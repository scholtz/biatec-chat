using Algorand.Algod.Model.Transactions;

namespace Biatec.Chat.Tools.Algod;

/// <summary>
/// The one check that a built transaction is for the network the user asked for. The genesis hash is what binds a
/// signature to a chain, so the genesis id alone is not enough; a network not listed here never matches.
/// </summary>
public static class AlgorandGenesis
{
    public const string MainnetHash = "wGHE2Pwdvd7S12BL5FaOP20EGYesN73ktiC1qzkkit8=";
    public const string TestnetHash = "SGO1GKSzyE7IEPItTxCByw9x8FmnrCDexi9/cOUJOiI=";

    /// <summary>Whether <paramref name="tx"/> carries both the genesis id and the genesis hash of <paramref name="network"/> (<c>mainnet</c> or <c>testnet</c>).</summary>
    public static bool Matches(Transaction tx, string network)
    {
        (string Id, string Hash)? expected = network switch
        {
            "mainnet" => ("mainnet-v1.0", MainnetHash),
            "testnet" => ("testnet-v1.0", TestnetHash),
            _ => null,
        };
        return expected is { } e && tx.GenesisId == e.Id && tx.GenesisHash?.Bytes is { } hash && Convert.ToBase64String(hash) == e.Hash;
    }
}
