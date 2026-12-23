using System.Text.Json;
using System.Text.Json.Nodes;
using Algorand;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Tools.Algod;

namespace Biatec.Chat.Tests;

/// <summary>
/// The captured sidecar fixtures were built against a fake algod with a made-up genesis hash (32 bytes of 7). They are
/// stamped with testnet's here, so that they are what the sidecar returns on the real network.
/// </summary>
internal static class TestGenesis
{
    public static readonly Digest Testnet = new(Convert.FromBase64String(AlgorandGenesis.TestnetHash));
    public static readonly Digest Mainnet = new(Convert.FromBase64String(AlgorandGenesis.MainnetHash));

    /// <summary>Every step's <c>transactions</c>, with testnet's genesis hash and the group id that follows from it.</summary>
    public static JsonElement OnTestnet(string fixtureJson)
    {
        var root = JsonNode.Parse(fixtureJson)!.AsObject();
        foreach (var step in root.Select(p => p.Value).OfType<JsonObject>())
            if (step["transactions"] is JsonArray txs)
                step["transactions"] = new JsonArray(Stamp(txs.Select(t => t!.GetValue<string>()), "testnet-v1.0", Testnet).Select(t => (JsonNode?)JsonValue.Create(t)).ToArray());
        return JsonDocument.Parse(root.ToJsonString()).RootElement.Clone();
    }

    public static IReadOnlyList<string> Stamp(IEnumerable<string> transactions, string id, Digest hash)
    {
        var txs = AlgorandGroup.Decode(transactions);
        var grouped = txs.Any(t => t.Group is { } g && g.Bytes.Any(b => b != 0));
        foreach (var t in txs) { t.GenesisId = id; t.GenesisHash = hash; t.Group = null!; }
        return grouped ? AlgorandGroup.Ensure(txs).ToBase64() : txs.Select(t => Convert.ToBase64String(Algorand.Utils.Encoder.EncodeToMsgPackOrdered(t))).ToList();
    }

    /// <summary>What a builder for another chain could return for a testnet request: another chain, or only one of the two fields right.</summary>
    public static TheoryData<string, string> Foreign => new()
    {
        { "mainnet-v1.0", AlgorandGenesis.MainnetHash },
        { "testnet-v1.0", AlgorandGenesis.MainnetHash },
        { "mainnet-v1.0", AlgorandGenesis.TestnetHash },
    };
}
