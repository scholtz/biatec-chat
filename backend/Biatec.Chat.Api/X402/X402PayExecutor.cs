using System.Globalization;
using System.Text.Json.Nodes;
using Biatec.Chat.Api.Chat.Confirm;
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Api.Orchestration;
using Biatec.Chat.Api.Wallet.Read;
using Biatec.Chat.Core.Canonical;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Builders;
using Biatec.Chat.Tools.Mcp;
using Biatec.Chat.Tools.X402;
using Microsoft.Extensions.DependencyInjection;

namespace Biatec.Chat.Api.X402;

/// <summary>
/// <c>x402.pay</c>: builds the USDC transfer for an x402-protected resource and shows it as a preview. The preview's amount
/// is what the built group decodes to, not the seller's advertised price. Nothing is signed or paid here: the user confirms
/// the preview, the group goes to Biatec OIDC for signing, and only then does the facilitator settle.
/// Only registered when the platform flag <c>X402:Enabled</c> is on; the tool gate additionally needs the tenant's x402Enabled.
/// </summary>
public sealed class X402PayExecutor(IServiceScopeFactory scopes, IBiatecMcpClient mcp, TimeProvider clock) : IToolExecutor
{
    public const int UsdcDecimals = 6;
    /// <summary>Roughly the block time, used to turn the group's round window into a wall-clock expiry.</summary>
    private const double SecondsPerRound = 2.8;
    private static readonly TimeSpan MaxStepLifetime = TimeSpan.FromMinutes(30);

    public string CapabilityName => "x402.pay";
    public string? StatusLabel(JsonNode arguments) => "Preparing the x402 payment";

    public async Task<ToolExecutionResult> ExecuteAsync(ToolExecutionContext context, JsonNode arguments, CancellationToken ct)
    {
        // Defence in depth: the gate already hid the capability unless the tenant flag was on.
        if (context.Tier != Core.Data.SessionTier.Authenticated || context.Tenant?.X402Enabled != true)
            return new ToolExecutionResult("x402 payments are not available.", true);

        var network = Arg(arguments, "network");
        var from = Arg(arguments, "from");
        var resourceUrl = Arg(arguments, "resourceUrl");
        if (string.IsNullOrWhiteSpace(network) || !X402PayService.UsdcAssetIds.ContainsKey(network))
            return new ToolExecutionResult("network must be \"mainnet\" or \"testnet\".", true);
        if (string.IsNullOrWhiteSpace(from) || string.IsNullOrWhiteSpace(resourceUrl))
            return new ToolExecutionResult("from and resourceUrl are required strings.", true);

        var own = await mcp.ListAlgorandAddressesAsync(new McpCallContext(context.TenantId, context.SessionId, context.Scopes), ct);
        if (own.IsError) return new ToolExecutionResult("The addresses could not be read. Tell the user to try again.", true);
        if (!WalletReadExecutor.ParseAddresses(own.Json).Contains(from, StringComparer.Ordinal))
            return new ToolExecutionResult("That address does not belong to the signed-in user. Use wallet.listAddresses to see the user's addresses.", true);

        using var scope = scopes.CreateScope();
        var pay = scope.ServiceProvider.GetRequiredService<X402PayService>();
        X402Preparation prep;
        try { prep = await pay.PrepareAsync(network, from, resourceUrl, ct); }
        catch (X402PolicyException e) { return new ToolExecutionResult($"The resource cannot be used: {e.Code}. {e.Message}", true); }
        catch (X402Exception e) { return new ToolExecutionResult($"The payment could not be prepared: {e.Code}. {e.Message}", true); }

        var t = prep.Transfer;
        var amount = FormatUsdc(t.Amount);
        var (_, lastValid) = prep.Group.ValidityWindow();
        var window = ExpiryWindow(prep.Group.Transactions.Min(x => x.FirstValid), lastValid);
        var expires = clock.GetUtcNow() + window;

        // The step carries the name the confirm step, Biatec OIDC and Biatec MCP use. The canonical JSON keeps the chat name: settlement rebuilds the requirements from it.
        var stepNetwork = McpNetworks.Algorand(network);
        var canonical = JsonCanonicalizer.Canonicalize(new JsonObject
        {
            ["capability"] = CapabilityName,
            ["network"] = network,
            ["resourceUrl"] = prep.ResourceUrl,
            ["from"] = t.Sender,
            ["payTo"] = t.Receiver,
            ["assetId"] = t.AssetId.ToString(CultureInfo.InvariantCulture),
            ["amount"] = t.Amount.ToString(CultureInfo.InvariantCulture),
            ["groupHash"] = prep.Group.GroupHash,
        });

        var previews = scope.ServiceProvider.GetRequiredService<ActionPreviewService>();
        var snapshot = await previews.CreateAsync(new NewPreviewSpec(
            context.ConversationId, CapabilityName, canonical,
            [new NewStepSpec(ActionStepKind.Sign, prep.Group.GroupHash, expires, UnsignedGroup: new JsonArray(prep.Group.ToBase64().Select(b => (JsonNode?)JsonValue.Create(b)).ToArray()).ToJsonString(),
                SenderAddress: t.Sender, Network: stepNetwork, FirstValid: (long)prep.Group.Transactions.Min(x => x.FirstValid), LastValid: (long)lastValid)]), ct);

        var intent = $"Pay {amount} USDC to {t.Receiver} for {prep.ResourceUrl}";
        var card = new Contracts.ActionPreview
        {
            PreviewId = snapshot.Preview.Id.ToString(),
            Capability = CapabilityName,
            Intent = intent,
            Network = stepNetwork,
            GenesisId = prep.Group.Transactions[0].GenesisId ?? "",
            Status = Contracts.ActionPreviewStatus.AwaitingConfirmation,
            ExpiresAt = snapshot.Preview.ExpiresAt,
            Steps =
            [
                new Contracts.ActionStep
                {
                    StepId = snapshot.Steps[0].Id.ToString(),
                    Index = 0,
                    Title = "Pay for the resource",
                    Status = Contracts.ActionPreviewStatus.AwaitingConfirmation,
                    GroupHash = prep.Group.GroupHash,
                    From = t.Sender,
                    To = t.Receiver,
                    Assets = [new AssetAmount { AssetId = t.AssetId.ToString(CultureInfo.InvariantCulture), Symbol = "USDC", Amount = t.Amount.ToString(CultureInfo.InvariantCulture), Decimals = UsdcDecimals }],
                    FeeAmount = GroupFees.Display(prep.Group.Transactions.Select(x => x.Fee)),
                    SimulationSummary = $"Decoded from the built transaction: {amount} USDC from {t.Sender} to {t.Receiver}.",
                },
            ],
            // x402 predicts no step-up; if OIDC asks at confirm time the confirm flow reports consent_pending.
            ExpectsAuthenticatorApproval = snapshot.Preview.PredictedNeedsConsent,
        };

        var content = new JsonObject
        {
            ["previewId"] = card.PreviewId,
            ["status"] = "awaiting_confirmation",
            ["intent"] = intent,
            ["amountUsdc"] = amount,
            ["note"] = "The user must confirm the preview card. Nothing has been paid.",
        };
        return new ToolExecutionResult(content.ToJsonString(), false, [new PreviewCardEvent(card)]);
    }

    /// <summary>Wall-clock lifetime of the group's round window, capped at <see cref="MaxStepLifetime"/>.</summary>
    public static TimeSpan ExpiryWindow(ulong firstValid, ulong lastValid)
    {
        var rounds = lastValid > firstValid ? lastValid - firstValid : 0;
        var window = TimeSpan.FromSeconds(rounds * SecondsPerRound);
        return window < MaxStepLifetime ? window : MaxStepLifetime;
    }

    private static string? Arg(JsonNode arguments, string name) =>
        arguments is JsonObject o && o[name] is JsonValue v && v.TryGetValue<string>(out var s) ? s : null;

    internal static string FormatUsdc(ulong baseUnits)
    {
        var whole = baseUnits / 1_000_000UL;
        var frac = baseUnits % 1_000_000UL;
        return frac == 0 ? whole.ToString(CultureInfo.InvariantCulture) : $"{whole}.{frac:D6}".TrimEnd('0');
    }
}

public static class X402Registration
{
    /// <summary>
    /// Registers the x402 executor only when <c>X402:Enabled</c> is true. With the flag off (the default) nothing is
    /// registered, so no x402 client, policy or executor exists and the capability stays unreachable.
    /// </summary>
    public static IServiceCollection AddX402Pay(this IServiceCollection services, Microsoft.Extensions.Configuration.IConfiguration configuration)
    {
        if (!configuration.GetValue<bool>($"{X402Options.Section}:Enabled")) return services;
        services.AddBuildersClient(configuration);
        services.AddX402(configuration);
        services.AddSingleton<IToolExecutor, X402PayExecutor>();
        services.AddSingleton<ISettlementHandler, X402SettlementHandler>();
        return services;
    }
}
