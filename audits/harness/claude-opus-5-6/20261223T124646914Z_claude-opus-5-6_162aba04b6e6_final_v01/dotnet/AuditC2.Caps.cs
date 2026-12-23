using Biatec.Chat.Tools.Caps;

namespace Biatec.Chat.Tests.Caps;

public sealed partial class SpendCapsTests
{
    /// <summary>Transfer, liquidity and x402 previews carry no value; Biatec OIDC returns no valuedEur yet. An unknown value must not count as free.</summary>
    [Fact]
    public async Task AuditC2_transfers_of_unknown_value_are_not_unlimited_under_the_soft_cap()
    {
        var outcomes = new List<CapOutcome>();
        for (var i = 0; i < 50; i++)
        {
            var step = Guid.NewGuid();
            outcomes.Add((await ReserveAsync(null, stepId: step)).Outcome);
            await WithCapsAsync(c => c.FinalizeAsync(step, null));
        }
        Assert.Contains(outcomes, o => o != CapOutcome.Allowed);
    }
}
