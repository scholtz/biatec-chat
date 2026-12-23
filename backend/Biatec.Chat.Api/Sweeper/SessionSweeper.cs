using System.Security.Cryptography;
using Biatec.Chat.Api.Auth.Logout;
using Biatec.Chat.Api.Sessions;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Api.Sweeper;

public sealed class SweeperOptions
{
    public const string Section = "Sweeper";

    public bool Enabled { get; set; } = true;
    public TimeSpan Interval { get; set; } = TimeSpan.FromMinutes(1);
    public int BatchSize { get; set; } = 200;
}

public sealed record SweepResult(int Ended, int Skipped);

/// <summary>
/// Ends sessions that are idle past their timeout (except one with an open ConsentRequest, which is exempt from the
/// idle timeout only) or past their absolute lifetime. Order per session, as the spec fixes it: read the refresh
/// token, revoke it (or park it in PendingRevocation), delete the vault entry, then delete the session. A session whose
/// vault cannot be read, or whose token could be neither revoked nor parked, is left for the next run, so a token is
/// never dropped unrevoked because Redis or the database hiccuped (the vault entry's Redis TTL bounds the retries).
/// </summary>
public sealed class SessionSweeper(
    ChatDbContext db,
    ITokenVault vault,
    IRevocationService revocation,
    IOptions<SweeperOptions> options,
    TimeProvider clock,
    ILogger<SessionSweeper> log)
{
    public async Task<SweepResult> SweepAsync(CancellationToken ct)
    {
        var now = clock.GetUtcNow();
        // The exact complement of the request path's live test: expired absolutely, or idle without an open consent.
        var due = await db.ChatSessions.AsNoTracking()
            .Where(SessionLiveness.IsDue(db, now))
            .OrderBy(s => s.AbsoluteExpiresAt)
            .Take(options.Value.BatchSize)
            .ToListAsync(ct);

        int ended = 0, skipped = 0;
        foreach (var s in due)
        {
            ct.ThrowIfCancellationRequested();
            try
            {
                await EndAsync(s, ct);
                ended++;
            }
            catch (Exception ex) when (ex is not OperationCanceledException || !ct.IsCancellationRequested) // a timeout is an OperationCanceledException too, and only this session's problem
            {
                skipped++;
                log.LogWarning("Sweeping a session failed, retrying next run: {ErrorType}", ex.GetType().Name);
            }
        }
        return new SweepResult(ended, skipped);
    }

    private async Task EndAsync(ChatSession s, CancellationToken ct)
    {
        var vaultId = s.Id.ToString("N");
        try { await vault.EndAsync(vaultId, RetireAsync, ct); }
        catch (CryptographicException)
        {
            log.LogError("A vault entry could not be decrypted; it is deleted without revocation.");
            await vault.DeleteAsync(vaultId, ct);
        }
        await db.ChatSessions.Where(x => x.Id == s.Id).ExecuteDeleteAsync(ct);

        async Task RetireAsync(TokenVaultEntry entry)
        {
            var tenant = await db.Tenants.AsNoTracking().FirstOrDefaultAsync(t => t.Id == s.TenantId, ct);
            if (tenant is null)
            {
                // Cannot revoke or park without the tenant: keep the vault entry and the session for the next run.
                log.LogWarning("A session's tenant is missing; the session is left for the next run.");
                throw new InvalidOperationException("Tenant missing for session.");
            }
            await revocation.RevokeOrParkAsync(tenant, entry.RefreshToken, ct);
        }
    }
}

/// <summary>Runs the sweeper and the pending-revocation retry every minute. A failure is logged by type and the loop goes on.</summary>
public sealed class SweeperHostedService(IServiceScopeFactory scopes, IOptions<SweeperOptions> options, TimeProvider clock, ILogger<SweeperHostedService> log) : BackgroundService
{
    protected override async Task ExecuteAsync(CancellationToken stoppingToken)
    {
        if (!options.Value.Enabled) return;
        using var timer = new PeriodicTimer(options.Value.Interval, clock);
        try
        {
            while (await timer.WaitForNextTickAsync(stoppingToken))
            {
                try
                {
                    await using var scope = scopes.CreateAsyncScope();
                    await scope.ServiceProvider.GetRequiredService<SessionSweeper>().SweepAsync(stoppingToken);
                    await scope.ServiceProvider.GetRequiredService<IRevocationService>().RetryPendingAsync(stoppingToken);
                }
                catch (Exception ex) when (ex is not OperationCanceledException || !stoppingToken.IsCancellationRequested) // only a shutdown ends the loop, not a timeout inside a run
                {
                    log.LogError("Sweeper run failed: {ErrorType}", ex.GetType().Name);
                }
            }
        }
        catch (OperationCanceledException) { }
    }
}
