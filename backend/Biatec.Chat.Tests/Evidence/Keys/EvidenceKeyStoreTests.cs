using System.Net;
using System.Reflection;
using System.Security.Cryptography;
using System.Text.Json.Nodes;
using Amazon.KeyManagementService;
using Amazon.KeyManagementService.Model;
using Biatec.Chat.Api.Data;
using Biatec.Chat.Api.Evidence.Jwks;
using Biatec.Chat.Api.Evidence.Keys;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Diagnostics.HealthChecks;
using Microsoft.Extensions.Logging;
using Npgsql;

namespace Biatec.Chat.Tests.Evidence.Keys;

public class EvidenceKeyMaterialTests
{
    private static readonly byte[] Master = RandomNumberGenerator.GetBytes(32);

    [Fact]
    public async Task SecretMaterial_DerivedPublicPointMatchesPrivateKey_AndIsDeterministicAcrossInstances()
    {
        using var a = new SecretEvidenceKeyMaterial(Master);
        using var b = new SecretEvidenceKeyMaterial(Master);
        for (var i = 0; i < 5; i++)
        {
            var k = await a.CreateAsync(new HashSet<string>(), default);
            var data = RandomNumberGenerator.GetBytes(40);
            // A second instance with the same master signs with the same kid; the published point verifies it.
            var sig = await b.SignAsync(k.Kid, data, default);
            Assert.Equal(64, sig.Length);
            using var pub = ECDsa.Create(new ECParameters { Curve = ECCurve.NamedCurves.nistP256, Q = new ECPoint { X = k.X, Y = k.Y } });
            Assert.True(pub.VerifyData(data, sig, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation));
        }
    }

    [Fact]
    public async Task SecretMaterial_DifferentMasterCannotProduceValidSignature()
    {
        using var a = new SecretEvidenceKeyMaterial(Master);
        using var other = new SecretEvidenceKeyMaterial(RandomNumberGenerator.GetBytes(32));
        var k = await a.CreateAsync(new HashSet<string>(), default);
        var msg = new byte[] { 1, 2, 3 };
        var sig = await other.SignAsync(k.Kid, msg, default);
        using var pub = ECDsa.Create(new ECParameters { Curve = ECCurve.NamedCurves.nistP256, Q = new ECPoint { X = k.X, Y = k.Y } });
        Assert.False(pub.VerifyData(msg, sig, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation));
    }

    internal sealed class CapturingLoggerProvider : Microsoft.Extensions.Logging.ILoggerProvider
    {
        private readonly List<(Microsoft.Extensions.Logging.LogLevel Level, string Message)> _entries = [];
        public (Microsoft.Extensions.Logging.LogLevel Level, string Message)[] Entries { get { lock (_entries) return [.. _entries]; } }
        public Microsoft.Extensions.Logging.ILogger CreateLogger(string categoryName) => new Capture(_entries);
        public void Dispose() { }
        private sealed class Capture(List<(Microsoft.Extensions.Logging.LogLevel, string)> entries) : Microsoft.Extensions.Logging.ILogger
        {
            public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
            public bool IsEnabled(Microsoft.Extensions.Logging.LogLevel logLevel) => true;
            public void Log<TState>(Microsoft.Extensions.Logging.LogLevel logLevel, Microsoft.Extensions.Logging.EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
            {
                lock (entries) entries.Add((logLevel, formatter(state, exception)));
            }
        }
    }

    private sealed class ProductionEnv : Microsoft.Extensions.Hosting.IHostEnvironment
    {
        public string EnvironmentName { get; set; } = "Production";
        public string ApplicationName { get; set; } = "test";
        public string ContentRootPath { get; set; } = ".";
        public Microsoft.Extensions.FileProviders.IFileProvider ContentRootFileProvider { get; set; } = null!;
    }

    // BCHAT-014: the Secret key store derives every key from one master; the operator is told when it is built.
    [Fact]
    public void SecretKeyStore_LogsAWarningAboutTheSingleMasterDerivation()
    {
        var logs = new CapturingLoggerProvider();
        var config = new Microsoft.Extensions.Configuration.ConfigurationBuilder().AddInMemoryCollection(new Dictionary<string, string?>
        {
            ["Evidence:KeyStore"] = "Secret",
            ["Evidence:Secret:MasterKey"] = Convert.ToBase64String(Master),
        }).Build();
        var services = new ServiceCollection();
        services.AddLogging();
        services.AddSingleton<Microsoft.Extensions.Logging.ILoggerProvider>(logs);
        services.AddSingleton<Microsoft.Extensions.Hosting.IHostEnvironment>(new ProductionEnv());
        services.AddScoped<ChatDbContext>(_ => null!);
        Biatec.Chat.Api.Evidence.Jwks.EvidenceJwks.AddEvidence(services, config);
        using var sp = services.BuildServiceProvider();

        var store = sp.GetRequiredService<IEvidenceKeyStore>();

        Assert.NotNull(store);
        var warning = Assert.Single(logs.Entries, e => e.Level == Microsoft.Extensions.Logging.LogLevel.Warning);
        Assert.Contains("one master secret", warning.Message);
        Assert.Contains("Kms", warning.Message);
    }

    [Fact]
    public void SecretMaterial_RejectsMissingOrShortMaster()
    {
        Assert.Throws<InvalidOperationException>(() => SecretEvidenceKeyMaterial.FromBase64(null));
        Assert.Throws<InvalidOperationException>(() => SecretEvidenceKeyMaterial.FromBase64("not base64!"));
        Assert.Throws<InvalidOperationException>(() => SecretEvidenceKeyMaterial.FromBase64(Convert.ToBase64String(new byte[16])));
    }

    internal class KmsStub : DispatchProxy
    {
        public Dictionary<string, ECDsa> Keys { get; } = [];
        public Exception? Error { get; set; }
        protected override object? Invoke(MethodInfo? method, object?[]? args)
        {
            if (method?.Name != nameof(IAmazonKeyManagementService.GetPublicKeyAsync)) throw new NotSupportedException(method?.Name);
            if (Error is not null) return Task.FromException<GetPublicKeyResponse>(Error);
            var id = ((GetPublicKeyRequest)args![0]!).KeyId;
            return Task.FromResult(new GetPublicKeyResponse { PublicKey = new MemoryStream(Keys[id].ExportSubjectPublicKeyInfo()) });
        }
    }

    // BCHAT-053, the KMS variant: the kid is made from the configured key id, so an alias that points to another key keeps its kid.
    [Fact]
    public async Task KmsMaterial_ReturnsTheKeyBehindTheKid_NullForAnUnlistedKid_AndPassesErrorsOn()
    {
        var kms = DispatchProxy.Create<IAmazonKeyManagementService, KmsStub>();
        var stub = (KmsStub)(object)kms;
        using var first = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        using var second = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        stub.Keys["alias/evidence"] = first;
        var material = new KmsEvidenceKeyMaterial(kms, ["alias/evidence"]);

        var created = await material.CreateAsync(new HashSet<string>(), default);
        Assert.Equal(created.X, (await material.GetPublicAsync(created.Kid, default))!.X);
        stub.Keys["alias/evidence"] = second;
        Assert.NotEqual(created.X, (await material.GetPublicAsync(created.Kid, default))!.X);
        Assert.Null(await material.GetPublicAsync("ev-0011223344556677", default));
        stub.Error = new AmazonKeyManagementServiceException("throttled");
        await Assert.ThrowsAsync<AmazonKeyManagementServiceException>(() => material.GetPublicAsync(created.Kid, default));
    }

    [Fact]
    public void KmsDerSignature_ConvertsToFixedWidthP1363()
    {
        using var ec = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        var data = new byte[] { 9, 9, 9 };
        for (var i = 0; i < 20; i++)
        {
            var p1363 = ec.SignData(data, HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation);
            var der = ec.SignData(data, HashAlgorithmName.SHA256, DSASignatureFormat.Rfc3279DerSequence);
            Assert.True(ec.VerifyData(data, KmsEvidenceKeyMaterial.DerToP1363(der), HashAlgorithmName.SHA256, DSASignatureFormat.IeeeP1363FixedFieldConcatenation));
            Assert.Equal(p1363.Length, KmsEvidenceKeyMaterial.DerToP1363(der).Length);
        }
    }
}

public sealed class EvidenceKeyStoreTests : IAsyncLifetime
{
    private static readonly string AdminCs = Environment.GetEnvironmentVariable("Postgres__AdminConnectionString")
        ?? "Host=127.0.0.1;Port=5432;Database=postgres;Username=biatec;Password=biatec-dev-only";

    private readonly string _dbName = "biatec_test_" + Guid.NewGuid().ToString("N");
    private readonly string _master = Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));

    private string Cs => new NpgsqlConnectionStringBuilder(AdminCs) { Database = _dbName, Pooling = true, MaxPoolSize = 40 }.ConnectionString;
    private ChatDbContext NewContext() => new(new DbContextOptionsBuilder<ChatDbContext>().ConfigureNpgsql(Cs).Options);

    private async Task AdminAsync(string sql)
    {
        await using var conn = new NpgsqlConnection(AdminCs);
        await conn.OpenAsync();
        await using var cmd = new NpgsqlCommand(sql, conn);
        await cmd.ExecuteNonQueryAsync();
    }

    public async Task InitializeAsync()
    {
        await AdminAsync($"CREATE DATABASE \"{_dbName}\"");
        await using var db = NewContext();
        await db.Database.MigrateAsync();
    }

    public async Task DisposeAsync()
    {
        NpgsqlConnection.ClearAllPools();
        await AdminAsync($"DROP DATABASE IF EXISTS \"{_dbName}\" WITH (FORCE)");
    }

    private WebApplicationFactory<Program> Host(string? env = "Testing", Dictionary<string, string?>? extra = null, string? master = null) =>
        new WebApplicationFactory<Program>().WithWebHostBuilder(b =>
        {
            b.UseEnvironment(env ?? "Testing");
            b.ConfigureAppConfiguration((_, c) =>
            {
                c.AddInMemoryCollection(new Dictionary<string, string?>
                {
                    ["Oidc:Issuer"] = "https://oidc.example.test",
                    ["Oidc:McpResource"] = "https://mcp.example.test",
                    ["Mcp:Endpoint"] = "https://mcp.example.test/mcp",
                    ["Redis:ConnectionString"] = "127.0.0.1:1",
                    ["Postgres:ConnectionString"] = Cs,
                    ["Algod:Networks:testnet:Url"] = "https://algod.example.test",
                    ["Kms:KeyId"] = "alias/test",
                    ["Evidence:KeyStore"] = "Secret",
                    ["Evidence:Secret:MasterKey"] = master ?? _master,
                });
                if (extra is not null) c.AddInMemoryCollection(extra);
            });
            b.ConfigureServices(s =>
            {
                s.RemoveAll<ITenantStore>();
                s.AddSingleton<ITenantStore>(new SingleHostStore());
            });
        });

    private static async Task<Dictionary<string, EvidencePublicKey>> FetchJwks(WebApplicationFactory<Program> host)
    {
        using var client = host.CreateClient();
        var res = await client.GetAsync("http://chat.biatec.io" + EvidenceJwks.JwksPath);
        Assert.Equal(HttpStatusCode.OK, res.StatusCode);
        var keys = JsonNode.Parse(await res.Content.ReadAsStringAsync())!["keys"]!.AsArray();
        return keys.ToDictionary(j => (string)j!["kid"]!, j => new EvidencePublicKey(
            (string)j!["kid"]!, EvidenceVerifier.FromBase64Url((string)j["x"]!), EvidenceVerifier.FromBase64Url((string)j["y"]!),
            DateTimeOffset.Parse((string)j["created_at"]!), j["retired_at"] is null ? null : DateTimeOffset.Parse((string)j["retired_at"]!)));
    }

    private static async Task AppendAsync(WebApplicationFactory<Program> host, Guid conv, int n)
    {
        await using var scope = host.Services.CreateAsyncScope();
        var log = scope.ServiceProvider.GetRequiredService<IEvidenceLog>();
        for (var i = 0; i < n; i++)
            await log.AppendAsync(conv, "message", new JsonObject { ["text"] = "m" + i });
    }

    private static async Task<IReadOnlyList<EvidenceEntry>> ChainAsync(WebApplicationFactory<Program> host, Guid conv)
    {
        await using var scope = host.Services.CreateAsyncScope();
        return await scope.ServiceProvider.GetRequiredService<IEvidenceLog>().GetChainAsync(conv);
    }

    [Fact]
    public async Task TwoInstancesSharingDatabaseAndSecret_ServeIdenticalJwks_AndVerifyEachOthersEntries()
    {
        await using var a = Host();
        await using var b = Host();
        var conv = Guid.NewGuid();
        await AppendAsync(a, conv, 2);
        await AppendAsync(b, conv, 2);

        var ja = await FetchJwks(a);
        var jb = await FetchJwks(b);
        Assert.Single(ja);
        Assert.Equal(ja.Keys.OrderBy(k => k), jb.Keys.OrderBy(k => k));
        Assert.All(ja, p => Assert.Equal(p.Value.X, jb[p.Key].X));

        var chain = await ChainAsync(a, conv);
        Assert.Equal(4, chain.Count);
        Assert.True(EvidenceVerifier.Verify(chain, ja).Valid);
        Assert.True(EvidenceVerifier.Verify(chain, jb).Valid);
    }

    [Fact]
    public async Task Restart_KeepsEveryKid_RetiredOnesWithDate_AndOldEntriesStillVerify()
    {
        var conv = Guid.NewGuid();
        string firstKid;
        await using (var first = Host())
        {
            await AppendAsync(first, conv, 1);
            firstKid = (await FetchJwks(first)).Keys.Single();
            await first.Services.GetRequiredService<IEvidenceKeyStore>().RotateAsync(default);
            await AppendAsync(first, conv, 1);
            Assert.Equal(2, (await FetchJwks(first)).Count);
        }

        await using var restarted = Host();
        var jwks = await FetchJwks(restarted);
        Assert.Equal(2, jwks.Count);
        Assert.NotNull(jwks[firstKid].RetiredAt);
        Assert.Single(jwks.Values, k => k.RetiredAt is null);
        await AppendAsync(restarted, conv, 1);
        var chain = await ChainAsync(restarted, conv);
        Assert.Equal(3, chain.Count);
        Assert.Equal(2, chain.Select(e => e.Kid).Distinct().Count());
        Assert.True(EvidenceVerifier.Verify(chain, jwks).Valid);
    }

    [Fact]
    public async Task RotationOnOneInstance_IsVisibleOnTheOther()
    {
        await using var a = Host();
        await using var b = Host();
        await FetchJwks(a);
        var newKid = await a.Services.GetRequiredService<IEvidenceKeyStore>().RotateAsync(default);
        Assert.Equal(newKid, await b.Services.GetRequiredService<IEvidenceKeyStore>().GetActiveKidAsync(default));
        Assert.Equal(2, (await FetchJwks(b)).Count);
    }

    private sealed class ManualTime(DateTimeOffset start) : TimeProvider
    {
        public DateTimeOffset Now { get; set; } = start;
        public override DateTimeOffset GetUtcNow() => Now;
    }

    [Fact]
    public async Task RotateIfOlderThan_RotatesOnlyAgedKeys_AndActiveKidIsCachedBriefly()
    {
        await using var a = Host();
        await FetchJwks(a);
        var time = new ManualTime(DateTimeOffset.UtcNow);
        using var material = SecretEvidenceKeyMaterial.FromBase64(_master);
        var store = new DbEvidenceKeyStore(a.Services.GetRequiredService<IServiceScopeFactory>(), material, time);

        // The store sees the key the host provisioned: same database, same master, like a second replica.
        var first = await store.GetActiveKidAsync(default);
        Assert.Null(await store.RotateIfOlderThanAsync(TimeSpan.FromDays(90), default));
        Assert.Equal(first, await store.GetActiveKidAsync(default));

        time.Now = time.Now.AddDays(91);
        var rotated = await store.RotateIfOlderThanAsync(TimeSpan.FromDays(90), default);
        Assert.NotNull(rotated);
        Assert.NotEqual(first, rotated);
        Assert.Equal(rotated, await store.GetActiveKidAsync(default));
        Assert.Null(await store.RotateIfOlderThanAsync(TimeSpan.FromDays(90), default));
        Assert.Equal(2, (await store.GetPublicKeysAsync(default)).Count);

        // Another replica rotates: this one keeps the cached kid until the TTL ends, then follows.
        var other = await a.Services.GetRequiredService<IEvidenceKeyStore>().RotateAsync(default);
        Assert.Equal(rotated, await store.GetActiveKidAsync(default));
        time.Now = time.Now.AddMinutes(1);
        Assert.Equal(other, await store.GetActiveKidAsync(default));
    }

    [Fact]
    public async Task Database_HoldsOnlyPublicKeyMaterial()
    {
        await using var a = Host();
        await FetchJwks(a);
        await using var db = NewContext();
        var row = await db.EvidenceSigningKeys.AsNoTracking().SingleAsync();
        Assert.Equal(32, row.X.Length);
        Assert.Equal(32, row.Y.Length);
        // The table has no column that could hold a private scalar or a wrapped key.
        var columns = db.Model.FindEntityType(typeof(EvidenceSigningKey))!.GetProperties().Select(p => p.Name).Order().ToArray();
        Assert.Equal(["CreatedAt", "IsActive", "Kid", "RetiredAt", "X", "Y"], columns);
    }

    [Fact]
    public async Task StartupOutsideDevelopment_FailsWithoutConfiguredStore()
    {
        await using var host = Host("Production", new() { ["Evidence:KeyStore"] = "" });
        var ex = Assert.ThrowsAny<Exception>(() => host.Services.GetRequiredService<IEvidenceKeyStore>());
        Assert.Contains("Evidence:KeyStore", ex.ToString());
    }

    [Fact]
    public async Task SecretStore_WithoutMasterKey_FailsToStart()
    {
        await using var host = Host("Production", new() { ["Evidence:Secret:MasterKey"] = "" });
        var ex = Assert.ThrowsAny<Exception>(() => host.Services.GetRequiredService<IEvidenceKeyStore>());
        Assert.Contains("MasterKey", ex.ToString());
    }

    // ---- BCHAT-053: the private key does not belong to the stored public key ----

    private static string OtherMaster() => Convert.ToBase64String(RandomNumberGenerator.GetBytes(32));

    private DbEvidenceKeyStore Store(WebApplicationFactory<Program> host, IEvidenceKeyMaterial material, TimeProvider? time = null) =>
        new(host.Services.GetRequiredService<IServiceScopeFactory>(), material, time);

    private static (EvidenceKeyCheckService Service, EvidenceKeyMaterialTests.CapturingLoggerProvider Logs) Check(IEvidenceKeyStore store, EvidenceKeyStatus? status = null)
    {
        var logs = new EvidenceKeyMaterialTests.CapturingLoggerProvider();
        var sp = new ServiceCollection().AddSingleton(store).AddSingleton(status ?? new EvidenceKeyStatus()).AddLogging(b => b.AddProvider(logs)).AddSingleton<EvidenceKeyCheckService>().BuildServiceProvider();
        return (sp.GetRequiredService<EvidenceKeyCheckService>(), logs);
    }

    [Fact]
    public async Task ChangedMasterKey_IsReportedAtStart_AndNoEntryIsSignedUnderTheOldKid()
    {
        var conv = Guid.NewGuid();
        await using (var before = Host()) await AppendAsync(before, conv, 1);

        var logs = new EvidenceKeyMaterialTests.CapturingLoggerProvider();
        await using var plain = Host(master: OtherMaster());
        await using var changed = plain.WithWebHostBuilder(b => b.ConfigureServices(s => s.AddSingleton<ILoggerProvider>(logs)));
        using var client = changed.CreateClient(); // starts the host, and with it the check
        for (var i = 0; i < 300 && !logs.Entries.Any(e => e.Level == LogLevel.Critical); i++) await Task.Delay(100);

        var kid = (await FetchJwks(changed)).Keys.Single(); // still served, still the old public key
        Assert.Contains(logs.Entries, e => e.Level == LogLevel.Critical && e.Message.Contains(kid) && e.Message.Contains("does not belong"));
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => AppendAsync(changed, conv, 1));
        // The direct path (bundle signatures) is refused as well.
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => changed.Services.GetRequiredService<IEvidenceKeyStore>().SignAsync(kid, [1], default));
        Assert.Single(await ChainAsync(changed, conv));

        // The right master again: evidence goes on, and the whole chain verifies.
        await using var restored = Host();
        await AppendAsync(restored, conv, 1);
        var chain = await ChainAsync(restored, conv);
        Assert.Equal(2, chain.Count);
        Assert.True(EvidenceVerifier.Verify(chain, await FetchJwks(restored)).Valid);
    }

    [Fact]
    public async Task UnchangedKey_AndFirstStart_ReportNothing()
    {
        await using var host = Host(extra: new() { ["Evidence:RotationDays"] = "0" });
        var (service, logs) = Check(host.Services.GetRequiredService<IEvidenceKeyStore>());

        Assert.True(await service.CheckAsync(default)); // empty table
        await using (var db = NewContext()) Assert.False(await db.EvidenceSigningKeys.AnyAsync()); // the check provisions nothing
        await AppendAsync(host, Guid.NewGuid(), 1);
        Assert.True(await service.CheckAsync(default));
        Assert.Empty(logs.Entries);
    }

    [Fact]
    public async Task Mismatch_IsNeverRotatedAway_AndRetiringTheKidByHandRecovers()
    {
        var conv = Guid.NewGuid();
        await using var a = Host();
        await AppendAsync(a, conv, 1);
        var kid = await a.Services.GetRequiredService<IEvidenceKeyStore>().GetActiveKidAsync(default);

        var time = new ManualTime(DateTimeOffset.UtcNow.AddDays(91)); // the key is due for rotation
        using var material = SecretEvidenceKeyMaterial.FromBase64(OtherMaster());
        var wrong = Store(a, material, time);
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => wrong.RotateIfOlderThanAsync(TimeSpan.FromDays(90), default));
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => wrong.RotateAsync(default));
        await AppendAsync(a, conv, 1); // the replica with the right key still signs under the same kid
        Assert.Equal(kid, Assert.Single(await wrong.GetPublicKeysAsync(default)).Kid);

        // The runbook of k8s/README.md for a master that is lost.
        Assert.Equal(kid, await wrong.GetActiveKidAsync(default));
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => wrong.SignAsync(kid, [1], default));
        await using (var db = NewContext())
            Assert.Equal(1, await db.Database.ExecuteSqlRawAsync("""UPDATE "EvidenceSigningKeys" SET "IsActive" = false, "RetiredAt" = now() WHERE "IsActive" """));
        var fresh = await wrong.GetActiveKidAsync(default); // at once, not after the cache time
        Assert.NotEqual(kid, fresh);
        Assert.Equal(64, (await wrong.SignAsync(fresh, [1], default)).Length);
        Assert.Equal(2, (await wrong.GetPublicKeysAsync(default)).Count); // old entries keep their published key
    }

    [Fact]
    public async Task ReplicaWithAnotherMaster_RefusesTheKeyTheOtherRotatedIn()
    {
        await using var a = Host();
        await using var b = Host();
        var storeB = b.Services.GetRequiredService<IEvidenceKeyStore>();
        await AppendAsync(b, Guid.NewGuid(), 1);
        await storeB.EnsureActiveKeyMatchesAsync(default);

        // A replica from another rollout, holding another master, activates its own key.
        using var foreign = SecretEvidenceKeyMaterial.FromBase64(OtherMaster());
        var k = await foreign.CreateAsync(new HashSet<string>(), default);
        await using (var db = NewContext())
        {
            await db.EvidenceSigningKeys.ExecuteUpdateAsync(u => u.SetProperty(x => x.IsActive, false).SetProperty(x => x.RetiredAt, DateTimeOffset.UtcNow));
            db.EvidenceSigningKeys.Add(new EvidenceSigningKey { Kid = k.Kid, X = k.X, Y = k.Y, CreatedAt = DateTimeOffset.UtcNow, IsActive = true });
            await db.SaveChangesAsync();
        }
        var ex = await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => storeB.EnsureActiveKeyMatchesAsync(default));
        Assert.Equal(k.Kid, ex.Kid);
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(() => storeB.SignAsync(k.Kid, [1], default));
    }

    /// <summary>Fails while <see cref="Error"/> is set, like KMS or the network would.</summary>
    private sealed class FakeMaterial(IEvidenceKeyMaterial inner) : IEvidenceKeyMaterial
    {
        public Exception? Error { get; set; }
        public bool NoKey { get; set; }
        public bool Hang { get; set; }
        public bool CanCreate(IReadOnlySet<string> usedKids) => inner.CanCreate(usedKids);
        public Task<NewEvidenceKey> CreateAsync(IReadOnlySet<string> usedKids, CancellationToken ct) => inner.CreateAsync(usedKids, ct);
        public Task<NewEvidenceKey?> GetPublicAsync(string kid, CancellationToken ct) =>
            Hang ? new TaskCompletionSource<NewEvidenceKey?>().Task.WaitAsync(ct) : Error is not null ? Task.FromException<NewEvidenceKey?>(Error) : NoKey ? Task.FromResult<NewEvidenceKey?>(null) : inner.GetPublicAsync(kid, ct);
        public Task<byte[]> SignAsync(string kid, byte[] data, CancellationToken ct) => inner.SignAsync(kid, data, ct);
    }

    /// <summary>A key source whose key can be replaced behind the same kid, as a KMS alias can.</summary>
    private sealed class SwappableMaterial(IEvidenceKeyMaterial first) : IEvidenceKeyMaterial
    {
        public IEvidenceKeyMaterial Current { get; set; } = first;
        public bool CanCreate(IReadOnlySet<string> usedKids) => Current.CanCreate(usedKids);
        public Task<NewEvidenceKey> CreateAsync(IReadOnlySet<string> usedKids, CancellationToken ct) => Current.CreateAsync(usedKids, ct);
        public Task<NewEvidenceKey?> GetPublicAsync(string kid, CancellationToken ct) => Current.GetPublicAsync(kid, ct);
        public Task<byte[]> SignAsync(string kid, byte[] data, CancellationToken ct) => Current.SignAsync(kid, data, ct);
    }

    [Theory]
    [InlineData(true)] // the periodic check runs between the swap and the next entry
    [InlineData(false)] // no check: the signature itself is refused
    public async Task KeyReplacedBehindTheKidWhileRunning_IsReported_AndSignsNothing(bool checkFirst)
    {
        await using var a = Host();
        using var one = SecretEvidenceKeyMaterial.FromBase64(_master);
        using var two = SecretEvidenceKeyMaterial.FromBase64(OtherMaster());
        var material = new SwappableMaterial(one);
        var store = Store(a, material);
        var (service, logs) = Check(store);
        var conv = Guid.NewGuid();
        async Task AppendOneAsync() { await using var db = NewContext(); await new EvidenceLog(db, store).AppendAsync(conv, "message", new JsonObject()); }
        await AppendOneAsync();
        await service.CheckAsync(default);
        Assert.Empty(logs.Entries);

        material.Current = two;
        if (checkFirst)
        {
            await service.CheckAsync(default);
            Assert.Equal(LogLevel.Critical, Assert.Single(logs.Entries).Level);
        }
        await Assert.ThrowsAsync<EvidenceKeyMismatchException>(AppendOneAsync);
        Assert.True(await EvidenceKeyGuard.IsMismatchedAsync(store, default)); // payments

        material.Current = one;
        await AppendOneAsync();
        await using var read = NewContext();
        var log = new EvidenceLog(read, store);
        Assert.Equal(2, (await log.GetChainAsync(conv)).Count);
        Assert.True((await log.VerifyAsync(conv)).Valid);
    }

    [Fact]
    public async Task NoActiveKey_AndNoneThatCanBeActivated_StaysUnavailable_UntilAnUnusedIdIsAdded()
    {
        await using var a = Host(extra: new() { ["Evidence:RotationDays"] = "0" });
        var kms = DispatchProxy.Create<IAmazonKeyManagementService, EvidenceKeyMaterialTests.KmsStub>();
        var stub = (EvidenceKeyMaterialTests.KmsStub)(object)kms;
        using var first = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        using var second = ECDsa.Create(ECCurve.NamedCurves.nistP256);
        stub.Keys["alias/x"] = first;
        var store = Store(a, new KmsEvidenceKeyMaterial(kms, ["alias/x"]));
        var status = new EvidenceKeyStatus();
        var (service, logs) = Check(store, status);
        Assert.True(await service.CheckAsync(default)); // first start on an empty database
        Assert.Empty(logs.Entries);
        await store.GetActiveKidAsync(default);

        stub.Keys["alias/x"] = second;
        await service.CheckAsync(default);
        await using (var db = NewContext())
            await db.Database.ExecuteSqlRawAsync("""UPDATE "EvidenceSigningKeys" SET "IsActive" = false, "RetiredAt" = now() WHERE "IsActive" """);
        await service.CheckAsync(default);
        Assert.True(status.Mismatched);
        Assert.True(await EvidenceKeyGuard.IsMismatchedAsync(store, default));
        Assert.All(logs.Entries, e => Assert.Equal(LogLevel.Critical, e.Level));
        Assert.Contains("never used", logs.Entries[^1].Message);

        stub.Keys["alias/y"] = second;
        var next = Store(a, new KmsEvidenceKeyMaterial(kms, ["alias/x", "alias/y"]));
        await next.EnsureActiveKeyMatchesAsync(default);
        Assert.Equal(KmsEvidenceKeyMaterial.KidFor("alias/y"), await next.GetActiveKidAsync(default));
    }

    [Fact]
    public async Task KeySourceError_IsNotAMismatch_AndTheNextCheckDecides()
    {
        await using var a = Host();
        await AppendAsync(a, Guid.NewGuid(), 1);
        using var right = SecretEvidenceKeyMaterial.FromBase64(_master);
        var material = new FakeMaterial(right) { Error = new TimeoutException() };
        var store = Store(a, material);
        var (service, logs) = Check(store);

        Assert.False(await service.CheckAsync(default));
        Assert.False(await EvidenceKeyGuard.IsMismatchedAsync(store, default));
        Assert.Equal(LogLevel.Warning, Assert.Single(logs.Entries).Level);

        material.Error = null;
        Assert.True(await service.CheckAsync(default));
        Assert.Single(logs.Entries);
        Assert.Equal(64, (await store.SignAsync(await store.GetActiveKidAsync(default), [1], default)).Length);
    }

    [Fact]
    public async Task WhenTheKeyCannotBeCompared_AKnownMismatchStands_UntilACheckClearsIt()
    {
        await using var a = Host();
        await AppendAsync(a, Guid.NewGuid(), 1);
        using var right = SecretEvidenceKeyMaterial.FromBase64(_master);
        var material = new FakeMaterial(right) { Error = new TimeoutException() };
        var store = Store(a, material);
        var status = new EvidenceKeyStatus();
        var (service, _) = Check(store, status);
        Assert.False(await EvidenceKeyGuard.IsMismatchedAsync(store, default, status)); // unknown, and nothing known before

        (material.Error, material.NoKey) = (null, true);
        Assert.True(await EvidenceKeyGuard.IsMismatchedAsync(store, default, status));
        material.Error = new TimeoutException();
        Assert.True(await EvidenceKeyGuard.IsMismatchedAsync(store, default, status)); // unknown, but the mismatch is known
        Assert.False(await service.CheckAsync(default));
        Assert.True(status.Mismatched);

        (material.Error, material.NoKey) = (null, false);
        Assert.True(await service.CheckAsync(default));
        material.Error = new TimeoutException();
        Assert.False(await EvidenceKeyGuard.IsMismatchedAsync(store, default, status));
    }

    [Fact]
    public async Task DatabaseErrorAtStart_IsNotAMismatch()
    {
        var services = new ServiceCollection();
        services.AddScoped(_ => new ChatDbContext(new DbContextOptionsBuilder<ChatDbContext>().ConfigureNpgsql("Host=127.0.0.1;Port=1;Database=x;Username=x;Password=x;Timeout=2").Options));
        await using var sp = services.BuildServiceProvider();
        using var material = SecretEvidenceKeyMaterial.FromBase64(_master);
        var store = new DbEvidenceKeyStore(sp.GetRequiredService<IServiceScopeFactory>(), material);
        var (service, logs) = Check(store);

        Assert.False(await service.CheckAsync(default));
        Assert.False(await EvidenceKeyGuard.IsMismatchedAsync(store, default));
        Assert.Equal(LogLevel.Warning, Assert.Single(logs.Entries).Level);
    }

    [Fact]
    public async Task KeySourceWithoutTheActiveKid_IsAMismatch_AndItsEndIsReported()
    {
        await using var a = Host();
        await AppendAsync(a, Guid.NewGuid(), 1);
        using var right = SecretEvidenceKeyMaterial.FromBase64(_master);
        var material = new FakeMaterial(right) { NoKey = true }; // for example a KMS key id removed from the list
        var (service, logs) = Check(Store(a, material));

        Assert.True(await service.CheckAsync(default));
        Assert.Equal(LogLevel.Critical, Assert.Single(logs.Entries).Level);
        material.NoKey = false;
        Assert.True(await service.CheckAsync(default));
        Assert.Equal(LogLevel.Information, logs.Entries[^1].Level);
    }

    [Fact]
    public async Task HealthCheck_ShowsTheLastVerdict_AndNeverWaitsForTheKeySource()
    {
        await using var a = Host();
        await AppendAsync(a, Guid.NewGuid(), 1);
        using var right = SecretEvidenceKeyMaterial.FromBase64(_master);
        var material = new FakeMaterial(right) { NoKey = true };
        var status = new EvidenceKeyStatus();
        var (service, _) = Check(Store(a, material), status);
        async Task<HealthStatus> HealthAsync() => (await new EvidenceKeyHealthCheck(status).CheckHealthAsync(new HealthCheckContext())).Status;

        Assert.Equal(HealthStatus.Healthy, await HealthAsync());
        await service.CheckAsync(default);
        Assert.Equal(HealthStatus.Degraded, await HealthAsync());
        material.NoKey = false;
        await service.CheckAsync(default);
        Assert.Equal(HealthStatus.Healthy, await HealthAsync());

        // /health is the readiness probe: a key source that never answers must not take the pod out of service.
        using var never = SecretEvidenceKeyMaterial.FromBase64(_master);
        var hanging = new FakeMaterial(never) { Hang = true };
        await using var plain = Host();
        await using var host = plain.WithWebHostBuilder(b => b.ConfigureServices(s =>
        {
            s.RemoveAll<IEvidenceKeyStore>();
            s.AddSingleton<IEvidenceKeyStore>(Store(a, hanging));
            s.PostConfigure<HealthCheckServiceOptions>(o =>
            {
                foreach (var r in o.Registrations.Where(r => r.Name != "evidence-key").ToList()) o.Registrations.Remove(r); // no Redis in this test
                Assert.Single(o.Registrations);
            });
        }));
        using var client = host.CreateClient();
        var res = await client.GetAsync("http://chat.biatec.io/health").WaitAsync(TimeSpan.FromSeconds(8)); // the health cache would give up after 10
        Assert.Equal(HttpStatusCode.OK, res.StatusCode);
        Assert.Equal("Healthy", await res.Content.ReadAsStringAsync());
    }

    [Fact]
    public async Task TheApplicationsOwnConfirmService_RefusesWhileTheKeyIsWrong_AlsoWhenItCannotBeComparedAgain()
    {
        await using (var before = Host()) await AppendAsync(before, Guid.NewGuid(), 1);
        await using var host = Host(master: OtherMaster());
        await using var scope = host.Services.CreateAsyncScope();
        var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
        var now = DateTimeOffset.UtcNow;
        var tenant = TenantSeed.BiatecChat();
        var conv = new Conversation { Id = Guid.NewGuid(), TenantId = tenant.Id, OidcSub = "user-1", CreatedAt = now, LastMessageAt = now };
        var session = new ChatSession
        {
            Id = Guid.NewGuid(), ConversationId = conv.Id, Tier = SessionTier.Authenticated, TenantId = tenant.Id, OidcSub = "user-1",
            CreatedAt = now, LastActivityAt = now, AbsoluteExpiresAt = now.AddHours(8),
        };
        var preview = new ActionPreview { Id = Guid.NewGuid(), ConversationId = conv.Id, Capability = "wallet.transfer", CanonicalJson = "{}", ExpiresAt = now.AddMinutes(40), Status = ActionPreviewStatus.Proposed };
        var hash = new string('a', 64);
        db.AddRange(conv, session, preview, new ActionStep
        {
            Id = Guid.NewGuid(), PreviewId = preview.Id, Seq = 1, Kind = ActionStepKind.Sign, SubjectHash = hash, Network = "testnet",
            ExpiresAt = preview.ExpiresAt, Status = StepStatus.Pending,
        });
        await db.SaveChangesAsync();

        var r = await scope.ServiceProvider.GetRequiredService<Biatec.Chat.Api.Chat.Confirm.ConfirmService>()
            .ConfirmAsync(tenant, session, preview.Id, hash, "https://web.biatec.io", default);
        Assert.Equal(Biatec.Chat.Api.Chat.Confirm.ConfirmService.EvidenceUnavailableCode, r.ErrorCode);

        // The key source does not answer any more; the application still knows its verdict.
        using var right = SecretEvidenceKeyMaterial.FromBase64(_master);
        await using var throttled = host.WithWebHostBuilder(b => b.ConfigureServices(s =>
        {
            s.RemoveAll<IEvidenceKeyStore>();
            s.AddSingleton<IEvidenceKeyStore>(Store(host, new FakeMaterial(right) { Error = new TimeoutException() }));
        }));
        async Task<string?> ConfirmAgainAsync()
        {
            await using var again = throttled.Services.CreateAsyncScope();
            return (await again.ServiceProvider.GetRequiredService<Biatec.Chat.Api.Chat.Confirm.ConfirmService>()
                .ConfirmAsync(tenant, session, preview.Id, hash, "https://web.biatec.io", default)).ErrorCode;
        }
        throttled.Services.GetRequiredService<EvidenceKeyStatus>().Mismatched = true;
        Assert.Equal(Biatec.Chat.Api.Chat.Confirm.ConfirmService.EvidenceUnavailableCode, await ConfirmAgainAsync());
        throttled.Services.GetRequiredService<EvidenceKeyStatus>().Mismatched = false;
        Assert.NotEqual(Biatec.Chat.Api.Chat.Confirm.ConfirmService.EvidenceUnavailableCode, await ConfirmAgainAsync()); // past the gate
    }

    [Fact]
    public async Task EndpointThatNeedsASignature_AnswersA503()
    {
        var app = new Microsoft.AspNetCore.Builder.ApplicationBuilder(new ServiceCollection().AddLogging().AddProblemDetails().BuildServiceProvider());
        EvidenceKeyGuard.UseEvidenceKeyMismatchResponse(app);
        app.Use(_ => _ => throw new EvidenceKeyMismatchException("ev-1", "detail"));
        var ctx = new Microsoft.AspNetCore.Http.DefaultHttpContext { RequestServices = app.ApplicationServices };
        ctx.Response.Body = new MemoryStream();
        await app.Build()(ctx);
        Assert.Equal(503, ctx.Response.StatusCode);
        ctx.Response.Body.Position = 0;
        Assert.DoesNotContain("ev-1", await new StreamReader(ctx.Response.Body).ReadToEndAsync());
    }

    private sealed class SingleHostStore : ITenantStore
    {
        public Task<Tenant?> FindByHostAsync(string host, CancellationToken ct) =>
            Task.FromResult<Tenant?>(host == "chat.biatec.io" ? TenantSeed.BiatecChat() : null);
    }
}
