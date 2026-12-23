using Algorand.Algod.Model.Transactions;
using Algorand.Utils;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Safe.Proposals;

namespace Biatec.Chat.Tests.Canonical;

/// <summary>
/// The group rules of the consent protocol (spec section 3.1, vectors/group-rules.json): Biatec OIDC refuses a group whose fees are above the ceiling, so what
/// this backend accepts from its builders must stay below it, or a legitimate action would be refused at signing.
/// </summary>
public partial class ConsentProtocolVectorTests
{
    [Fact]
    public void The_backends_fee_caps_fit_under_the_consent_ceiling()
    {
        var ceiling = (ulong)Load("group-rules.json")["max_group_fee_microalgo"]!;
        Assert.True(GroupFees.MaxGroupFeeMicroAlgo <= ceiling);
        Assert.True(SafeProposalBuilder.MaxExecuteFeeMicroAlgo <= ceiling);
    }

    [Fact]
    public void The_group_rule_vectors_give_their_verdict_with_the_dotnet_sdk()
    {
        var file = Load("group-rules.json");
        var ceiling = (ulong)file["max_group_fee_microalgo"]!;
        var vectors = file["vectors"]!.AsArray();
        Assert.NotEmpty(vectors);
        foreach (var v in vectors)
        {
            var txs = v!["unsigned_group"]!.AsArray().Select(t => Encoder.DecodeFromMsgPack<Transaction>(Convert.FromBase64String((string)t!))).ToList();
            var plain = txs.All(t => t is not (ApplicationUpdateTransaction or ApplicationDeleteTransaction or ApplicationCloseOutTransaction or ApplicationClearStateTransaction));
            var fees = txs.Aggregate(0UL, (sum, t) => checked(sum + t.Fee));
            Assert.True((bool)v["accepted"]! == (plain && fees <= ceiling), (string)v["name"]!);
        }
    }
}
