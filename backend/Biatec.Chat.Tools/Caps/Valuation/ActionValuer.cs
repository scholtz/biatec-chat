using System.Numerics;
using System.Text.Json;
using System.Text.Json.Nodes;
using Algorand;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Dex.Liquidity;
using Biatec.Chat.Tools.Market;
using Biatec.Chat.Tools.Safe.Proposals;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Tools.Caps.Valuation;

/// <param name="Eur">The value of everything that has a price.</param>
/// <param name="Complete">False when something that leaves the account has no known value: <paramref name="Eur"/> is then only a lower bound.</param>
/// <param name="PriceAsOf">The time of the oldest market price in it; null when no market price was needed or none was found.</param>
public sealed record ActionValue(decimal Eur, bool Complete, DateTimeOffset? PriceAsOf = null);

/// <summary>Values one signing request in EUR for the caps, from the group that is about to be signed.</summary>
public interface IActionValuer
{
    Task<ActionValue> ValueAsync(ActionPreview preview, IReadOnlyList<Transaction> group, CancellationToken ct = default);
}

/// <summary>
/// The backend's own valuation (the documented fallback of required-changes row 11). It reads the stored group, not the preview's text, so every step of
/// an action counts what that step moves: all payments and asset transfers that leave the sender are added up (both sides of a deposit), transfers to the
/// sender itself and opt-ins are zero, and network fees are left out (they are capped elsewhere). LP tokens given back to a registered Biatec DEX pool
/// are worth their share of what the pool holds. A <c>safe.approve</c> is worth the payload it authorizes. Whatever cannot be read or priced makes the
/// value incomplete, never zero.
/// </summary>
/// <param name="pools">Null when the liquidity capabilities are not configured: LP tokens then have no known value.</param>
public sealed class ActionValuer(IEurPrices prices, IAlgodAssetReader? assets, ILiquidityPoolRegistry? pools, IOptions<MarketOptions> options) : IActionValuer
{
    /// <summary>All lookups together: a confirm does not wait longer for its value.</summary>
    public static readonly TimeSpan Budget = TimeSpan.FromSeconds(5);
    /// <summary>Stands for every larger amount: over any cap, and still storable.</summary>
    public const decimal MaxEur = 1_000_000_000_000m;
    private const string Network = "mainnet";
    private const string StepNetwork = "algorand-mainnet";
    private const decimal PoolScale = 1_000_000_000m;
    /// <summary>LP tokens have 6 decimals, the pool counts liquidity with 9.</summary>
    private const decimal LpToPoolScale = 1_000m;

    private sealed record Outflow(ulong AssetId, BigInteger Amount);
    private sealed record Movements(List<Outflow> Out, List<ulong> Apps) { public bool Complete { get; set; } = true; }

    public async Task<ActionValue> ValueAsync(ActionPreview preview, IReadOnlyList<Transaction> group, CancellationToken ct = default)
    {
        // Prices are mainnet's. The genesis hash is what binds the signature to a chain.
        if (group.Count == 0 || !group.All(t => AlgorandGenesis.Matches(t, Network))) return new ActionValue(0m, false);
        var moves = SpendCaps.KindOf(preview.Capability) == CapKind.SafeApproval ? OfPayload(preview.CanonicalJson) : OfGroup(group);

        using var budget = CancellationTokenSource.CreateLinkedTokenSource(ct);
        budget.CancelAfter(Budget);
        var (sum, complete) = (0m, moves.Complete);
        DateTimeOffset? asOf = null;
        foreach (var o in moves.Out.GroupBy(x => x.AssetId).Select(g => new Outflow(g.Key, g.Aggregate(BigInteger.Zero, (s, x) => s + x.Amount))).Where(x => x.Amount.Sign > 0))
        {
            EurPrice? value;
            try { value = await ValueAsync(o, moves.Apps, budget.Token); }
            catch (OverflowException) { value = new EurPrice(MaxEur, null); }
            catch (OperationCanceledException) when (!ct.IsCancellationRequested) { value = null; }
            if (value is null) { complete = false; continue; }
            sum = Math.Min(MaxEur, sum + Math.Min(MaxEur, value.Eur));
            asOf = EurPrices.Older(asOf, value.AsOf);
        }
        ct.ThrowIfCancellationRequested();
        // Rounded up to what the database keeps, so a tiny amount never becomes nothing.
        return new ActionValue(Math.Ceiling(sum * 100_000_000m) / 100_000_000m, complete, asOf);
    }

    private async Task<EurPrice?> ValueAsync(Outflow o, IReadOnlyList<ulong> apps, CancellationToken ct)
    {
        // An LP token is worth its share of the pool or an unknown amount, never what somebody trades it for.
        var (maybeLp, lp) = await LpValueAsync(o, apps, ct);
        if (maybeLp) return lp;
        if (await prices.PriceAsync(o.AssetId, ct) is not { } price || await DecimalsAsync(o.AssetId, ct) is not { } decimals) return null;
        return new EurPrice((decimal)o.Amount / Pow10(decimals) * price.Eur, price.AsOf);
    }

    /// <summary>The LP token of a pool the same group calls: the share of both of the pool's assets it gives back. Its value is null when either side has no known price, or when it cannot be told whether it is one.</summary>
    private async Task<(bool MaybeLp, EurPrice? Value)> LpValueAsync(Outflow o, IReadOnlyList<ulong> apps, CancellationToken ct)
    {
        if (pools is null || o.AssetId == 0 || o.AssetId == options.Value.EurAssetId || o.AssetId == options.Value.UsdAssetId) return (false, null);
        var unconfirmed = false;
        foreach (var app in apps.Distinct().Take(4))
        {
            PoolInfo? pool;
            try { pool = await pools.FindAsync(Network, app, ct); }
            catch (PoolUnconfirmedException) { unconfirmed = true; continue; }
            if (pool?.LpTokenId != o.AssetId) continue;
            if (pool.Reserves is not { } r) return (true, null);
            if (await prices.PriceAsync(pool.AssetA, ct) is not { } a || await prices.PriceAsync(pool.AssetB, ct) is not { } b) return (true, null);
            var share = Math.Min(1m, (decimal)o.Amount * LpToPoolScale / (decimal)r.UserLiquidity);
            return (true, new EurPrice(share * ((decimal)r.AssetA / PoolScale * a.Eur + (decimal)r.AssetB / PoolScale * b.Eur), EurPrices.Older(a.AsOf, b.AsOf)));
        }
        return (unconfirmed, null);
    }

    private async Task<int?> DecimalsAsync(ulong assetId, CancellationToken ct) =>
        assetId == 0 || assetId == options.Value.EurAssetId || assetId == options.Value.UsdAssetId ? 6
            : assets is null ? null : (await assets.GetAssetAsync(StepNetwork, assetId, ct))?.Decimals;

    private static decimal Pow10(int decimals)
    {
        var p = 1m;
        for (var i = 0; i < decimals; i++) p *= 10m;
        return p;
    }

    private static Movements OfGroup(IReadOnlyList<Transaction> group)
    {
        var m = new Movements([], []);
        foreach (var tx in group)
        {
            var self = tx.Sender.EncodeAsString();
            if (IsSet(tx.RekeyTo)) m.Complete = false; // hands over the whole account
            switch (tx)
            {
                case PaymentTransaction { CloseRemainderTo: var close } when IsSet(close): m.Complete = false; break;
                case PaymentTransaction pay: Add(0, pay.Amount ?? 0, pay.Receiver); break;
                case AssetClawbackTransaction or AssetCloseTransaction: m.Complete = false; break;
                case AssetTransferTransaction axfer: Add(axfer.XferAsset, axfer.AssetAmount, axfer.AssetReceiver); break;
                case AssetAcceptTransaction: break; // an opt-in: zero, to the sender itself
                // A call moves nothing of the sender's by itself: what it takes is transferred next to it.
                case ApplicationNoopTransaction call: if (call.ApplicationId is { } app and > 0) m.Apps.Add(app); break;
                case ApplicationOptInTransaction: break;
                default: m.Complete = false; break;
            }

            void Add(ulong asset, ulong amount, Address? receiver)
            {
                if (receiver?.EncodeAsString() != self) m.Out.Add(new Outflow(asset, amount));
            }
        }
        return m;
    }

    /// <summary>The payload of the safe proposal, as the preview stored it (sanitized text fields).</summary>
    private static Movements OfPayload(string canonicalJson)
    {
        var m = new Movements([], []);
        JsonObject? root;
        try { root = JsonNode.Parse(canonicalJson) as JsonObject; }
        catch (JsonException) { root = null; }
        if (root?["payload"] is not JsonArray { Count: > 0 } payload) { m.Complete = false; return m; }
        if (!SafeProposalService.MovesValue(payload)) return m; // opt-ins and administrative changes
        var safe = root["safeAddress"]?.ToString();
        foreach (var e in payload)
        {
            var type = e?["type"]?.ToString();
            if (type is "payment" or "assetTransfer" or "optIn")
            {
                if (e!["closesAccountTo"] is not null || e["closesAssetTo"] is not null
                    || !BigInteger.TryParse(e["amount"]?.ToString(), System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out var amount)
                    || !TryId(type == "payment" ? "0" : e["assetId"]?.ToString(), out var asset)) { m.Complete = false; continue; }
                if (safe is null || e["receiver"]?.ToString() != safe) m.Out.Add(new Outflow(asset, amount));
            }
            else if (type == "appCall" && TryId(e!["appId"]?.ToString(), out var app)) m.Apps.Add(app);
            else if (SafeProposalService.MovesValue([e?.DeepClone()])) m.Complete = false;
        }
        return m;

        static bool TryId(string? s, out ulong id) => ulong.TryParse(s, System.Globalization.NumberStyles.None, System.Globalization.CultureInfo.InvariantCulture, out id);
    }

    private static bool IsSet(Address? a) => a?.Bytes is { } b && b.Any(x => x != 0);
}
