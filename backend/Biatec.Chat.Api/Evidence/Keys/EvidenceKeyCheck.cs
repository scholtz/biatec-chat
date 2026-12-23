using Biatec.Chat.Core.Evidence;
using Microsoft.Extensions.Diagnostics.HealthChecks;

namespace Biatec.Chat.Api.Evidence.Keys;

/// <summary>What the rest of the backend does when the evidence key does not match its published public key (BCHAT-053).</summary>
public static class EvidenceKeyGuard
{
    private static readonly TimeSpan CheckTimeout = TimeSpan.FromSeconds(10);

    /// <summary>True only when it is proven that nothing can be signed (a mismatch, or no key that can be activated). A check that could not be made (database or KMS error) says nothing about the key, so the last verdict in <paramref name="status"/> stands: false unless a mismatch is known.</summary>
    public static async Task<bool> IsMismatchedAsync(IEvidenceKeyStore? keys, CancellationToken ct, EvidenceKeyStatus? status = null)
    {
        if (keys is null) return false;
        try
        {
            using var limit = CancellationTokenSource.CreateLinkedTokenSource(ct);
            limit.CancelAfter(CheckTimeout); // an answer that does not come is an error too
            await keys.EnsureActiveKeyMatchesAsync(limit.Token);
            return false;
        }
        catch (EvidenceKeyMismatchException)
        {
            if (status is not null) status.Mismatched = true; // known from now on; only the periodic check clears it, and reports that
            return true;
        }
        catch (Exception) when (!ct.IsCancellationRequested) { return status?.Mismatched == true; }
    }

    /// <summary>Endpoints that cannot answer without a signature (evidence export, agent mode, admin changes) say so with 503.</summary>
    public static void UseEvidenceKeyMismatchResponse(IApplicationBuilder app) => app.Use(async (ctx, next) =>
    {
        try { await next(ctx); }
        catch (EvidenceKeyMismatchException) when (!ctx.Response.HasStarted)
        {
            ctx.Response.Headers.CacheControl = "no-store";
            await Results.Problem("The evidence log cannot be signed right now, so this request could not be completed. Please try again later.",
                statusCode: StatusCodes.Status503ServiceUnavailable).ExecuteAsync(ctx);
        }
    });
}

/// <summary>
/// Compares the active evidence key with its published public key at start, and again every <see cref="Interval"/>, so that a
/// replaced master key is reported before anybody verifies a bundle. It only reports: the refusal to sign is in
/// <see cref="DbEvidenceKeyStore"/> and does not depend on this service having run.
/// </summary>
public sealed class EvidenceKeyCheckService(IServiceProvider sp, EvidenceKeyStatus status, ILogger<EvidenceKeyCheckService> log) : BackgroundService
{
    public static readonly TimeSpan Interval = TimeSpan.FromMinutes(5);
    private static readonly TimeSpan RetryAfterError = TimeSpan.FromSeconds(15);

    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        try
        {
            while (true)
                await Task.Delay(await CheckAsync(stoppingToken) ? Interval : RetryAfterError, stoppingToken);
        }
        catch (OperationCanceledException) when (stoppingToken.IsCancellationRequested) { }
    }

    /// <summary>One check. False when it could not be made (the database or KMS did not answer), which is never reported as a mismatch.</summary>
    public async Task<bool> CheckAsync(CancellationToken ct)
    {
        try
        {
            await sp.GetRequiredService<IEvidenceKeyStore>().EnsureActiveKeyMatchesAsync(ct);
            if (status.Mismatched) log.LogInformation("There is an active evidence key that matches its published public key again; evidence is signed and payments are accepted.");
            status.Mismatched = false;
            return true;
        }
        catch (EvidenceKeyMismatchException ex)
        {
            status.Mismatched = true;
            log.LogCritical("{Reason} No evidence is recorded and payments are refused until this is fixed: {Remedy} (k8s/README.md, \"Evidence key mismatch\").", ex.Message,
                ex.Kid is null
                    ? "add a KMS key id that was never used to Evidence:Kms:KeyIds and roll out"
                    : "restore the evidence master key (or KMS key) this environment had before, or, if it is lost, retire the key id");
            return true;
        }
        catch (Exception ex) when (!ct.IsCancellationRequested)
        {
            log.LogWarning("The evidence key could not be compared with its published public key yet ({ErrorType}); will retry", ex.GetType().Name);
            return false;
        }
    }
}

/// <summary>The last known verdict: set by <see cref="EvidenceKeyCheckService"/> and by a payment that finds a mismatch, cleared only by the former.</summary>
public sealed class EvidenceKeyStatus
{
    private volatile bool _mismatched;
    public bool Mismatched { get => _mismatched; set => _mismatched = value; }
}

/// <summary>
/// Degraded (still 200) on a mismatch, or when no key can be activated. It only reads the last verdict: <c>/health</c> is the startup and readiness probe, and a slow
/// KMS or database call in here would take the chat out of service.
/// </summary>
public sealed class EvidenceKeyHealthCheck(EvidenceKeyStatus status) : IHealthCheck
{
    public Task<HealthCheckResult> CheckHealthAsync(HealthCheckContext context, CancellationToken cancellationToken = default) =>
        Task.FromResult(status.Mismatched ? HealthCheckResult.Degraded("There is no evidence key that matches its published public key.") : HealthCheckResult.Healthy());
}
