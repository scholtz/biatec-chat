using System.Net;
using System.Text;
using System.Text.Json.Nodes;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Dex.Liquidity;
using Biatec.Chat.Api.Safe.Proposals;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Builders;
using Biatec.Chat.Tools.Dex.Liquidity;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;

namespace Biatec.Chat.Tests.Dex.Liquidity;

/// <summary>The backend's own pool lookup (fake algod, no live calls), through the registration both capabilities use.</summary>
public sealed class AlgodLiquidityPoolRegistryTests
{
    private const ulong Pool = 1001;
    private const string Provider = "741107916"; // testnet's pool provider

    private sealed class FakeAlgod : HttpMessageHandler
    {
        public readonly List<string> Requests = [];
        public readonly Dictionary<string, (HttpStatusCode, string)> Answers = [];
        public bool Down;
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            if (Down) throw new HttpRequestException("down");
            var path = Uri.UnescapeDataString(request.RequestUri!.PathAndQuery);
            Requests.Add(path);
            var (status, body) = Answers.GetValueOrDefault(path, (HttpStatusCode.NotFound, """{"message":"not found"}"""));
            return Task.FromResult(new HttpResponseMessage(status) { Content = new StringContent(body, Encoding.UTF8, "application/json") });
        }
    }

    private sealed class NoBuilders : IBuildersClient
    {
        public Task<bool> IsHealthyAsync(CancellationToken ct = default) => Task.FromResult(true);
        public Task<BuildResult> BuildAsync(string builder, string network, object? parameters, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<System.Text.Json.JsonElement> QueryAsync(string query, string network, object? parameters, CancellationToken ct = default) =>
            Task.FromResult(System.Text.Json.JsonDocument.Parse("""{"pools":[{"appId":"1001"}],"excluded":[]}""").RootElement);
    }

    private static string B64(byte[] b) => Convert.ToBase64String(b);
    private static byte[] U64(ulong v) => BitConverter.GetBytes(v).Reverse().ToArray();

    /// <summary>The state keys of BiatecClammPool; <c>L</c> is a uint256.</summary>
    private static string App(ulong lp = 900, ulong? config = 741107917, bool reserves = false)
    {
        JsonObject Entry(string key, JsonObject value) => new() { ["key"] = B64(Encoding.ASCII.GetBytes(key)), ["value"] = value };
        var state = new JsonArray();
        foreach (var (k, v) in new (string, ulong)[] { ("a", 100), ("b", 200), ("lp", lp), ("pMin", 1_000_000_000), ("pMax", 1_200_000_000), ("f", 1_000_000), ("c", 2), ("price", 1_080_000_000) })
            state.Add(Entry(k, new JsonObject { ["type"] = 2, ["uint"] = v, ["bytes"] = "" }));
        if (config is { } bc) state.Add(Entry("bc", new JsonObject { ["type"] = 2, ["uint"] = bc, ["bytes"] = "" }));
        state.Add(Entry("L", new JsonObject { ["type"] = 1, ["bytes"] = B64([.. new byte[24], .. U64(5_000_000)]), ["uint"] = 0 }));
        if (reserves)
            foreach (var (k, v) in new (string, ulong)[] { ("ab", 7_000_000_000), ("bb", 9_000_000_000), ("Lu", 300_000), ("Lb", 200_000) })
                state.Add(Entry(k, new JsonObject { ["type"] = 1, ["bytes"] = B64([.. new byte[24], .. U64(v)]), ["uint"] = 0 }));
        return new JsonObject { ["id"] = Pool, ["params"] = new JsonObject { ["global-state"] = state } }.ToJsonString();
    }

    /// <summary>The box registerPool writes: "fc" + appId, assetA, assetB, min, max, fee, lpTokenId, class (uint8).</summary>
    private static string BoxPath(ulong appId = Pool, ulong lp = 900, ulong assetA = 100) => $"/v2/applications/{Provider}/box?name=b64:" +
        B64([.. "fc"u8, .. U64(appId), .. U64(assetA), .. U64(200), .. U64(1_000_000_000), .. U64(1_200_000_000), .. U64(1_000_000), .. U64(lp), 2]);

    private static (HttpStatusCode, string) Box(ulong appId = Pool) => (HttpStatusCode.OK, new JsonObject { ["round"] = 1, ["value"] = B64(U64(appId)) }.ToJsonString());

    private readonly FakeAlgod _algod = new();

    private ServiceProvider Services(Action<IServiceCollection, IConfiguration> register)
    {
        var config = new ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?> { ["Builders:BaseAddress"] = "http://builders.test", ["Builders:InternalSecret"] = "test-only" }).Build();
        var services = new ServiceCollection().AddSingleton<IConfiguration>(config);
        services.Configure<AlgodOptions>(o => o.Networks["testnet"] = new Biatec.Chat.Api.Config.AlgodNetworkOptions { Url = "https://testnet.example" });
        register(services, config);
        services.Replace(ServiceDescriptor.Singleton<IBuildersClient>(new NoBuilders()));
        services.AddHttpClient(AlgodLiquidityPoolRegistry.HttpClientName).ConfigurePrimaryHttpMessageHandler(() => _algod);
        return services.BuildServiceProvider();
    }

    private ILiquidityPoolRegistry Registry() => Services((s, _) => s.AddLiquidityBuilder()).GetRequiredService<ILiquidityPoolRegistry>();

    [Fact]
    public async Task Pool_registry_returns_the_chains_facts_of_a_registered_pool()
    {
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App());
        _algod.Answers[BoxPath()] = Box();
        Assert.Equal(new PoolInfo(Pool, 100, 200, 900, "0.1", "1000000000", "1200000000", "1080000000", "5000000", 2), await Registry().FindAsync("testnet", Pool));
    }

    [Fact]
    public async Task Pool_registry_reads_what_the_pool_holds_and_the_liquidity_without_collected_fees()
    {
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App(reserves: true));
        _algod.Answers[BoxPath()] = Box();
        Assert.Equal(new PoolReserves(7_000_000_000, 9_000_000_000, 4_500_000), (await Registry().FindAsync("testnet", Pool))!.Reserves);
    }

    [Theory]
    [InlineData("\"uint\":0,")]
    [InlineData("")]
    public async Task Pool_registry_reads_an_algo_pool_with_or_without_the_zero_written_out(string uint0)
    {
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App().Replace("\"uint\":100,", uint0));
        _algod.Answers[BoxPath(assetA: 0)] = Box();
        Assert.Equal(0UL, (await Registry().FindAsync("testnet", Pool))!.AssetA);
    }

    [Theory]
    [InlineData("noApp")]
    [InlineData("noBox")]
    [InlineData("otherLp")]
    [InlineData("otherApp")]
    [InlineData("boxOfAnother")]
    [InlineData("noState")]
    [InlineData("foreignConfig")]
    [InlineData("noConfig")]
    public async Task Pool_registry_does_not_know_an_app_the_provider_did_not_register_as_it_stands(string attack)
    {
        // An attacker's app can hold any global state, so its state alone proves nothing.
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App());
        _algod.Answers[BoxPath()] = Box();
        switch (attack)
        {
            case "noApp": _algod.Answers.Remove($"/v2/applications/{Pool}"); break;
            case "noBox": _algod.Answers.Remove(BoxPath()); break;
            case "otherLp": _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App(lp: 31566704)); break;
            case "otherApp": _algod.Answers.Remove(BoxPath()); _algod.Answers[BoxPath(1002)] = Box(1002); break;
            case "boxOfAnother": _algod.Answers[BoxPath()] = Box(1002); break;
            // The registration box matches in both; only the configuration app is not Biatec's.
            case "foreignConfig": _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App(config: 3074197827)); break;
            case "noConfig": _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App(config: null)); break;
            case "noState": _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, """{"params":{}}"""); break;
        }
        Assert.Null(await Registry().FindAsync("testnet", Pool));
    }

    [Fact]
    public async Task Pool_registry_fails_closed_without_an_algod_answer()
    {
        var r = Registry();
        await Assert.ThrowsAsync<PoolUnconfirmedException>(() => r.FindAsync("mainnet", Pool)); // no endpoint configured
        await Assert.ThrowsAsync<PoolUnconfirmedException>(() => r.FindAsync("voimain", Pool)); // no Biatec deployment known
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.TooManyRequests, "");
        await Assert.ThrowsAsync<PoolUnconfirmedException>(() => r.FindAsync("testnet", Pool));
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, "<html>");
        await Assert.ThrowsAsync<PoolUnconfirmedException>(() => r.FindAsync("testnet", Pool));
        _algod.Down = true;
        await Assert.ThrowsAsync<PoolUnconfirmedException>(() => r.FindAsync("testnet", Pool));
    }

    [Theory]
    [InlineData(true)]
    [InlineData(false)]
    public async Task Both_registrations_give_the_builder_the_registry(bool dex)
    {
        _algod.Answers[$"/v2/applications/{Pool}"] = (HttpStatusCode.OK, App());
        _algod.Answers[BoxPath()] = Box();
        using var sp = Services((s, c) => _ = dex ? s.AddDexLiquidityTools(c) : s.AddSafeProposalTools(c));
        var listing = await sp.GetRequiredService<ILiquidityBuilder>().ListPoolsAsync("testnet", null, null, Pool, null);
        Assert.Equal("1080000000", Assert.Single(listing.Pools).CurrentPrice); // the sidecar's answer carried the app id only
        Assert.Equal(2, _algod.Requests.Count);
    }
}
