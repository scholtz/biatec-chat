using System.Collections.Concurrent;
using System.Diagnostics;
using Biatec.Chat.Tools.Market;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Tools.Caps.Valuation;

/// <param name="Eur">What one whole unit is worth.</param>
/// <param name="AsOf">The age of the oldest market price it rests on; null when it rests on none (the euro asset, or the assumed dollar rate).</param>
public sealed record EurPrice(decimal Eur, DateTimeOffset? AsOf);

public interface IEurPrices
{
    /// <summary>
    /// What one whole unit of an Algorand mainnet asset (0 is ALGO) is worth in EUR, or null when that is not known. Throws when <paramref name="ct"/> is
    /// cancelled: a caller that left has learned nothing about the price.
    /// </summary>
    Task<EurPrice?> PriceAsync(ulong assetId, CancellationToken ct);
}

/// <summary>
/// EUR prices from Biatec DEX, for the backend's caps only (never shown to the user). An asset is priced against the US dollar asset and through ALGO;
/// when both exist the higher price counts, because one pool with a wrong price must not make spending look small. For the same reason a route that was
/// <b>not answered</b> is not the same as one that <b>has no market</b>: without its last known price the asset has no known price at all, whatever the
/// other route says. The last known price of a pair bridges an outage until it is older than <see cref="MarketOptions.MaxPriceAge"/>.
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

    /// <summary>How long callers wait for one lookup, counted from its start. The lookup itself goes on, so the next confirm finds its answer.</summary>
    private static readonly TimeSpan Wait = TimeSpan.FromSeconds(3);
    /// <summary>After no answer: an outage must not slow down every confirm, and a hiccup must not last long.</summary>
    private static readonly TimeSpan AskAgain = TimeSpan.FromSeconds(10);

    /// <summary>One pair. The lookup belongs to nobody: no caller's cancellation ends it or decides what is remembered.</summary>
    private sealed class Pair
    {
        public Task? Lookup;
        public long StartedAt;
        public DateTimeOffset AskFrom = DateTimeOffset.MinValue;
        /// <summary>The last lookup was answered, with a price or with "no market".</summary>
        public bool Answered;
        public MarketPrice? Last;
    }

    /// <summary>Price null and Answered: the pair has no market. Price null and not Answered: nobody knows.</summary>
    private sealed record Quote(MarketPrice? Price, bool Answered);

    private readonly ConcurrentDictionary<(ulong, ulong), Pair> _pairs = new();

    public async Task<EurPrice?> PriceAsync(ulong assetId, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        var o = options.Value;
        if (assetId == o.EurAssetId) return new EurPrice(1m, null);
        // Asked together: a market that does not answer costs one wait, not one per pair.
        var usdRate = QuoteAsync(o.UsdAssetId, o.EurAssetId, ct);
        var direct = assetId == o.UsdAssetId ? null : QuoteAsync(assetId, o.UsdAssetId, ct);
        var inAlgo = direct is null || assetId == Algo ? null : QuoteAsync(assetId, Algo, ct);
        var algo = inAlgo is null ? null : QuoteAsync(Algo, o.UsdAssetId, ct);
        await Task.WhenAll(new Task?[] { usdRate, direct, inAlgo, algo }.OfType<Task>());

        var usd = (await usdRate).Price is { Price: >= MinUsdRate and <= MaxUsdRate } rate ? new EurPrice(rate.Price, rate.AsOf) : new EurPrice(UsdFallbackRate, null);
        if (direct is null) return usd;

        var best = await direct;
        if (best is { Price: null, Answered: false }) return null;
        var price = best.Price;
        if (inAlgo is not null)
        {
            var leg = await inAlgo;
            if (leg is { Price: null, Answered: false }) return null;
            if (leg.Price is { } a)
            {
                if ((await algo!).Price is not { } b) return null; // it trades against ALGO, for an amount nobody can say
                if (price is null || a.Price * b.Price > price.Price) price = new MarketPrice(a.Price * b.Price, Older(a.AsOf, b.AsOf)!.Value);
            }
        }
        return price is null ? null : new EurPrice(price.Price * usd.Eur, Older(price.AsOf, usd.AsOf));
    }

    internal static DateTimeOffset? Older(DateTimeOffset? a, DateTimeOffset? b) => a is null ? b : b is null || a < b ? a : b;

    /// <summary>The pair's price, asked for at most once per <see cref="MarketOptions.CacheDuration"/> and by all callers together.</summary>
    private async Task<Quote> QuoteAsync(ulong a, ulong b, CancellationToken ct)
    {
        if (_pairs.Count >= MaxPairs && !_pairs.ContainsKey((a, b))) _pairs.Clear();
        var pair = _pairs.GetOrAdd((a, b), _ => new Pair());
        Task? lookup;
        TimeSpan left;
        lock (pair)
        {
            if (pair.Lookup is null && clock.GetUtcNow() >= pair.AskFrom)
            {
                pair.StartedAt = Stopwatch.GetTimestamp();
                pair.Lookup = Task.Run(() => LookupAsync(pair, a, b), CancellationToken.None);
            }
            lookup = pair.Lookup;
            left = Wait - Stopwatch.GetElapsedTime(pair.StartedAt);
        }
        if (lookup is not null && left > TimeSpan.Zero)
        {
            try { await lookup.WaitAsync(left, ct); }
            catch (TimeoutException) { }
        }
        lock (pair)
        {
            var fresh = pair.Last is { } last && clock.GetUtcNow() - last.AsOf <= options.Value.MaxPriceAge ? last : null;
            return new Quote(fresh, pair.Answered && pair.Lookup is null);
        }
    }

    /// <summary>Never throws. Runs on its own time limit.</summary>
    private async Task LookupAsync(Pair pair, ulong a, ulong b)
    {
        MarketPrice? found = null;
        var answered = false;
        try
        {
            using var limit = new CancellationTokenSource(options.Value.RequestTimeout);
            found = await market.GetPriceAsync(a, b, options.Value.MaxPriceAge, limit.Token);
            answered = true;
        }
        catch (NoMarketException) { answered = true; }
        catch (Exception) { } // not answered, for whatever reason
        lock (pair)
        {
            pair.Last = found ?? pair.Last;
            pair.Answered = answered;
            pair.AskFrom = clock.GetUtcNow() + (answered || options.Value.CacheDuration < AskAgain ? options.Value.CacheDuration : AskAgain);
            pair.Lookup = null;
        }
    }
}
