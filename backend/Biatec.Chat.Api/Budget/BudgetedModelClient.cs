using System.Runtime.CompilerServices;
using System.Text;
using System.Text.Json;
using Amazon.BedrockRuntime;
using Amazon.BedrockRuntime.Model;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Model;
using Biatec.Chat.Api.Tenancy;
using SessionTier = Biatec.Chat.Core.Data.SessionTier;
using Tenant = Biatec.Chat.Core.Data.Tenant;
using Message = Amazon.BedrockRuntime.Model.Message;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Api.Budget;

/// <summary>The tenant a model call is made for; null outside a tenant request.</summary>
public interface IBudgetTenantSource
{
    Tenant? Current { get; }
}

public sealed class HttpBudgetTenantSource(IHttpContextAccessor http) : IBudgetTenantSource
{
    public Tenant? Current => http.HttpContext?.GetTenant();
}

/// <summary>Both the tenant's and the global budget are used up, for every tier.</summary>
public sealed class BudgetExhaustedException() : Exception("The Bedrock budget for this window is used up.");

/// <summary>
/// Caps Bedrock spend per tenant and globally around any <see cref="IModelClient"/>. Each call reserves its largest
/// likely cost in the window's counters and settles it once, however it ends: to the priced usage, or, when no usage
/// arrived (caller gone, stall, error), to the input plus the output produced so far, or to nothing when the model never
/// ran. If the process dies in between, the reservation stays counted until the window ends. Before a call, anonymous sessions are held to <c>(1 - reserved share)</c> of
/// each budget: past it the breaker answers from the cached-answer store, or with a refusal, and Bedrock is not
/// called. Authenticated sessions may use the whole budget and get <see cref="BudgetExhaustedException"/> past it.
/// The check reads the counters before the call, so calls that start at the same moment can overshoot a budget by their own
/// cost; it is a cost limiter, not an exact quota. Redis errors fail open (logged), because the budget must never
/// take the chat down on its own.
/// </summary>
public sealed class BudgetedModelClient(
    IModelClient inner,
    IBudgetLedger ledger,
    IAnswerCache cache,
    IBudgetTenantSource tenants,
    IOptions<BudgetOptions> options,
    IOptions<BedrockOptions> bedrock,
    TimeProvider clock,
    ILogger<BudgetedModelClient> log,
    Biatec.Chat.Api.Telemetry.ChatMetrics? metrics = null) : IModelClient
{
    /// <summary>The refusal reason in <c>biatec.chat.refusals</c>; a cached answer is not counted.</summary>
    public const string RefusalReason = "budget_exhausted";

    public const string AnonymousRefusal = "Biatec Chat has reached its usage limit for anonymous questions for now. Please try again later.";
    public const string SignInHint = " Signing in keeps the assistant available.";
    private const string NoTenant = "-";

    private readonly BudgetOptions _o = options.Value;

    public async IAsyncEnumerable<ModelStreamEvent> StreamAsync(ModelRequest request, [EnumeratorCancellation] CancellationToken ct = default)
    {
        if (!_o.Enabled)
        {
            await foreach (var e in inner.StreamAsync(request, ct))
                yield return e;
            yield break;
        }

        var tenant = tenants.Current;
        var tenantId = tenant?.Id ?? NoTenant;
        var tenantCap = ToMicro(TenantUsd(tenant));
        var globalCap = ToMicro(_o.GlobalUsdPerWindow);
        var anonymous = request.Profile == ModelProfile.Anonymous;
        var modelId = BedrockModelClient.ModelIdFor(request, bedrock.Value);
        var answerKey = tenant is null ? null : AnswerKey.For(tenantId, request, modelId);

        // Reservation and settlement go to the same window, also when the call outlives it.
        var now = clock.GetUtcNow();
        var spend = await TryGetSpendAsync(tenantId, now, ct);
        if (spend is { } s)
        {
            var fullyUsed = s.TenantMicroUsd >= tenantCap || s.GlobalMicroUsd >= globalCap;
            var share = 1m - _o.ReservedAuthenticatedShare;
            var anonymousUsed = s.TenantMicroUsd >= (long)(tenantCap * share) || s.GlobalMicroUsd >= (long)(globalCap * share);
            if (anonymous && anonymousUsed)
            {
                log.LogWarning("Bedrock budget breaker open for anonymous sessions of tenant {Tenant}", tenantId);
                var cached = answerKey is null ? null : await TryGetCachedAsync(answerKey, ct);
                if (cached is null) metrics?.Refusal(SessionTier.Anonymous, RefusalReason);
                foreach (var e in Answer(cached ?? AnonymousRefusal + (fullyUsed ? "" : SignInHint)))
                    yield return e;
                yield break;
            }
            if (fullyUsed)
            {
                log.LogWarning("Bedrock budget used up for tenant {Tenant}", tenantId);
                metrics?.Refusal(SessionTier.Authenticated, RefusalReason);
                throw new BudgetExhaustedException();
            }
        }

        var text = new StringBuilder();
        var toolUse = false;
        string? stopReason = null;
        var meter = new ModelCallMeter();
        var price = ModelPrices.For(modelId, _o.Prices);
        var inputTokens = ModelCostEstimate.InputTokens(request);
        long? usageCost = null;
        var started = false;
        long seenBytes = 0;

        // With the counters unreadable there is nothing to hold the reservation against; the cost is still added at the end.
        var reserved = spend is null ? 0 : ModelCostEstimate.MicroUsd(inputTokens, Math.Max(0, BedrockModelClient.MaxTokensFor(request, bedrock.Value)), price);
        if (!await TryAddAsync(tenantId, reserved, now)) reserved = 0;
        try
        {
            await foreach (var e in inner.StreamAsync(request with { Meter = meter }, ct))
            {
                started = true;
                switch (e)
                {
                    case ModelTextDelta d: text.Append(d.Text); seenBytes += Encoding.UTF8.GetByteCount(d.Text); break;
                    case ModelToolUse t: toolUse = true; seenBytes += Encoding.UTF8.GetByteCount(t.InputJson); break;
                    case ModelMessageStop stop: stopReason = stop.StopReason; break;
                    case ModelUsage u: usageCost = (usageCost ?? 0) + ModelPrices.MicroUsd(u, ModelPrices.For(u.ModelId, _o.Prices)); break;
                }
                yield return e;
            }
        }
        finally
        {
            var (attempts, outputBytes) = meter.Unreported(lastReported: usageCost is not null);
            if (usageCost is null && started)
            {
                // Also right for a client that doesn't fill the meter.
                attempts = Math.Max(1, attempts);
                outputBytes = Math.Max(outputBytes, seenBytes);
            }
            var cost = (usageCost ?? 0) + ModelCostEstimate.MicroUsd(attempts * inputTokens, ModelCostEstimate.Tokens(outputBytes), price);
            await TryAddAsync(tenantId, cost - reserved, now);
        }

        // Only a complete, tool-free answer to a conversation's single question is reusable as a cached answer.
        if (answerKey is not null && !toolUse && stopReason == "end_turn" && text.Length > 0)
            await TryPutCachedAsync(answerKey, text.ToString(), ct);
    }

    /// <summary>The tenant's <c>bedrockBudgets.usdPerWindow</c>, or the configured default.</summary>
    public decimal TenantUsd(Tenant? tenant)
    {
        if (string.IsNullOrWhiteSpace(tenant?.BedrockBudgets)) return _o.TenantUsdPerWindow;
        try
        {
            using var doc = JsonDocument.Parse(tenant.BedrockBudgets);
            return doc.RootElement.ValueKind == JsonValueKind.Object
                && doc.RootElement.TryGetProperty("usdPerWindow", out var v) && v.TryGetDecimal(out var usd) && usd >= 0
                ? usd : _o.TenantUsdPerWindow;
        }
        catch (JsonException)
        {
            return _o.TenantUsdPerWindow;
        }
    }

    private static IEnumerable<ModelStreamEvent> Answer(string text)
    {
        yield return new ModelTextDelta(text);
        yield return new ModelMessageStop("end_turn", new Message { Role = ConversationRole.Assistant, Content = [new ContentBlock { Text = text }] });
    }

    private static long ToMicro(decimal usd) => (long)Math.Min(usd * 1_000_000m, long.MaxValue);

    private async Task<BudgetSpend?> TryGetSpendAsync(string tenantId, DateTimeOffset now, CancellationToken ct)
    {
        try { return await ledger.GetAsync(tenantId, now, ct); }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            log.LogWarning("Bedrock budget read failed, not enforcing: {ErrorType}", ex.GetType().Name);
            return null;
        }
    }

    private async Task<bool> TryAddAsync(string tenantId, long microUsd, DateTimeOffset now)
    {
        if (microUsd == 0) return true;
        // The model is paid for either way, so the spend is recorded even if the caller has gone.
        try
        {
            await ledger.AddAsync(tenantId, microUsd, now, CancellationToken.None);
            return true;
        }
        catch (Exception ex)
        {
            log.LogWarning("Bedrock budget update failed, {MicroUsd} micro-USD not counted: {ErrorType}", microUsd, ex.GetType().Name);
            return false;
        }
    }

    private async Task<string?> TryGetCachedAsync(string key, CancellationToken ct)
    {
        try { return await cache.GetAsync(key, ct); }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            log.LogWarning("Cached answer read failed: {ErrorType}", ex.GetType().Name);
            return null;
        }
    }

    private async Task TryPutCachedAsync(string key, string answer, CancellationToken ct)
    {
        try { await cache.PutAsync(key, answer, ct); }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            log.LogWarning("Cached answer write failed: {ErrorType}", ex.GetType().Name);
        }
    }
}
