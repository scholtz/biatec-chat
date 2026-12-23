using System.Globalization;
using Biatec.Chat.Core.Data;
using Microsoft.EntityFrameworkCore;

namespace Biatec.Chat.Tools.Caps;

/// <summary>Which counter a signing request was reserved against.</summary>
public enum CapKind { None, SoftCap, SafeApproval, SafeExecution }

/// <summary>What the caps decided for one signing request. Callers must handle every value; anything but Allowed reserved nothing.</summary>
public enum CapOutcome
{
    /// <summary>Within every cap; the value was reserved (unless there was nothing to reserve).</summary>
    Allowed,
    /// <summary>Over a cap: the sign request carries <c>requireConsent</c> (or, against real Biatec OIDC, it is refused).</summary>
    RequireConsent,
    /// <summary>T-061: refused outright (the reduced cap for a user without an active device).</summary>
    Refused,
}

/// <summary>
/// The decision for one signing request. On <see cref="CapOutcome.RequireConsent"/> nothing was reserved, because a
/// phone-approved action is never counted against the soft cap. <see cref="Reason"/> names the cap that decided it
/// (soft_cap, soft_cap_unknown_value, safe_approval_cap, safe_execution_cap, no_device_daily_cap).
/// </summary>
public sealed record CapDecision(CapOutcome Outcome, CapKind Reserved, string? Reason)
{
    /// <summary>The action is over the cap by itself: it does not fit into an empty window either, so waiting does not help.</summary>
    public bool AloneOverCap { get; init; }

    public static CapDecision None { get; } = new(CapOutcome.Allowed, CapKind.None, null);
}

/// <summary>One signing request as the caps see it. Only the OIDC <c>sub</c> identifies the user.</summary>
/// <param name="StepId">The action step being signed; it is also the id of the reservation row.</param>
/// <param name="ValueEur">The backend's predicted value of the user's own funds (for safe.approve: the payload's value); null when it is unknown.</param>
/// <param name="NoDeviceDailyCapEur">T-061: set for a user without an active device; the day's own-funds total must stay within it.</param>
/// <param name="AtLeastEur">For an unknown value: the part of it that is known (one side of a deposit), so the unknown part never makes it count less.</param>
/// <param name="TestNetwork">The group is for a test network, whose assets have no market price: it counts as zero, never as an unknown value (T-260).</param>
public sealed record CapRequest(Tenant Tenant, string OidcSub, Guid StepId, string Capability, decimal? ValueEur, decimal? NoDeviceDailyCapEur = null, decimal AtLeastEur = 0m, bool TestNetwork = false)
{
    /// <summary>The time of the oldest market price in the value, for the evidence; null when none was used.</summary>
    public DateTimeOffset? PriceAsOf { get; init; }

    /// <summary>
    /// What the request counts as. An unknown value never counts as zero (BCHAT-058): it counts as the default consent threshold, the most an
    /// action may be worth without a phone approval by default. That is a stand-in, not a bound: until Biatec OIDC enforces consent, and for a user who
    /// raised their threshold, the action may be worth more. One such action still fits into an empty window, so a missing price does not stop the user.
    /// </summary>
    public (decimal Eur, string Source) Counted =>
        SpendCaps.KindOf(Capability) == CapKind.SafeExecution ? (0m, "predicted")
        : ValueEur is { } v ? (Math.Max(0m, v), "predicted")
        : TestNetwork ? (0m, "test_network")
        : (Math.Max(UnknownValueEur(Tenant), AtLeastEur), "unknown");

    public static decimal UnknownValueEur(Tenant tenant) =>
        tenant.ConsentThresholdCeilingEur > 0 ? tenant.ConsentThresholdCeilingEur : CapDefaults.ConsentThresholdCeilingEur;
}

public sealed class CapsOptions
{
    public const string Section = "Caps";

    /// <summary>
    /// Whether Biatec OIDC honours <c>requireConsent</c> on the signing request (docs/required-changes-biatec-oidc.md
    /// row 3, fallback "None": only the mock does today). False (the default): an action a cap would send to the phone
    /// is refused instead, so the cap is a hard stop for the rest of the window against real Biatec OIDC.
    /// </summary>
    public bool OidcHonoursRequireConsent { get; set; }
}

/// <summary>
/// Tenant soft cap and safe approval caps. Enforced by the backend in addition to, never instead of, Biatec OIDC's limits.
/// Reservation is an atomic compare-and-add in PostgreSQL (a transaction-scoped advisory lock on sub + tenant), so
/// concurrent reservations on any pod cannot exceed the cap.
/// </summary>
public interface ISpendCaps
{
    /// <inheritdoc cref="CapsOptions.OidcHonoursRequireConsent"/>
    bool OidcHonoursRequireConsent { get; }

    /// <summary>Before every signing request: reserve the action's value, or decide that it needs phone consent.</summary>
    Task<CapDecision> ReserveAsync(CapRequest request, CancellationToken ct = default);

    /// <summary>Biatec OIDC signed without a challenge: the reservation becomes final, valued at <paramref name="valuedEur"/> when given.</summary>
    Task FinalizeAsync(Guid stepId, string? valuedEur, CancellationToken ct = default);

    /// <summary>No signature came back (step-up challenge, refusal, outage, failure): the reservation is released.</summary>
    Task ReleaseAsync(Guid stepId, CancellationToken ct = default);

    /// <summary>Signed, but provably nothing moved (not broadcast, rejected, expired): every row of the step is removed, final ones too.</summary>
    Task RevokeAsync(Guid stepId, CancellationToken ct = default);

    /// <summary>
    /// A request signed after phone consent. Never counted against the soft cap; a safe approval or execution is still
    /// recorded, since each cap counts every action of its kind.
    /// </summary>
    Task RecordConsentedAsync(CapRequest request, string? valuedEur, CancellationToken ct = default);

    /// <summary>Releases reservations whose step has expired or is gone, and prunes rows older than the longest window plus one hour.</summary>
    Task<int> PruneAsync(CancellationToken ct = default);
}

/// <remarks>
/// A safe action in flight is a <c>Reserved</c> <see cref="SoftCapSpend"/> row whose <c>ValueSource</c> marks its kind
/// (<see cref="SafeApproveReserved"/>, <see cref="SafeExecuteReserved"/>). It counts toward its safe cap only, never the
/// soft cap, and shares the soft cap's lifecycle (released on the known paths and by the pruner once its step expired);
/// when Biatec OIDC signs, it becomes a <see cref="SafeApprovalCount"/> row.
/// </remarks>
/// <param name="noDevice">T-061: when the no-device cap is enabled, final rows are kept for its daily window.</param>
public sealed class SpendCaps(ChatDbContext db, TimeProvider clock, CapsOptions? options = null, NoDevice.NoDeviceCapOptions? noDevice = null) : ISpendCaps
{
    public const string SafeApprove = "safe.approve";
    public const string SafeExecute = "safe.execute";
    /// <summary>Over the soft cap only because the action's value is unknown and counts as the default consent threshold.</summary>
    public const string UnknownValueReason = "soft_cap_unknown_value";
    public const string SafeApproveReserved = "reserved:safe.approve";
    public const string SafeExecuteReserved = "reserved:safe.execute";

    public bool OidcHonoursRequireConsent => options?.OidcHonoursRequireConsent ?? false;

    /// <summary>Capabilities that move the safe's funds, not the user's: never counted in the user soft cap.</summary>
    public static CapKind KindOf(string capability) => capability switch
    {
        SafeApprove => CapKind.SafeApproval,
        SafeExecute => CapKind.SafeExecution,
        _ => CapKind.SoftCap,
    };

    public async Task<CapDecision> ReserveAsync(CapRequest request, CancellationToken ct = default)
    {
        var kind = KindOf(request.Capability);
        var (value, source) = request.Counted;
        var now = clock.GetUtcNow();
        var cutoff = now - CapDefaults.Window;
        var (sub, tenantId) = (request.OidcSub, request.Tenant.Id);

        await using var tx = await db.Database.BeginTransactionAsync(ct);
        await db.Database.ExecuteSqlInterpolatedAsync($"SELECT pg_advisory_xact_lock(hashtextextended({"biatec-chat-caps:" + tenantId + ":" + sub}, 0))", ct);

        // A retried confirm of the same step replaces its earlier, unfinished reservation instead of adding to it.
        await db.SoftCapSpends.Where(x => x.Id == request.StepId && x.Status == SoftCapStatus.Reserved).ExecuteDeleteAsync(ct);

        var mine = db.SoftCapSpends.AsNoTracking().Where(x => x.OidcSub == sub && x.TenantId == tenantId);
        // The user's soft cap applies to every signing request, safe ones included (they add zero to it).
        var spent = await mine
            .Where(x => x.ValueSource != SafeApproveReserved && x.ValueSource != SafeExecuteReserved
                        && (x.Status == SoftCapStatus.Reserved || (x.SpentAt != null && x.SpentAt > cutoff)))
            .SumAsync(x => (decimal?)x.AmountEur, ct) ?? 0m;
        var softValue = kind == CapKind.SoftCap ? value : 0m;
        // T-061: reduced daily cap for a user without an active device, checked under the same lock.
        // A zero-value action (safe.execute, every safe action here) adds nothing and is never refused by it.
        if (request.NoDeviceDailyCapEur is { } dailyCap && softValue > 0m
            && (await NoDevice.NoDevicePolicy.CountedToday(mine, now).SumAsync(x => (decimal?)x.AmountEur, ct) ?? 0m) + softValue > dailyCap)
        {
            await tx.CommitAsync(ct);
            return new CapDecision(CapOutcome.Refused, CapKind.None, NoDevice.NoDevicePolicy.DailyCapReason);
        }
        var softCap = SoftCapPolicy.EffectiveCapEur(request.Tenant);
        if (spent + softValue > softCap)
        {
            await tx.CommitAsync(ct);
            // The unknown part is the reason only when the known part would have fitted into an empty window.
            return new CapDecision(CapOutcome.RequireConsent, CapKind.None,
                kind == CapKind.SoftCap && source == "unknown" && request.AtLeastEur <= softCap ? UnknownValueReason : "soft_cap") { AloneOverCap = softValue > softCap };
        }

        if (kind != CapKind.SoftCap)
        {
            var caps = SafeCaps.Parse(request.Tenant.SafeApprovalCaps);
            var (safeKind, marker) = kind == CapKind.SafeApproval
                ? (SafeApprovalKind.Approve, SafeApproveReserved) : (SafeApprovalKind.Execute, SafeExecuteReserved);
            var counted = db.SafeApprovalCounts.AsNoTracking()
                .Where(x => x.OidcSub == sub && x.TenantId == tenantId && x.Kind == safeKind && x.ApprovedAt > cutoff);
            var inFlight = mine.Where(x => x.Status == SoftCapStatus.Reserved && x.ValueSource == marker);
            var count = await counted.CountAsync(ct) + await inFlight.CountAsync(ct);
            var over = kind == CapKind.SafeApproval
                ? count + 1 > caps.ApprovalsPerHour
                  || (await counted.SumAsync(x => (decimal?)x.ValueEur, ct) ?? 0m) + (await inFlight.SumAsync(x => (decimal?)x.AmountEur, ct) ?? 0m) + value > caps.ApprovalEurPerHour
                : count + 1 > caps.ExecutionsPerHour;
            if (over)
            {
                await tx.CommitAsync(ct);
                return new CapDecision(CapOutcome.RequireConsent, CapKind.None, kind == CapKind.SafeApproval ? "safe_approval_cap" : "safe_execution_cap")
                    { AloneOverCap = kind == CapKind.SafeApproval ? caps.ApprovalsPerHour < 1 || value > caps.ApprovalEurPerHour : caps.ExecutionsPerHour < 1 };
            }
            await InsertReservedAsync(request.StepId, sub, tenantId, value, marker, now, ct);
        }
        else
        {
            await InsertReservedAsync(request.StepId, sub, tenantId, value, source, now, ct);
        }
        await tx.CommitAsync(ct);
        return new CapDecision(CapOutcome.Allowed, kind, null);
    }

    public async Task FinalizeAsync(Guid stepId, string? valuedEur, CancellationToken ct = default)
    {
        var now = clock.GetUtcNow();
        var oidc = ParseEur(valuedEur);
        var row = await db.SoftCapSpends.AsNoTracking().FirstOrDefaultAsync(x => x.Id == stepId && x.Status == SoftCapStatus.Reserved, ct);
        if (row is null) return;
        if (row.ValueSource is SafeApproveReserved or SafeExecuteReserved)
        {
            var approve = row.ValueSource == SafeApproveReserved;
            await using var tx = await db.Database.BeginTransactionAsync(ct);
            await InsertSafeAsync(stepId, row.OidcSub, row.TenantId, approve ? SafeApprovalKind.Approve : SafeApprovalKind.Execute,
                approve ? Math.Max(row.AmountEur, oidc ?? 0m) : 0m, now, ct);
            await db.SoftCapSpends.Where(x => x.Id == stepId && x.Status == SoftCapStatus.Reserved).ExecuteDeleteAsync(ct);
            await tx.CommitAsync(ct);
            return;
        }
        // Count what Biatec OIDC valued when it says; else the backend's prediction stays (its valueSource too).
        if (oidc is { } v)
            await db.SoftCapSpends.Where(x => x.Id == stepId && x.Status == SoftCapStatus.Reserved)
                .ExecuteUpdateAsync(u => u.SetProperty(x => x.Status, SoftCapStatus.Final).SetProperty(x => x.SpentAt, now)
                    .SetProperty(x => x.AmountEur, v).SetProperty(x => x.ValueSource, "oidc"), ct);
        else
            await db.SoftCapSpends.Where(x => x.Id == stepId && x.Status == SoftCapStatus.Reserved)
                .ExecuteUpdateAsync(u => u.SetProperty(x => x.Status, SoftCapStatus.Final).SetProperty(x => x.SpentAt, now), ct);
    }

    public Task ReleaseAsync(Guid stepId, CancellationToken ct = default) =>
        db.SoftCapSpends.Where(x => x.Id == stepId && x.Status == SoftCapStatus.Reserved).ExecuteDeleteAsync(ct);

    public async Task RevokeAsync(Guid stepId, CancellationToken ct = default)
    {
        await db.SoftCapSpends.Where(x => x.Id == stepId).ExecuteDeleteAsync(ct);
        await db.SafeApprovalCounts.Where(x => x.Id == stepId).ExecuteDeleteAsync(ct);
    }

    public async Task RecordConsentedAsync(CapRequest request, string? valuedEur, CancellationToken ct = default)
    {
        var kind = KindOf(request.Capability);
        if (kind == CapKind.SoftCap) return;
        var approve = kind == CapKind.SafeApproval;
        await InsertSafeAsync(request.StepId, request.OidcSub, request.Tenant.Id, approve ? SafeApprovalKind.Approve : SafeApprovalKind.Execute,
            !approve ? 0m : ParseEur(valuedEur) is { } oidc ? Math.Max(oidc, request.ValueEur ?? 0m) : request.Counted.Eur, clock.GetUtcNow(), ct);
    }

    public async Task<int> PruneAsync(CancellationToken ct = default)
    {
        var now = clock.GetUtcNow();
        var old = now - CapDefaults.Retention;
        // A reservation (soft or safe) is released when its preview expires: its step's group window has passed, or the step is gone.
        var released = await db.SoftCapSpends
            .Where(x => x.Status == SoftCapStatus.Reserved
                        && (x.ReservedAt < old || !db.ActionSteps.Any(s => s.Id == x.Id && s.ExpiresAt > now)))
            .ExecuteDeleteAsync(ct);
        // T-061: with the no-device cap on, final own-funds rows stay for its daily window plus one hour.
        var oldFinal = now - (noDevice?.Enabled == true ? CapDefaults.FinalRetention : CapDefaults.Retention);
        var finals = await db.SoftCapSpends.Where(x => x.Status == SoftCapStatus.Final && x.SpentAt < oldFinal).ExecuteDeleteAsync(ct);
        var safes = await db.SafeApprovalCounts.Where(x => x.ApprovedAt < old).ExecuteDeleteAsync(ct);
        return released + finals + safes;
    }

    private static decimal? ParseEur(string? s) =>
        decimal.TryParse(s, NumberStyles.Number, CultureInfo.InvariantCulture, out var v) && v >= 0 ? v : null;

    private Task<int> InsertReservedAsync(Guid id, string sub, string tenantId, decimal value, string source, DateTimeOffset at, CancellationToken ct) =>
        db.Database.ExecuteSqlInterpolatedAsync($"""
            INSERT INTO "SoftCapSpends" ("Id", "OidcSub", "TenantId", "Status", "ReservedAt", "SpentAt", "AmountEur", "ValueSource")
            VALUES ({id}, {sub}, {tenantId}, {nameof(SoftCapStatus.Reserved)}, {at}, NULL, {value}, {source})
            """, ct);

    private Task<int> InsertSafeAsync(Guid id, string sub, string tenantId, SafeApprovalKind kind, decimal value, DateTimeOffset at, CancellationToken ct) =>
        db.Database.ExecuteSqlInterpolatedAsync($"""
            INSERT INTO "SafeApprovalCounts" ("Id", "OidcSub", "TenantId", "Kind", "ValueEur", "ApprovedAt")
            VALUES ({id}, {sub}, {tenantId}, {kind.ToString()}, {value}, {at})
            ON CONFLICT ("Id") DO NOTHING
            """, ct);
}
