using System.Net;
using System.Net.Http.Json;
using Biatec.Chat.Api.Auth;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Consent;
using Biatec.Chat.Api.Data;
using Biatec.Chat.Api.Sessions;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Tools.Consent;
using Microsoft.AspNetCore.Hosting;
using Microsoft.AspNetCore.Mvc.Testing;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Configuration;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.IdentityModel.Tokens;
using Npgsql;
using ActionPreview = Biatec.Chat.Core.Data.ActionPreview;
using ActionPreviewStatus = Biatec.Chat.Core.Data.ActionPreviewStatus;
using ActionStep = Biatec.Chat.Core.Data.ActionStep;
using SessionTier = Biatec.Chat.Core.Data.SessionTier;

namespace Biatec.Chat.Tests.Consent;

/// <summary>POST /chat/previews/{id}/consent/stream while other requests change what it follows (T-258). Needs the docker-compose postgres.</summary>
public sealed class ConsentStreamEndpointTests : IAsyncLifetime
{
    private sealed class MemoryTenantStore(params Tenant[] tenants) : ITenantStore
    {
        public Task<Tenant?> FindByHostAsync(string host, CancellationToken ct) => Task.FromResult(tenants.FirstOrDefault(t => t.Host == host));
    }

    private sealed class AlwaysPending : ICibaTokenClient
    {
        public Task<CibaPollOutcome> PollAsync(Uri tokenEndpoint, string clientId, string clientSecret, string resource, string authReqId, CancellationToken ct = default) =>
            Task.FromResult<CibaPollOutcome>(new CibaPollOutcome.Pending());
    }

    private sealed class FakeMetadata : IOidcMetadataProvider
    {
        private const string Issuer = "https://oidc.example.test";
        public Task<OidcMetadata> GetAsync(CancellationToken ct) =>
            Task.FromResult(new OidcMetadata(Issuer, new Uri(Issuer + "/authorize"), new Uri(Issuer + "/token"), new Uri(Issuer + "/jwks")));
        public Task<IReadOnlyList<SecurityKey>> GetSigningKeysAsync(bool forceRefresh, CancellationToken ct) => Task.FromResult<IReadOnlyList<SecurityKey>>([]);
    }

    private sealed class FakeSecrets : ISecretResolver
    {
        public string Resolve(string secretRef) => "test-client-secret";
    }

    private static readonly string AdminCs = Environment.GetEnvironmentVariable("Postgres__AdminConnectionString")
        ?? "Host=127.0.0.1;Port=5432;Database=postgres;Username=biatec;Password=biatec-dev-only";

    private readonly string _dbName = "biatec_test_" + Guid.NewGuid().ToString("N");
    private string Cs => new NpgsqlConnectionStringBuilder(AdminCs) { Database = _dbName, Pooling = false }.ConnectionString;
    private WebApplicationFactory<Program> _factory = null!;

    public async Task InitializeAsync()
    {
        await AdminAsync($"CREATE DATABASE \"{_dbName}\"");
        await using (var db = NewContext()) await db.Database.MigrateAsync();
        _factory = new WebApplicationFactory<Program>().WithWebHostBuilder(b =>
        {
            b.UseEnvironment("Testing");
            b.ConfigureAppConfiguration((_, c) => c.AddInMemoryCollection(new Dictionary<string, string?>
            {
                ["Oidc:Issuer"] = "https://oidc.example.test",
                ["Oidc:McpResource"] = "https://mcp.example.test",
                ["Mcp:Endpoint"] = "https://mcp.example.test/mcp",
                ["Redis:ConnectionString"] = "127.0.0.1:1",
                ["Postgres:ConnectionString"] = Cs,
                ["Algod:Networks:testnet:Url"] = "https://algod.example.test",
                ["Kms:KeyId"] = "alias/test",
                ["Evidence:AllowEphemeralKeys"] = "true",
            }));
            b.ConfigureServices(s =>
            {
                s.RemoveAll<ITenantStore>();
                s.AddSingleton<ITenantStore>(new MemoryTenantStore(TenantSeed.BiatecChat()));
                s.RemoveAll<ICibaTokenClient>();
                s.AddSingleton<ICibaTokenClient>(new AlwaysPending());
                s.RemoveAll<IOidcMetadataProvider>();
                s.AddSingleton<IOidcMetadataProvider>(new FakeMetadata());
                s.RemoveAll<ISecretResolver>();
                s.AddSingleton<ISecretResolver>(new FakeSecrets());
                s.Configure<ConsentStreamOptions>(o => o.Interval = TimeSpan.FromMilliseconds(50));
            });
        });
    }

    public async Task DisposeAsync()
    {
        _factory.Dispose();
        await AdminAsync($"DROP DATABASE IF EXISTS \"{_dbName}\" WITH (FORCE)");
    }

    private static async Task AdminAsync(string sql)
    {
        await using var conn = new NpgsqlConnection(AdminCs);
        await conn.OpenAsync();
        await using var cmd = new NpgsqlCommand(sql, conn);
        await cmd.ExecuteNonQueryAsync();
    }

    private ChatDbContext NewContext() => new(new DbContextOptionsBuilder<ChatDbContext>().ConfigureNpgsql(Cs).Options);

    private static HttpRequestMessage Req(HttpMethod m, string path, string? cookie)
    {
        var r = new HttpRequestMessage(m, "http://chat.biatec.io" + path);
        if (m == HttpMethod.Post) r.Content = JsonContent.Create(new { });
        r.Headers.TryAddWithoutValidation("Origin", "https://web.biatec.io");
        r.Headers.TryAddWithoutValidation("X-Biatec-Chat", "1");
        r.Headers.TryAddWithoutValidation("X-Biatec-Client-Key", "biatec-web");
        if (cookie is not null) r.Headers.TryAddWithoutValidation("Cookie", $"{SessionPolicy.CookieName}={cookie}");
        return r;
    }

    /// <summary>A signed-in session whose preview is waiting for the phone.</summary>
    private async Task<(string Cookie, Guid PreviewId)> SeedAsync(HttpClient client)
    {
        var opened = await client.SendAsync(Req(HttpMethod.Get, "/session", null));
        var cookie = opened.Headers.GetValues("Set-Cookie").Single(x => x.StartsWith(SessionPolicy.CookieName + "="))[(SessionPolicy.CookieName.Length + 1)..].Split(';')[0];
        var sessionId = SessionService.IdFromToken(cookie);
        var previewId = Guid.NewGuid();
        await using (var db = NewContext())
        {
            await db.ChatSessions.Where(x => x.Id == sessionId).ExecuteUpdateAsync(u => u.SetProperty(x => x.Tier, SessionTier.Authenticated));
            var conv = (await db.ChatSessions.AsNoTracking().SingleAsync(x => x.Id == sessionId)).ConversationId;
            var exp = DateTimeOffset.UtcNow.AddMinutes(20);
            var step = new ActionStep { Id = Guid.NewGuid(), PreviewId = previewId, Seq = 0, Kind = ActionStepKind.Sign, SubjectHash = new('a', 64), Network = "algorand-testnet", ExpiresAt = exp, Status = StepStatus.AwaitingConsent };
            db.ActionPreviews.Add(new ActionPreview { Id = previewId, ConversationId = conv, Capability = "wallet.transfer", CanonicalJson = "{}", Status = ActionPreviewStatus.Confirmed, ExpiresAt = exp });
            db.ActionSteps.Add(step);
            db.ConsentRequests.Add(new ConsentRequest { Id = Guid.NewGuid(), StepId = step.Id, SubjectHash = step.SubjectHash, AuthReqId = "ar_1", BindingCode = "482193", ExpiresAt = exp, Status = ConsentStatus.Pending, PollIntervalSeconds = 1 });
            await db.SaveChangesAsync();
        }
        return (cookie, previewId);
    }

    /// <summary>Opens the stream of a consent that is waiting for the phone, applies the change after the first status, and returns the rest of the stream.</summary>
    private async Task<string> StreamAsync(Func<ChatDbContext, Task> change)
    {
        using var client = _factory.CreateClient();
        var (cookie, previewId) = await SeedAsync(client);

        using var cts = new CancellationTokenSource(TimeSpan.FromSeconds(20)); // the stream must end by itself well before this
        using var res = await client.SendAsync(Req(HttpMethod.Post, $"/chat/previews/{previewId}/consent/stream", cookie), HttpCompletionOption.ResponseHeadersRead, cts.Token);
        Assert.Equal(HttpStatusCode.OK, res.StatusCode);
        using var reader = new StreamReader(await res.Content.ReadAsStreamAsync(cts.Token));
        Assert.Equal("event: consent_status", await reader.ReadLineAsync(cts.Token));
        var first = await reader.ReadLineAsync(cts.Token);
        Assert.Contains("482193", first);
        Assert.Contains("\"state\":\"Pending\"", first);
        await using (var db = NewContext()) await change(db);
        return await reader.ReadToEndAsync(cts.Token);
    }

    // BCHAT-060: what the widget reads after it lost the answer to its confirm. Without the hash the endpoint answers as before.
    [Fact]
    public async Task Reconcile_WithTheGroupHash_AnswersForAnyStateOfTheStep()
    {
        using var client = _factory.CreateClient();
        var (cookie, previewId) = await SeedAsync(client);
        async Task<(HttpStatusCode Code, string Body)> ReconcileAsync(object? body)
        {
            var req = Req(HttpMethod.Post, $"/chat/previews/{previewId}/reconcile", cookie);
            req.Content = body is null ? null : JsonContent.Create(body);
            using var res = await client.SendAsync(req);
            return (res.StatusCode, await res.Content.ReadAsStringAsync());
        }
        var hash = new { groupHash = new string('a', 64) };

        var (code, text) = await ReconcileAsync(hash);
        Assert.Equal(HttpStatusCode.Accepted, code);
        Assert.Contains("\"status\":\"consent_pending\"", text);
        Assert.Contains("\"state\":\"Pending\"", text); // spelled as in the contract: the widget drops any other
        Assert.Contains("482193", text);

        await using (var db = NewContext())
        {
            await db.ConsentRequests.ExecuteDeleteAsync();
            await db.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Pending));
        }
        (code, text) = await ReconcileAsync(hash); // confirmed and being signed right now
        Assert.Equal(HttpStatusCode.Accepted, code);
        Assert.Contains("\"status\":\"in_progress\"", text);

        await using (var db = NewContext()) await db.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Proposed));
        (code, text) = await ReconcileAsync(hash);
        Assert.Equal(HttpStatusCode.OK, code);
        Assert.Contains("\"status\":\"awaiting_confirmation\"", text);

        Assert.Equal(HttpStatusCode.Conflict, (await ReconcileAsync(new { groupHash = new string('b', 64) })).Code);
        Assert.Equal(HttpStatusCode.BadRequest, (await ReconcileAsync(new { groupHash = "" })).Code);
        Assert.Equal(HttpStatusCode.BadRequest, (await ReconcileAsync(new { groupHash = " " })).Code);
        Assert.Equal(HttpStatusCode.Conflict, (await ReconcileAsync(new { })).Code);
        Assert.Equal(HttpStatusCode.Conflict, (await ReconcileAsync(null)).Code);
    }

    // BCHAT-057
    [Fact]
    public async Task ALogout_EndsAnOpenStream()
    {
        var rest = await StreamAsync(db => db.ChatSessions.ExecuteDeleteAsync());
        Assert.EndsWith("event: error\ndata: {\"error\":\"SignInRequired\",\"message\":\"Your session has ended. Please sign in again.\"}\n\n", rest);
        Assert.DoesNotContain("confirm_result", rest);
    }

    // Another follower claimed the step and never finished (a crash): the stream ends after a while, with no outcome claimed.
    [Fact]
    public async Task AStreamWhoseActionIsNeverFinished_EndsAfterAWhile_WithoutAResult()
    {
        var rest = await StreamAsync(async db =>
        {
            await db.ConsentRequests.ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentStatus.Approved).SetProperty(c => c.LastPolledAt, DateTimeOffset.UtcNow.AddMinutes(-10)));
            await db.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Signed));
        });
        Assert.Contains("\"state\":\"Approved\"", rest);
        Assert.DoesNotContain("confirm_result", rest);
        Assert.DoesNotContain("event: error", rest);
    }

    // BCHAT-048
    [Fact]
    public async Task AStreamWhoseActionLandedThroughAnotherTab_EndsWithTheStoredResultAndItsTxIds()
    {
        var rest = await StreamAsync(async db =>
        {
            await db.ConsentRequests.ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentStatus.Approved));
            await db.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Confirmed).SetProperty(s => s.TxIds, new[] { "TX1" }));
            await db.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Completed));
        });
        var result = rest[rest.IndexOf("event: confirm_result", StringComparison.Ordinal)..];
        Assert.Contains("\"status\":\"landed\"", result);
        Assert.Contains("\"txIds\":[\"TX1\"]", result);
    }
}
