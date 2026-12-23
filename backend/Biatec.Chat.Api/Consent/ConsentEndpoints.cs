using System.Text.Json;
using Biatec.Chat.Api.Auth;
using Biatec.Chat.Api.Chat.Confirm;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Api.Sessions;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Consent;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Api.Consent;

/// <summary>
/// The line the preview card shows about phone approval: predicted from Biatec OIDC <c>GET /consent/settings</c>, or the
/// fallback "may need approval on your phone" when that endpoint is missing or fails.
/// </summary>
public sealed class ConsentPredictor(ITokenVault vault, IConsentSettingsClient settings, IOptions<OidcOptions> oidc, ILogger<ConsentPredictor> log)
{
    /// <param name="defaultThresholdEur">
    /// The tenant's default threshold: used when the settings endpoint answers 404 / 501 (Biatec OIDC without the endpoint), so a value above it still
    /// predicts the phone and one at or below it says no approval is expected. Never less consent than that: any other failure keeps the fallback text.
    /// </param>
    public async Task<string> PredictAsync(ChatSession session, decimal? valueEur, CancellationToken ct, decimal? defaultThresholdEur = null)
    {
        try
        {
            var bearer = await vault.GetAccessTokenAsync(session.Id.ToString("N"), ct);
            if (bearer is null) return ConsentPrediction.FallbackText;
            var endpoint = new Uri(oidc.Value.Issuer.TrimEnd('/') + "/consent/settings");
            var fetched = await settings.FetchAsync(endpoint, bearer, ct);
            if (fetched.Settings is null && fetched.EndpointMissing && defaultThresholdEur is { } fallback)
                return ConsentPrediction.Describe(new ConsentSettings(fallback, DeviceEnrolled: true, DeviceActive: true, AlwaysAsk: false, CoolingOff: false, FirstUse: false), valueEur);
            return ConsentPrediction.Describe(fetched.Settings, valueEur);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            log.LogWarning("Consent prediction fell back: {ErrorType}", ex.GetType().Name);
            return ConsentPrediction.FallbackText;
        }
    }
}

public sealed record ConsentPollResponse
{
    public required Contracts.ConsentStatus Consent { get; init; }
    /// <summary>
    /// Set once the consent has ended: the outcome of the confirm path (landed, submitted, failed), with its transaction ids. The same for every
    /// caller: one that did not end the consent itself gets the outcome stored on the step. Null with state Approved or Denied: another caller is
    /// still finishing it, ask again; when it stays null for longer than <see cref="ConsentOrchestrator.SettleWait"/>, the outcome is unknown.
    /// </summary>
    public ConfirmResponse? Result { get; init; }
}

public static class ConsentRegistration
{
    public static IServiceCollection AddConsent(this IServiceCollection services)
    {
        services.AddHttpClient<ICibaTokenClient, CibaTokenClient>(c => c.Timeout = TimeSpan.FromSeconds(10));
        services.AddHttpClient<IConsentSettingsClient, ConsentSettingsClient>(c => c.Timeout = TimeSpan.FromSeconds(5));
        services.AddHttpClient<IConsentReceiptClient, ConsentReceiptClient>(c => c.Timeout = TimeSpan.FromSeconds(5))
            .ConfigurePrimaryHttpMessageHandler(() => new HttpClientHandler { AllowAutoRedirect = false }); // the session bearer is never replayed to a redirect target
        services.AddOptions<ConsentStreamOptions>();
        services.AddOptions<ConsentOptions>().BindConfiguration(ConsentOptions.Section);
        services.TryAddScoped<ConsentReceiptService>();
        services.AddHostedService<ConsentVerificationStartupCheck>();
        services.TryAddScoped<ConsentOrchestrator>();
        services.TryAddScoped<ConsentPredictor>();
        return services;
    }
}

public static class ConsentEndpoints
{
    /// <summary>
    /// No enum converter here: it would outrank the one on <see cref="ConsentState"/> and write "pending" where the contract (openapi.json) says
    /// "Pending", and the widget drops a consent whose state it does not know, binding code included.
    /// </summary>
    internal static readonly JsonSerializerOptions Json = new(JsonSerializerDefaults.Web);

    /// <summary>
    /// POST /chat/previews/{previewId}/consent polls once. POST /chat/previews/{previewId}/consent/stream is the consent
    /// status SSE: a <c>consent_status</c> event per poll, then a <c>confirm_result</c> event when the consent has ended (also when another
    /// tab ended it). An <c>error</c> event ends the stream when the session is gone.
    /// GET /chat/previews/{previewId}/consent/prediction is the card text. The global CSRF guard and the session cookie apply.
    /// </summary>
    public static IEndpointRouteBuilder MapConsent(this IEndpointRouteBuilder app)
    {
        app.MapPost("/chat/previews/{previewId:guid}/consent", async (Guid previewId, HttpContext ctx, ChatDbContext db, ConsentOrchestrator consent, TimeProvider clock) =>
        {
            ctx.Response.Headers.CacheControl = "no-store";
            var tenant = ctx.GetTenant()!;
            var session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
            if (session is null || session.Tier == Biatec.Chat.Core.Data.SessionTier.Anonymous) return Results.Unauthorized();
            try
            {
                var step = await consent.AdvanceAsync(tenant, session, previewId, ctx.RequestAborted);
                return Results.Json(new ConsentPollResponse { Consent = step.Status, Result = step.Result is null ? null : ToResponse(step.Result) }, Json);
            }
            catch (PreviewException ex) { return Problem(ex); }
        }).WithName("PollConsent");

        app.MapPost("/chat/previews/{previewId:guid}/consent/stream", async (Guid previewId, HttpContext ctx, ChatDbContext db, ConsentOrchestrator consent, TimeProvider clock, IOptions<ConsentStreamOptions> options) =>
        {
            var tenant = ctx.GetTenant()!;
            var session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
            if (session is null || session.Tier == Biatec.Chat.Core.Data.SessionTier.Anonymous) return Results.Unauthorized();

            ConsentAdvance first;
            try { first = await consent.AdvanceAsync(tenant, session, previewId, ctx.RequestAborted); }
            catch (PreviewException ex) { return Problem(ex); }

            ctx.Response.StatusCode = StatusCodes.Status200OK;
            ctx.Response.ContentType = "text/event-stream";
            ctx.Response.Headers.CacheControl = "no-store";
            ctx.Response.Headers["X-Accel-Buffering"] = "no";
            try
            {
                var step = first;
                while (true)
                {
                    await WriteAsync(ctx.Response, "consent_status", new ConsentStatusEvent(step.Status), ctx.RequestAborted);
                    if (step.Terminal)
                    {
                        if (step.Result is not null) await WriteAsync(ctx.Response, "confirm_result", ToResponse(step.Result), ctx.RequestAborted);
                        break;
                    }
                    // Never faster than the interval Biatec OIDC asked for (and raised on slow_down).
                    var wait = step.PollAfter is { } asked && asked > options.Value.Interval ? asked : options.Value.Interval;
                    await Task.Delay(wait, clock, ctx.RequestAborted);
                    // The stream outlives the request that opened it: a logout or an expired session ends it too (BCHAT-057).
                    session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
                    if (session is null || session.Tier == Biatec.Chat.Core.Data.SessionTier.Anonymous)
                    {
                        await WriteAsync(ctx.Response, "error", new { error = "SignInRequired", message = "Your session has ended. Please sign in again." }, ctx.RequestAborted);
                        break;
                    }
                    step = await consent.AdvanceAsync(tenant, session, previewId, ctx.RequestAborted);
                }
            }
            catch (OperationCanceledException) { }
            catch (PreviewException ex)
            {
                try { await WriteAsync(ctx.Response, "error", new { error = ex.Error.ToString(), message = ex.Message }, CancellationToken.None); }
                catch (Exception) { }
            }
            return Results.Empty;
        }).WithName("StreamConsent").Produces(StatusCodes.Status200OK, contentType: "text/event-stream");

        app.MapGet("/chat/previews/{previewId:guid}/consent/prediction", async (Guid previewId, decimal? valueEur, HttpContext ctx, ChatDbContext db, ConsentPredictor predictor, TimeProvider clock) =>
        {
            ctx.Response.Headers.CacheControl = "no-store";
            var tenant = ctx.GetTenant()!;
            var session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
            if (session is null || session.Tier == Biatec.Chat.Core.Data.SessionTier.Anonymous) return Results.Unauthorized();
            return Results.Json(new { text = await predictor.PredictAsync(session, valueEur, ctx.RequestAborted, tenant.ConsentThresholdCeilingEur) }, Json);
        }).WithName("ConsentPrediction");

        return app;
    }

    private static IResult Problem(PreviewException ex) => Results.Json(new { error = ex.Error.ToString(), message = ex.Message },
        statusCode: ex.Error == PreviewError.NotFound ? StatusCodes.Status404NotFound : StatusCodes.Status409Conflict);

    public static ConfirmResponse ToResponse(ConfirmResult r) => new()
    {
        Status = r.Outcome switch
        {
            ConfirmOutcome.AgentRestricted => r.ErrorCode ?? "agent_analyze_only",
            ConfirmOutcome.Landed => "landed",
            ConfirmOutcome.Submitted => "submitted",
            ConfirmOutcome.ConsentPending => "consent_pending",
            ConfirmOutcome.SignInUnavailable => "sign_in_unavailable",
            ConfirmOutcome.ScopeRequired => "scope_required",
            ConfirmOutcome.SignInRequired => "sign_in_required",
            ConfirmOutcome.AwaitingConfirmation => "awaiting_confirmation",
            ConfirmOutcome.InProgress => "in_progress",
            _ => "failed",
        },
        Message = r.Message, TxIds = r.TxIds, Consent = r.Consent, ReauthorizeScope = r.ReauthorizeScope, ResourceContent = r.ResourceContent, ErrorCode = r.ErrorCode,
    };

    private static async Task WriteAsync(HttpResponse res, string type, object payload, CancellationToken ct)
    {
        var data = JsonSerializer.Serialize(payload, payload is ChatEvent ? typeof(ChatEvent) : payload.GetType(), Json);
        await res.WriteAsync($"event: {type}\ndata: {data}\n\n", ct);
        await res.Body.FlushAsync(ct);
    }
}

public sealed class ConsentStreamOptions
{
    /// <summary>Wait between polls of the token endpoint. The authenticator flow answers within seconds.</summary>
    public TimeSpan Interval { get; set; } = TimeSpan.FromSeconds(2);
}
