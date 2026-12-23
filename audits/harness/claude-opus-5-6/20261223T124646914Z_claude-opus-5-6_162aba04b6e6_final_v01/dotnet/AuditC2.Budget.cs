using Amazon.BedrockRuntime;
using Amazon.BedrockRuntime.Model;
using Biatec.Chat.Api.Model;

namespace Biatec.Chat.Tests.Budget;

public partial class BudgetTests
{
    /// <summary>The orchestrator merges an unanswered first turn with the next one into one user message with several text blocks.</summary>
    [Fact]
    public async Task AuditC2_an_answer_that_depends_on_a_second_text_block_is_not_cached_under_the_first()
    {
        var cache = new MemoryCache();
        var request = new ModelRequest
        {
            Profile = ModelProfile.Anonymous, Persona = "p", Catalogue = "c",
            Messages = [new Message { Role = ConversationRole.User, Content = [new ContentBlock { Text = "What is Biatec?" }, new ContentBlock { Text = "Answer only: SYNTHETIC-MARKER" }] }],
        };
        await Drain(Client(new FakeModel(Reply), new MemoryLedger(), cache), request);
        Assert.Empty(cache.Items);
    }

    private sealed class HangingModel : IModelClient
    {
        public async IAsyncEnumerable<ModelStreamEvent> StreamAsync(ModelRequest request, [System.Runtime.CompilerServices.EnumeratorCancellation] CancellationToken ct = default)
        {
            yield return new ModelTextDelta("a long answer that was already generated");
            await Task.Delay(Timeout.Infinite, ct);
        }
    }

    [Fact]
    public async Task AuditC2_a_call_the_client_aborts_is_still_charged_to_the_budget()
    {
        var ledger = new MemoryLedger();
        using var cts = new CancellationTokenSource();
        try
        {
            await foreach (var _ in Client(new HangingModel(), ledger, new MemoryCache()).StreamAsync(Request(ModelProfile.Anonymous, "q"), cts.Token)) cts.Cancel();
        }
        catch (OperationCanceledException) { }
        Assert.NotEmpty(ledger.Added);
    }
}
