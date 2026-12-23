namespace Biatec.Chat.Tools.Market;

/// <summary>Biatec DEX market settings (section "Market"). The base URL is configuration, never code.</summary>
public sealed class MarketOptions
{
    public const string Section = "Market";
    /// <summary>Base URL of the public Biatec DEX (AVM Trade Reporter) API.</summary>
    public string BaseUrl { get; set; } = "https://api.algorand.scan.biatec.io";
    /// <summary>How long a snapshot is reused for the same pair. Short, so the "not live" card is never old.</summary>
    public TimeSpan CacheDuration { get; set; } = TimeSpan.FromSeconds(60);
    public TimeSpan RequestTimeout { get; set; } = TimeSpan.FromSeconds(8);

    // Valuing the user's own actions in EUR for the backend's caps (T-260). Algorand mainnet only: a test network has no market price.
    /// <summary>The mainnet asset taken as one euro (EURS).</summary>
    public ulong EurAssetId { get; set; } = 227855942;
    /// <summary>The mainnet asset taken as one US dollar (USDC): most pairs trade against it.</summary>
    public ulong UsdAssetId { get; set; } = 31566704;
    /// <summary>Trades older than this make no price. It is also how long the last known price bridges an outage.</summary>
    public TimeSpan MaxPriceAge { get; set; } = TimeSpan.FromDays(7);
}

/// <summary>
/// A 24 hour market snapshot of one pair. Every number is a decimal string, never a double. <see cref="AsOf"/> is the
/// timestamp of the newest data point, not of the request.
/// </summary>
public sealed record MarketSnapshot(
    string Pair,
    string Price,
    string Change24hPct,
    string High24h,
    string Low24h,
    string Volume24h,
    IReadOnlyList<string> Series,
    DateTimeOffset AsOf,
    string Source);

/// <summary>The price of one whole unit of an asset in whole units of another, and the time of the newest trades behind it.</summary>
public sealed record MarketPrice(decimal Price, DateTimeOffset AsOf);

public interface IMarketPriceReader
{
    /// <summary>
    /// The usual price of asset A in asset B (0 is ALGO) of the last <paramref name="maxAge"/>: the median hour of that time or of the last day, whichever is higher, so one odd trade does not set it. Throws
    /// <see cref="NoMarketException"/> when the source says the pair did not trade, and <see cref="MarketDataUnavailableException"/> when it could not say.
    /// </summary>
    Task<MarketPrice> GetPriceAsync(ulong assetA, ulong assetB, TimeSpan maxAge, CancellationToken ct);
}

/// <summary>Public Biatec DEX market data. Mocked in tests; the HTTP implementation is <see cref="BiatecDexMarketClient"/>.</summary>
public interface IBiatecDexMarketClient
{
    /// <summary>Snapshot of asset A priced in asset B (0 is ALGO). Throws <see cref="MarketDataUnavailableException"/> on any upstream failure or empty data.</summary>
    Task<MarketSnapshot> GetSnapshotAsync(ulong assetA, ulong assetB, CancellationToken ct);
}

public class MarketDataUnavailableException(string message, Exception? inner = null) : Exception(message, inner);

/// <summary>The source was asked and answered: this pair has no trades. Not the same as an answer that did not come.</summary>
public sealed class NoMarketException(string message) : MarketDataUnavailableException(message);
