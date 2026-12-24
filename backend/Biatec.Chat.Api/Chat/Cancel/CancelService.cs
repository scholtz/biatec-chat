using System.Text.Json.Nodes;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Microsoft.EntityFrameworkCore;

namespace Biatec.Chat.Api.Chat.Cancel;

public enum CancelOutcome
{
    /// <summary>The preview and its open steps are now Cancelled.</summary>
    Cancelled,
    /// <summary>It was already Cancelled; nothing changed.</summary>
    AlreadyCancelled,
    /// <summary>No such preview.</summary>
    NotFound,
    /// <summary>The preview belongs to another conversation.</summary>
    Foreign,
    /// <summary>The group hash is not that of the stored step.</summary>
    HashMismatch,
    /// <summary>Completed, failed, expired, or a signature is already in flight or on chain.</summary>
    NotCancellable,
}

public sealed record CancelResult(CancelOutcome Outcome, string Message, string? Status = null);

/// <summary>
/// The user's Cancel of an open action preview (spec, User Experience 5 and 8). Cancelling never needs permission, so
/// agent mode and pause are deliberately not consulted. It never touches a step that is already signing or submitted.
/// </summary>
public sealed class CancelService(ChatDbContext db, TimeProvider clock, ILogger<CancelService> log, IEvidenceRecorder? recorder = null)
{
    public const string EvidenceKind = "preview_cancelled";
    private static readonly TimeSpan EvidenceTimeout = TimeSpan.FromSeconds(10);

    /// <summary>
    /// Another user signed in over this session (BCHAT-065): its open previews are cancelled by the same rules as the user's own Cancel, so an
    /// action that is being signed, was approved on the phone or was submitted is left to its real outcome. Best effort: no session reaches
    /// the conversation any more, so a preview that could not be cancelled can't be confirmed either; it only runs into its expiry.
    /// </summary>
    /// <remarks>
    /// The sign-in waits only for the database: the browser needs its new cookie soon, and each evidence entry can take as long as
    /// <see cref="EvidenceTimeout"/> when the key service hangs. So the entries follow on their own, in a scope of their own.
    /// </remarks>
    /// <returns>Completes when the previews are cancelled. The inner task completes when their evidence is recorded or given up; it never fails.</returns>
    public async Task<Task> CancelOpenAsync(ChatSession replaced, string reason, IServiceScopeFactory scopes, CancellationToken ct)
    {
        var cancelled = new List<JsonObject>();
        try
        {
            var open = await db.ActionSteps.AsNoTracking()
                .Where(s => (s.Status == StepStatus.Pending || s.Status == StepStatus.AwaitingConsent) && db.ActionPreviews.Any(p => p.Id == s.PreviewId
                    && p.ConversationId == replaced.ConversationId
                    && (p.Status == ActionPreviewStatus.Proposed || p.Status == ActionPreviewStatus.Confirmed || p.Status == ActionPreviewStatus.InProgress)))
                .Select(s => new { s.PreviewId, s.Seq, s.SubjectHash }).ToListAsync(ct);
            foreach (var step in open.GroupBy(s => s.PreviewId).Select(g => g.MinBy(s => s.Seq)!))
            {
                try
                {
                    if ((await CancelCoreAsync(replaced, step.PreviewId, step.SubjectHash, reason, ct)).Evidence is { } evidence) cancelled.Add(evidence);
                }
                catch (Exception ex) when (!ct.IsCancellationRequested)
                {
                    log.LogError("Could not cancel preview {PreviewId} of a replaced session: {ErrorType}", step.PreviewId, ex.GetType().Name); // the others still are
                }
            }
        }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            log.LogError("Could not cancel the open previews of a replaced session: {ErrorType}", ex.GetType().Name);
        }
        return cancelled.Count == 0 ? Task.CompletedTask : Task.Run(() => RecordLaterAsync(scopes, replaced.ConversationId, cancelled), CancellationToken.None);
    }

    private async Task RecordLaterAsync(IServiceScopeFactory scopes, Guid conversationId, List<JsonObject> payloads)
    {
        try
        {
            await using var scope = scopes.CreateAsyncScope();
            foreach (var payload in payloads) await RecordAsync(scope.ServiceProvider.GetService<IEvidenceRecorder>(), conversationId, payload);
        }
        catch (Exception ex)
        {
            log.LogError("Could not record evidence {Kind}: {ErrorType}", EvidenceKind, ex.GetType().Name);
        }
    }

    public async Task<CancelResult> CancelAsync(ChatSession session, Guid previewId, string groupHash, CancellationToken ct)
    {
        var (result, evidence) = await CancelCoreAsync(session, previewId, groupHash, null, ct);
        if (evidence is not null) await RecordAsync(recorder, session.ConversationId, evidence);
        return result;
    }

    /// <summary>Cancels in the database only. Returns the evidence payload still to be recorded, or null when nothing was cancelled.</summary>
    /// <param name="reason">Why, when it was not the user's own Cancel; recorded in evidence.</param>
    private async Task<(CancelResult Result, JsonObject? Evidence)> CancelCoreAsync(ChatSession session, Guid previewId, string groupHash, string? reason, CancellationToken ct)
    {
        var preview = await db.ActionPreviews.AsNoTracking().FirstOrDefaultAsync(p => p.Id == previewId, ct);
        if (preview is null) return (new CancelResult(CancelOutcome.NotFound, "Preview not found."), null);
        if (preview.ConversationId != session.ConversationId) return (new CancelResult(CancelOutcome.Foreign, "Not your preview."), null);

        var steps = await db.ActionSteps.AsNoTracking().Where(s => s.PreviewId == previewId).OrderBy(s => s.Seq).ToListAsync(ct);
        var open = steps.Where(s => s.Status is StepStatus.Pending or StepStatus.AwaitingConsent).ToList();

        // The hash must be that of the step the user was looking at: the open one, or any stored step once none is open.
        var wanted = groupHash.Trim().ToLowerInvariant();
        if (!(open.Count > 0 ? open : steps).Any(s => string.Equals(s.SubjectHash, wanted, StringComparison.Ordinal)))
            return (new CancelResult(CancelOutcome.HashMismatch, "The hash is not the hash of the pending group."), null);

        if (preview.Status == ActionPreviewStatus.Cancelled)
            return (new CancelResult(CancelOutcome.AlreadyCancelled, "The preview was already cancelled.", "cancelled"), null);
        if (preview.Status is ActionPreviewStatus.Completed or ActionPreviewStatus.Failed or ActionPreviewStatus.Expired)
            return (new CancelResult(CancelOutcome.NotCancellable, $"The preview is {preview.Status}."), null);
        if (open.Count == 0 || steps.Any(s => s.Status is StepStatus.Signed or StepStatus.Submitted))
            return (new CancelResult(CancelOutcome.NotCancellable, "The preview has no step that can still be cancelled."), null);
        var now = clock.GetUtcNow();
        if (open.All(s => s.ExpiresAt <= now))
            return (new CancelResult(CancelOutcome.NotCancellable, "The preview has expired."), null);
        // Confirmed with a Pending step means signing is in flight right now; only a step awaiting consent can be stopped.
        if (preview.Status == ActionPreviewStatus.Confirmed && open.Any(s => s.Status == StepStatus.Pending))
            return (new CancelResult(CancelOutcome.NotCancellable, "Signing is already in progress."), null);

        // An approved consent is being redeemed (signing may already be under way on the resumed path): too late to cancel.
        var awaitingIds = open.Where(s => s.Status == StepStatus.AwaitingConsent).Select(s => s.Id).ToList();
        if (awaitingIds.Count > 0 && await db.ConsentRequests.AnyAsync(c => awaitingIds.Contains(c.StepId) && c.Status == ConsentStatus.Approved
                && !db.ConsentRequests.Any(p => p.StepId == c.StepId && p.Status == ConsentStatus.Pending), ct)) // a second round that is still pending can be cancelled
            return (new CancelResult(CancelOutcome.NotCancellable, "The approval was already given; signing is in progress."), null);

        // A step awaiting consent is claimed by the resume path with the same conditional update: whoever flips the row first
        // wins, so a cancel that returns 200 can never be followed by a signature (BCHAT-002).
        if (awaitingIds.Count > 0)
        {
            var won = await db.ActionSteps.Where(s => awaitingIds.Contains(s.Id) && s.Status == StepStatus.AwaitingConsent)
                .ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Cancelled), ct);
            if (won != awaitingIds.Count)
                return (new CancelResult(CancelOutcome.NotCancellable, "The approval was already given; signing is in progress."), null);
        }

        // Atomic: only one of a cancel and a concurrent confirm wins the status flip.
        var observed = preview.Status;
        var flipped = await db.ActionPreviews
            .Where(p => p.Id == previewId && p.Status == observed)
            .ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Cancelled), ct);
        if (flipped == 0) return (new CancelResult(CancelOutcome.NotCancellable, "The preview changed; please look at it again."), null);

        var openIds = open.Select(s => s.Id).ToList();
        await db.ActionSteps.Where(s => openIds.Contains(s.Id) && (s.Status == StepStatus.Pending || s.Status == StepStatus.AwaitingConsent))
            .ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Cancelled), ct);
        var consents = await db.ConsentRequests
            .Where(c => openIds.Contains(c.StepId) && c.Status == ConsentStatus.Pending)
            .ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentStatus.Cancelled), ct);

        var payload = new JsonObject
        {
            ["previewId"] = previewId.ToString(), ["capability"] = preview.Capability,
            ["stepIds"] = new JsonArray(openIds.Select(i => (JsonNode?)JsonValue.Create(i.ToString())).ToArray()),
            ["groupHash"] = wanted, ["consentCancelled"] = consents > 0,
        };
        if (reason is not null) payload["reason"] = reason;
        return (new CancelResult(CancelOutcome.Cancelled, "The action was cancelled. Nothing was signed.", "cancelled"), payload);
    }

    private async Task RecordAsync(IEvidenceRecorder? to, Guid conversationId, JsonObject payload)
    {
        if (to is null) return;
        try
        {
            // The cancel is done. "Revoke all access" signs out only after it is answered, so a key service that hangs must not hold it.
            using var limit = new CancellationTokenSource(EvidenceTimeout);
            await to.RecordAsync(conversationId, EvidenceKind, payload, limit.Token);
        }
        catch (Exception ex)
        {
            log.LogError("Could not record evidence {Kind}: {ErrorType}", EvidenceKind, ex.GetType().Name);
        }
    }
}
