using System.Buffers.Binary;
using System.Globalization;
using System.Net;
using System.Numerics;
using System.Text;
using System.Text.Json;
using Biatec.Chat.Tools.Dex.Liquidity;
using Biatec.Chat.Tools.Safe.Proposals;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Api.Dex.Liquidity;

/// <summary>
/// <see cref="ILiquidityPoolRegistry"/> over algod. The pool's own global state only claims its configuration (any app can
/// write the same keys). Two things together make it a Biatec pool: the pool provider holds a box whose name is that whole
/// configuration, app id included, and the pool uses Biatec's own configuration app.
/// </summary>
public sealed class AlgodLiquidityPoolRegistry(IHttpClientFactory http, IOptions<Config.AlgodOptions> algod) : ILiquidityPoolRegistry
{
    public const string HttpClientName = "algod-pools";

    public async Task<PoolInfo?> FindAsync(string network, ulong appId, CancellationToken ct = default)
    {
        if (BiatecDexApps.For(network) is not { } apps || !algod.Value.Networks.TryGetValue(network, out var net))
            throw new PoolUnconfirmedException("No algod endpoint or Biatec DEX deployment is known for this network.");

        using var app = await GetAsync(net, $"v2/applications/{Id(appId)}", ct);
        if (app is null) return null;
        var state = GlobalState(app.RootElement);
        if (!Uint("a", out var a) || !Uint("b", out var b) || !Uint("lp", out var lp) || !Uint("pMin", out var min) || !Uint("pMax", out var max)
            || !Uint("f", out var fee) || !Uint("c", out var cls) || cls > byte.MaxValue) return null;

        // The pool must use Biatec's own configuration app; the box name does not include it.
        if (!Uint("bc", out var config) || config != apps.ConfigAppId) return null;

        // "fc" + FullConfig(appId, assetA, assetB, min, max, fee, lpTokenId as uint64, verificationClass as uint8); the value is the app id.
        var name = new byte[59];
        "fc"u8.CopyTo(name);
        ulong[] fields = [appId, a, b, min, max, fee, lp];
        for (var i = 0; i < fields.Length; i++) BinaryPrimitives.WriteUInt64BigEndian(name.AsSpan(2 + 8 * i), fields[i]);
        name[58] = (byte)cls;
        using var box = await GetAsync(net, $"v2/applications/{Id(apps.PoolProviderAppId)}/box?name={Uri.EscapeDataString("b64:" + Convert.ToBase64String(name))}", ct);
        if (box is null || Bytes(box.RootElement, "value") is not { Length: 8 } value || BinaryPrimitives.ReadUInt64BigEndian(value) != appId) return null;

        // Registered and on Biatec's configuration, so the rest of its state can be believed too.
        var liquidity = Big("L") ?? BigInteger.Zero;
        // "ab"/"bb": the pool's own holdings; "Lu"/"Lb": liquidity collected as fees, which no LP token was issued for.
        var userLiquidity = liquidity - (Big("Lu") ?? 0) - (Big("Lb") ?? 0);
        var reserves = Big("ab") is { } ab && Big("bb") is { } bb && userLiquidity.Sign > 0 ? new PoolReserves(ab, bb, userLiquidity) : null;
        return new PoolInfo(appId, a, b, lp, LiquidityFormat.Scaled((new BigInteger(fee) * 100).ToString(CultureInfo.InvariantCulture)),
            Id(min), Id(max), Id(Uint("price", out var price) ? price : 0), liquidity.ToString(CultureInfo.InvariantCulture), (int)cls) { Reserves = reserves };

        BigInteger? Big(string key) => state.TryGetValue(key, out var e) && Bytes(e, "bytes") is { } raw ? new BigInteger(raw, isUnsigned: true, isBigEndian: true) : null;

        bool Uint(string key, out ulong v)
        {
            v = 0;
            return state.TryGetValue(key, out var e) && e.TryGetProperty("type", out var t) && t.ValueKind == JsonValueKind.Number && t.GetDouble() == 2
                // A zero (asset 0 is ALGO) may be left out of the answer; the box below still has to match it.
                && (!e.TryGetProperty("uint", out var u) || u.ValueKind == JsonValueKind.Number && u.TryGetUInt64(out v));
        }
    }

    /// <summary>The global state by key text. Anything malformed is left out, so the app does not pass for a pool.</summary>
    private static Dictionary<string, JsonElement> GlobalState(JsonElement app)
    {
        var state = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        if (app.ValueKind == JsonValueKind.Object && app.TryGetProperty("params", out var p) && p.ValueKind == JsonValueKind.Object
            && p.TryGetProperty("global-state", out var entries) && entries.ValueKind == JsonValueKind.Array)
            foreach (var e in entries.EnumerateArray())
                if (e.ValueKind == JsonValueKind.Object && Bytes(e, "key") is { } key && e.TryGetProperty("value", out var v) && v.ValueKind == JsonValueKind.Object)
                    state[Encoding.Latin1.GetString(key)] = v;
        return state;
    }

    private static byte[]? Bytes(JsonElement e, string name) =>
        e.ValueKind == JsonValueKind.Object && e.TryGetProperty(name, out var v) && v.ValueKind == JsonValueKind.String && v.TryGetBytesFromBase64(out var b) ? b : null;

    /// <summary>The JSON answer, or null for algod's 404 (no such app or box). Every other failure means the chain was not asked.</summary>
    private async Task<JsonDocument?> GetAsync(Config.AlgodNetworkOptions net, string path, CancellationToken ct)
    {
        try
        {
            using var req = new HttpRequestMessage(HttpMethod.Get, new Uri(new Uri(net.Url.TrimEnd('/') + "/"), path));
            if (!string.IsNullOrEmpty(net.Token)) req.Headers.TryAddWithoutValidation("X-Algo-API-Token", net.Token);
            using var res = await http.CreateClient(HttpClientName).SendAsync(req, ct);
            if (res.StatusCode == HttpStatusCode.NotFound) return null;
            res.EnsureSuccessStatusCode();
            return JsonDocument.Parse(await res.Content.ReadAsStringAsync(ct));
        }
        catch (Exception e) when ((e is HttpRequestException or JsonException or TaskCanceledException or UriFormatException) && !ct.IsCancellationRequested)
        {
            throw new PoolUnconfirmedException("algod did not answer the pool lookup.");
        }
    }

    private static string Id(ulong v) => v.ToString(CultureInfo.InvariantCulture);
}

public static class LiquidityBuilderRegistration
{
    /// <summary>The liquidity builder with the backend's own pool registry, shared by the DEX and the safe capabilities.</summary>
    public static IServiceCollection AddLiquidityBuilder(this IServiceCollection services)
    {
        services.AddHttpClient(AlgodLiquidityPoolRegistry.HttpClientName, c =>
        {
            c.Timeout = TimeSpan.FromSeconds(10);
            c.MaxResponseContentBufferSize = 1024 * 1024; // an application answer carries its programs, still far below this
        });
        services.TryAddSingleton<ILiquidityPoolRegistry, AlgodLiquidityPoolRegistry>();
        services.TryAddSingleton<ILiquidityBuilder, LiquidityBuilder>();
        return services;
    }
}
