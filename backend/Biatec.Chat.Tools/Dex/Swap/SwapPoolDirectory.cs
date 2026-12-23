using System.Globalization;
using Biatec.Chat.Tools.Builders;
using Biatec.Chat.Tools.Dex.Liquidity;

namespace Biatec.Chat.Tools.Dex.Swap;

/// <summary>Lists the registered Biatec DEX pools of an asset pair.</summary>
public interface ISwapPoolDirectory
{
    /// <summary>Pools the <paramref name="account"/> may use are in <c>Pools</c>, with the chain's own facts; the rest are in <c>Excluded</c>.</summary>
    Task<SwapPoolListing> ListAsync(string network, ulong assetA, ulong assetB, string account, CancellationToken ct = default);
}

public sealed class SwapPoolDirectoryException(string message) : Exception(message);

/// <summary>
/// The pools as <see cref="ILiquidityBuilder"/> lists them: the sidecar only proposes app ids, each one is confirmed on the
/// chain, and an answer that is too large or names anything else is refused.
/// </summary>
public sealed class SwapPoolDirectory(ILiquidityBuilder liquidity) : ISwapPoolDirectory
{
    /// <summary><see cref="PoolInfo.FeePercent"/> is the pool's 1e9-scaled fee times 100, as decimal text.</summary>
    private const decimal FeeUnitsPerPercent = 10_000_000m;

    public async Task<SwapPoolListing> ListAsync(string network, ulong assetA, ulong assetB, string account, CancellationToken ct = default)
    {
        PoolListing listing;
        try { listing = await liquidity.ListPoolsAsync(network, assetA, assetB, null, account, ct); }
        catch (Exception e) when (e is BuilderException or LiquidityBuildException or HttpRequestException
            || (e is TaskCanceledException && !ct.IsCancellationRequested))
        {
            throw new SwapPoolDirectoryException($"The pools could not be listed: {e.Message}");
        }
        return new SwapPoolListing(
            listing.Pools.Select(p => new SwapPool(p.AppId, p.AssetA, p.AssetB, RawFee(p.FeePercent), p.FeePercent, p.PriceMin, p.PriceMax,
                p.CurrentPrice, p.Liquidity, p.VerificationClass)).ToList(),
            listing.Excluded.Select(e => new SwapPoolExclusion(e.AppId, e.RequiredVerificationClass, "verification_class")).ToList(),
            listing.AccountVerificationClass);
    }

    private static string RawFee(string percent) =>
        (decimal.Parse(percent, NumberStyles.AllowDecimalPoint, CultureInfo.InvariantCulture) * FeeUnitsPerPercent).ToString("0", CultureInfo.InvariantCulture);
}
