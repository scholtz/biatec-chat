using System.Globalization;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Dex.Liquidity;
using Biatec.Chat.Tools.Safe.Proposals;

namespace Biatec.Chat.Tools.Dex.Swap;

/// <summary>
/// Checks that a group returned by a builder or by Biatec MCP is the swap the card describes, before the card is built.
/// Only one shape is accepted, the one <c>clammSwapTxs</c> builds: the transfer of the requested asset and amount to the
/// pool, then the pool's <c>swap</c> call with the card's minimum. Everything else is refused.
/// </summary>
public static class SwapGroupVerifier
{
    private const string ZeroAddress = "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAY5HFKQ";

    /// <summary>The whole check. <paramref name="pool"/> must come from <see cref="ILiquidityPoolRegistry"/>, not from the builder.</summary>
    /// <exception cref="GroupException">The group differs from the request.</exception>
    public static void Verify(IReadOnlyList<string> base64, IReadOnlyList<Transaction> txs, SwapRequest req, PoolInfo pool, ulong amount, ulong minimum)
    {
        AlgorandGroup.RequireNoHiddenFields(base64, txs);
        Verify(txs, req.From, req.FromAssetId, amount, pool.AppId);

        var apps = BiatecDexApps.For(req.Network) ?? throw new GroupException("No Biatec DEX deployment is known for this network.");
        if (txs.Any(t => !AlgorandGenesis.Matches(t, req.Network))) throw new GroupException("The swap belongs to a different network.");
        if ((req.FromAssetId, req.ToAssetId) != (pool.AssetA, pool.AssetB) && (req.ToAssetId, req.FromAssetId) != (pool.AssetA, pool.AssetB))
            throw new GroupException("The pool does not trade the requested assets.");
        // The pool does not check the received amount at all when its minimum is zero.
        if (minimum == 0) throw new GroupException("The swap has no minimum received.");
        var call = (ApplicationNoopTransaction)txs[1];
        if (!apps.IsSwapCall(call.ApplicationArgs?.ToList() ?? [], pool.AssetA, pool.AssetB, minimum))
            throw new GroupException(string.Create(CultureInfo.InvariantCulture, $"The pool call is not a swap of the pool's assets for at least {minimum}."));
        if (!apps.RefersOnlyTo(call, req.From, pool.AppId, pool.AssetA, pool.AssetB))
            throw new GroupException("The pool call refers to something other than the pool's own apps and assets.");
    }

    /// <summary>
    /// The group's shape alone: the funding transfer to the pool and one plain call to it, both the user's, nothing else.
    /// It does not look at what the call does, so it is not enough for a preview.
    /// </summary>
    /// <exception cref="GroupException">The group differs from the request.</exception>
    public static void Verify(IReadOnlyList<Transaction> txs, string from, ulong fromAssetId, ulong amount, ulong poolAppId)
    {
        if (txs.Count != 2) throw new GroupException("The swap is not exactly a transfer to the pool and a call to it.");
        foreach (var tx in txs)
        {
            if (!Same(tx.Sender, from)) throw new GroupException("A transaction in the swap is not sent from the user's address.");
            if (IsSet(tx.RekeyTo)) throw new GroupException("A transaction in the swap rekeys an account.");
            if (GroupFees.TooHigh(tx.Fee, tx is ApplicationCallTransaction)) throw new GroupException("A transaction in the swap pays an unexpectedly high fee.");
        }

        var (asset, sent, receiver) = txs[0] switch
        {
            PaymentTransaction pay when !IsSet(pay.CloseRemainderTo) => (0UL, pay.Amount ?? 0, pay.Receiver),
            AssetClawbackTransaction or AssetCloseTransaction or AssetAcceptTransaction => throw new GroupException("The swap does not start with a plain transfer."),
            AssetTransferTransaction axfer => (axfer.XferAsset, axfer.AssetAmount, axfer.AssetReceiver),
            _ => throw new GroupException("The swap does not start with a plain transfer."),
        };
        // An asset transfer of asset 0 is not ALGO.
        if (asset != fromAssetId || sent != amount || (asset == 0) != (txs[0] is PaymentTransaction))
            throw new GroupException("The swap does not send the requested asset and amount from the user's account.");
        if (receiver is null || !Same(receiver, Algorand.Address.ForApplication(poolAppId).EncodeAsString()))
            throw new GroupException("The swap pays someone other than the pool.");
        if (txs[1] is not ApplicationNoopTransaction call || call.ApplicationId != poolAppId)
            throw new GroupException("The swap does not call the chosen pool.");
    }

    private static bool Same(Algorand.Address? a, string b) => a is not null && string.Equals(a.EncodeAsString(), b, StringComparison.Ordinal);

    private static bool IsSet(Algorand.Address? a) => a is not null && a.EncodeAsString() != ZeroAddress;
}
