using System.Security.Cryptography;
using System.Text;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using StackExchange.Redis;

namespace Biatec.Chat.Tests.Vault;

/// <summary>Runs only when Redis is reachable (docker compose up -d redis; override with VAULT_TEST_REDIS).</summary>
public sealed class RedisFactAttribute : FactAttribute
{
    public static readonly string Conn = Environment.GetEnvironmentVariable("VAULT_TEST_REDIS") ?? "127.0.0.1:6379";

    public RedisFactAttribute()
    {
        try
        {
            using var mux = ConnectionMultiplexer.Connect(Conn + ",connectTimeout=1000,abortConnect=false");
            if (!mux.IsConnected) Skip = $"Redis not reachable at {Conn}";
        }
        catch { Skip = $"Redis not reachable at {Conn}"; }
    }
}

public sealed class KmsFactAttribute : FactAttribute
{
    public KmsFactAttribute()
    {
        if (string.IsNullOrEmpty(Environment.GetEnvironmentVariable("BIATEC_TEST_KMS_KEY_ID")))
            Skip = "Set BIATEC_TEST_KMS_KEY_ID (and AWS credentials for eu-central-1) to run the KMS integration test.";
    }
}

public class VaultTests
{
    private sealed class CountingRefresher(TimeSpan delay, bool rotates = true) : ITokenRefresher
    {
        private int _calls;
        private readonly TaskCompletionSource _started = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public int Calls => _calls;
        /// <summary>Completes when a refresh has read the entry and is at the identity provider. The lock alone is taken earlier, before the entry is read.</summary>
        public Task Started => _started.Task.WaitAsync(TimeSpan.FromSeconds(10));
        public async Task<TokenRefreshResult> RefreshAsync(string sessionId, string refreshToken, CancellationToken ct)
        {
            var n = Interlocked.Increment(ref _calls);
            _started.TrySetResult();
            await Task.Delay(delay, ct);
            return new TokenRefreshResult
            {
                AccessToken = $"access-{n}",
                AccessExpiresAt = DateTimeOffset.UtcNow.AddMinutes(15),
                RefreshToken = rotates ? $"refresh-{n}-from-{refreshToken}" : null,
                Tenant = TenantSeed.BiatecChat(),
            };
        }
    }

    private static TokenVaultEntry Entry(DateTimeOffset abs, DateTimeOffset? accessExp = null) => new()
    {
        AccessToken = "SECRET-ACCESS-TOKEN",
        AccessExpiresAt = accessExp ?? DateTimeOffset.UtcNow.AddMinutes(15),
        RefreshToken = "SECRET-REFRESH-TOKEN",
        IdToken = "SECRET-ID-TOKEN",
        Scopes = ["openid", "sign"],
        AbsoluteExpiresAt = abs,
    };

    private static TokenVault NewVault(IConnectionMultiplexer mux, ITokenRefresher r, IKeyProvider? keys = null, IRefreshTokenRetirement? retirement = null,
        TimeSpan? endWait = null, ILogger<TokenVault>? log = null) =>
        new(mux, keys ?? new DevKeyProvider(), r, retirement ?? new RecordingRetirement(),
            Options.Create(new VaultOptions { EndWaitTimeout = endWait ?? TimeSpan.FromSeconds(5) }), log ?? NullLogger<TokenVault>.Instance);

    private sealed class RecordingRetirement : IRefreshTokenRetirement
    {
        public readonly List<string> Tokens = [];
        public bool Fails;
        public Task RetireAsync(Tenant tenant, string refreshToken)
        {
            Assert.Equal("biatec-chat", tenant.Id);
            if (Fails) throw new InvalidOperationException("could not park " + refreshToken);
            Tokens.Add(refreshToken);
            return Task.CompletedTask;
        }
    }

    private sealed class CapturingLog : ILogger<TokenVault>
    {
        public readonly List<string> Lines = [];
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        public void Log<TState>(LogLevel l, EventId id, TState state, Exception? ex, Func<TState, Exception?, string> f)
        {
            lock (Lines) Lines.Add(f(state, ex) + ex);
        }
    }

    private const string Rotated = "refresh-1-from-SECRET-REFRESH-TOKEN";

    private static TokenVaultEntry Expired() => Entry(DateTimeOffset.UtcNow.AddHours(8), accessExp: DateTimeOffset.UtcNow.AddSeconds(-5));

    [Fact]
    public async Task Vault_crypto_round_trips_and_binds_to_session()
    {
        var keys = new DevKeyProvider();
        var blob = await VaultCrypto.SealAsync(keys, "s1", Encoding.UTF8.GetBytes("hello"), default);
        Assert.Equal("hello", Encoding.UTF8.GetString(await VaultCrypto.OpenAsync(keys, "s1", blob, default)));
        await Assert.ThrowsAnyAsync<CryptographicException>(() => VaultCrypto.OpenAsync(keys, "s2", blob, default));
        blob[^1] ^= 1;
        await Assert.ThrowsAnyAsync<CryptographicException>(() => VaultCrypto.OpenAsync(keys, "s1", blob, default));
    }

    [Fact]
    public async Task Vault_seal_uses_fresh_nonce_and_data_key_each_time()
    {
        var keys = new DevKeyProvider();
        var a = await VaultCrypto.SealAsync(keys, "s", [1, 2, 3], default);
        var b = await VaultCrypto.SealAsync(keys, "s", [1, 2, 3], default);
        Assert.NotEqual(a, b);
    }

    [Fact]
    public void Vault_entry_and_logs_redact_tokens()
    {
        var e = Entry(DateTimeOffset.UtcNow.AddHours(8));
        Assert.DoesNotContain("SECRET", e.ToString());
        Assert.DoesNotContain("SECRET", $"{e}");
        Assert.Equal(8, Redact.Session("any-session-id").Length);
    }

    [Fact]
    public async Task Vault_dev_provider_works_without_aws()
    {
        var keys = new DevKeyProvider(RandomNumberGenerator.GetBytes(32));
        var dk = await keys.GenerateDataKeyAsync(default);
        Assert.Equal(dk.Plaintext, await keys.UnwrapDataKeyAsync(dk.Wrapped, default));
        await Assert.ThrowsAnyAsync<CryptographicException>(() => new DevKeyProvider().UnwrapDataKeyAsync(dk.Wrapped, default));
    }

    [Fact]
    public async Task Vault_secret_provider_round_trips_and_rejects_other_keys()
    {
        var keys = new SecretKeyProvider(RandomNumberGenerator.GetBytes(32));
        var dk = await keys.GenerateDataKeyAsync(default);
        Assert.Equal(dk.Plaintext, await keys.UnwrapDataKeyAsync(dk.Wrapped, default));
        await Assert.ThrowsAnyAsync<CryptographicException>(() =>
            new SecretKeyProvider(RandomNumberGenerator.GetBytes(32)).UnwrapDataKeyAsync(dk.Wrapped, default));
        Assert.Throws<ArgumentException>(() => new SecretKeyProvider(new byte[16]));
    }

    [RedisFact]
    public async Task Vault_stores_ciphertext_with_ttl_absolute_plus_one_hour()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var vault = NewVault(mux, new CountingRefresher(TimeSpan.Zero));
        var sid = "t-" + Guid.NewGuid();
        var abs = DateTimeOffset.UtcNow.AddHours(8);
        await vault.PutAsync(sid, Entry(abs));
        try
        {
            byte[] raw = (await mux.GetDatabase().StringGetAsync(TokenVault.EntryKey(sid)))!;
            var text = Encoding.UTF8.GetString(raw);
            foreach (var s in new[] { "SECRET", "access", "refresh", "openid" }) Assert.DoesNotContain(s, text);

            var ttl = (await mux.GetDatabase().KeyTimeToLiveAsync(TokenVault.EntryKey(sid)))!.Value;
            Assert.InRange(ttl.TotalSeconds, 9 * 3600 - 10, 9 * 3600);

            var back = await vault.GetAsync(sid);
            Assert.Equal("SECRET-REFRESH-TOKEN", back!.RefreshToken);
            Assert.Equal("SECRET-ID-TOKEN", back.IdToken);
        }
        finally { await vault.DeleteAsync(sid); }
    }

    [RedisFact]
    public async Task Vault_concurrent_refresh_calls_the_refresher_once_across_pods()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(400));
        var keys = new DevKeyProvider();
        // Two vault instances stand in for two pods sharing Redis and the key.
        var podA = NewVault(mux, refresher, keys);
        var podB = NewVault(mux, refresher, keys);
        var sid = "t-" + Guid.NewGuid();
        var abs = DateTimeOffset.UtcNow.AddHours(8);
        await podA.PutAsync(sid, Entry(abs, accessExp: DateTimeOffset.UtcNow.AddSeconds(-5)));
        try
        {
            var results = await Task.WhenAll(Enumerable.Range(0, 8).Select(i => (i % 2 == 0 ? podA : podB).GetAccessTokenAsync(sid)));
            Assert.Equal(1, refresher.Calls);
            Assert.All(results, r => Assert.Equal("access-1", r));

            var stored = (await podA.GetAsync(sid))!;
            Assert.Equal("refresh-1-from-SECRET-REFRESH-TOKEN", stored.RefreshToken); // rotated
            Assert.Equal(abs.ToUnixTimeSeconds(), stored.AbsoluteExpiresAt.ToUnixTimeSeconds()); // expiry inherited
            var ttl = (await mux.GetDatabase().KeyTimeToLiveAsync(TokenVault.EntryKey(sid)))!.Value;
            Assert.InRange(ttl.TotalSeconds, 9 * 3600 - 10, 9 * 3600);
            Assert.False(await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid)); // lock released
        }
        finally { await podA.DeleteAsync(sid); }
    }

    [RedisFact]
    public async Task Vault_fresh_token_is_returned_without_refresh_and_missing_session_is_null()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var refresher = new CountingRefresher(TimeSpan.Zero);
        var vault = NewVault(mux, refresher);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Entry(DateTimeOffset.UtcNow.AddHours(8)));
        try
        {
            Assert.Equal("SECRET-ACCESS-TOKEN", await vault.GetAccessTokenAsync(sid));
            Assert.Equal(0, refresher.Calls);
            Assert.Null(await vault.GetAccessTokenAsync("t-" + Guid.NewGuid()));
        }
        finally { await vault.DeleteAsync(sid); }
    }

    [RedisFact]
    public Task Vault_refresh_failure_does_not_leak_tokens_and_fails_waiters_fast() => RefreshFailsAsync(new HttpRequestException("boom"));

    /// <summary>An HTTP timeout is a cancellation nobody asked for: the refresh failed, so a confirm answers "sign-in unavailable".</summary>
    [RedisFact]
    public Task Vault_refresh_timeout_is_a_failed_refresh_not_a_cancellation() => RefreshFailsAsync(new TaskCanceledException("timed out"));

    private static async Task RefreshFailsAsync(Exception failure)
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var vault = NewVault(mux, new ThrowingRefresher(failure));
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Entry(DateTimeOffset.UtcNow.AddHours(8), DateTimeOffset.UtcNow.AddSeconds(-1)));
        try
        {
            var ex = await Assert.ThrowsAsync<VaultRefreshException>(() => vault.GetAccessTokenAsync(sid));
            Assert.DoesNotContain("SECRET", ex.ToString());
            await Assert.ThrowsAsync<VaultRefreshException>(() => vault.GetAccessTokenAsync(sid)); // marker, no second grant
        }
        finally { await vault.DeleteAsync(sid); await mux.GetDatabase().KeyDeleteAsync("biatec:vault:refreshfail:" + sid); }
    }

    private sealed class ThrowingRefresher(Exception ex) : ITokenRefresher
    {
        public Task<TokenRefreshResult> RefreshAsync(string sessionId, string refreshToken, CancellationToken ct) =>
            throw ex;
    }

    [KmsFact]
    public async Task Vault_kms_provider_round_trips_data_key()
    {
        var keyId = Environment.GetEnvironmentVariable("BIATEC_TEST_KMS_KEY_ID")!;
        var kms = new KmsKeyProvider(new Amazon.KeyManagementService.AmazonKeyManagementServiceClient(Amazon.RegionEndpoint.EUCentral1), keyId);
        var blob = await VaultCrypto.SealAsync(kms, "kms-session", Encoding.UTF8.GetBytes("payload"), default);
        Assert.Equal("payload", Encoding.UTF8.GetString(await VaultCrypto.OpenAsync(kms, "kms-session", blob, default)));
    }

    [RedisFact]
    public async Task Vault_replace_waits_for_a_refresh_in_progress_and_replaces_the_rotated_entry()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(500));
        var vault = NewVault(mux, refresher);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Entry(DateTimeOffset.UtcNow.AddHours(8), accessExp: DateTimeOffset.UtcNow.AddSeconds(-5)));
        try
        {
            var refresh = vault.GetAccessTokenAsync(sid); // takes the lock and spends 500 ms in the refresher
            await refresher.Started;
            string? seenRefreshToken = null;
            var replaced = await vault.ReplaceAsync(sid, current =>
            {
                seenRefreshToken = current.RefreshToken;
                return new TokenVaultEntry { AccessToken = "ELEVATED", AccessExpiresAt = DateTimeOffset.UtcNow.AddMinutes(15), RefreshToken = "ELEVATED-REFRESH", IdToken = current.IdToken, Scopes = ["openid", "sign"], AbsoluteExpiresAt = current.AbsoluteExpiresAt };
            });
            await refresh;

            // The replacement saw the entry AFTER the rotation (not the stale one) and is what is stored now; the rotated token is the superseded one.
            Assert.Equal("refresh-1-from-SECRET-REFRESH-TOKEN", seenRefreshToken);
            Assert.Equal("refresh-1-from-SECRET-REFRESH-TOKEN", replaced!.RefreshToken);
            Assert.Equal("ELEVATED-REFRESH", (await vault.GetAsync(sid))!.RefreshToken);
            Assert.False(await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid));
        }
        finally { await vault.DeleteAsync(sid); }
    }

    [RedisFact]
    public async Task Vault_replace_writes_nothing_when_the_callback_declines_or_the_entry_is_gone()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var vault = NewVault(mux, new CountingRefresher(TimeSpan.Zero));
        var sid = "t-" + Guid.NewGuid();
        Assert.Null(await vault.ReplaceAsync(sid, _ => throw new InvalidOperationException("no entry: never called")));
        await vault.PutAsync(sid, Entry(DateTimeOffset.UtcNow.AddHours(8)));
        try
        {
            Assert.Null(await vault.ReplaceAsync(sid, _ => null));
            Assert.Equal("SECRET-REFRESH-TOKEN", (await vault.GetAsync(sid))!.RefreshToken);
            Assert.False(await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid));
        }
        finally { await vault.DeleteAsync(sid); }
    }

    // BCHAT-063: a session that ends while its tokens are refreshed.

    [RedisFact]
    public async Task Vault_entry_deleted_during_a_refresh_is_not_recreated_and_the_rotated_token_is_retired()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var retirement = new RecordingRetirement();
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(500));
        var vault = NewVault(mux, refresher, retirement: retirement);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        var refresh = vault.GetAccessTokenAsync(sid);
        await refresher.Started;
        await vault.DeleteAsync(sid);

        await Assert.ThrowsAsync<VaultRefreshException>(() => refresh);

        Assert.Null(await vault.GetAsync(sid));
        Assert.Equal([Rotated], retirement.Tokens);
        Assert.False(await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid));
    }

    [RedisFact]
    public async Task Vault_end_waits_for_a_refresh_in_progress_and_retires_the_rotated_token()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var retirement = new RecordingRetirement();
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(400));
        var vault = NewVault(mux, refresher, retirement: retirement);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        var refresh = vault.GetAccessTokenAsync(sid);
        await refresher.Started;

        var retired = new List<string>();
        var ended = await vault.EndAsync(sid, async e =>
        {
            Assert.NotNull(await vault.GetAsync(sid)); // retired first, deleted after: a crash here leaves the entry for the sweeper
            retired.Add(e.RefreshToken);
        });

        Assert.Equal("access-1", await refresh);
        Assert.Equal([Rotated], retired);
        Assert.Equal(Rotated, ended!.RefreshToken);
        Assert.Null(await vault.GetAsync(sid));
        Assert.Empty(retirement.Tokens);
        Assert.False(await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid));
    }

    [RedisFact]
    public async Task Vault_end_does_not_wait_for_a_long_refresh_and_both_tokens_are_retired()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var retirement = new RecordingRetirement();
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(1500));
        var vault = NewVault(mux, refresher, retirement: retirement, endWait: TimeSpan.FromMilliseconds(100));
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        var refresh = vault.GetAccessTokenAsync(sid);
        await refresher.Started;

        var retired = new List<string>();
        await vault.EndAsync(sid, e => { retired.Add(e.RefreshToken); return Task.CompletedTask; });

        Assert.False(refresh.IsCompleted);
        Assert.Equal(["SECRET-REFRESH-TOKEN"], retired);
        Assert.Null(await vault.GetAsync(sid));
        await Assert.ThrowsAsync<VaultRefreshException>(() => refresh);
        Assert.Null(await vault.GetAsync(sid));
        Assert.Equal([Rotated], retirement.Tokens);
    }

    [RedisFact]
    public async Task Vault_end_without_the_lock_stops_the_write_of_a_pod_of_the_previous_version()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var redis = mux.GetDatabase();
        var vault = NewVault(mux, new CountingRefresher(TimeSpan.Zero), endWait: TimeSpan.FromMilliseconds(100));
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        await redis.StringSetAsync("biatec:vault:lock:" + sid, "old-pod", TimeSpan.FromSeconds(30));

        await vault.EndAsync(sid, _ => Task.CompletedTask);

        // The script as released before BCHAT-063: it checks only the lock.
        const string previous = "if redis.call('get', KEYS[1]) == ARGV[1] then redis.call('set', KEYS[2], ARGV[2], 'PX', ARGV[3]) return 1 end return 0";
        Assert.Equal(0, (int)await redis.ScriptEvaluateAsync(previous, ["biatec:vault:lock:" + sid, TokenVault.EntryKey(sid)], ["old-pod", "blob", 60000]));
        Assert.Null(await vault.GetAsync(sid));
    }

    [RedisFact]
    public async Task Vault_end_retires_an_entry_that_changed_between_read_and_delete()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var vault = NewVault(mux, new CountingRefresher(TimeSpan.Zero));
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        var retired = new List<string>();

        await vault.EndAsync(sid, async e =>
        {
            retired.Add(e.RefreshToken);
            if (retired.Count == 1)
                await vault.PutAsync(sid, new TokenVaultEntry { AccessToken = "A", AccessExpiresAt = e.AccessExpiresAt, RefreshToken = "NEWER", AbsoluteExpiresAt = e.AbsoluteExpiresAt });
        });

        Assert.Equal(["SECRET-REFRESH-TOKEN", "NEWER"], retired);
        Assert.Null(await vault.GetAsync(sid));
    }

    [RedisFact]
    public async Task Vault_end_keeps_the_entry_when_retiring_fails_and_is_a_no_op_without_an_entry()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var vault = NewVault(mux, new CountingRefresher(TimeSpan.Zero));
        var sid = "t-" + Guid.NewGuid();
        Assert.Null(await vault.EndAsync(sid, _ => throw new InvalidOperationException("no entry: never called")));
        await vault.PutAsync(sid, Expired());
        try
        {
            await Assert.ThrowsAsync<InvalidOperationException>(() => vault.EndAsync(sid, _ => throw new InvalidOperationException("db down")));
            Assert.Equal("SECRET-REFRESH-TOKEN", (await vault.GetAsync(sid))!.RefreshToken);
            Assert.False(await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid));
        }
        finally { await vault.DeleteAsync(sid); }
    }

    [RedisFact]
    public async Task Vault_refresh_whose_caller_goes_away_still_stores_the_rotated_token()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(300));
        var vault = NewVault(mux, refresher);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        try
        {
            using var cts = new CancellationTokenSource();
            var refresh = vault.GetAccessTokenAsync(sid, cts.Token);
            await refresher.Started;
            cts.Cancel();
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => refresh);

            for (var i = 0; i < 100 && await mux.GetDatabase().KeyExistsAsync("biatec:vault:lock:" + sid); i++) await Task.Delay(50);
            Assert.Equal(Rotated, (await vault.GetAsync(sid))!.RefreshToken);
        }
        finally { await vault.DeleteAsync(sid); }
    }

    [RedisFact]
    public async Task Vault_refresh_without_rotation_leaves_nothing_to_retire_when_the_session_ended()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var retirement = new RecordingRetirement();
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(300), rotates: false);
        var vault = NewVault(mux, refresher, retirement: retirement);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        var refresh = vault.GetAccessTokenAsync(sid);
        await refresher.Started;
        await vault.DeleteAsync(sid);
        await Assert.ThrowsAsync<VaultRefreshException>(() => refresh);
        Assert.Null(await vault.GetAsync(sid));
        Assert.Empty(retirement.Tokens);
    }

    [RedisFact]
    public async Task Vault_logs_no_token_when_a_rotated_token_can_be_neither_stored_nor_parked()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var log = new CapturingLog();
        var refresher = new CountingRefresher(TimeSpan.FromMilliseconds(500));
        var vault = NewVault(mux, refresher, retirement: new RecordingRetirement { Fails = true },
            endWait: TimeSpan.FromMilliseconds(50), log: log);
        var sid = "t-" + Guid.NewGuid();
        await vault.PutAsync(sid, Expired());
        var refresh = vault.GetAccessTokenAsync(sid);
        await refresher.Started;
        await vault.EndAsync(sid, _ => Task.CompletedTask);

        var ex = await Assert.ThrowsAsync<VaultRefreshException>(() => refresh);

        Assert.DoesNotContain("refresh-1", ex.ToString());
        Assert.Contains(log.Lines, l => l.Contains("neither stored nor revoked nor parked"));
        Assert.All(log.Lines, l => { Assert.DoesNotContain("SECRET", l); Assert.DoesNotContain("refresh-1", l); Assert.DoesNotContain(sid, l); });
    }

    private sealed class FailingKms(Exception error) : Amazon.KeyManagementService.AmazonKeyManagementServiceClient(
        new Amazon.Runtime.AnonymousAWSCredentials(), Amazon.RegionEndpoint.EUCentral1)
    {
        public override Task<Amazon.KeyManagementService.Model.DecryptResponse> DecryptAsync(Amazon.KeyManagementService.Model.DecryptRequest request, CancellationToken ct = default) =>
            Task.FromException<Amazon.KeyManagementService.Model.DecryptResponse>(error);
    }

    public static TheoryData<Exception, bool> KmsErrors => new()
    {
        { new Amazon.KeyManagementService.Model.InvalidCiphertextException("bad blob"), true },
        { new Amazon.KeyManagementService.Model.IncorrectKeyException("other key"), true },
        { new Amazon.KeyManagementService.AmazonKeyManagementServiceException("throttled") { ErrorCode = "ThrottlingException" }, false },
        { new Amazon.KeyManagementService.AmazonKeyManagementServiceException("denied") { ErrorCode = "AccessDeniedException" }, false },
        { new HttpRequestException("network"), false },
    };

    [Theory]
    [MemberData(nameof(KmsErrors), DisableDiscoveryEnumeration = true)]
    public async Task Vault_kms_provider_reports_only_an_unopenable_key_as_unreadable(Exception error, bool unreadable)
    {
        using var client = new FailingKms(error);
        var ex = await Assert.ThrowsAnyAsync<Exception>(() => new KmsKeyProvider(client, "alias/test").UnwrapDataKeyAsync([1, 2, 3], default));
        if (unreadable) Assert.Same(error, Assert.IsType<CryptographicException>(ex).InnerException);
        else Assert.Same(error, ex);
    }
}
