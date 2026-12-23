namespace Biatec.Chat.Tools.Dex.Liquidity;

/// <summary>
/// The Biatec DEX pools as the chain itself knows them, read through the backend's own algod and never through the
/// builder sidecar. A group is only verified against a pool that comes from here.
/// </summary>
public interface ILiquidityPoolRegistry
{
    /// <summary>The pool with its on-chain facts, or null when the app is not registered at the network's Biatec pool provider or does not use Biatec's own configuration app.</summary>
    /// <exception cref="PoolUnconfirmedException">The chain could not be asked (no algod for the network, or it did not answer).</exception>
    Task<PoolInfo?> FindAsync(string network, ulong appId, CancellationToken ct = default);
}

/// <summary>A pool could not be checked on the chain, so nothing is built with it.</summary>
public sealed class PoolUnconfirmedException(string message) : LiquidityBuildException(message)
{
    /// <summary>What the executors tell the model.</summary>
    public const string PublicMessage = "The pool could not be confirmed on the chain right now, so nothing was previewed. Tell the user to try again later.";
}
