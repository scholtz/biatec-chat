using System.Numerics;
using Algorand;
using Algorand.Algod.Model;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Caps.Valuation;
using Biatec.Chat.Tools.Dex.Liquidity;
using Biatec.Chat.Tools.Market;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Tests.Caps;

/// <summary>Prices by pair; a pair without one has no market.</summary>
internal sealed class FakePrices : IMarketPriceReader
{
    public readonly Dictionary<(ulong, ulong), decimal> Prices = [];
    public readonly List<(ulong, ulong)> Asked = [];
    public DateTimeOffset? AsOf;
    public bool Down, Hangs;
    /// <summary>These pairs do not answer.</summary>
    public readonly HashSet<(ulong, ulong)> Silent = [];
    /// <summary>These pairs answer only once the gate opens.</summary>
    public readonly Dictionary<(ulong, ulong), TaskCompletionSource> Gates = [];
    public int Calls => Asked.Count;
    public async Task<MarketPrice> GetPriceAsync(ulong assetA, ulong assetB, TimeSpan maxAge, CancellationToken ct)
    {
        lock (Asked) Asked.Add((assetA, assetB));
        if (Gates.TryGetValue((assetA, assetB), out var gate)) await gate.Task.WaitAsync(ct);
        if (Hangs) await Task.Delay(Timeout.Infinite, ct);
        if (Down || Silent.Contains((assetA, assetB))) throw new MarketDataUnavailableException("no answer");
        return Prices.TryGetValue((assetA, assetB), out var p) ? new MarketPrice(p, AsOf ?? DateTimeOffset.MaxValue) : throw new NoMarketException("no trades");
    }
}

/// <summary>Values a group that an executor really built. The fixtures build on the test network, so the group is moved to mainnet and the given ids stand for EURS and USDC.</summary>
internal static class BuiltGroups
{
    public static async Task<ActionValue> ValueAsync(string capability, IEnumerable<string> unsigned, ulong eurs, ulong usdc, ILiquidityPoolRegistry? pools = null)
    {
        var group = unsigned.Select(Transaction.FromBase64String).ToArray();
        foreach (var t in group) (t.GenesisId, t.GenesisHash) = ("mainnet-v1.0", new Digest(Convert.FromBase64String(AlgorandGenesis.MainnetHash)));
        var market = Options.Create(new MarketOptions { EurAssetId = eurs, UsdAssetId = usdc });
        var prices = new FakePrices { AsOf = DateTimeOffset.UtcNow, Prices = { [(usdc, eurs)] = 0.9m } };
        return await new ActionValuer(new EurPrices(prices, market, TimeProvider.System), null, pools, market)
            .ValueAsync(new ActionPreview { Capability = capability, CanonicalJson = "{}" }, group) with { PriceAsOf = null };
    }
}

/// <summary>T-260: what a group is worth for the backend's caps. No database, no network.</summary>
public sealed class ActionValuerTests
{
    private const ulong Usdc = 31566704, Eurs = 227855942, Token = 777, Pool = 1001, Lp = 900;

    private sealed class Clock : TimeProvider
    {
        public DateTimeOffset Now = new(2026, 12, 23, 12, 0, 0, TimeSpan.Zero);
        public override DateTimeOffset GetUtcNow() => Now;
    }

    private sealed class Assets : IAlgodAssetReader
    {
        public readonly Dictionary<ulong, int> Decimals = [];
        public Task<AlgodAssetParams?> GetAssetAsync(string network, ulong assetId, CancellationToken ct = default) =>
            Task.FromResult(network == "algorand-mainnet" && Decimals.TryGetValue(assetId, out var d) ? new AlgodAssetParams(assetId, d, null) : null);
        public Task<AlgodAccountAsset?> GetAccountAssetAsync(string network, string address, ulong assetId, CancellationToken ct = default) => throw new NotSupportedException();
        public bool IsConfigured(string network) => true;
    }

    private sealed class Pools : ILiquidityPoolRegistry
    {
        public PoolInfo? Info;
        public bool Down;
        public Task<PoolInfo?> FindAsync(string network, ulong appId, CancellationToken ct = default) =>
            Down ? throw new PoolUnconfirmedException("down") : Task.FromResult(network == "mainnet" && appId == Info?.AppId ? Info : null);
    }

    private readonly Clock _clock = new();
    private readonly FakePrices _prices = new() { Prices = { [(Usdc, Eurs)] = 0.9m, [(0, Usdc)] = 0.2m } };
    private readonly Assets _assets = new();
    private readonly Pools _pools = new();
    private readonly EurPrices _eur;
    private readonly Address _user = new Account().Address, _other = new Account().Address;

    public ActionValuerTests()
    {
        _prices.AsOf = _clock.Now;
        _eur = new EurPrices(_prices, Options.Create(new MarketOptions()), _clock);
    }

    private Task<ActionValue> ValueAsync(params Transaction[] txs) => ValueAsync("wallet.transfer", "{}", txs);

    /// <summary>Without the price's time, which has its own test.</summary>
    private async Task<ActionValue> ValueAsync(string capability, string canonical, params Transaction[] txs) => await ValueWithTimeAsync(capability, canonical, txs) with { PriceAsOf = null };

    private Task<ActionValue> ValueWithTimeAsync(string capability, string canonical, params Transaction[] txs)
    {
        foreach (var t in txs)
        {
            t.Sender = _user;
            t.GenesisId ??= "mainnet-v1.0";
            t.GenesisHash ??= new Digest(Convert.FromBase64String(AlgorandGenesis.MainnetHash));
        }
        return new ActionValuer(_eur, _assets, _pools, Options.Create(new MarketOptions()))
            .ValueAsync(new ActionPreview { Capability = capability, CanonicalJson = canonical }, txs);
    }

    private PaymentTransaction Pay(ulong microAlgo, Address? to = null) => new() { Receiver = to ?? _other, Amount = microAlgo };
    private AssetTransferTransaction Send(ulong asset, ulong amount, Address? to = null) => new() { AssetReceiver = to ?? _other, XferAsset = asset, AssetAmount = amount };

    [Fact]
    public async Task Euro_dollar_and_algo_amounts_use_their_own_prices_and_decimals()
    {
        Assert.Equal(new ActionValue(12.5m, true), await ValueAsync(Send(Eurs, 12_500_000)));
        Assert.Equal(new ActionValue(90m, true), await ValueAsync(Send(Usdc, 100_000_000)));
        Assert.Equal(new ActionValue(1.8m, true), await ValueAsync(Pay(10_000_000)));
        _prices.Prices[(Token, Usdc)] = 50m;
        _assets.Decimals[Token] = 8; // not 6: the market's price is per whole unit
        Assert.Equal(new ActionValue(45m, true), await ValueAsync(Send(Token, 100_000_000)));
        _prices.Prices[(778, Usdc)] = 2m;
        _assets.Decimals[778] = 0;
        Assert.Equal(new ActionValue(5.4m, true), await ValueAsync(Send(778, 3)));
    }

    [Fact]
    public async Task Everything_that_leaves_the_account_is_added_up_and_what_stays_is_zero()
    {
        Assert.Equal(new ActionValue(91.8m, true), await ValueAsync(Pay(10_000_000), Send(Usdc, 100_000_000), new ApplicationNoopTransaction { ApplicationId = Pool }));
        Assert.Equal(new ActionValue(0m, true), await ValueAsync(Pay(10_000_000, _user), Send(Token, 5, _user), new AssetAcceptTransaction { AssetReceiver = _user, XferAsset = Token }));
    }

    [Fact]
    public async Task Without_a_price_or_decimals_the_value_is_incomplete_and_keeps_the_known_part()
    {
        Assert.Equal(new ActionValue(90m, false), await ValueAsync(Send(Usdc, 100_000_000), Send(Token, 5))); // no price
        _prices.Prices[(778, Usdc)] = 2m;
        Assert.Equal(new ActionValue(0m, false), await ValueAsync(Send(778, 5))); // no decimals
        Assert.False((await ValueAsync(new PaymentTransaction { Receiver = _other, Amount = 1, CloseRemainderTo = _other })).Complete);
        Assert.False((await ValueAsync(new AssetCloseTransaction { XferAsset = Usdc, AssetReceiver = _other, AssetCloseTo = _other })).Complete);
        Assert.False((await ValueAsync(new ApplicationClearStateTransaction { ApplicationId = 5 })).Complete);
        Assert.False((await ValueAsync(new PaymentTransaction { Receiver = _user, Amount = 0, RekeyTo = _other })).Complete);
        Assert.False((await ValueAsync(new KeyRegisterOfflineTransaction())).Complete);
        Assert.False((await ValueAsync()).Complete);
        var testnet = Send(Usdc, 1);
        (testnet.GenesisId, testnet.GenesisHash) = ("testnet-v1.0", new Digest(Convert.FromBase64String(AlgorandGenesis.TestnetHash)));
        Assert.False((await ValueAsync(testnet)).Complete); // mainnet prices are never used for another network
    }

    [Fact]
    public async Task Very_large_and_very_small_amounts_neither_fail_nor_vanish()
    {
        _assets.Decimals[Token] = 0;
        _prices.Prices[(Token, Usdc)] = 1_000_000_000_000_000m;
        Assert.Equal(new ActionValue(ActionValuer.MaxEur, true), await ValueAsync(Send(Token, ulong.MaxValue), Send(Usdc, 1)));
        _assets.Decimals[778] = 19;
        _prices.Prices[(778, Usdc)] = 0.0000001m;
        Assert.Equal(new ActionValue(0.00000001m, true), await ValueAsync(Send(778, 1)));
    }

    [Fact]
    public async Task An_asset_is_also_priced_through_algo_and_the_higher_price_counts()
    {
        _assets.Decimals[Token] = 6;
        _prices.Prices[(Token, 0)] = 10m; // 10 ALGO = 2 USD = 1.8 EUR
        Assert.Equal(1.8m, (await ValueAsync(Send(Token, 1_000_000))).Eur);
        _prices.Prices[(778, 0)] = 10m;
        _prices.Prices[(778, Usdc)] = 0.0001m; // a dust pool
        Assert.Equal(1.8m, (await _eur.PriceAsync(778, default))!.Eur);
    }

    [Theory]
    [InlineData(null)]
    [InlineData(0.01)] // moved by a tiny trade
    [InlineData(40.0)]
    public async Task A_missing_or_impossible_dollar_rate_counts_a_dollar_as_a_euro(double? rate)
    {
        if (rate is { } r) _prices.Prices[(Usdc, Eurs)] = (decimal)r; else _prices.Prices.Remove((Usdc, Eurs));
        Assert.Equal(new ActionValue(100m, true), await ValueAsync(Send(Usdc, 100_000_000)));
    }

    [Fact]
    public async Task An_outage_uses_the_last_price_until_it_is_too_old_and_is_not_asked_every_time()
    {
        Assert.Equal(1.8m, (await ValueAsync(Pay(10_000_000))).Eur);
        _prices.Down = true;
        _clock.Now = _clock.Now.AddDays(6);
        Assert.Equal(new ActionValue(1.8m, true), await ValueAsync(Pay(10_000_000)));
        var calls = _prices.Calls;
        Assert.Equal(new ActionValue(1.8m, true), await ValueAsync(Pay(10_000_000)));
        Assert.Equal(calls, _prices.Calls);
        _clock.Now = _clock.Now.AddDays(2);
        Assert.Equal(new ActionValue(0m, false), await ValueAsync(Pay(10_000_000)));
        _prices.Down = false;
        (_prices.AsOf, _clock.Now) = (_clock.Now, _clock.Now.AddMinutes(2));
        Assert.True((await ValueAsync(Pay(10_000_000))).Complete);
    }

    [Fact]
    public async Task A_market_that_does_not_answer_costs_a_bounded_time_and_leaves_the_dollar_known()
    {
        _prices.Hangs = true;
        var watch = System.Diagnostics.Stopwatch.StartNew();
        Assert.Equal(new ActionValue(100m, false), await ValueAsync(Send(Usdc, 100_000_000), Pay(1)));
        Assert.True(watch.Elapsed < ActionValuer.Budget * 2, watch.Elapsed.ToString());
    }

    private static readonly TimeSpan Soon = TimeSpan.FromSeconds(20);
    private void TokenWithADustPool()
    {
        _assets.Decimals[Token] = 6;
        _prices.Prices[(Token, 0)] = 5m; // 5 ALGO = 1 USD = 0.9 EUR
        _prices.Prices[(Token, Usdc)] = 0.000001m;
    }

    [Theory]
    [InlineData(Token, 0UL)] // the route with the real price
    [InlineData(Token, Usdc)]
    [InlineData(0UL, Usdc)] // the second half of the ALGO route
    public async Task A_route_that_did_not_answer_makes_the_value_unknown_never_the_other_routes_price(ulong a, ulong b)
    {
        TokenWithADustPool();
        _prices.Silent.Add((a, b));
        Assert.Equal(new ActionValue(0m, false), await ValueAsync(Send(Token, 1_000_000_000)));
        _prices.Silent.Clear();
        _clock.Now = _clock.Now.AddSeconds(11); // asked again soon, not only after the whole cache time
        Assert.Equal(new ActionValue(900m, true), await ValueAsync(Send(Token, 1_000_000_000)));
        _prices.Silent.Add((a, b));
        _clock.Now = _clock.Now.AddHours(1);
        Assert.Equal(new ActionValue(900m, true), await ValueAsync(Send(Token, 1_000_000_000))); // the last known price
    }

    [Fact]
    public async Task A_caller_that_leaves_stores_nothing_and_does_not_end_the_lookup_for_others()
    {
        TokenWithADustPool();
        var gate = _prices.Gates[(Token, 0)] = new(TaskCreationOptions.RunContinuationsAsynchronously);
        using var leaves = new CancellationTokenSource();
        var first = _eur.PriceAsync(Token, leaves.Token);
        var other = _eur.PriceAsync(Token, CancellationToken.None);
        leaves.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => first.WaitAsync(Soon));
        Assert.False(other.IsCompleted);
        gate.SetResult();
        Assert.Equal(0.9m, (await other.WaitAsync(Soon))!.Eur);
        Assert.Equal(0.9m, (await _eur.PriceAsync(Token, default))!.Eur); // an honest retry
        Assert.Single(_prices.Asked, x => x == (Token, 0UL)); // one lookup for all three
        using var gone = new CancellationTokenSource();
        gone.Cancel();
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => _eur.PriceAsync(Token, gone.Token));
    }

    [Fact]
    public async Task A_lookup_that_hangs_makes_the_value_unknown_in_a_bounded_time()
    {
        TokenWithADustPool();
        _prices.Gates[(Token, 0)] = new();
        var watch = System.Diagnostics.Stopwatch.StartNew();
        Assert.Equal(new ActionValue(90m, false), await ValueAsync(Send(Token, 1_000_000_000), Send(Usdc, 100_000_000)));
        Assert.True(watch.Elapsed < ActionValuer.Budget * 2, watch.Elapsed.ToString());
    }

    [Fact]
    public async Task The_value_carries_the_time_of_its_oldest_price()
    {
        Assert.Equal(_clock.Now, (await ValueWithTimeAsync("wallet.transfer", "{}", Pay(1))).PriceAsOf);
        Assert.Null((await ValueWithTimeAsync("wallet.transfer", "{}", Send(Eurs, 1))).PriceAsOf);
        var then = _clock.Now;
        _prices.Down = true;
        _clock.Now = _clock.Now.AddDays(1);
        Assert.Equal(new ActionValue(0.18m, false, then), await ValueWithTimeAsync("wallet.transfer", "{}", Pay(1_000_000), Send(Token, 1))); // the last known one
    }

    [Fact]
    public async Task Lp_tokens_are_worth_their_share_of_both_assets_of_the_pool()
    {
        // 1000 ALGO and 200 USDC in the pool, 10 % of its LP tokens given back.
        _pools.Info = new PoolInfo(Pool, 0, Usdc, Lp, "0.1", "1", "2", "1", "1", 0) { Reserves = new PoolReserves(1000 * Pow9, 200 * Pow9, 50 * Pow9) };
        Task<ActionValue> Remove(ulong app = Pool) => ValueAsync("dex.removeLiquidity", "{}", Send(Lp, 5_000_000), new ApplicationNoopTransaction { ApplicationId = app });
        Assert.Equal(new ActionValue(36m, true), await Remove());
        Assert.False((await Remove(app: 5)).Complete); // LP tokens sent anywhere else have no known value
        // Never what somebody trades the LP token for, also when the pool cannot be read.
        _assets.Decimals[Lp] = 6;
        _prices.Prices[(Lp, Usdc)] = 0.000001m;
        _pools.Down = true;
        Assert.False((await Remove()).Complete);
        _pools.Down = false;
        _pools.Info = _pools.Info with { AssetA = Token };
        Assert.False((await Remove()).Complete); // one side without a price
    }

    private static readonly BigInteger Pow9 = 1_000_000_000;

    [Theory]
    [InlineData("""{"type":"payment","amount":"10000000","receiver":"X"},{"type":"assetTransfer","assetId":"31566704","amount":"100000000","receiver":"X"},{"type":"appCall","appId":"5"}""", 91.8, true)]
    [InlineData("""{"type":"assetTransfer","assetId":"31566704","amount":"100000000","receiver":"SAFE"},{"type":"payment","amount":"10000000","receiver":"X"}""", 1.8, true)]
    [InlineData("""{"type":"optIn","assetId":"777","amount":"0"}""", 0, true)]
    [InlineData("""{"type":"addMember","member":"X"}""", 0, true)]
    [InlineData("""{"type":"payment","amount":"10000000","receiver":"X"},{"type":"rekey"}""", 1.8, false)]
    [InlineData("""{"type":"payment","amount":"0","receiver":"X","closesAccountTo":"X"}""", 0, false)]
    [InlineData("""{"type":"payment","amount":"many","receiver":"X"}""", 0, false)]
    [InlineData("", 0, false)]
    public async Task A_safe_approval_is_worth_the_payload_it_authorizes(string payload, double eur, bool complete) =>
        Assert.Equal(new ActionValue((decimal)eur, complete),
            await ValueAsync("safe.approve", $$"""{"safeAddress":"SAFE","payload":[{{payload}}]}""", new ApplicationNoopTransaction { ApplicationId = 5 }));

    [Fact]
    public async Task The_api_registration_provides_the_valuer()
    {
        var config = new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?> { ["Market:MaxPriceAge"] = "2.00:00:00" }).Build();
        var services = new ServiceCollection().AddSingleton<IConfiguration>(config);
        Biatec.Chat.Api.Market.MarketRegistration.AddMarketSnapshotTool(services, config);
        Biatec.Chat.Api.Caps.CapsRegistration.AddSpendCaps(services);
        await using var sp = services.BuildServiceProvider();
        await using var scope = sp.CreateAsyncScope();
        Assert.IsType<ActionValuer>(scope.ServiceProvider.GetRequiredService<IActionValuer>());
        Assert.IsType<BiatecDexMarketClient>(sp.GetRequiredService<IMarketPriceReader>());
        Assert.Equal(TimeSpan.FromDays(2), sp.GetRequiredService<IOptions<MarketOptions>>().Value.MaxPriceAge);
    }
}
