using Biatec.Chat.Api.Model;
using Biatec.Chat.Api.Orchestration;

namespace Biatec.Chat.Tests.Orchestration;

public sealed partial class OrchestrationTests
{
    [Fact]
    public async Task AuditC2_a_tool_call_is_not_run_when_the_model_stopped_for_another_reason()
    {
        var ran = 0;
        var exec = new FakeExecutor("kb.search", _ => { ran++; return new ToolExecutionResult("x"); });
        var model = new ScriptedModel(
            _ => ToolCall("tu-1", "kb_search", """{"query":"x"}""").Select(e => e is ModelMessageStop ? new ModelMessageStop("max_tokens", null) : e),
            _ => Text("ok"));
        using var f = Factory(model, exec);
        await (await PostChatAsync(f, new { message = "truncated" })).Content.ReadAsStringAsync();
        Assert.Equal(0, ran);
    }
}
