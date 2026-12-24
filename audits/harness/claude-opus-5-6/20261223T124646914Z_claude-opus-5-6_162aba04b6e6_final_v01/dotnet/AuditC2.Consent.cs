// Audit cycle 2 reproductions. Compiled into an exported copy of Biatec.Chat.Tests by run-dotnet.sh. Each test asserts the CORRECT behaviour, so it fails while the finding is open.
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Core.Data;
using Microsoft.EntityFrameworkCore;
using ConsentState = Biatec.Chat.Api.Contracts.ConsentState;

namespace Biatec.Chat.Tests.Consent;

public sealed partial class ConsentOrchestratorTests
{
    /// <summary>A consent stream keeps one DbContext for its whole life; a second follower uses another one.</summary>
    [Fact]
    public async Task AuditC2_a_losing_follower_never_overwrites_a_landed_action_as_expired()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var streamDb = NewContext();
        var stream = NewOrchestrator(streamDb);
        _clock.Now = _clock.Now.AddSeconds(3);
        Assert.Equal(ConsentState.Pending, (await stream.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None)).Status.State);

        _server.State = "approved";
        await AdvanceAsync(b.PreviewId); // the other follower: signed, submitted, landed
        var landed = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Confirmed, landed.Step.Status);
        Assert.NotEmpty(_mcp.Submits);

        _clock.Now = landed.Consent.ExpiresAt.AddSeconds(1);
        try { await stream.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None); } catch (Biatec.Chat.Core.Previews.PreviewException) { }

        var after = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Confirmed, after.Step.Status);
        Assert.Equal(landed.Preview.Status, after.Preview.Status);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "consent_expired");
    }

    /// <summary>The stream passes the session it loaded when it opened; PUT /session/agent writes the database row.</summary>
    [Fact]
    public async Task AuditC2_a_pause_set_in_another_request_stops_an_open_consent_stream_before_signing()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var streamDb = NewContext();
        var stream = NewOrchestrator(streamDb);
        _clock.Now = _clock.Now.AddSeconds(3);
        await stream.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None);

        await using (var other = NewContext())
            await other.ChatSessions.Where(s => s.Id == _session.Id).ExecuteUpdateAsync(u => u.SetProperty(s => s.Paused, true));
        _server.State = "approved";
        _clock.Now = _clock.Now.AddSeconds(3);
        try { await stream.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None); } catch (Biatec.Chat.Core.Previews.PreviewException) { }

        Assert.DoesNotContain(_wallet.Calls, c => c.Bearer == ConsentToken);
        Assert.Empty(_mcp.Submits);
    }

    [Fact]
    public async Task AuditC2_slow_down_stays_in_force_on_the_same_consent_stream()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var streamDb = NewContext();
        var stream = NewOrchestrator(streamDb);
        _server.State = "slow_down";
        _clock.Now = _clock.Now.AddSeconds(3);
        Assert.Equal(TimeSpan.FromSeconds(7), (await stream.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None)).PollAfter);
        _server.State = "pending";
        _clock.Now = _clock.Now.AddSeconds(8);
        Assert.Equal(TimeSpan.FromSeconds(7), (await stream.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None)).PollAfter);
    }
}
