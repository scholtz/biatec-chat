using System.Text.Json.Nodes;
using Biatec.Chat.Api.Auth;
using Biatec.Chat.Api.Chat.Confirm;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Api.Evidence.Recording;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Consent;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;
using ActionPreview = Biatec.Chat.Core.Data.ActionPreview;
using ActionStep = Biatec.Chat.Core.Data.ActionStep;
using ConsentRequestStatus = Biatec.Chat.Core.Data.ConsentStatus;

namespace Biatec.Chat.Api.Consent;

/// <summary>
/// One step of a consent: the status the widget shows and, once the consent has ended, the outcome of the confirm
/// path it completed (signed and submitted, denied, or expired). A caller that did not end the consent itself (a second tab, a
/// reconnected stream) gets the outcome stored on the step, with its transaction ids. <paramref name="Settling"/>: the consent is decided, but
/// another follower is still finishing it (signing, handing the group on, ending a denial), so its outcome is still to come.
/// </summary>
public sealed record ConsentAdvance(Contracts.ConsentStatus Status, ConfirmResult? Result, TimeSpan? PollAfter = null, bool Settling = false)
{
    public bool Terminal => Status.State != ConsentState.Pending && !Settling;
}

/// <summary>
/// Completes the confirm path when Biatec OIDC asked for phone approval (T-049). The 401 step-up is handled by
/// <see cref="ConfirmService"/>, which stores the <see cref="ConsentRequest"/> with the binding code. Each call here
/// polls the CIBA token endpoint once: on approval the receipt is stored verbatim and recorded in evidence, then the
/// same previewed group is signed again with the elevated token and submitted. A denial cancels the action; an expired
/// consent expires the preview so it is rebuilt. Nothing here reaches the browser except the binding code and state.
/// </summary>
public sealed class ConsentOrchestrator(
    ChatDbContext db,
    ConfirmService confirm,
    ICibaTokenClient ciba,
    IOidcMetadataProvider metadata,
    ISecretResolver secrets,
    IOptions<OidcOptions> oidc,
    IEvidenceLog evidence,
    TimeProvider clock,
    ILogger<ConsentOrchestrator> log,
    ConsentReceiptService receipts,
    IEvidenceRecorder? recorder = null)
{
    /// <summary>Upper bound of the poll interval after repeated <c>slow_down</c> answers.</summary>
    public const int MaxPollIntervalSeconds = 60;

    /// <summary>
    /// How long after the poll that brought the decision other followers wait for the one that finishes it: signing, submitting and the wait for the
    /// chain. After that it has most likely gone away, and the last stored state is reported as it is.
    /// </summary>
    public static readonly TimeSpan SettleWait = TimeSpan.FromMinutes(2);

    public async Task<ConsentAdvance> AdvanceAsync(Tenant tenant, ChatSession session, Guid previewId, CancellationToken ct)
    {
        // A stream keeps this scope (and its DbContext) open for many polls while other requests cancel, sign, land or slow down the same consent.
        // Every poll therefore starts from the database: nothing an earlier poll loaded is reused, and what is read here is not tracked (BCHAT-048, BCHAT-061).
        db.ChangeTracker.Clear();
        var (preview, step, request) = await LoadAsync(session, previewId, ct);
        if (request is null || request.Status != ConsentRequestStatus.Pending || step.Status != StepStatus.AwaitingConsent)
            return Describe(preview, step, request);

        if (clock.GetUtcNow() >= request.ExpiresAt)
            return await EndAsync(session, previewId, request, ConsentRequestStatus.Expired, denied: false, "window_elapsed", ct);

        // The interval is enforced here, not left to the caller: a reconnected stream, a second tab or the plain poll endpoint cannot poll faster
        // than Biatec OIDC asked. One caller wins the slot (atomic), the others get the same pending status and when to come back.
        var now = clock.GetUtcNow();
        var interval = TimeSpan.FromSeconds(Math.Max(1, request.PollIntervalSeconds));
        if (request.LastPolledAt is { } last && now - last < interval)
            return Describe(preview, step, request);
        var since = now - interval;
        var slot = await db.ConsentRequests.Where(c => c.Id == request.Id && c.Status == ConsentRequestStatus.Pending && c.PollIntervalSeconds == request.PollIntervalSeconds
                && (c.LastPolledAt == null || c.LastPolledAt <= since)) // the interval too: a slow_down another follower just got counts at once
            .ExecuteUpdateAsync(u => u.SetProperty(c => c.LastPolledAt, now), CancellationToken.None);
        if (slot == 0) return await StoredAsync(session, previewId, ct); // another follower polls right now, or has ended the consent

        CibaPollOutcome polled;
        try
        {
            var meta = await metadata.GetAsync(ct);
            polled = await ciba.PollAsync(meta.TokenEndpoint, tenant.OidcClientId, secrets.Resolve(tenant.ClientSecretRef),
                oidc.Value.McpResource, request.AuthReqId, ct);
        }
        catch (OidcException ex)
        {
            log.LogWarning("Consent poll could not reach Biatec OIDC: {ErrorType}", ex.GetType().Name);
            polled = new CibaPollOutcome.Unavailable("oidc_exception");
        }

        switch (polled)
        {
            case CibaPollOutcome.Denied d:
            {
                // Claim the denial first (one poller wins), then fetch and record the receipt: a second tab or stream polling meanwhile
                // sees a request that is no longer pending and neither records the evidence twice nor ends the consent twice.
                var won = await db.ConsentRequests.Where(c => c.Id == request.Id && c.Status == ConsentRequestStatus.Pending)
                    .ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentRequestStatus.Denied), CancellationToken.None);
                if (won == 0) return await StoredAsync(session, previewId, ct); // another poll took the denial and ends it, or the user cancelled
                try
                {
                    await RecordDenialAsync(tenant, session, previewId, request, step, d.Reason, ct);
                    // The claim is made: the consent MUST now be ended whatever happened to the evidence or to this request, so it is not tied to the caller token.
                    return await EndAsync(session, previewId, request, ConsentRequestStatus.Denied, denied: true, d.Reason ?? "deny", CancellationToken.None);
                }
                catch
                {
                    // Ending failed (for example the database): hand the request back, so a later poll finishes the denial instead of finding it claimed and never ended.
                    try
                    {
                        await db.ConsentRequests.Where(c => c.Id == request.Id && c.Status == ConsentRequestStatus.Denied
                                && db.ActionSteps.Any(s => s.Id == c.StepId && s.Status == StepStatus.AwaitingConsent)) // an ended step keeps its denial
                            .ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentRequestStatus.Pending), CancellationToken.None);
                    }
                    catch (Exception) { /* the original failure is the one to surface */ }
                    throw;
                }
            }
            case CibaPollOutcome.Expired:
                return await EndAsync(session, previewId, request, ConsentRequestStatus.Expired, denied: false, "expired_token", ct);
            case CibaPollOutcome.Approved a:
                return await ApprovedAsync(tenant, session, previewId, request, step, a, ct);
            case CibaPollOutcome.Pending { SlowDown: true }:
            {
                // RFC 8628 3.5 / CIBA 10.2: the server asked for a slower rate, so every later poll waits 5 seconds longer (kept, so a new stream starts slow too).
                await db.ConsentRequests.Where(c => c.Id == request.Id)
                    .ExecuteUpdateAsync(u => u.SetProperty(c => c.PollIntervalSeconds, c => Math.Min(c.PollIntervalSeconds + 5, MaxPollIntervalSeconds)), CancellationToken.None); // atomic: two slow_downs are +10
                return await StoredAsync(session, previewId, ct, justPolled: true);
            }
            default:
                // Pending, an already redeemed request (another poll took it) or an outage: still waiting, at the interval Biatec OIDC gave,
                // unless the consent ended while this poll was on its way.
                return await StoredAsync(session, previewId, ct, justPolled: true);
        }
    }

    /// <summary>The preview's current consent, read from the database and not tracked: its step, and the request that counts (a second round that is still pending wins over the approved first one).</summary>
    private async Task<(ActionPreview Preview, ActionStep Step, ConsentRequest? Request)> LoadAsync(ChatSession session, Guid previewId, CancellationToken ct)
    {
        var preview = await db.ActionPreviews.AsNoTracking().FirstOrDefaultAsync(p => p.Id == previewId && p.ConversationId == session.ConversationId, ct);
        // One statement for step and request: read apart, a follower that finishes in between would show as a mix of before and after.
        var rows = preview is null ? [] : await (from s in db.ActionSteps.AsNoTracking()
                                                 where s.PreviewId == previewId
                                                 join c in db.ConsentRequests.AsNoTracking() on s.Id equals c.StepId into consents
                                                 from c in consents.DefaultIfEmpty()
                                                 orderby s.Seq
                                                 select new { Step = s, Request = c }).ToListAsync(ct);
        if (preview is null || rows.Count == 0) throw new PreviewException(PreviewError.NotFound, "Unknown preview.");
        var current = rows.Where(r => r.Request is not null)
            .OrderByDescending(r => r.Request!.Status == ConsentRequestStatus.Pending).ThenByDescending(r => r.Request!.ExpiresAt).FirstOrDefault() ?? rows[0];
        return (preview, current.Step, current.Request);
    }

    /// <summary>What the database says now, for a caller that did not end the consent itself. A pure read: it records nothing.</summary>
    /// <param name="settled">The caller did the work itself and is done: nobody else is still settling it, so what is stored is reported at once.</param>
    private async Task<ConsentAdvance> StoredAsync(ChatSession session, Guid previewId, CancellationToken ct, bool justPolled = false, bool settled = false)
    {
        var (preview, step, request) = await LoadAsync(session, previewId, ct);
        return Describe(preview, step, request, justPolled, settled);
    }

    private ConsentAdvance Describe(ActionPreview preview, ActionStep step, ConsentRequest? request, bool justPolled = false, bool settled = false)
    {
        if (request is null) return new ConsentAdvance(StatusOf(preview.Id, step.Id, ConsentState.NotRequired, null, null), null);
        var state = step.Status switch
        {
            StepStatus.Submitted or StepStatus.Confirmed => ConsentState.Approved,
            StepStatus.Cancelled => ConsentState.Denied,
            StepStatus.Expired when request.Status != ConsentRequestStatus.Approved => ConsentState.TimedOut,
            _ => StateOf(request.Status),
        };
        TimeSpan? pollAfter = null;
        if (state == ConsentState.Pending)
        {
            var interval = TimeSpan.FromSeconds(Math.Max(1, request.PollIntervalSeconds));
            var elapsed = justPolled || request.LastPolledAt is not { } last ? TimeSpan.Zero : clock.GetUtcNow() - last;
            pollAfter = elapsed < interval ? interval - elapsed : TimeSpan.Zero;
        }
        var outcome = ConfirmService.StoredOutcome(preview, step, request.Status);
        // The decided request is not polled again, so its last poll is when the decision arrived.
        var settling = !settled && state != ConsentState.Pending && (outcome is null || step.Status == StepStatus.Submitted)
            && request.LastPolledAt is { } decided && clock.GetUtcNow() < decided + SettleWait;
        // Submitted is stored BEFORE the group is handed on, so it is not yet an outcome: the network side may still refuse it. But it is held back
        // only inside the consent window: the widget looks a last time soon after it, and must then learn of a transaction that may still land.
        if (step.Status == StepStatus.Submitted && clock.GetUtcNow() >= request.ExpiresAt) settling = false;
        return new ConsentAdvance(StatusOf(preview.Id, step.Id, state, request.BindingCode, request.ExpiresAt), settling ? null : outcome, pollAfter, settling);
    }

    private async Task<ConsentAdvance> ApprovedAsync(Tenant tenant, ChatSession session, Guid previewId, ConsentRequest request, Biatec.Chat.Core.Data.ActionStep step,
        CibaPollOutcome.Approved approved, CancellationToken ct)
    {
        // Biatec OIDC always returns the signed receipt with the token. Without it there is nothing to keep as proof.
        if (string.IsNullOrEmpty(approved.Receipt))
            return await EndAsync(session, previewId, request, ConsentRequestStatus.Cancelled, denied: false, "receipt_missing", CancellationToken.None, "receipt_missing");

        // The receipt is checked against what this backend asked for before anything resumes (T-238). A receipt that does not verify is not consent:
        // the elevated token that came with it is dropped unused, and the step ends like a missing receipt.
        if (receipts.Enabled)
        {
            var verdict = await receipts.VerifyApprovalAsync(tenant, session, request, step, approved.Receipt, CancellationToken.None); // the one-time token is spent: not tied to the caller
            if (verdict != ReceiptVerdict.Valid)
            {
                log.LogWarning("A consent receipt was refused: {FailureCode}", verdict.Code());
                await RecordAsync(session, EvidenceKinds.ConsentReceiptRejected,
                    EvidencePayloads.ConsentReceiptRejected(previewId, step.Id, request.AuthReqId, step.SubjectHash, verdict.Code(), Sha256Hex(approved.Receipt)));
                return await EndAsync(session, previewId, request, ConsentRequestStatus.Cancelled, denied: false, "receipt_invalid", CancellationToken.None, "receipt_invalid");
            }
        }

        // Exactly one poller wins the approval (the token can be redeemed once anyway).
        var claimed = await db.ConsentRequests.Where(c => c.Id == request.Id && c.Status == ConsentRequestStatus.Pending)
            .ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentRequestStatus.Approved).SetProperty(c => c.Receipt, approved.Receipt), CancellationToken.None);
        if (claimed == 0) return await StoredAsync(session, previewId, CancellationToken.None); // cancelled or timed out while the poll was on its way
        // The open-consent exemption ends here: restart the idle window so signing is not swept mid-flow (T-080).
        await Sessions.SessionLiveness.TouchByIdAsync(db, session.Id, clock.GetUtcNow(), CancellationToken.None);

        await RecordAsync(session, EvidenceKinds.ConsentReceipt, EvidencePayloads.ConsentReceipt(previewId, step.Id, request.AuthReqId, step.SubjectHash, approved.Receipt));

        ConfirmResult result;
        try { result = await confirm.ResumeAfterConsentAsync(tenant, session, previewId, approved.AccessToken, ct); }
        catch (Exception ex)
        {
            // The approval is used up (one-shot token), so a step that is still waiting must not stay AwaitingConsent: end it so the preview is rebuilt.
            log.LogError("Resuming after consent failed: {ErrorType}", ex.GetType().Name);
            ConfirmResult? ended = null;
            try { ended = await confirm.EndConsentAsync(session, previewId, denied: false, "resume_failed", CancellationToken.None, "resume_failed"); }
            catch (PreviewException) { /* the step moved on (cancelled, or already handed to the network): the stored outcome is the answer, not a failure */ }
            catch (Exception endEx) { log.LogError("The approved action could not be ended: {ErrorType}", endEx.GetType().Name); }
            if (ex is OperationCanceledException && ct.IsCancellationRequested) throw;
            if (ended is null) return await StoredAsync(session, previewId, CancellationToken.None, settled: true);
            result = ended;
        }
        // The approval could not be used and one new round was started (ConfirmService allows exactly one): the consent is pending again, under the new request.
        if (result.Outcome == ConfirmOutcome.ConsentPending) return await StoredAsync(session, previewId, CancellationToken.None);
        return new ConsentAdvance(StatusOf(previewId, step.Id, ConsentState.Approved, request.BindingCode, request.ExpiresAt), result);
    }

    /// <summary>
    /// A denial is always honoured; its signed receipt is evidence. It is fetched (best effort, bounded) and verified; a denial whose receipt cannot be
    /// had or does not verify is recorded as <c>consent_denied_unverified</c>, and the action is cancelled all the same.
    /// </summary>
    private async Task RecordDenialAsync(Tenant tenant, ChatSession session, Guid previewId, ConsentRequest request, Biatec.Chat.Core.Data.ActionStep step, string? reason, CancellationToken ct)
    {
        if (!receipts.Enabled) return;
        try
        {
            var denial = await receipts.FetchDenialAsync(tenant, session, request, step, ct);
            if (denial.Verified)
                await RecordAsync(session, EvidenceKinds.ConsentReceipt, EvidencePayloads.ConsentReceipt(previewId, step.Id, request.AuthReqId, step.SubjectHash, denial.Receipt!));
            else
                await RecordAsync(session, EvidenceKinds.ConsentDeniedUnverified,
                    EvidencePayloads.ConsentDeniedUnverified(previewId, step.Id, request.AuthReqId, step.SubjectHash, reason, denial.FailureCode));
        }
        catch (Exception ex) // the claim is made, so the denial is ended whatever happens to the evidence (cancellation included)
        {
            log.LogWarning("The denial receipt could not be recorded: {ErrorType}", ex.GetType().Name);
        }
    }

    private async Task RecordAsync(ChatSession session, string kind, System.Text.Json.Nodes.JsonObject payload)
    {
        try
        {
            if (recorder is not null) await recorder.RecordAsync(session.ConversationId, kind, payload, CancellationToken.None);
            else await evidence.AppendAsync(session.ConversationId, kind, payload, ct: CancellationToken.None);
        }
        catch (Exception ex) // never the caller leaving: no caller token is used here
        {
            log.LogError("Could not record {Kind}: {ErrorType}", kind, ex.GetType().Name);
        }
    }

    private static string Sha256Hex(string text) => Convert.ToHexStringLower(System.Security.Cryptography.SHA256.HashData(System.Text.Encoding.UTF8.GetBytes(text)));

    private async Task<ConsentAdvance> EndAsync(ChatSession session, Guid previewId, ConsentRequest request, ConsentRequestStatus status,
        bool denied, string reason, CancellationToken ct, string? errorCode = null)
    {
        ConfirmResult result;
        // A denial was claimed on its request before; every other end claims the request together with the step.
        try { result = await confirm.EndConsentAsync(session, previewId, denied, reason, ct, errorCode, denied ? null : new ConsentClaim(request.Id, status)); }
        catch (PreviewException ex) when (ex.Error == PreviewError.InvalidState)
        {
            return await StoredAsync(session, previewId, CancellationToken.None); // another follower or a cancel was first: report what it stored
        }
        await Sessions.SessionLiveness.TouchByIdAsync(db, session.Id, clock.GetUtcNow(), CancellationToken.None);
        return new ConsentAdvance(StatusOf(previewId, request.StepId, denied ? ConsentState.Denied : ConsentState.TimedOut, null, request.ExpiresAt), result);
    }

    private static ConsentState StateOf(ConsentRequestStatus s) => s switch
    {
        ConsentRequestStatus.Pending => ConsentState.Pending,
        ConsentRequestStatus.Approved => ConsentState.Approved,
        ConsentRequestStatus.Denied or ConsentRequestStatus.Cancelled => ConsentState.Denied,
        _ => ConsentState.TimedOut,
    };

    private static Contracts.ConsentStatus StatusOf(Guid previewId, Guid stepId, ConsentState state, string? code, DateTimeOffset? expires) => new()
    {
        PreviewId = previewId.ToString(), StepId = stepId.ToString(), State = state,
        BindingCode = state == ConsentState.Pending ? code : null, ExpiresAt = expires,
    };
}
