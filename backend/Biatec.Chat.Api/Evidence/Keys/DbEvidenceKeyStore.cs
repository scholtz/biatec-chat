using System.Collections.Concurrent;
using System.Security.Cryptography;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Microsoft.EntityFrameworkCore;

namespace Biatec.Chat.Api.Evidence.Keys;

/// <summary>
/// Production <see cref="IEvidenceKeyStore"/>: key metadata (kid, public point, created/retired dates, which one is
/// active) lives in PostgreSQL so every replica publishes the same JWKS and retired keys survive restarts; private
/// keys come from an <see cref="IEvidenceKeyMaterial"/> (secret or KMS) and are never stored here. The two can come apart
/// (a replaced master secret, another KMS key behind the same id), so each kid is compared with its stored public point
/// before this process signs under it (BCHAT-053).
/// </summary>
public sealed class DbEvidenceKeyStore(IServiceScopeFactory scopes, IEvidenceKeyMaterial material, TimeProvider? time = null) : IEvidenceKeyStore
{
    private static readonly TimeSpan ActiveKidTtl = TimeSpan.FromSeconds(30);
    private readonly TimeProvider _time = time ?? TimeProvider.System;
    private (string Kid, DateTimeOffset Until)? _cached;
    /// <summary>The stored public point of each kid whose key was compared and matches. Only signing uses it, and verifies what it signed; every check compares again.</summary>
    private readonly ConcurrentDictionary<string, ECPoint> _matching = new();

    /// <summary>Active kid, cached briefly: after a rotation on another replica this one may sign with the retired kid for up to the TTL, which still verifies because retired keys stay in the JWKS.</summary>
    public async Task<string> GetActiveKidAsync(CancellationToken ct)
    {
        if (_cached is { } c && c.Until > _time.GetUtcNow()) return c.Kid;
        var kid = await LoadActiveKidAsync(ct);
        _cached = (kid, _time.GetUtcNow() + ActiveKidTtl);
        return kid;
    }

    private async Task<string> LoadActiveKidAsync(CancellationToken ct)
    {
        for (var attempt = 0; ; attempt++)
        {
            await using var scope = scopes.CreateAsyncScope();
            var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
            var kid = await db.EvidenceSigningKeys.AsNoTracking().Where(k => k.IsActive).Select(k => k.Kid).FirstOrDefaultAsync(ct);
            if (kid is not null) return kid;
            // First start on an empty database: provision the first key. Another replica may win the race (unique active index).
            try { return await ProvisionAsync(db, retire: null, ct); }
            catch (DbUpdateException) when (attempt < 3) { }
        }
    }

    /// <summary>
    /// The signature is verified with the stored public point before it is returned: a KMS alias can be pointed at another key at any
    /// moment, also right after a comparison.
    /// </summary>
    public async Task<byte[]> SignAsync(string kid, byte[] data, CancellationToken ct)
    {
        if (!_matching.TryGetValue(kid, out var point))
        {
            await using var scope = scopes.CreateAsyncScope();
            var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
            var stored = await db.EvidenceSigningKeys.AsNoTracking().SingleOrDefaultAsync(k => k.Kid == kid, ct)
                ?? throw new InvalidOperationException($"Unknown evidence key '{kid}'.");
            point = await EnsureMatchesAsync(stored, ct);
        }
        var signature = await material.SignAsync(kid, data, ct);
        using var pub = ECDsa.Create(new ECParameters { Curve = ECCurve.NamedCurves.nistP256, Q = point });
        return pub.VerifyData(data, signature, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation)
            ? signature
            : throw Mismatch(kid, "its signature does not verify with the public key published for it.");
    }

    /// <summary>
    /// Compares now, without the cache. On an empty database there is nothing to compare, and the first key is provisioned when it is first
    /// needed. When the active key was retired by hand, the next one is activated here, so that a match means that entries can be signed.
    /// </summary>
    public async Task EnsureActiveKeyMatchesAsync(CancellationToken ct)
    {
        await using var scope = scopes.CreateAsyncScope();
        var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
        var active = await db.EvidenceSigningKeys.AsNoTracking().SingleOrDefaultAsync(k => k.IsActive, ct);
        if (active is null)
        {
            if (!await db.EvidenceSigningKeys.AnyAsync(ct)) return;
            var kid = await LoadActiveKidAsync(ct);
            active = await db.EvidenceSigningKeys.AsNoTracking().SingleAsync(k => k.Kid == kid, ct);
        }
        await EnsureMatchesAsync(active, ct);
    }

    private async Task<ECPoint> EnsureMatchesAsync(EvidenceSigningKey stored, CancellationToken ct)
    {
        var held = await material.GetPublicAsync(stored.Kid, ct);
        if (held is null) throw Mismatch(stored.Kid, "the configured key store has no private key for it.");
        if (!held.X.AsSpan().SequenceEqual(stored.X) || !held.Y.AsSpan().SequenceEqual(stored.Y))
            throw Mismatch(stored.Kid, "the private key in the configured key store does not belong to the public key published for it.");
        return _matching[stored.Kid] = new ECPoint { X = stored.X, Y = stored.Y };
    }

    private EvidenceKeyMismatchException Mismatch(string? kid, string detail)
    {
        if (kid is not null) _matching.TryRemove(kid, out _);
        _cached = null; // once an operator retires this kid, the next entry must not still be tried under it
        return new EvidenceKeyMismatchException(kid, detail);
    }

    public async Task<IReadOnlyList<EvidencePublicKey>> GetPublicKeysAsync(CancellationToken ct)
    {
        await using var scope = scopes.CreateAsyncScope();
        var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
        var rows = await db.EvidenceSigningKeys.AsNoTracking().ToListAsync(ct);
        if (rows.Count == 0)
        {
            await GetActiveKidAsync(ct); // first start on an empty database provisions the first key
            rows = await db.EvidenceSigningKeys.AsNoTracking().ToListAsync(ct);
        }
        return rows.OrderBy(k => k.CreatedAt).ThenBy(k => k.Kid, StringComparer.Ordinal)
            .Select(k => new EvidencePublicKey(k.Kid, k.X, k.Y, k.CreatedAt, k.RetiredAt)).ToList();
    }

    public async Task<string> RotateAsync(CancellationToken ct) => (await RotateCoreAsync(null, ct))!;

    /// <summary>Rotates only if the active key is at least <paramref name="maxAge"/> old (or none exists); returns the new kid, or null when nothing changed. Safe to call from every replica: the unique active index lets one win.</summary>
    public async Task<string?> RotateIfOlderThanAsync(TimeSpan maxAge, CancellationToken ct)
    {
        try { return await RotateCoreAsync(maxAge, ct); }
        catch (DbUpdateException) { _cached = null; return null; } // another replica rotated first
    }

    private async Task<string?> RotateCoreAsync(TimeSpan? maxAge, CancellationToken ct)
    {
        await using var scope = scopes.CreateAsyncScope();
        var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
        await using var tx = await db.Database.BeginTransactionAsync(ct);
        var active = await db.EvidenceSigningKeys.Where(k => k.IsActive).SingleOrDefaultAsync(ct);
        if (maxAge is { } age && active is not null && _time.GetUtcNow() - active.CreatedAt < age) return null;
        // Never rotate away from a mismatch: a replica with a wrong key would retire the key the others sign with, and hide the loss.
        if (active is not null) await EnsureMatchesAsync(active, ct);
        var kid = await ProvisionAsync(db, active, ct);
        await tx.CommitAsync(ct);
        _cached = null;
        return kid;
    }

    private async Task<string> ProvisionAsync(ChatDbContext db, EvidenceSigningKey? retire, CancellationToken ct)
    {
        var used = (await db.EvidenceSigningKeys.AsNoTracking().Select(k => k.Kid).ToListAsync(ct)).ToHashSet();
        if (retire is null && !material.CanCreate(used))
            throw Mismatch(null, "every configured key id has been used, so none can be activated.");
        var fresh = await material.CreateAsync(used, ct);
        var now = _time.GetUtcNow();
        if (retire is not null)
        {
            // Retire first and flush so the partial unique index never sees two active rows.
            retire.IsActive = false;
            retire.RetiredAt = now;
            await db.SaveChangesAsync(ct);
        }
        db.EvidenceSigningKeys.Add(new EvidenceSigningKey { Kid = fresh.Kid, X = fresh.X, Y = fresh.Y, CreatedAt = now, IsActive = true });
        await db.SaveChangesAsync(ct);
        return fresh.Kid;
    }
}
