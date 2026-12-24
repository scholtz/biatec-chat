using Biatec.Chat.Core.Data;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;

namespace Biatec.Chat.Tests.X402;

public sealed partial class X402ExecutorPreviewTests
{
    /// <summary>ConfirmService only signs steps whose network starts with "algorand".</summary>
    [Fact]
    public async Task AuditC2_an_x402_preview_names_the_network_the_way_confirm_requires()
    {
        var r = await Executor([X402Fixtures.From], true, out var sp).ExecuteAsync(Ctx(true), Args(), CancellationToken.None);
        Assert.False(r.IsError, r.Content);
        using var scope = sp.CreateScope();
        var step = await scope.ServiceProvider.GetRequiredService<ChatDbContext>().ActionSteps.AsNoTracking().SingleAsync();
        Assert.StartsWith("algorand", step.Network);
    }
}
