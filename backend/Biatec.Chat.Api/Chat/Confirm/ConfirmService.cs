using ActionPreviewStatus = Biatec.Chat.Core.Data.ActionPreviewStatus;
using ActionPreview = Biatec.Chat.Core.Data.ActionPreview;
using ActionStep = Biatec.Chat.Core.Data.ActionStep;
using System.Text.Json;
using System.Text.Json.Nodes;
using Biatec.Chat.Api.Auth.Elevation;
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Mcp;
using Biatec.Chat.Tools.Signing;
using Microsoft.EntityFrameworkCore;
using Biatec.Chat.Api.Hosting;

namespace Biatec.Chat.Api.Chat.Confirm;

public enum ConfirmOutcome
{
    /// <summary>On chain; the step's txIds are recorded.</summary>
    Landed,
    /// <summary>Broadcast, but not yet seen confirmed within the wait.</summary>
    Submitted,
    /// <summary>Biatec OIDC asked for authenticator approval; completion is T-049.</summary>
    ConsentPending,
    /// <summary>Biatec OIDC (or the token refresh in front of it) is unreachable. Tier and vault are untouched.</summary>
    SignInUnavailable,
    /// <summary>The session's token lacks <c>sign</c>; the widget offers "Authorize signing".</summary>
    ScopeRequired,
    /// <summary>The user has to sign in again (no usable tokens).</summary>
    SignInRequired,
    /// <summary>Signing or submission failed for good; the preview must be rebuilt.</summary>
    Failed,
    /// <summary>The user set the agent to analyze only or paused it; nothing was touched and the preview stays valid.</summary>
    AgentRestricted,
    /// <summary>Only from reconcile: the step still waits for the user's Confirm, so nothing of it was submitted.</summary>
    AwaitingConfirmation,
    /// <summary>Only from reconcile: a confirm or an approval is being worked on, and nobody knows yet how it ends.</summary>
    InProgress,
}

public sealed record ConfirmResult(
    ConfirmOutcome Outcome,
    string Message,
    IReadOnlyList<string> TxIds,
    Contracts.ConsentStatus? Consent = null,
    string? ReauthorizeScope = null,
    string? ErrorCode = null,
    string? ResourceContent = null);

/// <summary>The consent request that ends together with its step, and the status it ends in.</summary>
public sealed record ConsentClaim(Guid RequestId, Biatec.Chat.Core.Data.ConsentStatus Status);

/// <summary>
/// The confirm path every fund-moving capability shares: the user's Confirm, then the scope check, then the
/// exact previewed bytes to Biatec OIDC <c>POST /wallet/{network}/{address}/sign</c> (never Biatec MCP's
/// signTransaction), verification of what comes back against the previewed group, submission through Biatec MCP and
/// confirmation tracking.
/// </summary>
public sealed class ConfirmService(
    ChatDbContext db,
    ActionPreviewService previews,
    IScopeGuard scopes,
    ITokenVault vault,
    IWalletSigningClient signer,
    IBiatecMcpClient mcp,
    ITransactionConfirmer confirmer,
    IEvidenceLog evidence,
    TimeProvider clock,
    ILogger<ConfirmService> log,
    IEnumerable<ISettlementHandler>? settlementHandlers = null,
    Biatec.Chat.Api.Limits.LimitsConfirmService? limits = null,
    IEvidenceRecorder? recorder = null,
    IEnumerable<IStepLandedObserver>? landedObservers = null,
    IEnumerable<IPreviewFreshnessGate>? freshnessGates = null,
    Biatec.Chat.Tools.Caps.ISpendCaps? caps = null,
    Biatec.Chat.Tools.Caps.NoDevice.INoDeviceGate? noDevice = null,
    IEvidenceKeyStore? evidenceKeys = null,
    Biatec.Chat.Api.Evidence.Keys.EvidenceKeyStatus? evidenceKeyStatus = null,
    Biatec.Chat.Tools.Caps.Valuation.IActionValuer? valuer = null)
{
    public const string EvidenceUnavailableCode = "evidence_unavailable";
    public const string EvidenceUnavailableMessage = "Payments and other signed actions are paused here, because the service cannot keep a verifiable record of them right now. Nothing was signed; please try again later.";

    /// <summary>
    /// BCHAT-053: true when this backend holds the wrong evidence key. Recording is best effort and swallows its failures, so without
    /// this check an action would be signed and leave no evidence. When it cannot be checked, a known mismatch stands; otherwise recording stays best effort.
    /// </summary>
    private Task<bool> EvidenceKeyMismatchedAsync(CancellationToken ct) => Biatec.Chat.Api.Evidence.Keys.EvidenceKeyGuard.IsMismatchedAsync(evidenceKeys, ct, evidenceKeyStatus);

    public const string OutageMessage = "The sign-in service is unavailable. Your session is unchanged; please try again shortly.";

    /// <param name="pageOrigin">
    /// The page origin the user confirmed from: the request's Origin as <see cref="Security.OriginPolicy.AllowedOrigin"/>
    /// validated it against the tenant's registered origins. It is checked against that list again here and reported to
    /// Biatec OIDC with the signing request (per-origin pending slots, rate limits and pauses). Null only for internal
    /// callers without a page pass <see cref="BackendOrigin"/>; anything not registered is reported as the backend origin.
    /// </param>
    public async Task<ConfirmResult> ConfirmAsync(Tenant tenant, ChatSession session, Guid previewId, string groupHash, string pageOrigin, CancellationToken ct)
    {
        var sessionId = session.Id.ToString("N");

        // Agent mode and pause are enforced here, server-side, before anything is flipped. The one exception is a limits
        // step: LimitsConfirmService refuses any raise, so lowering stays possible in every mode ("a user without a
        // device can always reduce their own exposure"). The peek is read-only.
        var restriction = Biatec.Chat.Api.Agent.AgentModePolicy.ConfirmRefusal(session);
        // While restricted, a missing or expired preview is refused as restricted too (uniform refusal, existing contract);
        // otherwise it surfaces as itself (preview_not_found / expired).
        PreviewSnapshot? peek = null;
        PreviewException? peekError = null;
        try { peek = await previews.GetAsync(session.ConversationId, previewId, session.AbsoluteExpiresAt, ct); }
        catch (PreviewException ex) { peekError = ex; }
        var pending = peek?.Steps.FirstOrDefault(s => s.Status == StepStatus.Pending);
        if (restriction is not null && pending is not { Kind: ActionStepKind.Limits })
            return new ConfirmResult(ConfirmOutcome.AgentRestricted, restriction.Message, [], ErrorCode: restriction.Code);
        if (peek is null) throw peekError!;
        // A limits step (lowering only) goes to Biatec OIDC PUT /wallet/limits, not to the signing endpoint.
        if (pending is { Kind: ActionStepKind.Limits } && limits is not null && peek.Preview.Status == ActionPreviewStatus.Proposed)
            return await limits.ConfirmAsync(tenant, session, previewId, groupHash, ct);
        if (pending is null || pending.Kind != ActionStepKind.Sign || peek.Preview.Status != ActionPreviewStatus.Proposed)
            throw new PreviewException(PreviewError.InvalidState, "The preview has no signing step awaiting confirmation.");

        // Refused before the preview is flipped, so it stays confirmable. Limits changes (lowering only) went their own way above.
        if (await EvidenceKeyMismatchedAsync(ct))
            return new ConfirmResult(ConfirmOutcome.Failed, EvidenceUnavailableMessage, [], ErrorCode: EvidenceUnavailableCode);

        // Capability-specific freshness (Bitcoin: expiry, spent input, fee rate move) before scope, consent or signing.
        foreach (var gate in freshnessGates ?? [])
            if (await gate.CheckAsync(peek.Preview, pending, ct) is { } stale)
                return new ConfirmResult(ConfirmOutcome.Failed, stale, [], ErrorCode: "preview_stale");

        var scope = await scopes.CheckAsync(sessionId, ElevationScopes.Sign, ct);
        if (!scope.Allowed)
        {
            return scope.Reauthorize is null
                ? new ConfirmResult(ConfirmOutcome.SignInRequired, scope.Message ?? "Sign in to continue.", [], ErrorCode: "sign_in_required")
                : new ConfirmResult(ConfirmOutcome.ScopeRequired, scope.Message ?? "Signing needs your permission.", [], ReauthorizeScope: scope.Reauthorize, ErrorCode: "scope_required");
        }

        IReadOnlyList<Algorand.Algod.Model.Transactions.Transaction> group;
        string address;
        try { (group, address) = PrepareGroup(pending); }
        catch (SigningVerificationException ex)
        {
            await FailAsync(peek.Preview, pending, ct);
            await RecordAsync(session, "signing_refused", new JsonObject { ["previewId"] = previewId.ToString(), ["stepId"] = pending.Id.ToString(), ["reason"] = "group_mismatch" }, ct);
            return new ConfirmResult(ConfirmOutcome.Failed, ex.Message + " Nothing was signed; the preview must be rebuilt.", [], ErrorCode: "group_mismatch");
        }

        // The user's Confirm: hash, expiry and the 600 second gate are enforced here (throws PreviewException).
        var snapshot = await previews.ConfirmAsync(session.ConversationId, previewId, groupHash, session.AbsoluteExpiresAt, ct);
        var preview = snapshot.Preview;
        var step = snapshot.Steps.First(s => s.Id == pending.Id);
        await RecordExtraAsync(session, EvidenceKinds.UserConfirmed, new JsonObject
        {
            ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["seq"] = step.Seq, ["groupHash"] = step.SubjectHash,
            ["capability"] = preview.Capability,
        }, ct);

        try
        {
            return await SignAndSubmitAsync(tenant, session, preview, step, group, address, sessionId, previewId, ReportedOrigin(tenant, pageOrigin), ct);
        }
        catch (Exception ex)
        {
            // The preview is Confirmed here. If nothing was handed on yet (the step is still Pending), an unexpected
            // error or an aborted request must not leave it stuck: put it back to awaiting confirmation. A cancelled
            // request may already have reached Biatec OIDC, so the abort is recorded and the revert ignores the token.
            if (step.Status == StepStatus.Pending)
            {
                try
                {
                    await RevertAsync(preview, CancellationToken.None);
                    await RecordAsync(session, "confirm_aborted", new JsonObject
                    {
                        ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(),
                        ["reason"] = ex is OperationCanceledException && ct.IsCancellationRequested ? "cancelled" : ex.GetType().Name,
                    }, CancellationToken.None);
                }
                catch (Exception revertEx)
                {
                    log.LogError("Could not revert preview after a failed confirm: {ErrorType}", revertEx.GetType().Name);
                }
            }
            throw;
        }
    }

    /// <summary>x402.pay needs the tenant flag and its settlement handler at signing time, however the signing was reached (a confirm or a resumed consent).</summary>
    private async Task<ConfirmResult?> RefuseUnavailableCapabilityAsync(Tenant tenant, ChatSession session, ActionPreview preview, ActionStep step)
    {
        if (UnavailableCapability(tenant, preview) is not { } u) return null;
        await FailAsync(preview, step, CancellationToken.None);
        await RecordAsync(session, "submission_failed", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = u.Code }, CancellationToken.None);
        return new ConfirmResult(ConfirmOutcome.Failed, u.Message, [], ErrorCode: u.Code);
    }

    private (string Code, string Message)? UnavailableCapability(Tenant tenant, ActionPreview preview)
    {
        if (!string.Equals(preview.Capability, "x402.pay", StringComparison.Ordinal)) return null;
        if (!tenant.X402Enabled) return ("feature_disabled", "x402 payments are disabled for this workspace. Nothing was signed; the preview must be rebuilt.");
        if (settlementHandlers?.Any(h => string.Equals(h.Capability, preview.Capability, StringComparison.Ordinal)) != true)
            return ("settlement_unavailable", "x402 payments are not available right now. Nothing was signed; the preview must be rebuilt.");
        return null;
    }

    private async Task<ConfirmResult> SignAndSubmitAsync(Tenant tenant, ChatSession session, ActionPreview preview, ActionStep step,
        IReadOnlyList<Algorand.Algod.Model.Transactions.Transaction> group, string address, string sessionId, Guid previewId, string origin, CancellationToken ct)
    {
        // Fail closed BEFORE anything is signed: x402.pay needs the tenant flag (it may have been turned off after the
        // preview was made) and its settlement handler (platform flag); the MCP broadcast would pay for nothing.
        if (await RefuseUnavailableCapabilityAsync(tenant, session, preview, step) is { } unavailable) return unavailable;

        string? bearer;
        try { bearer = await vault.GetAccessTokenAsync(sessionId, ct); }
        catch (VaultRefreshException)
        {
            return await OutageAsync(session, preview, step, "token_refresh", ct);
        }
        if (bearer is null)
        {
            await RevertAsync(preview, ct);
            return new ConfirmResult(ConfirmOutcome.SignInRequired, "Sign in to continue.", [], ErrorCode: "sign_in_required");
        }
        // Read before anything is reserved, signed or stored: a vault failure then leaves the preview confirmable.
        var mcpScopes = await SessionScopesAsync(sessionId, ct);

        var remaining = (int)Math.Max(30, (step.ExpiresAt - clock.GetUtcNow()).TotalSeconds); // Biatec OIDC refuses a consent window under 30 seconds
        // T-025: reserve against the tenant soft cap / safe caps before signing; over a cap, ask Biatec OIDC for consent.
        var capRequest = await CapRequestForAsync(tenant, session, preview, step, group, ct);
        // T-061: a user without an active device (rule 4 / rule 8 fallback, required-changes row 10) gets the reduced
        // daily cap and cannot sign anything that needs the phone. Checked before anything is reserved or signed.
        var noDeviceStatus = noDevice is null ? null : await noDevice.CheckAsync(sessionId, bearer, ct);
        if (noDeviceStatus is not null)
        {
            string? noDeviceRefusal = null;
            // Biatec OIDC asks for every safe approval it cannot value (row 1), whatever the backend thinks the payload is worth.
            var phoneValue = Biatec.Chat.Tools.Caps.SpendCaps.KindOf(preview.Capability) == Biatec.Chat.Tools.Caps.CapKind.SafeApproval ? preview.PredictedValueEur : capRequest?.ValueEur ?? preview.PredictedValueEur;
            if (Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.NeedsPhone(noDeviceStatus, phoneValue, PreviewRequiresConsent(preview)))
                noDeviceRefusal = Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.NeedsDeviceReason;
            else if (capRequest is null || caps is null)
                noDeviceRefusal = Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.UncheckedReason; // the reduced cap cannot be checked: fail closed
            else
                capRequest = capRequest with { NoDeviceDailyCapEur = noDeviceStatus.DailyCapEur };
            if (noDeviceRefusal is not null) return await NoDeviceRefusalAsync(session, preview, step, noDeviceRefusal, ct);
        }
        var cap = capRequest is null || caps is null ? Biatec.Chat.Tools.Caps.CapDecision.None : await caps.ReserveAsync(capRequest, ct);
        var capConsent = cap.Outcome switch
        {
            Biatec.Chat.Tools.Caps.CapOutcome.Allowed => false,
            Biatec.Chat.Tools.Caps.CapOutcome.RequireConsent => true,
            // T-061: over the reduced cap for a user without an active device. Any other refusal fails closed the same way.
            _ => (bool?)null,
        };
        if (capConsent is null)
            return await NoDeviceRefusalAsync(session, preview, step, cap.Reason ?? Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.DailyCapReason, ct, cap.Reason);
        // T-061: a cap would send it to a phone the user does not have.
        if (capConsent == true && noDeviceStatus is not null)
            return await NoDeviceRefusalAsync(session, preview, step, Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.NeedsDeviceReason, ct, cap.Reason);
        if (capConsent == true && caps is { OidcHonoursRequireConsent: false })
        {
            // Biatec OIDC does not honour requireConsent yet (required-changes row 3): the cap is a hard stop instead.
            await RevertAsync(preview, ct);
            await RecordAsync(session, "signing_refused", new JsonObject
            {
                ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["reason"] = cap.Reason, ["hardCap"] = true, ["valueEur"] = Invariant(capRequest?.ValueEur),
                ["countedEur"] = Invariant(capRequest?.Counted.Eur), ["valueSource"] = capRequest?.Counted.Source, ["priceAsOf"] = capRequest?.PriceAsOf?.ToString("O"),
            }, ct);
            return new ConfirmResult(ConfirmOutcome.Failed, CapRefusal(cap) + " Nothing was signed.", [], ErrorCode: cap.Reason);
        }
        // More consent only: the cap's decision and the preview's own flag are OR-ed, never subtracted.
        var requireConsent = capConsent == true || PreviewRequiresConsent(preview);
        await RecordExtraAsync(session, EvidenceKinds.SigningRequested, new JsonObject
        {
            ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash,
            ["network"] = step.Network, ["address"] = address, ["transactionCount"] = step.UnsignedGroupList().Count,
            ["maxConsentSeconds"] = remaining, ["origin"] = origin, ["requireConsent"] = requireConsent, ["capReason"] = cap.Reason,
            ["valueEur"] = Invariant(capRequest?.ValueEur), // null: unknown, or a test network
            // What the caps counted for it, why, and how old the oldest market price in it is (an old one: the last known price of an outage).
            ["countedEur"] = Invariant(capRequest?.Counted.Eur), ["valueSource"] = capRequest?.Counted.Source, ["priceAsOf"] = capRequest?.PriceAsOf?.ToString("O"),
        }, ct);
        WalletSignOutcome outcome;
        try
        {
            outcome = await signer.SignAsync(bearer, new WalletSignRequest(step.Network!, address, step.UnsignedGroupList(), Convert.FromHexString(step.SubjectHash),
                RequireConsent: requireConsent, MaxConsentSeconds: remaining, Origin: origin), ct);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            // A failed signing call releases the reservation. An aborted one may have reached Biatec OIDC: it stays
            // reserved until the step expires (the pruner frees it) or the step is confirmed again.
            await ReleaseCapAsync(step);
            throw;
        }
        if (requireConsent && outcome is WalletSignOutcome.Signed)
        {
            // Fail closed: consent was asked for and Biatec OIDC signed without a challenge. Never submitted, never counted.
            await ReleaseCapAsync(step);
            await RecordExtraAsync(session, EvidenceKinds.SigningOutcome, SigningOutcomePayload(previewId, step, outcome), CancellationToken.None);
            await FailAsync(preview, step, CancellationToken.None);
            await RecordAsync(session, "signing_refused", new JsonObject
            {
                ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["reason"] = "consent_not_enforced", ["capReason"] = cap.Reason,
            }, CancellationToken.None);
            return new ConfirmResult(ConfirmOutcome.Failed,
                "This needs approval on your phone, but the sign-in service didn't ask for it. Nothing was submitted; the preview must be rebuilt.", [], ErrorCode: "consent_not_enforced");
        }
        if (cap.Reserved != Biatec.Chat.Tools.Caps.CapKind.None)
        {
            // Only a signature without a challenge counts; a step-up is signed under consent and never counted.
            if (outcome is WalletSignOutcome.Signed counted) await FinalizeCapAsync(step, counted);
            else await ReleaseCapAsync(step);
        }

        await RecordExtraAsync(session, EvidenceKinds.SigningOutcome, SigningOutcomePayload(previewId, step, outcome), CancellationToken.None);

        switch (outcome)
        {
            case WalletSignOutcome.Unavailable u:
                return await OutageAsync(session, preview, step, u.Reason, ct);

            case WalletSignOutcome.StepUp when noDeviceStatus is not null:
                // T-061: Biatec OIDC asked for the phone (e.g. cooling-off or first use, before it implements rule 4) and the
                // user has no active device: no consent request is opened that nobody can approve. The reservation was
                // released above; the preview goes back to awaiting confirmation.
                return await NoDeviceRefusalAsync(session, preview, step, Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.NeedsDeviceReason, ct, "oidc_step_up");

            case WalletSignOutcome.StepUp s:
                return await ConsentPendingAsync(session, preview, step, s, origin, capConsent == true ? CapMessage(cap.Reason) : null);

            case WalletSignOutcome.Rejected { Error: "invalid_token" }:
                // An expired or invalid sign-in says nothing about the group: keep the preview confirmable after re-auth.
                await RevertAsync(preview, ct);
                await RecordAsync(session, "signing_refused", new JsonObject
                {
                    ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["error"] = "invalid_token",
                }, ct);
                return new ConfirmResult(ConfirmOutcome.SignInRequired, "Your sign-in is no longer valid. Please sign in again.", [], ErrorCode: "sign_in_required");

            case WalletSignOutcome.Rejected r when UserRefusal(r) is { } known:
            {
                // A refusal Biatec OIDC names: the user gets a code the widget has text for. Refusals the user can lift (no phone, paused,
                // too many requests) keep the preview confirmable; the others end it so it is rebuilt.
                if (known.KeepConfirmable) await RevertAsync(preview, ct); else await FailAsync(preview, step, ct);
                await RecordAsync(session, "signing_refused", new JsonObject
                {
                    ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["status"] = r.Status, ["error"] = r.Error,
                    ["reason"] = r.Reason, ["capEur"] = r.CapEur, ["userCode"] = known.Code,
                }, ct);
                return new ConfirmResult(ConfirmOutcome.Failed, known.Message, [], ErrorCode: known.Code);
            }

            case WalletSignOutcome.Rejected r:
                await FailAsync(preview, step, ct);
                await RecordAsync(session, "signing_refused", new JsonObject
                {
                    ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["status"] = r.Status, ["error"] = r.Error,
                }, ct);
                return new ConfirmResult(ConfirmOutcome.Failed, RejectionMessage(r), [], ErrorCode: r.Error);

            case WalletSignOutcome.Signed signed:
                return await SubmitAsync(tenant, session, preview, step, group, signed, mcpScopes, ct);

            default:
                throw new InvalidOperationException("Unknown signing outcome.");
        }
    }

    /// <summary>
    /// T-025, T-260: what the caps need from a signing request. No caps without a signed-in user. A value the preview was not created with is worked out
    /// here, from the step's own group and at the current price, so each step of an action counts what it moves; it stays null when it is not known.
    /// </summary>
    private async Task<Biatec.Chat.Tools.Caps.CapRequest?> CapRequestForAsync(Tenant tenant, ChatSession session, ActionPreview preview, ActionStep step,
        IReadOnlyList<Algorand.Algod.Model.Transactions.Transaction> group, CancellationToken ct)
    {
        if (string.IsNullOrEmpty(session.OidcSub)) return null;
        var request = new Biatec.Chat.Tools.Caps.CapRequest(tenant, session.OidcSub, step.Id, preview.Capability,
            Biatec.Chat.Tools.Caps.SpendCaps.KindOf(preview.Capability) == Biatec.Chat.Tools.Caps.CapKind.SafeExecution ? 0m : preview.PredictedValueEur,
            TestNetwork: group.All(t => Biatec.Chat.Tools.Algod.AlgorandGenesis.Matches(t, "testnet")));
        if (request.ValueEur is not null || request.TestNetwork || valuer is null) return request;
        try
        {
            var value = await valuer.ValueAsync(preview, group, ct);
            request = request with { PriceAsOf = value.PriceAsOf };
            return value.Complete ? request with { ValueEur = value.Eur } : request with { AtLeastEur = value.Eur };
        }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
        {
            log.LogError("Could not value an action: {ErrorType}", ex.GetType().Name);
            return request;
        }
    }

    private static string? Invariant(decimal? v) => v?.ToString(System.Globalization.CultureInfo.InvariantCulture);

    /// <summary>The scopes the submission's MCP call is made under.</summary>
    private async Task<IReadOnlyCollection<string>> SessionScopesAsync(string sessionId, CancellationToken ct) => (await vault.GetAsync(sessionId, ct))?.Scopes ?? [];

    /// <summary>A cap bookkeeping failure after Biatec OIDC answered never turns the outcome into an error; it is logged by type.</summary>
    private async Task FinalizeCapAsync(ActionStep step, WalletSignOutcome.Signed signed)
    {
        try { await caps!.FinalizeAsync(step.Id, signed.ValuedEur, CancellationToken.None); }
        catch (Exception ex) { log.LogError("Could not finalize a soft cap reservation: {ErrorType}", ex.GetType().Name); }
    }

    private async Task ReleaseCapAsync(ActionStep step)
    {
        if (caps is null) return;
        try { await caps.ReleaseAsync(step.Id, CancellationToken.None); }
        catch (Exception ex) { log.LogError("Could not release a soft cap reservation: {ErrorType}", ex.GetType().Name); }
    }

    /// <summary>Signed but provably nothing moved: the step's cap rows (final ones too) are removed.</summary>
    private async Task RevokeCapAsync(ActionStep step)
    {
        if (caps is null) return;
        try { await caps.RevokeAsync(step.Id, CancellationToken.None); }
        catch (Exception ex) { log.LogError("Could not revoke a soft cap row: {ErrorType}", ex.GetType().Name); }
    }

    /// <summary>T-061: refused for a user without an active device. Nothing was reserved or signed; the preview stays confirmable.</summary>
    private async Task<ConfirmResult> NoDeviceRefusalAsync(ChatSession session, ActionPreview preview, ActionStep step, string reason, CancellationToken ct, string? capReason = null)
    {
        await RevertAsync(preview, ct);
        await RecordAsync(session, "signing_refused", new JsonObject
        {
            ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["reason"] = reason, ["capReason"] = capReason, ["noActiveDevice"] = true,
        }, ct);
        return new ConfirmResult(ConfirmOutcome.Failed, Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.Message(reason), [], ErrorCode: reason);
    }

    /// <summary>The refusal while a cap is a hard stop. An action above the limit by itself never fits, however long the user waits.</summary>
    private static string CapRefusal(Biatec.Chat.Tools.Caps.CapDecision cap) => cap switch
    {
        { AloneOverCap: true, Reason: "soft_cap" } => "This action alone is above this site's hourly spending limit for actions without phone approval, so waiting doesn't help. Use a smaller amount.",
        { AloneOverCap: true, Reason: Biatec.Chat.Tools.Caps.SpendCaps.UnknownValueReason } => "The value of this action could not be determined, so it counts as a large one, above this site's hourly spending limit for actions without phone approval. It can be signed only when its value is known.",
        { AloneOverCap: true, Reason: "safe_approval_cap" } => "This approval alone is above this site's hourly limit for safe approvals without phone approval, so waiting doesn't help.",
        { AloneOverCap: true, Reason: "safe_execution_cap" } => "This site doesn't allow safe executions without phone approval.",
        _ => CapMessage(cap.Reason) + " This can't be signed until the hour's window frees up.",
    };

    /// <summary>What the user is told when a cap forces phone approval or, against real Biatec OIDC, refuses.</summary>
    private static string CapMessage(string? reason) => reason switch
    {
        "safe_approval_cap" => "You've reached this site's hourly limit for safe approvals without phone approval.",
        "safe_execution_cap" => "You've reached this site's hourly limit for safe executions without phone approval.",
        Biatec.Chat.Tools.Caps.SpendCaps.UnknownValueReason => "The value of this action could not be determined, so it counts as a large one, and that no longer fits this site's hourly spending limit for actions without phone approval.",
        _ => "You've reached this site's hourly spending limit for actions without phone approval.",
    };

    private (IReadOnlyList<Algorand.Algod.Model.Transactions.Transaction> Group, string Address) PrepareGroup(ActionStep step)
    {
        if (string.IsNullOrEmpty(step.UnsignedGroup) || string.IsNullOrEmpty(step.SenderAddress) || string.IsNullOrEmpty(step.Network))
            throw new SigningVerificationException("The step has no stored group, sender or network.");
        if (!step.Network.StartsWith("algorand", StringComparison.OrdinalIgnoreCase))
            throw new SigningVerificationException("Only Algorand groups can be confirmed here.");
        var group = SignedGroupVerifier.VerifyUnsigned(step.UnsignedGroupList(), step.SubjectHash);
        // One sender per signing call.
        if (group.Any(t => !string.Equals(t.Sender.EncodeAsString(), step.SenderAddress, StringComparison.Ordinal)))
            throw new SigningVerificationException("The group has more than one sender.");
        return (group, step.SenderAddress);
    }

    private async Task<ConfirmResult> SubmitAsync(Tenant tenant, ChatSession session, ActionPreview preview, ActionStep step,
        IReadOnlyList<Algorand.Algod.Model.Transactions.Transaction> group, WalletSignOutcome.Signed signed, IReadOnlyCollection<string> mcpScopes, CancellationToken ct)
    {
        // Binding check: what Biatec OIDC returned must be the previewed group, byte for byte.
        IReadOnlyList<byte[]> raw;
        try { raw = SignedGroupVerifier.VerifySigned(signed.SignedTransactions, group, step.SubjectHash); }
        catch (SigningVerificationException ex)
        {
            await RevokeCapAsync(step);
            await FailAsync(preview, step, ct);
            await RecordAsync(session, "signing_refused", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["reason"] = "signed_group_mismatch" }, ct);
            return new ConfirmResult(ConfirmOutcome.Failed, ex.Message + " Nothing was submitted.", [], ErrorCode: "signed_group_mismatch");
        }

        var txIds = Biatec.Chat.Tools.Algod.AlgorandGroup.Ensure(group).TxIds.ToArray();
        // Record "submitted, unconfirmed" BEFORE handing the group to MCP and ignore the request's cancellation: once
        // the signed bytes leave, the group may be broadcast even if this request is aborted, and Reconcile can only
        // resolve a Submitted step that has TxIds. Conditional: a step that was given up as expired meanwhile (EndLapsedAsync) is not submitted.
        if (!await TryMoveStepAsync(preview, step, step.Status, StepStatus.Submitted, ActionPreviewStatus.InProgress, txIds: txIds))
        {
            var instead = await MovedOnAsync(preview, step);
            if (instead.Outcome != ConfirmOutcome.Failed) return instead;
            await RevokeCapAsync(step);
            await RecordAsync(session, "submission_failed", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = instead.ErrorCode }, CancellationToken.None);
            return instead;
        }
        await db.SaveChangesAsync(CancellationToken.None); // whatever else this context still holds
        await Biatec.Chat.Api.Sessions.SessionLiveness.TouchByIdAsync(db, session.Id, clock.GetUtcNow(), CancellationToken.None); // signed: restart the idle window (T-080)

        var sessionId = session.Id.ToString("N");
        var handler = settlementHandlers?.FirstOrDefault(h => string.Equals(h.Capability, preview.Capability, StringComparison.Ordinal));
        if (handler is not null)
            return await SettleViaHandlerAsync(handler, session, preview, step, raw, txIds, signed, ct);
        var ctx = new McpCallContext(tenant.Id, sessionId, mcpScopes);
        McpToolResult? result = null;
        string? unknownError = null;
        try { result = await mcp.SubmitTransactionToBlockchainAsync(ctx, step.Network!, SignedGroupVerifier.ToSubmissionBlob(raw), ct); }
        catch (Exception ex)
        {
            // A timeout, network error or abort after the request left may still have been broadcast: the outcome is
            // unknown. The step stays Submitted so Reconcile resolves it. A timeout is a cancellation too: only the caller's own ends the request.
            unknownError = ex is OperationCanceledException && ct.IsCancellationRequested ? "cancelled" : ex.GetType().Name;
        }
        if (unknownError is null && (result is null || result.IsError))
        {
            // An explicit MCP error result: the group was not accepted.
            if (!await TryMoveStepAsync(preview, step, StepStatus.Submitted, StepStatus.Failed, ActionPreviewStatus.Failed, txIds: [])) return await SettledElsewhereAsync(preview, step, txIds);
            await RevokeCapAsync(step);
            await RecordAsync(session, "submission_failed", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash }, CancellationToken.None);
            return new ConfirmResult(ConfirmOutcome.Failed, "The signed transactions could not be submitted. Nothing moved; the preview must be rebuilt.", [], ErrorCode: "submit_failed");
        }

        if (unknownError is not null)
            await RecordAsync(session, "submission_unknown", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["error"] = unknownError }, CancellationToken.None);
        await RecordAsync(session, "action_submitted", new JsonObject
        {
            ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["seq"] = step.Seq,
            ["groupHash"] = step.SubjectHash, ["txIds"] = new JsonArray(txIds.Select(t => (JsonNode?)JsonValue.Create(t)).ToArray()),
            ["valuedEur"] = signed.ValuedEur,
        }, CancellationToken.None);

        if (unknownError == "cancelled") throw new OperationCanceledException(ct);

        return await TrackAsync(session, preview, step, txIds, unknownError is not null, ct);
    }

    /// <summary>
    /// Capabilities that settle the signed group themselves (x402) instead of the MCP broadcast. The step is recorded as
    /// submitted first, exactly as for the MCP path, so an abort or an unknown outcome can be reconciled on chain.
    /// </summary>
    private async Task<ConfirmResult> SettleViaHandlerAsync(ISettlementHandler handler, ChatSession session, ActionPreview preview, ActionStep step,
        IReadOnlyList<byte[]> raw, string[] txIds, WalletSignOutcome.Signed signed, CancellationToken ct)
    {
        await RecordAsync(session, "action_submitted", new JsonObject
        {
            ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["seq"] = step.Seq, ["groupHash"] = step.SubjectHash,
            ["txIds"] = new JsonArray(txIds.Select(t => (JsonNode?)JsonValue.Create(t)).ToArray()), ["valuedEur"] = signed.ValuedEur,
            ["settledBy"] = handler.Capability,
        }, CancellationToken.None);

        SettlementResult result;
        try { result = await handler.SettleAsync(preview, step, raw.Select(Convert.ToBase64String).ToArray(), ct); }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested) // a timeout is not the caller leaving
        {
            result = new SettlementResult(SettlementKind.Unknown, "The payment could not be confirmed either way; it may still settle. Check again shortly.", ErrorCode: ex.GetType().Name);
        }

        switch (result.Kind)
        {
            case SettlementKind.NotBroadcast:
                if (!await TryMoveStepAsync(preview, step, StepStatus.Submitted, StepStatus.Failed, ActionPreviewStatus.Failed, txIds: [])) return await SettledElsewhereAsync(preview, step, txIds);
                await RevokeCapAsync(step);
                await RecordAsync(session, "submission_failed", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = result.ErrorCode ?? "settlement_refused" }, CancellationToken.None);
                return new ConfirmResult(ConfirmOutcome.Failed, result.Message, [], ErrorCode: result.ErrorCode ?? "submit_failed");
            case SettlementKind.Settled:
                await previews.MarkStepLandedAsync(session.ConversationId, preview.Id, step.Seq, txIds, IsFinalStep(preview, step), CancellationToken.None);
                await RecordAsync(session, "action_receipt", new JsonObject
                {
                    ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["seq"] = step.Seq, ["groupHash"] = step.SubjectHash,
                    ["txIds"] = new JsonArray(txIds.Select(t => (JsonNode?)JsonValue.Create(t)).ToArray()),
                    ["settledBy"] = handler.Capability, ["delivered"] = result.Content is not null,
                }, CancellationToken.None);
                return new ConfirmResult(ConfirmOutcome.Landed, result.Message, txIds, ErrorCode: result.ErrorCode, ResourceContent: result.Content);
            default:
                await RecordAsync(session, "submission_unknown", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["error"] = result.ErrorCode }, CancellationToken.None);
                return await TrackAsync(session, preview, step, txIds, true, ct);
        }
    }

    /// <summary>
    /// Lazy reconciliation: a step left Submitted (the wait timed out, or the submit outcome was unknown) is checked
    /// on chain again; it moves to Landed with an <c>action_receipt</c>, or to Failed if the network rejected it.
    /// </summary>
    /// <param name="groupHash">
    /// The step asked about, for a caller that lost the answer to its confirm or consent (BCHAT-059, BCHAT-060): whatever became of that step is
    /// reported, also when it was never confirmed, still waits for the phone or has ended. Without it only a submitted or completed preview has an answer.
    /// </param>
    public async Task<ConfirmResult> ReconcileAsync(ChatSession session, Guid previewId, CancellationToken ct, string? groupHash = null)
    {
        var snap = await previews.GetAsync(session.ConversationId, previewId, session.AbsoluteExpiresAt, ct);
        if (groupHash is not null) // a blank hash names no step: it is refused, never answered for another step
        {
            var wanted = groupHash.Trim().ToLowerInvariant();
            var asked = snap.Steps.FirstOrDefault(s => string.Equals(s.SubjectHash, wanted, StringComparison.Ordinal))
                ?? throw new PreviewException(PreviewError.HashMismatch, "The hash is not the hash of a step of this preview.");
            return asked.Status == StepStatus.Submitted && asked.TxIds.Length > 0
                ? await TrackAsync(session, snap.Preview, asked, asked.TxIds, false, ct)
                : await StateOfStepAsync(session, snap.Preview, asked, ct);
        }
        var step = snap.Steps.FirstOrDefault(s => s.Status == StepStatus.Submitted && s.TxIds.Length > 0);
        if (step is null)
            return snap.Preview.Status == ActionPreviewStatus.Completed
                ? new ConfirmResult(ConfirmOutcome.Landed, "The transaction is confirmed on chain.", snap.Steps.SelectMany(s => s.TxIds).ToArray())
                : throw new PreviewException(PreviewError.InvalidState, "The preview has no submitted step to reconcile.");
        return await TrackAsync(session, snap.Preview, step, step.TxIds, false, ct);
    }

    /// <summary>
    /// How long after a step's own expiry an unfinished confirm of it is given up. A confirm starts at least 600 seconds before the expiry and an
    /// approval is used only before it, so by then the request that worked on the step is long gone (each of its outgoing calls is cut after 30 seconds).
    /// </summary>
    public static readonly TimeSpan LapsedAfter = TimeSpan.FromMinutes(5);

    private static ConfirmResult LapsedResult() =>
        new(ConfirmOutcome.Failed, "The preview expired. Nothing was submitted; it must be rebuilt.", [], ErrorCode: "preview_expired");

    /// <summary>
    /// A confirm that was never finished (the process stopped between the confirm and the submission): "submitted" is stored before anything is
    /// broadcast, so a signing step that is past its expiry without it cannot land. It is ended here, conditionally, and a submission is conditional on
    /// the same row, as is every other change this service makes to a step's status: a request that is running after all can then neither submit it nor bring it back. Not for a limits step, whose change may have been applied.
    /// </summary>
    private async Task<bool> EndLapsedAsync(ChatSession session, ActionPreview preview, ActionStep step)
    {
        if (step.Kind != ActionStepKind.Sign || clock.GetUtcNow() < step.ExpiresAt + LapsedAfter) return false;
        if (!await TryMoveStepAsync(preview, step, step.Status, StepStatus.Expired, ActionPreviewStatus.Expired)) return false;
        await RevokeCapAsync(step);
        await RecordAsync(session, "confirm_aborted", new JsonObject
        {
            ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = "preview_expired",
        }, CancellationToken.None);
        return true;
    }

    /// <summary>What is stored on a step that is not waiting for the chain. It changes nothing, except that an unfinished confirm past its expiry is ended.</summary>
    private async Task<ConfirmResult> StateOfStepAsync(ChatSession session, ActionPreview preview, ActionStep step, CancellationToken ct)
    {
        var request = await db.ConsentRequests.AsNoTracking().Where(c => c.StepId == step.Id)
            .OrderByDescending(c => c.Status == Biatec.Chat.Core.Data.ConsentStatus.Pending).ThenByDescending(c => c.ExpiresAt).FirstOrDefaultAsync(ct);
        var unfinished = step.Status == StepStatus.Signed || (step.Status == StepStatus.Pending && preview.Status == ActionPreviewStatus.Confirmed)
            || (step.Status == StepStatus.AwaitingConsent && request is not { Status: Biatec.Chat.Core.Data.ConsentStatus.Pending });
        if (unfinished && await EndLapsedAsync(session, preview, step)) return LapsedResult();
        return step.Status switch
        {
            StepStatus.Pending when preview.Status == ActionPreviewStatus.Proposed =>
                new ConfirmResult(ConfirmOutcome.AwaitingConfirmation, "The action still waits for your confirmation. Nothing was submitted.", []),
            // Lost with the answer to the confirm: the phone is asking, and without this the user never sees the binding code.
            StepStatus.AwaitingConsent when request is { Status: Biatec.Chat.Core.Data.ConsentStatus.Pending } =>
                new ConfirmResult(ConfirmOutcome.ConsentPending, "Waiting for approval on your phone.", [], Consent: new Contracts.ConsentStatus
                {
                    PreviewId = preview.Id.ToString(), StepId = step.Id.ToString(), State = ConsentState.Pending,
                    BindingCode = request.BindingCode, ExpiresAt = request.ExpiresAt,
                }),
            StepStatus.Expired when request is null => LapsedResult(),
            _ => StoredOutcome(preview, step, request?.Status ?? Biatec.Chat.Core.Data.ConsentStatus.Cancelled),
        } ?? new ConfirmResult(ConfirmOutcome.InProgress, "The action is still being worked on, so its outcome is not known yet. Check again shortly.", []);
    }

    /// <summary>
    /// Consent orchestrator hook (T-049): the user approved on the phone, so the same previewed group goes back to
    /// Biatec OIDC with the elevated token (held in memory only, never vaulted or sent to the browser), then follows
    /// the normal submit path. Biatec OIDC checks the receipt and the group again.
    /// </summary>
    public async Task<ConfirmResult> ResumeAfterConsentAsync(Tenant tenant, ChatSession session, Guid previewId, string elevatedBearer, CancellationToken ct)
    {
        var snap = await previews.GetAsync(session.ConversationId, previewId, session.AbsoluteExpiresAt, ct);
        var preview = snap.Preview;
        var step = snap.Steps.FirstOrDefault(s => s.Status == StepStatus.AwaitingConsent)
            ?? throw new PreviewException(PreviewError.InvalidState, "The preview has no step awaiting consent.");
        if (preview.Status != ActionPreviewStatus.Confirmed)
            throw new PreviewException(PreviewError.InvalidState, "The preview is no longer awaiting consent.");
        // The gates ConfirmAsync enforces before signing are enforced again here (BCHAT-011): an approved consent never outranks them.
        // Every refusal ends the step with a conditional update, like a cancel, so a step that moved on meanwhile is never overwritten.
        if (await EvidenceKeyMismatchedAsync(ct))
            return await RefuseAsync(StepStatus.Failed, ActionPreviewStatus.Failed, "submission_failed",
                new ConfirmResult(ConfirmOutcome.Failed, EvidenceUnavailableMessage, [], ErrorCode: EvidenceUnavailableCode));
        foreach (var gate in freshnessGates ?? []) // Bitcoin expiry, spent input, fee rate move
            if (await gate.CheckAsync(preview, step, ct) is { } stale)
                return await RefuseAsync(StepStatus.Failed, ActionPreviewStatus.Failed, "submission_failed", new ConfirmResult(ConfirmOutcome.Failed, stale, [], ErrorCode: "preview_stale"));
        // The consent window starts after the confirm gate, so an approval can arrive after the preview has expired.
        // The simulation and policy check are stale then: nothing is signed and the preview is rebuilt.
        if (clock.GetUtcNow() >= step.ExpiresAt || clock.GetUtcNow() >= preview.ExpiresAt)
            return await EndConsentAsync(session, previewId, denied: false, "preview_expired", ct, "preview_expired");
        IReadOnlyList<Algorand.Algod.Model.Transactions.Transaction> group;
        string address;
        try { (group, address) = PrepareGroup(step); }
        catch (SigningVerificationException ex)
        {
            return await RefuseAsync(StepStatus.Failed, ActionPreviewStatus.Failed, "signing_refused",
                new ConfirmResult(ConfirmOutcome.Failed, ex.Message + " Nothing was signed; the preview must be rebuilt.", [], ErrorCode: "group_mismatch"));
        }

        // Last, right before the claim: the session and the tenant as they are now. The caller's copies date from when its stream was opened,
        // and a pause, analyze only, a logout or x402 being turned off happen in other requests during the phone wait (BCHAT-057).
        var liveSession = await db.ChatSessions.AsNoTracking().Where(Biatec.Chat.Api.Sessions.SessionLiveness.IsLive(db, clock.GetUtcNow()))
            .FirstOrDefaultAsync(s => s.Id == session.Id && s.TenantId == tenant.Id, ct);
        var liveTenant = await db.Tenants.AsNoTracking().FirstOrDefaultAsync(t => t.Id == tenant.Id, ct);
        if (liveSession is null || liveTenant is null)
            return await RefuseAsync(StepStatus.Cancelled, ActionPreviewStatus.Cancelled, "signing_refused",
                new ConfirmResult(ConfirmOutcome.SignInRequired, "Your session has ended. Nothing was signed; sign in and ask for the action again.", [], ErrorCode: "sign_in_required"), "session_ended");
        (session, tenant) = (liveSession, liveTenant);
        if (Biatec.Chat.Api.Agent.AgentModePolicy.ConfirmRefusal(session) is { } restriction)
            return await RefuseAsync(StepStatus.Cancelled, ActionPreviewStatus.Cancelled, "signing_refused",
                new ConfirmResult(ConfirmOutcome.AgentRestricted, restriction.Message + " Nothing was signed.", [], ErrorCode: restriction.Code));
        if (UnavailableCapability(tenant, preview) is { } unavailable)
            return await RefuseAsync(StepStatus.Failed, ActionPreviewStatus.Failed, "submission_failed", new ConfirmResult(ConfirmOutcome.Failed, unavailable.Message, [], ErrorCode: unavailable.Code));

        async Task<ConfirmResult> RefuseAsync(StepStatus stepTo, ActionPreviewStatus previewTo, string evidenceKind, ConfirmResult refusal, string? reason = null)
        {
            if (!await TryMoveStepAsync(preview, step, StepStatus.AwaitingConsent, stepTo, previewTo)) throw NoLongerAwaitingConsent();
            await RecordAsync(session, evidenceKind, new JsonObject
            {
                ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = reason ?? refusal.ErrorCode,
            }, CancellationToken.None);
            return refusal;
        }

        // Claim the step before anything is signed: a concurrent cancel flips this same row, so exactly one of them wins (BCHAT-002).
        var claimed = await db.ActionSteps
            .Where(s => s.Id == step.Id && s.Status == StepStatus.AwaitingConsent)
            .ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Signed), CancellationToken.None);
        if (claimed == 0) throw NoLongerAwaitingConsent();
        // Already persisted: not left dirty, or the next save on this context (evidence) would write it over whatever another request made of the step meanwhile.
        AlreadyPersisted(db.Entry(step).Property(s => s.Status), StepStatus.Signed);

        try
        {
            var remaining = (int)Math.Max(30, (step.ExpiresAt - clock.GetUtcNow()).TotalSeconds); // Biatec OIDC refuses a consent window under 30 seconds
            // The approval completes the request the user confirmed, so it reports the origin that consent was requested under.
            var origin = await ConsentOriginAsync(tenant, step, ct);
            var mcpScopes = await SessionScopesAsync(session.Id.ToString("N"), ct); // before anything is signed, as on a confirm
            // T-025: signed under phone consent, so not counted in the soft cap; a safe approval or execution still counts. Valued before it is signed: nothing waits between signature and broadcast.
            var consented = caps is null || Biatec.Chat.Tools.Caps.SpendCaps.KindOf(preview.Capability) == Biatec.Chat.Tools.Caps.CapKind.SoftCap
                ? null : await CapRequestForAsync(tenant, session, preview, step, group, ct);
            var outcome = await signer.SignAsync(elevatedBearer, new WalletSignRequest(step.Network!, address, step.UnsignedGroupList(), Convert.FromHexString(step.SubjectHash),
                RequireConsent: false, MaxConsentSeconds: remaining, Origin: origin), ct);
            await RecordExtraAsync(session, EvidenceKinds.SigningOutcome, SigningOutcomePayload(previewId, step, outcome), CancellationToken.None);
            if (outcome is WalletSignOutcome.Signed && consented is not null)
            {
                try { await caps!.RecordConsentedAsync(consented, ((WalletSignOutcome.Signed)outcome).ValuedEur, CancellationToken.None); }
                catch (Exception ex) { log.LogError("Could not record a consented safe action: {ErrorType}", ex.GetType().Name); }
            }

            switch (outcome)
            {
                case WalletSignOutcome.Signed signed:
                    return await SubmitAsync(tenant, session, preview, step, group, signed, mcpScopes, ct);
                case WalletSignOutcome.Unavailable u:
                    // The consent token is not kept: the user confirms again, which asks for fresh consent.
                    if (!await TryMoveStepAsync(preview, step, StepStatus.Signed, StepStatus.Pending, ActionPreviewStatus.Proposed)) return await MovedOnAsync(preview, step);
                    return await OutageAsync(session, preview, step, u.Reason, ct);
                case WalletSignOutcome.Rejected { Error: WalletSigningClient.ConsentNotUsableError } when await TryNewConsentRoundAsync(session, preview, step, origin, remaining, ct) is { } again:
                    return again;
                default:
                    // A second challenge, or a refusal after approval, ends this preview; it is rebuilt.
                    // The approval is spent, so the preview ends whatever the refusal; a refusal Biatec OIDC names gets the same user code and text as before the approval.
                    var known = outcome is WalletSignOutcome.Rejected named ? UserRefusal(named) : null;
                    var error = known?.Code ?? (outcome is WalletSignOutcome.Rejected r ? r.Error : "consent_not_accepted");
                    await FailAsync(preview, step, ct);
                    await RecordAsync(session, "signing_refused", new JsonObject
                    {
                        ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["error"] = error,
                    }, ct);
                    return new ConfirmResult(ConfirmOutcome.Failed, known?.Message ?? "Biatec OIDC did not accept the approval. Nothing was signed; the preview must be rebuilt.", [], ErrorCode: error);
            }
        }
        catch (Exception ex)
        {
            // The approval is used up. If nothing was submitted yet the claimed step must not stay Signed: end it like an expired
            // consent, so the preview is rebuilt (the same outcome EndConsentAsync gave when the step was still AwaitingConsent).
            if (!await TryMoveStepAsync(preview, step, StepStatus.Signed, StepStatus.Expired, ActionPreviewStatus.Expired))
                throw; // already submitted or otherwise moved on: leave it to Reconcile
            log.LogError("Resuming after consent failed: {ErrorType}", ex.GetType().Name);
            await RecordAsync(session, "consent_expired", new JsonObject
            {
                ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = "resume_failed",
            }, CancellationToken.None);
            if (ex is OperationCanceledException && ct.IsCancellationRequested) throw;
            return new ConfirmResult(ConfirmOutcome.Failed, "The approved action could not be completed. Nothing was submitted; ask for the preview again.", [], ErrorCode: "resume_failed");
        }
    }

    /// <summary>
    /// The approved token was refused as "consent not usable" (already spent, or not valid for this group). Exactly one new consent round is asked for:
    /// when the step already has two consent requests the second approval failed the same way, and the preview ends instead of looping.
    /// Null means no new round (the caller ends the preview).
    /// </summary>
    private async Task<ConfirmResult?> TryNewConsentRoundAsync(ChatSession session, ActionPreview preview, ActionStep step, string origin, int remaining, CancellationToken ct)
    {
        var rounds = await db.ConsentRequests.CountAsync(c => c.StepId == step.Id, ct);
        if (rounds >= 2) return null;
        string? bearer;
        try { bearer = await vault.GetAccessTokenAsync(session.Id.ToString("N"), ct); }
        catch (VaultRefreshException) { return null; }
        if (bearer is null) return null;

        var outcome = await signer.SignAsync(bearer, new WalletSignRequest(step.Network!, step.SenderAddress!, step.UnsignedGroupList(), Convert.FromHexString(step.SubjectHash),
            RequireConsent: true, MaxConsentSeconds: remaining, Origin: origin), ct);
        await RecordExtraAsync(session, EvidenceKinds.SigningOutcome, SigningOutcomePayload(preview.Id, step, outcome), CancellationToken.None);
        if (outcome is not WalletSignOutcome.StepUp s) return null; // anything else (even a signature without a challenge) is not taken
        return await ConsentPendingAsync(session, preview, step, s, origin, "The first approval could not be used, so a new one is needed.");
    }

    /// <summary>
    /// Consent orchestrator hook (T-049): the consent ended without approval. A denial cancels the action; an expired
    /// or lapsed consent expires it so the widget asks the assistant to rebuild the preview. Nothing was signed.
    /// Only a step that still awaits consent is ended, and only then is the end recorded in evidence. A step that another follower signed or a
    /// cancel ended meanwhile is left as it is: <see cref="PreviewError.InvalidState"/> is thrown and the caller reports the stored outcome (BCHAT-048).
    /// </summary>
    /// <param name="claim">The consent request to end with the step, in the same transaction: when it is no longer pending, nothing is ended.</param>
    public async Task<ConfirmResult> EndConsentAsync(ChatSession session, Guid previewId, bool denied, string? reason, CancellationToken ct, string? errorCode = null, ConsentClaim? claim = null)
    {
        var snap = await previews.GetAsync(session.ConversationId, previewId, session.AbsoluteExpiresAt, ct);
        var step = snap.Steps.FirstOrDefault(s => s.Status == StepStatus.AwaitingConsent)
            ?? throw new PreviewException(PreviewError.InvalidState, "The preview has no step awaiting consent.");
        if (!await TryMoveStepAsync(snap.Preview, step, StepStatus.AwaitingConsent, denied ? StepStatus.Cancelled : StepStatus.Expired,
                denied ? ActionPreviewStatus.Cancelled : ActionPreviewStatus.Expired, claim))
            throw NoLongerAwaitingConsent();
        await RecordAsync(session, denied ? "consent_denied" : "consent_expired", new JsonObject
        {
            ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = reason,
        }, CancellationToken.None); // the step has ended: its evidence does not depend on the caller still being there
        return denied
            ? (reason == "code_failed"
                ? new ConfirmResult(ConfirmOutcome.Failed, "The binding code was entered wrongly too many times on your phone. Nothing was signed.", [], ErrorCode: "code_failed")
                : new ConfirmResult(ConfirmOutcome.Failed, "You declined the action on your phone. Nothing was signed.", [], ErrorCode: "consent_denied"))
            : new ConfirmResult(ConfirmOutcome.Failed, errorCode switch
            {
                "preview_expired" => "The preview expired before the approval arrived. Nothing was signed; the preview must be rebuilt.",
                "receipt_missing" => "The approval came back without its signed receipt. Nothing was signed; the preview must be rebuilt.",
                "receipt_invalid" => "The approval's signed receipt could not be verified. Nothing was signed; the preview must be rebuilt.",
                _ => "The approval request expired. Nothing was signed; the preview must be rebuilt.",
            }, [], ErrorCode: errorCode ?? "consent_expired");
    }

    private static PreviewException NoLongerAwaitingConsent() => new(PreviewError.InvalidState, "The action was cancelled or is no longer awaiting consent.");

    /// <summary>
    /// Moves a step and its preview on (to its end, or to submitted) only if the step is still in <paramref name="from"/> in the database, whatever this
    /// context loaded earlier. False means someone else moved it first, and then nothing is changed. The one way a step is moved while another request
    /// may be working on it.
    /// </summary>
    /// <param name="evenIfProposed">The preview may not have been confirmed yet: a step refused before that must not leave its preview on offer.</param>
    /// <param name="opens">A consent request to store with the step, in the same transaction.</param>
    /// <param name="txIds">The step's transaction ids from now on; empty when the group was refused before it was broadcast, so the ids stored in advance will never exist. Null leaves them.</param>
    private async Task<bool> TryMoveStepAsync(ActionPreview preview, ActionStep step, StepStatus from, StepStatus stepTo, ActionPreviewStatus previewTo, ConsentClaim? claim = null, string[]? txIds = null, ConsentRequest? opens = null, bool evenIfProposed = false)
    {
        await using (var tx = await db.Database.BeginTransactionAsync(CancellationToken.None))
        {
            if (claim is not null && await db.ConsentRequests.Where(c => c.Id == claim.RequestId && c.Status == Biatec.Chat.Core.Data.ConsentStatus.Pending)
                    .ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, claim.Status), CancellationToken.None) == 0) return false;
            if (await db.ActionSteps.Where(s => s.Id == step.Id && s.Status == from)
                    .ExecuteUpdateAsync(u =>
                    {
                        u.SetProperty(s => s.Status, stepTo);
                        if (txIds is not null) u.SetProperty(s => s.TxIds, txIds);
                    }, CancellationToken.None) == 0) return false; // the claim is rolled back with it
            await db.ActionPreviews.Where(p => p.Id == preview.Id && (p.Status == ActionPreviewStatus.Confirmed || p.Status == ActionPreviewStatus.InProgress
                    || (evenIfProposed && p.Status == ActionPreviewStatus.Proposed)))
                .ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, previewTo), CancellationToken.None);
            if (opens is not null)
            {
                db.ConsentRequests.Add(opens);
                try { await db.SaveChangesAsync(CancellationToken.None); }
                catch { db.Entry(opens).State = EntityState.Detached; throw; }
            }
            await tx.CommitAsync(CancellationToken.None);
        }
        // Already persisted: the tracked copies follow without becoming dirty, so a later save on this context (evidence) cannot write them again.
        AlreadyPersisted(db.Entry(step).Property(x => x.Status), stepTo);
        if (txIds is not null) AlreadyPersisted(db.Entry(step).Property(x => x.TxIds), txIds);
        AlreadyPersisted(db.Entry(preview).Property(x => x.Status), previewTo);
        return true;
    }

    /// <summary>The tracked copy follows a change made in SQL. Equal current and original values alone leave the property marked as modified, and it would be written again.</summary>
    private static void AlreadyPersisted<TEntity, T>(Microsoft.EntityFrameworkCore.ChangeTracking.PropertyEntry<TEntity, T> property, T value) where TEntity : class
    {
        property.CurrentValue = value;
        property.OriginalValue = value;
        property.IsModified = false;
    }

    /// <summary>
    /// The outcome stored on a step that went through a consent, for a caller that did not produce it itself (a second tab, a reconnected stream).
    /// Null while there is none yet: still awaiting consent, being signed, or confirmed again after an outage.
    /// </summary>
    public static ConfirmResult? StoredOutcome(ActionPreview preview, ActionStep step, Biatec.Chat.Core.Data.ConsentStatus consent) => step.Status switch
    {
        StepStatus.Confirmed => new ConfirmResult(ConfirmOutcome.Landed, "The transaction is confirmed on chain.", step.TxIds),
        StepStatus.Submitted => new ConfirmResult(ConfirmOutcome.Submitted, "The transaction was handed over for submission and is not confirmed yet; it may still land. Check again shortly.", step.TxIds),
        // Biatec OIDC was unreachable after the approval: the preview went back to awaiting confirmation (OutageAsync).
        StepStatus.Pending when preview.Status == ActionPreviewStatus.Proposed => new ConfirmResult(ConfirmOutcome.SignInUnavailable, OutageMessage, [], ErrorCode: "sign_in_unavailable"),
        StepStatus.Failed => new ConfirmResult(ConfirmOutcome.Failed, "The action failed. Nothing moved; the preview must be rebuilt.", step.TxIds, ErrorCode: "action_failed"),
        StepStatus.Cancelled => consent == Biatec.Chat.Core.Data.ConsentStatus.Denied
            ? new ConfirmResult(ConfirmOutcome.Failed, "You declined the action on your phone. Nothing was signed.", [], ErrorCode: "consent_denied")
            : new ConfirmResult(ConfirmOutcome.Failed, "The action was cancelled. Nothing was signed.", [], ErrorCode: "action_cancelled"),
        StepStatus.Expired => consent switch
        {
            Biatec.Chat.Core.Data.ConsentStatus.Approved => new ConfirmResult(ConfirmOutcome.Failed, "The approved action could not be completed. Nothing was submitted; ask for the preview again.", [], ErrorCode: "resume_failed"),
            Biatec.Chat.Core.Data.ConsentStatus.Cancelled => new ConfirmResult(ConfirmOutcome.Failed, "The approval's signed receipt could not be verified. Nothing was signed; the preview must be rebuilt.", [], ErrorCode: "receipt_invalid"),
            _ => new ConfirmResult(ConfirmOutcome.Failed, "The approval request expired. Nothing was signed; the preview must be rebuilt.", [], ErrorCode: "consent_expired"),
        },
        _ => null,
    };

    private async Task<ConfirmResult> TrackAsync(ChatSession session, ActionPreview preview, ActionStep step, IReadOnlyList<string> txIds, bool unknownSubmit, CancellationToken ct)
    {
        // A group lands atomically, so following its first transaction is enough.
        var tracked = await confirmer.WaitAsync(step.Network!, txIds[0], LastValidOf(step), ct);
        switch (tracked.State)
        {
            case TxConfirmationState.Expired:
                // Not on chain and past LastValid: it can never land, so the preview ends here and can be rebuilt.
                if (!await TryMoveStepAsync(preview, step, StepStatus.Submitted, StepStatus.Failed, ActionPreviewStatus.Failed)) return await SettledElsewhereAsync(preview, step, txIds);
                await RevokeCapAsync(step);
                await RecordAsync(session, "submission_failed", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = "expired" }, ct);
                return new ConfirmResult(ConfirmOutcome.Failed, "The transaction did not land before it expired. Nothing moved; the preview must be rebuilt.", txIds, ErrorCode: "expired");
            case TxConfirmationState.Confirmed:
                // The confirm and a reconcile often follow the same step at the same time: the receipt is recorded once.
                if (await db.ActionSteps.AsNoTracking().AnyAsync(s => s.Id == step.Id && s.Status == StepStatus.Confirmed, ct))
                    return await SettledElsewhereAsync(preview, step, txIds);
                await previews.MarkStepLandedAsync(session.ConversationId, preview.Id, step.Seq, txIds, IsFinalStep(preview, step), ct);
                await NotifyLandedAsync(session, preview, step, tracked);
                await RecordAsync(session, "action_receipt", new JsonObject
                {
                    ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["seq"] = step.Seq,
                    ["groupHash"] = step.SubjectHash, ["confirmedRound"] = tracked.Round.ToString(),
                    ["txIds"] = new JsonArray(txIds.Select(t => (JsonNode?)JsonValue.Create(t)).ToArray()),
                }, ct);
                return new ConfirmResult(ConfirmOutcome.Landed, "The transaction is confirmed on chain.", txIds);
            case TxConfirmationState.Rejected:
                if (!await TryMoveStepAsync(preview, step, StepStatus.Submitted, StepStatus.Failed, ActionPreviewStatus.Failed)) return await SettledElsewhereAsync(preview, step, txIds);
                await RevokeCapAsync(step);
                await RecordAsync(session, "submission_failed", new JsonObject { ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash, ["reason"] = "network_rejected" }, ct);
                return new ConfirmResult(ConfirmOutcome.Failed, "The network rejected the transaction.", txIds, ErrorCode: "network_rejected");
            default:
                return new ConfirmResult(ConfirmOutcome.Submitted,
                    unknownSubmit ? "The submission could not be confirmed either way; the transaction may still land. Check again shortly."
                                  : "The transaction was submitted and is waiting to be confirmed.", txIds);
        }
    }

    /// <summary>What to report when another request moved the step on while this one was working on it. This one has then submitted nothing and changed nothing.</summary>
    private async Task<ConfirmResult> MovedOnAsync(ActionPreview preview, ActionStep step)
    {
        var now = await db.ActionSteps.AsNoTracking().SingleAsync(s => s.Id == step.Id, CancellationToken.None);
        return now.Status is StepStatus.Submitted or StepStatus.Confirmed or StepStatus.Cancelled or StepStatus.Failed
            ? StoredOutcome(preview, now, Biatec.Chat.Core.Data.ConsentStatus.Approved)! : LapsedResult();
    }

    /// <summary>Another request followed the same step and settled it first (it may have seen it land): its outcome stands and is what is reported.</summary>
    private async Task<ConfirmResult> SettledElsewhereAsync(ActionPreview preview, ActionStep step, IReadOnlyList<string> txIds)
    {
        var now = await db.ActionSteps.AsNoTracking().SingleAsync(s => s.Id == step.Id, CancellationToken.None);
        return StoredOutcome(preview, now, Biatec.Chat.Core.Data.ConsentStatus.Approved)
            ?? new ConfirmResult(ConfirmOutcome.Submitted, "The transaction was submitted and is waiting to be confirmed.", txIds);
    }

    /// <summary>Observers (safe.create records the deployed app id) never turn a landed step into an error.</summary>
    private async Task NotifyLandedAsync(ChatSession session, ActionPreview preview, ActionStep step, TxConfirmation tracked)
    {
        foreach (var o in landedObservers ?? [])
        {
            try { await o.OnLandedAsync(session.TenantId, preview, step, tracked, CancellationToken.None); }
            catch (Exception ex) { log.LogError("A landed-step observer failed: {ErrorType}", ex.GetType().Name); }
        }
    }

    /// <summary>The last round the step's group is valid for: the stored value, else read from the first transaction; 0 if unknown.</summary>
    private static ulong LastValidOf(ActionStep step)
    {
        if (step.LastValid is > 0) return (ulong)step.LastValid.Value;
        try { return step.UnsignedGroupList().Select(t => Algorand.Algod.Model.Transactions.Transaction.FromBase64String(t).LastValid).FirstOrDefault(); }
        catch (Exception ex) when (ex is not OperationCanceledException) { return 0; }
    }

    /// <summary>
    /// A step is the last one unless the preview's canonical JSON announces more in an integer <c>totalSteps</c>
    /// (multi-step actions build later steps only after the earlier one landed).
    /// </summary>
    /// <summary>
    /// A preview whose canonical JSON carries <c>"requireConsent": true</c> asks Biatec OIDC for consent whatever the value
    /// (T-033: a threshold-1 safe proposal, whose propose call is the only approval). More consent only, never less.
    /// </summary>
    private static bool PreviewRequiresConsent(ActionPreview preview)
    {
        try
        {
            using var doc = JsonDocument.Parse(preview.CanonicalJson);
            return doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty("requireConsent", out var r) && r.ValueKind == JsonValueKind.True;
        }
        catch (JsonException) { return false; }
    }

    private static bool IsFinalStep(ActionPreview preview, ActionStep step)
    {
        try
        {
            using var doc = JsonDocument.Parse(preview.CanonicalJson);
            if (doc.RootElement.ValueKind == JsonValueKind.Object && doc.RootElement.TryGetProperty("totalSteps", out var t) && t.TryGetInt32(out var total))
                return step.Seq + 1 >= total;
        }
        catch (JsonException) { }
        return true;
    }

    private async Task<ConfirmResult> ConsentPendingAsync(ChatSession session, ActionPreview preview, ActionStep step, WalletSignOutcome.StepUp s, string origin, string? capNote = null)
    {
        var expires = clock.GetUtcNow().AddSeconds(s.ExpiresInSeconds);
        // The phone is already asked: storing and recording that does not depend on the caller still being there. An abort in between would be taken
        // for a failed confirm or resume, and the step would end while its request stays open on the phone.
        var opened = await TryMoveStepAsync(preview, step, step.Status, StepStatus.AwaitingConsent, ActionPreviewStatus.Confirmed, opens: new ConsentRequest
        {
            Id = Guid.NewGuid(), StepId = step.Id, SubjectHash = step.SubjectHash, AuthReqId = s.AuthReqId,
            BindingCode = s.BindingCode, ExpiresAt = expires, Status = Biatec.Chat.Core.Data.ConsentStatus.Pending, Origin = origin,
            PollIntervalSeconds = Math.Clamp(s.IntervalSeconds, 1, 30),
        });
        if (!opened) return await MovedOnAsync(preview, step); // given up meanwhile: an approval of this request is never redeemed
        await RecordAsync(session, "consent_requested", new JsonObject
        {
            ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash,
            ["expiresAt"] = expires.ToString("O"),
        }, CancellationToken.None);
        return new ConfirmResult(ConfirmOutcome.ConsentPending, capNote is null ? "Waiting for approval on your phone." : capNote + " Waiting for approval on your phone.", [],
            Consent: new Contracts.ConsentStatus
            {
                PreviewId = preview.Id.ToString(), StepId = step.Id.ToString(), State = ConsentState.Pending,
                BindingCode = s.BindingCode, ExpiresAt = expires,
            });
    }

    /// <summary>
    /// Biatec OIDC is unreachable: the session keeps its tier and vault entry, the preview goes back to awaiting
    /// confirmation so the user can retry, and the outage is recorded as an evidence event.
    /// </summary>
    private async Task<ConfirmResult> OutageAsync(ChatSession session, ActionPreview preview, ActionStep step, string reason, CancellationToken ct)
    {
        await RevertAsync(preview, ct);
        await RecordAsync(session, "oidc_outage", new JsonObject
        {
            ["previewId"] = preview.Id.ToString(), ["stepId"] = step.Id.ToString(), ["reason"] = reason,
        }, ct);
        return new ConfirmResult(ConfirmOutcome.SignInUnavailable, OutageMessage, [], ErrorCode: "sign_in_unavailable");
    }

    private async Task RevertAsync(ActionPreview preview, CancellationToken ct)
    {
        if (preview.Status != ActionPreviewStatus.Confirmed) return;
        // Only a preview that is still confirmed: one that was ended meanwhile stays ended.
        await db.ActionPreviews.Where(p => p.Id == preview.Id && p.Status == ActionPreviewStatus.Confirmed)
            .ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Proposed), ct);
        AlreadyPersisted(db.Entry(preview).Property(p => p.Status), ActionPreviewStatus.Proposed);
    }

    /// <summary>A refusal ends the step. One that another request moved on meanwhile stays as it is; the refusal is still the answer, since nothing was submitted here.</summary>
    private async Task FailAsync(ActionPreview preview, ActionStep step, CancellationToken ct)
    {
        ct.ThrowIfCancellationRequested();
        await TryMoveStepAsync(preview, step, step.Status, StepStatus.Failed, ActionPreviewStatus.Failed, evenIfProposed: true);
    }

    /// <summary>Evidence must never turn an already-signed action into an error; a failed append is logged by type only.</summary>
    private async Task RecordAsync(ChatSession session, string kind, JsonObject payload, CancellationToken ct)
    {
        try { await evidence.AppendAsync(session.ConversationId, kind, payload, ct: ct); }
        catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested)
        {
            log.LogError("Could not record evidence {Kind}: {ErrorType}", kind, ex.GetType().Name);
        }
    }

    /// <summary>Signing result as Biatec OIDC reported it, including its spending-limit decisions. Signed bytes are not recorded.</summary>
    private static JsonObject SigningOutcomePayload(Guid previewId, ActionStep step, WalletSignOutcome outcome)
    {
        var o = new JsonObject { ["previewId"] = previewId.ToString(), ["stepId"] = step.Id.ToString(), ["groupHash"] = step.SubjectHash };
        switch (outcome)
        {
            case WalletSignOutcome.Signed signed:
                o["result"] = "signed"; o["valuedEur"] = signed.ValuedEur; o["signedCount"] = signed.SignedTransactions.Count;
                break;
            case WalletSignOutcome.StepUp s:
                o["result"] = "consent_required"; o["expiresInSeconds"] = s.ExpiresInSeconds;
                break;
            case WalletSignOutcome.Rejected r:
                o["result"] = "rejected"; o["status"] = r.Status; o["error"] = r.Error;
                break;
            default:
                o["result"] = "unavailable";
                break;
        }
        return o;
    }

    /// <summary>The tenant's backend origin (from its registered redirect URI): what is reported when no page origin is known.</summary>
    public static string BackendOrigin(Tenant tenant) => BackendUrls.Origin(tenant);

    /// <summary>
    /// The origin reported to Biatec OIDC: the page origin when it canonicalizes to one of the tenant's registered
    /// origins (never free text from the page or the model), otherwise the tenant's backend origin.
    /// </summary>
    public static string ReportedOrigin(Tenant tenant, string? pageOrigin) =>
        Security.OriginPolicy.AllowedOrigin(tenant, pageOrigin) ?? BackendOrigin(tenant);

    /// <summary>
    /// The origin stored on the step's consent request when consent was asked for, re-validated against the tenant's
    /// registered origins. Rows written before the column existed have none: the backend origin is reported then.
    /// </summary>
    private async Task<string> ConsentOriginAsync(Tenant tenant, ActionStep step, CancellationToken ct)
    {
        var stored = await db.ConsentRequests.AsNoTracking()
            .Where(c => c.StepId == step.Id && c.SubjectHash == step.SubjectHash)
            .OrderByDescending(c => c.ExpiresAt).Select(c => c.Origin).FirstOrDefaultAsync(ct);
        return ReportedOrigin(tenant, stored);
    }

    /// <summary>Hooks added by T-035; separate from <see cref="RecordAsync"/>, which writes the original confirm kinds.</summary>
    private Task RecordExtraAsync(ChatSession session, string kind, JsonObject payload, CancellationToken ct) =>
        recorder is null ? Task.CompletedTask : recorder.RecordAsync(session.ConversationId, kind, payload, ct);

    /// <summary>
    /// Biatec OIDC's named refusals as the user-facing code the widget renders (<c>no_active_device</c>, <c>no_device_daily_cap</c>,
    /// <c>client_paused</c>, <c>unproven_client_blocked</c>, <c>consent_unsupported</c>, <c>too_many_pending</c>), or null for any other.
    /// </summary>
    private static (string Code, string Message, bool KeepConfirmable)? UserRefusal(WalletSignOutcome.Rejected r)
    {
        const string nothing = " Nothing was signed.";
        var noDevice = Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.NeedsDeviceReason;
        return r.Error switch
        {
            "consent_unavailable" when r.Reason == "no_active_device" =>
                (noDevice, Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.Message(noDevice), true),
            "daily_cap_exceeded" when r.Reason is null or "no_active_device" => (Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.DailyCapReason,
                (r.CapEur is { Length: > 0 } cap ? $"You have reached the daily limit of {cap} EUR for accounts without an active authenticator." : "You have reached the daily limit for accounts without an active authenticator.")
                + nothing + " " + Biatec.Chat.Tools.Caps.NoDevice.NoDevicePolicy.EnrollHint, true),
            "client_paused" => ("client_paused", "You paused this site in your Biatec authenticator, so it cannot sign for you." + nothing, true),
            "unproven_client_blocked" => ("unproven_client_blocked", "This site could not prove its domain, and your settings block unproven applications." + nothing, false),
            "consent_unsupported_operation" or "consent_unsupported_network" =>
                ("consent_unsupported", "This action cannot be approved on your phone, so it cannot be signed." + nothing, false),
            "too_many_pending_requests" or "rate_limited" =>
                ("too_many_pending", "Too many approvals are waiting or requests are coming too fast. Please try again later." + nothing, true),
            _ => null,
        };
    }

    private static string RejectionMessage(WalletSignOutcome.Rejected r) => r.Error switch
    {
        "daily_cap_exceeded" => "This would exceed your spending limit.",
        "access_denied" => "The approval was denied.",
        "invalid_token" => "Your sign-in is no longer valid. Please sign in again.",
        _ => "Signing was refused. Nothing moved; the preview must be rebuilt.",
    };
}

internal static class ActionStepExtensions
{
    /// <summary>The step's unsigned group (JSON array of base64 msgpack).</summary>
    public static IReadOnlyList<string> UnsignedGroupList(this ActionStep step) =>
        Parse(step.UnsignedGroup);

    private static IReadOnlyList<string> Parse(string? json)
    {
        try { return JsonSerializer.Deserialize<List<string>>(json ?? "[]") ?? []; }
        catch (JsonException) { throw new SigningVerificationException("The stored group is not readable."); }
    }
}
