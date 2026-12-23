using System.Collections.Concurrent;
using Biatec.Chat.Tools.Market;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Tools.Caps.Valuation;

public interface IEurPrices
{
    /// <summary>What one whole unit of an Algorand mainnet asset (0 is ALGO) is worth in EUR, or null when no price is known.</summary>
    Task<decimal?> PriceAsync(ulong assetId, CancellationToken ct);
}

/// <summary>
/// EUR prices from the last trades on Biatec DEX, for the backend's caps only (never shown to the user). An asset is priced
/// against the US dollar asset and through ALGO; when both exist the higher price counts, because one pool with a wrong price must
/// not make spending look small. The last known price of a pair bridges an outage until it is older than <see cref="MarketOptions.MaxPriceAge"/>.
/// </summary>
public sealed class EurPrices(IMarketPriceReader market, IOptions<MarketOptions> options, TimeProvider clock) : IEurPrices
{
    private const ulong Algo = 0;
    private const int MaxPairs = 1024;

    /// <summary>
    /// The dollar in EUR while the EURS market cannot say, or says something no exchange rate has been: one to one. That is above the rate of the
    /// last decades but for short periods, so a missing rate makes an action count a little more, and USDC never loses its value to an outage.
    /// </summary>
    public const decimal UsdFallbackRate = 1m;
    private const decimal MinUsdRate = 0.6m, MaxUsdRate = 1.25m;

    private readonly ConcurrentDictionary<(ulong, ulong), (DateTimeOffset AskedAt, MarketPrice? Last)> _pairs = new();

    public async Task<decimal?> PriceAsync(ulong assetId, CancellationToken ct)
    {
        var o = options.Value;
        if (assetId == o.EurAssetId) return 1m;
        var usd = await PairAsync(o.UsdAssetId, o.EurAssetId, ct) is { } rate and >= MinUsdRate and <= MaxUsdRate ? rate : UsdFallbackRate;
        if (assetId == o.UsdAssetId) return usd;

        var price = await PairAsync(assetId, o.UsdAssetId, ct);
        if (assetId != Algo && await PairAsync(assetId, Algo, ct) is { } inAlgo && await PairAsync(Algo, o.UsdAssetId, ct) is { } algo)
            price = Math.Max(price ?? 0m, inAlgo * algo);
        return price * usd;
    }

    /// <summary>The last price of the pair, asked for at most once per <see cref="MarketOptions.CacheDuration"/>, also when there was no answer: an outage must not slow down every confirm.</summary>
    private async Task<decimal?> PairAsync(ulong a, ulong b, CancellationToken ct)
    {
        var o = options.Value;
        var now = clock.GetUtcNow();
        if (!_pairs.TryGetValue((a, b), out var known) || now - known.AskedAt >= o.CacheDuration)
        {
            try { known = (now, await market.GetLastPriceAsync(a, b, o.MaxPriceAge, ct)); }
            catch (Exception e) when (e is MarketDataUnavailableException or OperationCanceledException) { known = (now, known.Last); }
            if (_pairs.Count >= MaxPairs && !_pairs.ContainsKey((a, b))) _pairs.Clear();
            _pairs[(a, b)] = known;
        }
        return known.Last is { } last && now - last.AsOf <= o.MaxPriceAge ? last.Price : null;
    }
}
