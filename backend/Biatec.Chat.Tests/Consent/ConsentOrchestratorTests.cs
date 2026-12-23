using System.Net;
using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Algorand;
using Algorand.Algod.Model;
using Algorand.Algod.Model.Transactions;
using ActionPreview = Biatec.Chat.Core.Data.ActionPreview;
using ActionStep = Biatec.Chat.Core.Data.ActionStep;
using AgentMode = Biatec.Chat.Core.Data.AgentMode;
using ActionPreviewStatus = Biatec.Chat.Core.Data.ActionPreviewStatus;
using SessionTier = Biatec.Chat.Core.Data.SessionTier;
using Biatec.Chat.Api.Data;
using Biatec.Chat.Api.Auth;
using Biatec.Chat.Api.Auth.Elevation;
using Biatec.Chat.Api.Chat.Cancel;
using Biatec.Chat.Api.Chat.Confirm;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Consent;
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Consent;
using Microsoft.IdentityModel.Tokens;
using Biatec.Chat.Tools.Mcp;
using Biatec.Chat.Tools.Signing;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Logging;
using Microsoft.Extensions.Logging.Abstractions;
using Microsoft.Extensions.Options;
using Npgsql;
using AlgoEncoder = Algorand.Utils.Encoder;
using ConsentRequestStatus = Biatec.Chat.Core.Data.ConsentStatus;

namespace Biatec.Chat.Tests.Consent;

/// <summary>
/// The consent orchestrator (T-049) against an in-process mock of Biatec OIDC: the wallet sign endpoint answers the
/// step-up challenge until it is shown the elevated token, and the CIBA token endpoint speaks the wire format of the
/// consent protocol. Needs the docker-compose postgres. No network is touched.
/// </summary>
public sealed class ConsentOrchestratorTests : IAsyncLifetime
{
    private static readonly string AdminCs = Environment.GetEnvironmentVariable("Postgres__AdminConnectionString")
        ?? "Host=127.0.0.1;Port=5432;Database=postgres;Username=biatec;Password=biatec-dev-only";

    private const string Network = "algorand-testnet";
    private const string Issuer = "https://oidc.example.test";
    private const string Resource = "https://mcp.example.test";
    private const string AuthReqId = "ciba_8257c10231dd9b46e2f877484cf0b2a3";
    private const string ConsentToken = "consent_TOKEN_abc";

    private sealed class TestClock(DateTimeOffset start) : TimeProvider
    {
        public DateTimeOffset Now { get; set; } = start;
        public override DateTimeOffset GetUtcNow() => Now;
    }

    private sealed class MemoryVault : ITokenVault
    {
        public readonly Dictionary<string, TokenVaultEntry> Items = new();
        public Task PutAsync(string id, TokenVaultEntry e, CancellationToken ct = default) { Items[id] = e; return Task.CompletedTask; }
        public Task<TokenVaultEntry?> GetAsync(string id, CancellationToken ct = default) => Task.FromResult(Items.GetValueOrDefault(id));
        public Task DeleteAsync(string id, CancellationToken ct = default) { Items.Remove(id); return Task.CompletedTask; }
        public Task<string?> GetAccessTokenAsync(string id, CancellationToken ct = default) => Task.FromResult(Items.GetValueOrDefault(id)?.AccessToken);
    }

    /// <summary>Mock Biatec OIDC, wallet side: asks for consent until it is shown the elevated token.</summary>
    private sealed class MockWallet(Account account) : IWalletSigningClient
    {
        public readonly List<(string Bearer, WalletSignRequest Request)> Calls = [];
        public bool ThrowOnConsentToken;
        public Task<WalletSignOutcome> SignAsync(string bearer, WalletSignRequest request, CancellationToken ct = default)
        {
            Calls.Add((bearer, request));
            if (bearer == ConsentToken && ThrowOnConsentToken) throw new InvalidOperationException("boom");
            if (bearer != ConsentToken) return Task.FromResult<WalletSignOutcome>(new WalletSignOutcome.StepUp(AuthReqId, "483920", 300, 2));
            var signed = request.Transactions.Select(t => Convert.ToBase64String(AlgoEncoder.EncodeToMsgPackOrdered(Transaction.FromBase64String(t).Sign(account)))).ToList();
            return Task.FromResult<WalletSignOutcome>(new WalletSignOutcome.Signed(signed, "1200.00"));
        }
    }

    /// <summary>Mock Biatec OIDC, token side: POST /token with the CIBA grant, GET /consent/settings.</summary>
    private sealed class MockConsentServer : HttpMessageHandler
    {
        public string State = "pending"; // pending | approved | denied | code_failed | expired | slow_down
        public bool SettingsFail;
        public readonly List<Dictionary<string, string>> TokenRequests = [];
        public bool Redeemed;
        /// <summary>The consent_receipt of the approved token response: a real signed receipt (see ConsentTestKit).</summary>
        public string Receipt = "";
        /// <summary>What GET /consent/receipts/{auth_req_id} answers; null = 404 (not available).</summary>
        public string? DenialReceipt;
        public readonly List<(string Path, string? Bearer)> ReceiptRequests = [];

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            var url = request.RequestUri!;
            Assert.Equal(Issuer, url.GetLeftPart(UriPartial.Authority));
            if (url.AbsolutePath.StartsWith("/consent/receipts/", StringComparison.Ordinal))
            {
                ReceiptRequests.Add((url.AbsolutePath, request.Headers.Authorization?.Parameter));
                return DenialReceipt is null ? new HttpResponseMessage(HttpStatusCode.NotFound) : Json(200, DenialReceipt);
            }
            if (url.AbsolutePath == "/consent/settings")
            {
                Assert.Equal("Bearer", request.Headers.Authorization!.Scheme);
                return SettingsFail ? new HttpResponseMessage(HttpStatusCode.NotFound)
                    : Json(200, "{\"threshold_eur\":\"250.00\",\"device_enrolled\":true,\"device_active\":true,\"client\":{\"always_ask\":false,\"paused_until\":null,\"cooling_off_until\":null,\"first_use\":false}}");
            }
            Assert.Equal("/token", url.AbsolutePath);
            var form = System.Web.HttpUtility.ParseQueryString(await request.Content!.ReadAsStringAsync(ct));
            var f = form.AllKeys.ToDictionary(k => k!, k => form[k]!);
            TokenRequests.Add(f);
            if (f["client_id"] != "biatec-chat" || f["client_secret"] != "test-client-secret") return Json(401, "{\"error\":\"invalid_client\"}");
            if (f["grant_type"] != "urn:openid:params:grant-type:ciba" || f["auth_req_id"] != AuthReqId || f["resource"] != Resource) return Json(400, "{\"error\":\"invalid_grant\"}");
            if (Redeemed) return Json(400, "{\"error\":\"invalid_grant\"}");
            switch (State)
            {
                case "pending": return Json(400, "{\"error\":\"authorization_pending\"}");
                case "slow_down": return Json(400, "{\"error\":\"slow_down\"}");
                case "denied": return Json(400, "{\"error\":\"access_denied\"}");
                case "code_failed": return Json(400, "{\"error\":\"access_denied\",\"reason\":\"code_failed\"}");
                case "expired": return Json(400, "{\"error\":\"expired_token\"}");
                default:
                    Redeemed = true;
                    return Json(200, "{\"access_token\":\"" + ConsentToken + "\",\"token_type\":\"Bearer\",\"expires_in\":300,\"scope\":\"openid sign\",\"consent_receipt\":" + Receipt + "}");
            }
        }

        private static HttpResponseMessage Json(int status, string body) => new((HttpStatusCode)status) { Content = new StringContent(body, Encoding.UTF8, "application/json") };
    }

    private sealed class FakeMetadata : IOidcMetadataProvider
    {
        /// <summary>Simulates a rotation: the cached keys do not hold the signing key until a refresh is forced.</summary>
        public bool HideKeysUntilRefresh;
        public bool Unavailable;
        public int Refreshes;
        public Task<OidcMetadata> GetAsync(CancellationToken ct) =>
            Task.FromResult(new OidcMetadata(Issuer, new Uri(Issuer + "/authorize"), new Uri(Issuer + "/token"), new Uri(Issuer + "/jwks")));
        public Task<IReadOnlyList<SecurityKey>> GetSigningKeysAsync(bool forceRefresh, CancellationToken ct)
        {
            if (Unavailable) throw new OidcException("down");
            if (forceRefresh) Refreshes++;
            if (HideKeysUntilRefresh && !forceRefresh) return Task.FromResult<IReadOnlyList<SecurityKey>>([]);
            return Task.FromResult<IReadOnlyList<SecurityKey>>(new JsonWebKeySet(File.ReadAllText(Path.Combine(ConsentTestKit.VectorsDir(), "jwks.json"))).GetSigningKeys().ToList());
        }
    }

    private sealed class FakeSecrets : ISecretResolver
    {
        public string Resolve(string secretRef) => "test-client-secret";
    }

    private sealed class FakeMcp : IBiatecMcpClient
    {
        public readonly List<string> Submits = [];
        public bool SubmitFails;
        public Func<Task>? DuringSubmit;
        public async Task<McpToolResult> SubmitTransactionToBlockchainAsync(McpCallContext ctx, string network, string signedTransactionBase64, CancellationToken ct = default)
        {
            Submits.Add(signedTransactionBase64);
            if (DuringSubmit is not null) await DuringSubmit();
            return new McpToolResult(SubmitFails, "", null);
        }
        public Task<IReadOnlyList<McpToolInfo>> GetToolsAsync(McpCallContext ctx, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> ListAlgorandAddressesAsync(McpCallContext ctx, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> GetCryptoAddressAsync(McpCallContext ctx, string network, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> GetCryptoBalanceAsync(McpCallContext ctx, string network, string address, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> CreatePaymentTransactionAsync(McpCallContext ctx, string network, string sender, string receiver, string amount, ulong? assetId = null, string? note = null, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> CreateOptInTransactionAsync(McpCallContext ctx, string network, string address, ulong assetId, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> CreateBitcoinTransactionAsync(McpCallContext ctx, string network, string sender, string receiver, string amountBtc, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<McpToolResult> CreateSwapTransactionAsync(McpCallContext ctx, string network, string address, ulong fromAssetId, ulong toAssetId, string amount, string? slippage = null, CancellationToken ct = default) => throw new NotSupportedException();
    }

    private sealed class FakeConfirmer : ITransactionConfirmer
    {
        public Task<TxConfirmation> WaitAsync(string network, string txId, ulong lastValid, CancellationToken ct = default) =>
            Throws ? throw new HttpRequestException("algod down") : Task.FromResult(new TxConfirmation(TxConfirmationState.Confirmed, 4242));
        public bool Throws;
    }

    private sealed class FakeEvidence : IEvidenceLog
    {
        public readonly List<(string Kind, JsonObject Payload)> Entries = [];
        public Task<EvidenceEntry> AppendAsync(Guid conversationId, string kind, JsonObject payload, string? anchorRef = null, CancellationToken ct = default)
        {
            Entries.Add((kind, payload));
            return Task.FromResult(new EvidenceEntry());
        }
        public Task<bool> DeletePayloadAsync(Guid conversationId, long seq, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<int> DeleteAllPayloadsAsync(Guid conversationId, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<IReadOnlyList<EvidenceEntry>> GetChainAsync(Guid conversationId, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<EvidenceVerification> VerifyAsync(Guid conversationId, CancellationToken ct = default) => throw new NotSupportedException();
    }

    private readonly string _dbName = "biatec_test_" + Guid.NewGuid().ToString("N");
    private readonly TestClock _clock = new(new DateTimeOffset(2026, 10, 19, 12, 0, 0, TimeSpan.Zero));
    private readonly Account _user = new();
    private readonly MemoryVault _vault = new();
    private readonly FakeMcp _mcp = new();
    private readonly FakeConfirmer _confirmer = new();
    private readonly FakeEvidence _evidence = new();
    private readonly MockConsentServer _server = new();
    private readonly FakeMetadata _metadata = new();
    private readonly ConsentOptions _consentOptions = new();
    private GroupedTransactions _group = null!;
    private MockWallet _wallet = null!;
    private Tenant _tenant = null!;
    private ChatSession _session = null!;

    private ChatDbContext NewContext()
    {
        var cs = new NpgsqlConnectionStringBuilder(AdminCs) { Database = _dbName, Pooling = false }.ConnectionString;
        return new ChatDbContext(new DbContextOptionsBuilder<ChatDbContext>().ConfigureNpgsql(cs).Options);
    }

    private async Task AdminAsync(string sql)
    {
        await using var conn = new NpgsqlConnection(AdminCs);
        await conn.OpenAsync();
        await using var cmd = new NpgsqlCommand(sql, conn);
        await cmd.ExecuteNonQueryAsync();
    }

    public async Task InitializeAsync()
    {
        _wallet = new MockWallet(_user);
        _group = AlgorandGroup.Ensure([Pay(_user.Address)]);
        await AdminAsync($"CREATE DATABASE \"{_dbName}\"");
        await using var db = NewContext();
        await db.Database.MigrateAsync();
        _tenant = Biatec.Chat.Api.Tenancy.TenantSeed.BiatecChat();
        db.Tenants.Add(_tenant);
        var conv = new Conversation { Id = Guid.NewGuid(), TenantId = _tenant.Id, OidcSub = "user-1", CreatedAt = _clock.Now, LastMessageAt = _clock.Now };
        _session = new ChatSession
        {
            Id = Guid.NewGuid(), ConversationId = conv.Id, Tier = SessionTier.Authenticated, TenantId = _tenant.Id, OidcSub = "user-1",
            CreatedAt = _clock.Now, LastActivityAt = _clock.Now, AbsoluteExpiresAt = _clock.Now.AddHours(8),
        };
        db.Conversations.Add(conv);
        db.ChatSessions.Add(_session);
        await db.SaveChangesAsync();
        SetReceipt(_ => { });
        _vault.Items[_session.Id.ToString("N")] = new TokenVaultEntry
        {
            AccessToken = "ACCESS-TOKEN-SECRET", AccessExpiresAt = _clock.Now.AddMinutes(10), RefreshToken = "REFRESH-TOKEN-SECRET",
            Scopes = ["openid", "sign"], AbsoluteExpiresAt = _session.AbsoluteExpiresAt,
        };
    }

    public async Task DisposeAsync() => await AdminAsync($"DROP DATABASE IF EXISTS \"{_dbName}\" WITH (FORCE)");

    private static PaymentTransaction Pay(Address sender, ulong amount = 5_000_000) => new()
    {
        Sender = sender,
        Receiver = new Address("KV2XGKMXGYJ6PWYQA5374BYIQBL3ONRMSIARPCFCJEAMAHQEVYPB7PL3KU"),
        Amount = amount, Fee = 1000, FirstValid = 710399, LastValid = 711399,
        GenesisId = "testnet-v1.0",
        GenesisHash = new Digest(Convert.FromBase64String("SGO1GKSzyE7IEPItTxCByw9x8FmnrCDexi9/cOUJOiI=")),
        Note = Encoding.UTF8.GetBytes("t"),
    };

    private async Task<(GroupedTransactions Group, Guid PreviewId)> BuildPreviewAsync()
    {
        var group = _group;
        await using var db = NewContext();
        var snap = await new ActionPreviewService(db, _clock).CreateAsync(new NewPreviewSpec(_session.ConversationId, "wallet.transfer", "{\"intent\":\"send\"}",
        [
            new NewStepSpec(ActionStepKind.Sign, group.GroupHash, _clock.Now.AddSeconds(1500), UnsignedGroup: JsonSerializer.Serialize(group.ToBase64()),
                SenderAddress: _user.Address.EncodeAsString(), Network: Network),
        ]));
        return (group, snap.Preview.Id);
    }

    private ConfirmService NewConfirm(ChatDbContext db) =>
        new(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _wallet, _mcp, _confirmer, _evidence, _clock,
            NullLogger<ConfirmService>.Instance);

    private ConsentReceiptService NewReceipts() =>
        new(_metadata, new ConsentReceiptClient(new HttpClient(_server)), _vault, Options.Create(new OidcOptions { Issuer = Issuer, McpResource = Resource }),
            Options.Create(_consentOptions), _clock, NullLogger<ConsentReceiptService>.Instance);

    private ConsentOrchestrator NewOrchestrator(ChatDbContext db) =>
        new(db, NewConfirm(db), new CibaTokenClient(new HttpClient(_server)), _metadata, new FakeSecrets(),
            Options.Create(new OidcOptions { Issuer = Issuer, McpResource = Resource }), _evidence, _clock, NullLogger<ConsentOrchestrator>.Instance, NewReceipts());

    /// <summary>What a genuine phone signs for the previewed group: a valid 1.1 approval by the approval key, for this tenant, session and origin.</summary>
    private ReceiptSpec SpecFor(GroupedTransactions group) => new()
    {
        Sub = "user-1", AuthReqId = AuthReqId, ClientEntityId = _tenant.OidcClientId, BindingCode = "483920",
        Expiry = _clock.Now.AddHours(1).ToUnixTimeSeconds(), IssuedAt = _clock.Now.ToUnixTimeSeconds() - 30,
        GroupHash = ConsentReceiptVerifier.GroupHash(Convert.FromHexString(group.GroupHash)), Network = Network, Sender = _user.Address.EncodeAsString(),
        Origin = ConfirmService.BackendOrigin(_tenant), Issuer = Issuer,
    };

    /// <summary>The receipt the mock answers an approval with, as the genuine one altered by <paramref name="tweak"/>.</summary>
    private string SetReceipt(Action<ReceiptSpec> tweak) => _server.Receipt = ConsentTestKit.Build(SpecFor(_group).With(tweak));

    private string SetDenial(string decision, Action<ReceiptSpec>? tweak = null) => _server.DenialReceipt = ConsentTestKit.Build(SpecFor(_group).With(s =>
    {
        s.Decision = decision; s.BindingCode = decision == "deny" ? "" : "000000"; s.DeviceKey = decision == "deny" ? "presence" : "device";
        tweak?.Invoke(s);
    }));

    private async Task<ConfirmResult> ConfirmAsync(Guid previewId, string groupHash)
    {
        await using var db = NewContext();
        return await NewConfirm(db).ConfirmAsync(_tenant, _session, previewId, groupHash, Biatec.Chat.Api.Chat.Confirm.ConfirmService.BackendOrigin(_tenant), CancellationToken.None);
    }

    /// <summary>One poll of the consent. A real stream waits the poll interval between polls (the orchestrator enforces it), so the clock moves on first.</summary>
    private async Task<ConsentAdvance> AdvanceAsync(Guid previewId, int? afterSeconds = null)
    {
        await using var db = NewContext();
        // Default: one poll interval (plus a second) after the last poll, as a real stream waits. 0 polls again at once.
        var interval = await db.ConsentRequests.AsNoTracking().Select(c => (int?)c.PollIntervalSeconds).FirstOrDefaultAsync() ?? 0;
        _clock.Now = _clock.Now.AddSeconds(afterSeconds ?? interval + 1);
        return await NewOrchestrator(db).AdvanceAsync(_tenant, _session, previewId, CancellationToken.None);
    }

    private async Task<(ActionPreview Preview, ActionStep Step, ConsentRequest Consent)> LoadAsync(Guid previewId)
    {
        await using var db = NewContext();
        return (await db.ActionPreviews.AsNoTracking().SingleAsync(p => p.Id == previewId), await db.ActionSteps.AsNoTracking().SingleAsync(s => s.PreviewId == previewId),
            await db.ConsentRequests.AsNoTracking().SingleAsync());
    }

    [Fact]
    public async Task Poll_interval_is_kept_and_slow_down_adds_five_seconds_up_to_the_cap()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        Assert.Equal(2, (await LoadAsync(b.PreviewId)).Item3.PollIntervalSeconds); // what the step-up returned

        var pending = await AdvanceAsync(b.PreviewId);
        Assert.Equal(TimeSpan.FromSeconds(2), pending.PollAfter);

        _server.State = "slow_down";
        var slower = await AdvanceAsync(b.PreviewId);
        Assert.Equal(ConsentState.Pending, slower.Status.State);
        Assert.Equal(TimeSpan.FromSeconds(7), slower.PollAfter);
        Assert.Equal(7, (await LoadAsync(b.PreviewId)).Item3.PollIntervalSeconds); // kept: a new stream starts slow too

        // Back to pending: the raised interval stays. slow_down never goes past the cap (the window is stretched so it does not run out first).
        _server.State = "pending";
        Assert.Equal(TimeSpan.FromSeconds(7), (await AdvanceAsync(b.PreviewId)).PollAfter);
        await using (var db = NewContext())
            await db.ConsentRequests.ExecuteUpdateAsync(u => u.SetProperty(c => c.ExpiresAt, _clock.Now.AddDays(1)));
        _server.State = "slow_down";
        for (var i = 0; i < 20; i++) await AdvanceAsync(b.PreviewId);
        Assert.Equal(ConsentOrchestrator.MaxPollIntervalSeconds, (await LoadAsync(b.PreviewId)).Item3.PollIntervalSeconds);
    }

    [Fact]
    public async Task Polls_closer_together_than_the_interval_never_reach_the_token_endpoint()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await AdvanceAsync(b.PreviewId); // polls: the first slot
        var polls = _server.TokenRequests.Count;

        // A second tab, a reconnected stream or the plain poll endpoint right after: answered from the stored state, not by Biatec OIDC.
        var early = await AdvanceAsync(b.PreviewId, afterSeconds: 0);
        Assert.Equal(ConsentState.Pending, early.Status.State);
        Assert.Equal(TimeSpan.FromSeconds(2), early.PollAfter);
        var early2 = await AdvanceAsync(b.PreviewId, afterSeconds: 1);
        Assert.Equal(TimeSpan.FromSeconds(1), early2.PollAfter); // 2 s interval, 1 s since the poll
        Assert.Equal(polls, _server.TokenRequests.Count);

        // An approval that is already waiting is only seen once the interval has passed.
        _server.State = "approved";
        Assert.Equal(ConsentState.Pending, (await AdvanceAsync(b.PreviewId, afterSeconds: 0)).Status.State);
        Assert.Equal(ConsentState.Approved, (await AdvanceAsync(b.PreviewId, afterSeconds: 2)).Status.State);
    }

    /// <summary>A consent stream: one DbContext and the session and tenant it was opened with, for every poll. The clock moves one interval on first.</summary>
    private async Task<ConsentAdvance> StreamPollAsync(ConsentOrchestrator stream, Guid previewId, int seconds = 8)
    {
        _clock.Now = _clock.Now.AddSeconds(seconds);
        return await stream.AdvanceAsync(_tenant, _session, previewId, CancellationToken.None);
    }

    // BCHAT-061
    [Fact]
    public async Task SlowDown_StaysInForce_ForTheRestOfTheStream()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        var stream = NewOrchestrator(db);
        Assert.Equal(TimeSpan.FromSeconds(2), (await StreamPollAsync(stream, b.PreviewId)).PollAfter);
        _server.State = "slow_down";
        Assert.Equal(TimeSpan.FromSeconds(7), (await StreamPollAsync(stream, b.PreviewId)).PollAfter);
        _server.State = "pending";
        Assert.Equal(TimeSpan.FromSeconds(7), (await StreamPollAsync(stream, b.PreviewId)).PollAfter);
        // Asked again after the old interval: answered from the stored state, Biatec OIDC is not polled.
        var polls = _server.TokenRequests.Count;
        Assert.Equal(TimeSpan.FromSeconds(4), (await StreamPollAsync(stream, b.PreviewId, 3)).PollAfter);
        Assert.Equal(polls, _server.TokenRequests.Count);
        // A slow_down another follower received counts here too.
        _server.State = "slow_down";
        Assert.Equal(TimeSpan.FromSeconds(12), (await AdvanceAsync(b.PreviewId)).PollAfter);
        _server.State = "pending";
        Assert.Equal(TimeSpan.FromSeconds(4), (await StreamPollAsync(stream, b.PreviewId)).PollAfter);
    }

    // BCHAT-048: two followers of one consent. The one that did not sign reports the stored outcome, before and after the consent window.
    [Theory]
    [InlineData(StepStatus.Confirmed, ConfirmOutcome.Landed, "landed")]
    [InlineData(StepStatus.Submitted, ConfirmOutcome.Submitted, "submitted")]
    public async Task AFollowerThatDidNotSign_GetsTheStoredOutcomeWithItsTxIds_AndNeverExpiresIt(StepStatus stored, ConfirmOutcome outcome, string wire)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        var stream = NewOrchestrator(db);
        Assert.False((await StreamPollAsync(stream, b.PreviewId)).Terminal);

        _server.State = "approved";
        Assert.Equal(ConfirmOutcome.Landed, (await AdvanceAsync(b.PreviewId)).Result!.Outcome);
        if (stored == StepStatus.Submitted) // broadcast, not yet seen on chain
            await using (var other = NewContext())
            {
                await other.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Submitted));
                await other.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.InProgress));
            }
        var before = await LoadAsync(b.PreviewId);
        var recorded = _evidence.Entries.Count;

        foreach (var seconds in new[] { 8, 400 })
        {
            var r = await StreamPollAsync(stream, b.PreviewId, seconds);
            if (stored == StepStatus.Submitted && seconds < ConsentOrchestrator.SettleWait.TotalSeconds)
            {
                Assert.False(r.Terminal); // not an outcome yet: the follower that submits may still learn more
                Assert.Null(r.Result);
                continue;
            }
            Assert.True(r.Terminal);
            Assert.Equal(ConsentState.Approved, r.Status.State);
            Assert.Null(r.Status.BindingCode);
            Assert.Equal(outcome, r.Result!.Outcome);
            Assert.Equal(b.Group.TxIds, r.Result.TxIds);
            Assert.Null(r.Result.ErrorCode);
            Assert.Equal(wire, ConsentEndpoints.ToResponse(r.Result).Status);
        }
        var after = await LoadAsync(b.PreviewId);
        Assert.Equal(stored, after.Step.Status);
        Assert.Equal(before.Preview.Status, after.Preview.Status);
        Assert.Equal(ConsentRequestStatus.Approved, after.Consent.Status);
        Assert.Equal(recorded, _evidence.Entries.Count);
        Assert.Single(_mcp.Submits);
    }

    // The window is found elapsed by several followers at once: one ends the consent, the others report what it stored, one evidence entry.
    [Fact]
    public async Task ManyFollowersAtTheEndOfTheWindow_EndTheConsentOnce()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _clock.Now = _clock.Now.AddSeconds(301);
        var all = await Task.WhenAll(Enumerable.Range(0, 6).Select(_ => Task.Run(async () =>
        {
            await using var db = NewContext();
            return await NewOrchestrator(db).AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None);
        })));
        Assert.All(all, r => { Assert.Equal(ConsentState.TimedOut, r.Status.State); Assert.Equal("consent_expired", r.Result!.ErrorCode); });
        Assert.Single(_evidence.Entries, e => e.Kind == "consent_expired");
        Assert.Equal(StepStatus.Expired, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    // While another follower is signing there is no outcome yet: approved, not the end of the stream, and nothing is expired under it.
    [Fact]
    public async Task WhileAnotherFollowerIsSigning_TheStreamKeepsWaiting()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using (var other = NewContext())
        {
            await other.ConsentRequests.ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentRequestStatus.Approved).SetProperty(c => c.LastPolledAt, _clock.Now.AddSeconds(299)));
            await other.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Signed));
        }
        var r = await AdvanceAsync(b.PreviewId, afterSeconds: 301);
        Assert.Equal(ConsentState.Approved, r.Status.State);
        Assert.Null(r.Result);
        Assert.False(r.Terminal);
        Assert.Equal(StepStatus.Signed, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "consent_expired");
    }

    // Submitted is stored before the group is handed on: a follower is not told "submitted" with an id that will never exist.
    [Fact]
    public async Task AFollowerDuringASubmissionThatIsRefused_IsNeverToldItWasSubmitted()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        var follower = NewOrchestrator(db);
        ConsentAdvance? during = null;
        _mcp.SubmitFails = true;
        _mcp.DuringSubmit = async () => during = await follower.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None);
        _server.State = "approved";
        Assert.Equal("submit_failed", (await AdvanceAsync(b.PreviewId)).Result!.ErrorCode);

        Assert.Equal(ConsentState.Approved, during!.Status.State);
        Assert.Null(during.Result);
        Assert.False(during.Terminal);
        var after = await StreamPollAsync(follower, b.PreviewId);
        Assert.True(after.Terminal);
        Assert.Equal("action_failed", after.Result!.ErrorCode);
        Assert.Empty(after.Result.TxIds);
    }

    // Tracking fails after the group was handed on: the caller that did the work is told so at once, nobody else is settling it.
    [Fact]
    public async Task AResumeThatThrowsAfterTheSubmit_ReportsSubmittedWithItsTxIds()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _confirmer.Throws = true;
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);
        Assert.Single(_mcp.Submits);
        Assert.True(r.Terminal);
        Assert.Equal(ConfirmOutcome.Submitted, r.Result!.Outcome);
        Assert.Equal(b.Group.TxIds, r.Result.TxIds);
        Assert.Equal(StepStatus.Submitted, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "consent_expired");
    }

    // The widget asks a last time 10 seconds after the consent window: a transaction that may still land is never held back from that poll.
    [Fact]
    public async Task ALateApprovalLeftSubmitted_IsReportedToTheLastPollAfterTheWindow()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        var end = (await LoadAsync(b.PreviewId)).Consent.ExpiresAt;
        _clock.Now = end.AddSeconds(-30);
        _confirmer.Throws = true;
        _server.State = "approved";
        await AdvanceAsync(b.PreviewId, afterSeconds: 0);

        Assert.False((await AdvanceAsync(b.PreviewId, afterSeconds: 10)).Terminal); // another follower, inside the window: still being settled
        _clock.Now = end.AddSeconds(10);
        var last = await AdvanceAsync(b.PreviewId, afterSeconds: 0);
        Assert.True(last.Terminal);
        Assert.Equal(ConfirmOutcome.Submitted, last.Result!.Outcome);
        Assert.Equal(b.Group.TxIds, last.Result.TxIds);
    }

    // The denial is claimed first and its receipt fetched before the step ends: a follower in between waits for the result, but not for ever.
    [Fact]
    public async Task AFollowerWhileADenialIsBeingEnded_WaitsForItsResult()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using (var other = NewContext())
            await other.ConsentRequests.ExecuteUpdateAsync(u => u.SetProperty(c => c.Status, ConsentRequestStatus.Denied).SetProperty(c => c.LastPolledAt, _clock.Now));
        await using var db = NewContext();
        var follower = NewOrchestrator(db);
        var during = await StreamPollAsync(follower, b.PreviewId, 3);
        Assert.Equal(ConsentState.Denied, during.Status.State);
        Assert.Null(during.Result);
        Assert.False(during.Terminal);

        // The follower that was ending it never finished: denied is still true, and the stream ends.
        var late = await StreamPollAsync(follower, b.PreviewId, 200);
        Assert.Equal(ConsentState.Denied, late.Status.State);
        Assert.True(late.Terminal);

        await using (var other = NewContext())
            await other.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Cancelled));
        Assert.Equal("consent_denied", (await StreamPollAsync(follower, b.PreviewId, 3)).Result!.ErrorCode);
    }

    /// <summary>Runs something in another request while the CIBA poll is on its way.</summary>
    private sealed class DuringPoll(ICibaTokenClient inner, Func<Task> meanwhile) : ICibaTokenClient
    {
        public async Task<CibaPollOutcome> PollAsync(Uri tokenEndpoint, string clientId, string clientSecret, string resource, string authReqId, CancellationToken ct = default)
        {
            var r = await inner.PollAsync(tokenEndpoint, clientId, clientSecret, resource, authReqId, ct);
            await meanwhile();
            return r;
        }
    }

    private async Task<CancelOutcome> CancelAsync(Guid previewId, string groupHash)
    {
        await using var db = NewContext();
        return (await new CancelService(db, _clock, NullLogger<CancelService>.Instance).CancelAsync(_session, previewId, groupHash, CancellationToken.None)).Outcome;
    }

    // BCHAT-048, the lesser variant: the cancel wins, then the poll's answer arrives. It stays cancelled, with no false "expired" or "denied".
    [Theory]
    [InlineData("approved")]
    [InlineData("denied")]
    [InlineData("expired")]
    [InlineData("pending")]
    public async Task ACancelDuringThePoll_StaysCancelled_WhateverThePollAnswers(string answer)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _server.State = answer;
        var cancelled = CancelOutcome.NotFound;
        await using var db = NewContext();
        var orchestrator = new ConsentOrchestrator(db, NewConfirm(db), new DuringPoll(new CibaTokenClient(new HttpClient(_server)), async () => cancelled = await CancelAsync(b.PreviewId, b.Group.GroupHash)),
            _metadata, new FakeSecrets(), Options.Create(new OidcOptions { Issuer = Issuer, McpResource = Resource }), _evidence, _clock, NullLogger<ConsentOrchestrator>.Instance, NewReceipts());
        var r = await orchestrator.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None);

        Assert.Equal(CancelOutcome.Cancelled, cancelled);
        Assert.Equal(ConsentState.Denied, r.Status.State);
        Assert.Equal("action_cancelled", r.Result!.ErrorCode);
        var (preview, step, consent) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Cancelled, step.Status);
        Assert.Equal(ActionPreviewStatus.Cancelled, preview.Status);
        Assert.Equal(ConsentRequestStatus.Cancelled, consent.Status);
        Assert.Single(_wallet.Calls); // only the first call, which asked for consent
        Assert.Empty(_mcp.Submits);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind is "consent_expired" or "consent_denied");
    }

    // The same race one moment later: the approval is claimed, then the cancel reaches the step row before the resume does.
    [Fact]
    public async Task ACancelThatTakesTheStepAfterTheApproval_IsNotTurnedIntoExpired()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using (var other = NewContext()) // CancelService has flipped the step and is about to flip the rest
            await other.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Cancelled));
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);
        Assert.Equal("action_cancelled", r.Result!.ErrorCode);
        Assert.Equal(StepStatus.Cancelled, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.Empty(_mcp.Submits);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "consent_expired");
    }

    // BCHAT-057: PUT /session/agent and a logout write the database row; the stream still holds the session it was opened with.
    [Theory]
    [InlineData("paused", "agent_paused")]
    [InlineData("analyze", "agent_analyze_only")]
    [InlineData("logout", "sign_in_required")]
    public async Task ARestrictionSetInAnotherRequest_StopsAnOpenStreamBeforeSigning(string change, string code)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        var stream = NewOrchestrator(db);
        await StreamPollAsync(stream, b.PreviewId);
        await using (var other = NewContext())
            await (change switch
            {
                "paused" => other.ChatSessions.ExecuteUpdateAsync(u => u.SetProperty(s => s.Paused, true)),
                "analyze" => other.ChatSessions.ExecuteUpdateAsync(u => u.SetProperty(s => s.AgentMode, AgentMode.Analyze)),
                _ => other.ChatSessions.ExecuteDeleteAsync(),
            });
        _server.State = "approved";
        var r = await StreamPollAsync(stream, b.PreviewId);

        Assert.Equal(code, r.Result!.ErrorCode);
        Assert.DoesNotContain(_wallet.Calls, c => c.Bearer == ConsentToken);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(StepStatus.Cancelled, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "consent_expired");
    }

    [Fact]
    public async Task EndToEnd_Challenge_Approve_Signed()
    {
        var b = await BuildPreviewAsync();
        var confirmed = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        // The challenge: the card shows the binding code and the consent window, and the first call sent the maxConsentSeconds bound.
        Assert.Equal(ConfirmOutcome.ConsentPending, confirmed.Outcome);
        Assert.Equal("483920", confirmed.Consent!.BindingCode);
        Assert.InRange(_wallet.Calls[0].Request.MaxConsentSeconds!.Value, 1, 1500);
        Assert.Equal("ACCESS-TOKEN-SECRET", _wallet.Calls[0].Bearer);

        // The phone has not answered yet.
        var waiting = await AdvanceAsync(b.PreviewId);
        Assert.Equal(ConsentState.Pending, waiting.Status.State);
        Assert.Equal("483920", waiting.Status.BindingCode);
        Assert.Null(waiting.Result);
        Assert.Empty(_mcp.Submits);

        // slow_down keeps waiting too.
        _server.State = "slow_down";
        Assert.Equal(ConsentState.Pending, (await AdvanceAsync(b.PreviewId)).Status.State);

        // Approve on the phone: the next poll signs with the elevated token and submits the same previewed group.
        _server.State = "approved";
        var done = await AdvanceAsync(b.PreviewId);
        Assert.Equal(ConsentState.Approved, done.Status.State);
        Assert.Equal(ConfirmOutcome.Landed, done.Result!.Outcome);
        Assert.Equal(b.Group.TxIds, done.Result.TxIds);

        Assert.Equal(2, _wallet.Calls.Count);
        Assert.Equal(ConsentToken, _wallet.Calls[1].Bearer);
        Assert.Equal(b.Group.ToBase64(), _wallet.Calls[1].Request.Transactions);
        Assert.Single(_mcp.Submits);
        Assert.All(_server.TokenRequests, r => Assert.Equal(Resource, r["resource"]));

        var (preview, step, consent) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Completed, preview.Status);
        Assert.Equal(StepStatus.Confirmed, step.Status);
        Assert.Equal(ConsentRequestStatus.Approved, consent.Status);

        // Polling again after the end changes nothing and signs nothing twice.
        var again = await AdvanceAsync(b.PreviewId);
        Assert.Equal(ConsentState.Approved, again.Status.State);
        Assert.Equal(2, _wallet.Calls.Count);
        Assert.Single(_mcp.Submits);
    }

    [Fact]
    public async Task Receipt_IsStoredVerbatim_AndRecordedInEvidence_AndNoTokenLeaks()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _server.State = "approved";
        await AdvanceAsync(b.PreviewId);

        var (_, step, consent) = await LoadAsync(b.PreviewId);
        using (var stored = JsonDocument.Parse(consent.Receipt!))
            Assert.Equal("device-test-key-1", stored.RootElement.GetProperty("device").GetProperty("kid").GetString());
        // jsonb keeps the JSON value, not the byte layout; the exact text is in the evidence entry below.
        Assert.True(JsonNode.DeepEquals(JsonNode.Parse(_server.Receipt), JsonNode.Parse(consent.Receipt!)));

        var recorded = Assert.Single(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceipt).Payload;
        Assert.Equal(_server.Receipt, (string?)recorded["receipt"]);
        Assert.Equal(AuthReqId, (string?)recorded["authReqId"]);
        Assert.Equal(step.Id.ToString(), (string?)recorded["stepId"]);
        Assert.Equal(b.Group.GroupHash, (string?)recorded["groupHash"]);
        Assert.DoesNotContain(ConsentToken, string.Concat(_evidence.Entries.Select(e => e.Payload.ToJsonString())));
        // The consent_receipt entry comes before the signing outcome of the retry.
        Assert.Contains("action_submitted", _evidence.Entries.Select(e => e.Kind));
    }

    [Theory]
    [InlineData("denied", "deny")]
    [InlineData("code_failed", "code_failed")]
    public async Task Deny_CancelsTheAction_AndNothingIsSigned(string serverState, string reason)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _server.State = serverState;
        var denialReceipt = SetDenial(reason);
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConsentState.Denied, r.Status.State);
        Assert.Equal(ConfirmOutcome.Failed, r.Result!.Outcome);
        Assert.Equal(reason == "code_failed" ? "code_failed" : "consent_denied", r.Result.ErrorCode); // a wrong-code denial carries its reason (T-240)
        Assert.Single(_wallet.Calls);
        Assert.Empty(_mcp.Submits);

        var (preview, step, consent) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Cancelled, preview.Status);
        Assert.Equal(StepStatus.Cancelled, step.Status);
        Assert.Equal(ConsentRequestStatus.Denied, consent.Status);
        Assert.Null(consent.Receipt);
        var denied = Assert.Single(_evidence.Entries, e => e.Kind == "consent_denied").Payload;
        Assert.Equal(reason, (string?)denied["reason"]);
        // The signed denial receipt was fetched with the session's token, verified, and recorded as evidence.
        var fetched = Assert.Single(_server.ReceiptRequests);
        Assert.Equal("/consent/receipts/" + AuthReqId, fetched.Path);
        Assert.Equal("ACCESS-TOKEN-SECRET", fetched.Bearer);
        var recordedDenial = Assert.Single(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceipt).Payload;
        Assert.Equal(denialReceipt, (string?)recordedDenial["receipt"]);
        Assert.Equal(AuthReqId, (string?)recordedDenial["authReqId"]);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentDeniedUnverified);

        // Stays denied on later polls; the token endpoint is not asked again.
        var polls = _server.TokenRequests.Count;
        Assert.Equal(ConsentState.Denied, (await AdvanceAsync(b.PreviewId)).Status.State);
        Assert.Equal(polls, _server.TokenRequests.Count);
    }

    [Fact]
    public async Task ExpiredAtOidc_ExpiresThePreview_SoItIsRebuilt()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _server.State = "expired";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConsentState.TimedOut, r.Status.State);
        Assert.Equal("consent_expired", r.Result!.ErrorCode);
        Assert.Empty(_server.ReceiptRequests); // nobody decided: there is no device decision to prove
        var (preview, step, consent) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Expired, preview.Status);
        Assert.Equal(StepStatus.Expired, step.Status);
        Assert.Equal(ConsentRequestStatus.Expired, consent.Status);

        // The old card can no longer be confirmed: it has to be rebuilt, and a rebuilt preview with a new hash is accepted.
        await Assert.ThrowsAsync<PreviewException>(() => ConfirmAsync(b.PreviewId, b.Group.GroupHash));
        Assert.Empty(_mcp.Submits);
        var fresh = AlgorandGroup.Ensure([Pay(_user.Address, 6_000_000)]);
        await using var db = NewContext();
        var rebuilt = await new ActionPreviewService(db, _clock).RebuildAsync(_session.ConversationId, b.PreviewId, "{\"intent\":\"send\"}",
            [new NewStepSpec(ActionStepKind.Sign, fresh.GroupHash, _clock.Now.AddSeconds(1500), UnsignedGroup: JsonSerializer.Serialize(fresh.ToBase64()),
                SenderAddress: _user.Address.EncodeAsString(), Network: Network)]);
        Assert.Equal(ActionPreviewStatus.Proposed, rebuilt.Preview.Status);
    }

    private async Task<DateTimeOffset> SessionActivityAsync()
    {
        await using var db = NewContext();
        return (await db.ChatSessions.AsNoTracking().SingleAsync(s => s.Id == _session.Id)).LastActivityAt;
    }

    [Fact]
    public async Task Approval_RestartsTheSessionIdleWindow()
    {
        // T-080: the open-consent exemption ends at approval; signing must not run on a session that is already due.
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _clock.Now = _clock.Now.AddSeconds(240);
        _server.State = "approved";
        Assert.Equal(ConsentState.Approved, (await AdvanceAsync(b.PreviewId)).Status.State);
        Assert.Equal(_clock.Now, await SessionActivityAsync());
    }

    [Fact]
    public async Task TimeOut_RestartsTheSessionIdleWindow()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _clock.Now = _clock.Now.AddSeconds(301);
        Assert.Equal(ConsentState.TimedOut, (await AdvanceAsync(b.PreviewId)).Status.State);
        Assert.Equal(_clock.Now, await SessionActivityAsync());
    }

    [Fact]
    public async Task ConsentWindowElapsed_ExpiresWithoutAskingOidc()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _clock.Now = _clock.Now.AddSeconds(301);
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConsentState.TimedOut, r.Status.State);
        Assert.Empty(_server.TokenRequests);
        Assert.Equal(ActionPreviewStatus.Expired, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task ApprovalAfterPreviewExpiry_SignsNothing_AndExpiresThePreview()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        // A consent window that outlives the step (for example a longer window granted by Biatec OIDC).
        await using (var db = NewContext())
        {
            foreach (var c in await db.ConsentRequests.ToListAsync()) c.ExpiresAt = _clock.Now.AddSeconds(3000);
            await db.SaveChangesAsync();
        }
        _clock.Now = _clock.Now.AddSeconds(1501);
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal("preview_expired", r.Result!.ErrorCode);
        Assert.Single(_wallet.Calls);
        Assert.Empty(_mcp.Submits);
        var (preview, step, _) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Expired, preview.Status);
        Assert.Equal(StepStatus.Expired, step.Status);
        Assert.Contains(_evidence.Entries, e => e.Kind == "consent_expired" && (string?)e.Payload["reason"] == "preview_expired");
    }

    [Fact]
    public async Task ResumeThrowing_DoesNotLeaveTheStepAwaitingConsent()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _wallet.ThrowOnConsentToken = true;
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConfirmOutcome.Failed, r.Result!.Outcome);
        Assert.Equal("resume_failed", r.Result.ErrorCode);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(StepStatus.Expired, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    [Theory]
    [InlineData("1.1")]
    [InlineData("1")]
    public async Task AValidReceipt_OfEitherProtocolVersion_ResumesSigning(string version)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        SetReceipt(s => s.Version = version);
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConsentState.Approved, r.Status.State);
        Assert.Equal(ConfirmOutcome.Landed, r.Result!.Outcome);
        Assert.Equal(2, _wallet.Calls.Count);
        Assert.Single(_mcp.Submits);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceiptRejected);
    }

    [Theory]
    [InlineData("group_hash_mismatch")]
    [InlineData("sender_mismatch")]
    [InlineData("origin_mismatch")]
    [InlineData("binding_code_mismatch")]
    [InlineData("decision_not_allowed")]
    [InlineData("approval_key_required")]
    [InlineData("attestation_subject_mismatch")]
    [InlineData("attestation_expired")]
    [InlineData("attestation_unknown_key")]
    [InlineData("device_signature_invalid")]
    [InlineData("auth_req_id_mismatch")]
    [InlineData("subject_mismatch")]
    [InlineData("client_mismatch")]
    [InlineData("receipt_expired")]
    public async Task AnInvalidReceipt_EndsTheStepAsReceiptInvalid_SignsNothing_AndIsRecordedByItsHash(string failureCode)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        var receipt = SetReceipt(failureCode switch
        {
            "group_hash_mismatch" => s => s.GroupHash = ConsentReceiptVerifier.GroupHash(new byte[32]),
            "sender_mismatch" => s => s.Sender = "WSNJGAWN52IJMHAEFZIOPCS3IXSHS4C46QDNSKWDEWQ3E6M4HUNLYTHJXE",
            "origin_mismatch" => s => s.Origin = "https://evil.example",
            "binding_code_mismatch" => s => s.BindingCode = "000000",
            "decision_not_allowed" => s => { s.Decision = "deny"; s.BindingCode = ""; },
            "approval_key_required" => s => s.DeviceKey = "presence",
            "attestation_subject_mismatch" => s => s.MutateAttestation = c => c["sub"] = "someone-else",
            "attestation_expired" => s => s.MutateAttestation = c => c["exp"] = _clock.Now.ToUnixTimeSeconds() - 1,
            "attestation_unknown_key" => s => { s.AttestationKid = "rogue-key-1"; s.AttestationSigningKey = "new_presence"; },
            "device_signature_invalid" => s => s.TamperSigned = o => o["expiry"] = s.Expiry + 1,
            "auth_req_id_mismatch" => s => s.AuthReqId = "ciba_00000000000000000000000000000000",
            "subject_mismatch" => s => { s.Sub = "user-2"; },
            "client_mismatch" => s => s.ClientEntityId = "another-client",
            "receipt_expired" => s => s.Expiry = _clock.Now.ToUnixTimeSeconds() + 10,
            _ => throw new ArgumentOutOfRangeException(nameof(failureCode)),
        });
        // (For receipt_expired the approval arrives after the receipt's own expiry.)
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId, afterSeconds: failureCode == "receipt_expired" ? 100 : null);

        Assert.NotEqual(ConsentState.Approved, r.Status.State);
        Assert.Equal(ConfirmOutcome.Failed, r.Result!.Outcome);
        Assert.Equal("receipt_invalid", r.Result.ErrorCode);
        // The elevated token that came with the receipt is never used: no second signing call, nothing submitted.
        Assert.Single(_wallet.Calls);
        Assert.DoesNotContain(_wallet.Calls, c => c.Bearer == ConsentToken);
        Assert.Empty(_mcp.Submits);

        var (preview, step, consent) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Expired, preview.Status);
        Assert.Equal(StepStatus.Expired, step.Status);
        Assert.Equal(ConsentRequestStatus.Cancelled, consent.Status);
        Assert.Null(consent.Receipt);

        // The evidence names the failure and the receipt by its hash, never the receipt, and records no receipt as consent.
        var rejected = Assert.Single(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceiptRejected).Payload;
        Assert.Equal(failureCode, (string?)rejected["failureCode"]);
        Assert.Equal(ConsentTestKit.Sha256Hex(receipt), (string?)rejected["receiptSha256"]);
        Assert.Equal(AuthReqId, (string?)rejected["authReqId"]);
        Assert.False(rejected.ContainsKey("receipt"));
        Assert.DoesNotContain((string)JsonNode.Parse(receipt)!["signature"]!, rejected.ToJsonString());
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceipt);
        Assert.DoesNotContain(ConsentToken, string.Concat(_evidence.Entries.Select(e => e.Payload.ToJsonString())));
    }

    [Fact]
    public async Task AnUnknownAttestationKey_IsRefetchedOnce_ThenTheReceiptVerifies()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _metadata.HideKeysUntilRefresh = true; // the cached JWKS predates the rotation
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConfirmOutcome.Landed, r.Result!.Outcome);
        Assert.Equal(1, _metadata.Refreshes);
    }

    [Fact]
    public async Task WithoutTheSigningKeys_NothingCanBeVerified_AndTheReceiptIsRefused()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _metadata.Unavailable = true;
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal("receipt_invalid", r.Result!.ErrorCode);
        Assert.Empty(_mcp.Submits);
        Assert.Equal("keys_unavailable", (string?)Assert.Single(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceiptRejected).Payload["failureCode"]);
    }

    [Fact]
    public async Task VerifyReceiptsOff_ResumesLikeBefore_ForDiagnosingABrokenDeployment()
    {
        _consentOptions.VerifyReceipts = false;
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        SetReceipt(s => s.GroupHash = ConsentReceiptVerifier.GroupHash(new byte[32]));
        _server.State = "approved";
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConfirmOutcome.Landed, r.Result!.Outcome);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceiptRejected);
    }

    [Fact]
    public async Task StartupWarning_IsLogged_OnlyWhenVerificationIsOff()
    {
        var on = new CapturingLogger<ConsentVerificationStartupCheck>();
        await new ConsentVerificationStartupCheck(Options.Create(new ConsentOptions()), on).StartAsync(CancellationToken.None);
        Assert.Empty(on.Warnings);
        var off = new CapturingLogger<ConsentVerificationStartupCheck>();
        await new ConsentVerificationStartupCheck(Options.Create(new ConsentOptions { VerifyReceipts = false }), off).StartAsync(CancellationToken.None);
        Assert.Contains("Consent:VerifyReceipts", Assert.Single(off.Warnings));
    }

    private sealed class CapturingLogger<T> : ILogger<T>
    {
        public readonly List<string> Warnings = [];
        public IDisposable? BeginScope<TState>(TState state) where TState : notnull => null;
        public bool IsEnabled(LogLevel logLevel) => true;
        public void Log<TState>(LogLevel logLevel, EventId eventId, TState state, Exception? exception, Func<TState, Exception?, string> formatter)
        {
            if (logLevel == LogLevel.Warning) Warnings.Add(formatter(state, exception));
        }
    }

    [Fact]
    public async Task ADenialReceiptThatCannotBeFetched_IsRecordedAsUnverified_AndTheActionIsStillCancelled()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _server.State = "denied";
        _server.DenialReceipt = null; // 404
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConsentState.Denied, r.Status.State);
        Assert.Equal("consent_denied", r.Result!.ErrorCode);
        Assert.Equal(ActionPreviewStatus.Cancelled, (await LoadAsync(b.PreviewId)).Preview.Status);
        Assert.Empty(_mcp.Submits);
        var unverified = Assert.Single(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentDeniedUnverified).Payload;
        Assert.Equal("receipt_unavailable", (string?)unverified["failureCode"]);
        Assert.Equal(AuthReqId, (string?)unverified["authReqId"]);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceipt);
        Assert.Single(_evidence.Entries, e => e.Kind == "consent_denied");
    }

    [Theory]
    [InlineData("group_hash_mismatch")]
    [InlineData("decision_not_allowed")]
    [InlineData("device_signature_invalid")]
    public async Task ADenialReceiptThatDoesNotVerify_IsRecordedAsUnverified_AndTheActionIsStillCancelled(string failureCode)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _server.State = "denied";
        SetDenial("deny", failureCode switch
        {
            "group_hash_mismatch" => s => s.GroupHash = ConsentReceiptVerifier.GroupHash(new byte[32]),
            "decision_not_allowed" => s => { s.Decision = "approve"; s.BindingCode = "483920"; s.DeviceKey = "device"; }, // an approval is not a denial
            _ => s => s.TamperSigned = o => o["expiry"] = s.Expiry + 1,
        });
        var r = await AdvanceAsync(b.PreviewId);

        Assert.Equal(ConsentState.Denied, r.Status.State);
        Assert.Equal(ActionPreviewStatus.Cancelled, (await LoadAsync(b.PreviewId)).Preview.Status);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(failureCode, (string?)Assert.Single(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentDeniedUnverified).Payload["failureCode"]);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == EvidenceKinds.ConsentReceipt);
    }

    [Fact]
    public async Task ApprovalWithoutAReceipt_IsNotAccepted()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        var handler = new MockNoReceipt();
        await using var db = NewContext();
        var orchestrator = new ConsentOrchestrator(db, NewConfirm(db), new CibaTokenClient(new HttpClient(handler)), _metadata, new FakeSecrets(),
            Options.Create(new OidcOptions { Issuer = Issuer, McpResource = Resource }), _evidence, _clock, NullLogger<ConsentOrchestrator>.Instance, NewReceipts());
        var r = await orchestrator.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None);

        Assert.NotEqual(ConsentState.Approved, r.Status.State);
        Assert.Equal("receipt_missing", r.Result!.ErrorCode);
        Assert.Single(_wallet.Calls);
        Assert.Empty(_mcp.Submits);
    }

    private sealed class MockNoReceipt : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("{\"access_token\":\"consent_x\",\"token_type\":\"Bearer\",\"expires_in\":300}", Encoding.UTF8, "application/json") });
    }

    [Fact]
    public async Task UnknownPreview_IsNotFound()
    {
        var ex = await Assert.ThrowsAsync<PreviewException>(() => AdvanceAsync(Guid.NewGuid()));
        Assert.Equal(PreviewError.NotFound, ex.Error);
    }

    [Fact]
    public async Task OidcOutageWhilePolling_KeepsWaiting()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        var down = new ConsentOrchestrator(db, NewConfirm(db), new CibaTokenClient(new HttpClient(new Down())), _metadata, new FakeSecrets(),
            Options.Create(new OidcOptions { Issuer = Issuer, McpResource = Resource }), _evidence, _clock, NullLogger<ConsentOrchestrator>.Instance, NewReceipts());
        var r = await down.AdvanceAsync(_tenant, _session, b.PreviewId, CancellationToken.None);
        Assert.Equal(ConsentState.Pending, r.Status.State);
        Assert.Equal(StepStatus.AwaitingConsent, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    private sealed class Down : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct) => throw new HttpRequestException("down");
    }

    [Fact]
    public async Task Prediction_UsesConsentSettings_AndFallsBackWhenTheyFail()
    {
        var predictor = new ConsentPredictor(_vault, new ConsentSettingsClient(new HttpClient(_server)),
            Options.Create(new OidcOptions { Issuer = Issuer, McpResource = Resource }), NullLogger<ConsentPredictor>.Instance);

        Assert.Equal(ConsentPrediction.AskedText, await predictor.PredictAsync(_session, 1200m, CancellationToken.None));
        Assert.Equal(ConsentPrediction.NotExpectedText, await predictor.PredictAsync(_session, 20m, CancellationToken.None));
        Assert.Equal(ConsentPrediction.FallbackText, await predictor.PredictAsync(_session, null, CancellationToken.None));

        _server.SettingsFail = true;
        Assert.Equal("This may need approval on your phone.", await predictor.PredictAsync(_session, 1200m, CancellationToken.None));
    }

    [Fact]
    public void Prediction_WithoutADevice_TellsTheUserToEnroll()
    {
        var s = new ConsentSettings(250m, DeviceEnrolled: false, DeviceActive: false, AlwaysAsk: false, CoolingOff: false, FirstUse: false);
        Assert.Equal(ConsentPrediction.NoDeviceText, ConsentPrediction.Describe(s, 1000m));
        Assert.Equal(ConsentPrediction.FallbackText, ConsentPrediction.Describe(null, 1000m));
    }

    [Fact]
    public async Task CibaClient_MapsTheProtocolErrors()
    {
        var client = new CibaTokenClient(new HttpClient(_server));
        var ep = new Uri(Issuer + "/token");
        Task<CibaPollOutcome> Poll(string id = AuthReqId) => client.PollAsync(ep, "biatec-chat", "test-client-secret", Resource, id);

        Assert.IsType<CibaPollOutcome.Pending>(await Poll());
        Assert.IsType<CibaPollOutcome.Gone>(await Poll("unknown"));
        _server.State = "slow_down";
        Assert.True(Assert.IsType<CibaPollOutcome.Pending>(await Poll()).SlowDown);
        _server.State = "code_failed";
        Assert.Equal("code_failed", Assert.IsType<CibaPollOutcome.Denied>(await Poll()).Reason);
        _server.State = "expired";
        Assert.IsType<CibaPollOutcome.Expired>(await Poll());
        _server.State = "approved";
        var ok = Assert.IsType<CibaPollOutcome.Approved>(await Poll());
        Assert.Equal(ConsentToken, ok.AccessToken);
        Assert.Equal(_server.Receipt, ok.Receipt);
        Assert.DoesNotContain(ConsentToken, ok.ToString());
        Assert.IsType<CibaPollOutcome.Unavailable>(await new CibaTokenClient(new HttpClient(new Down())).PollAsync(ep, "c", "s", Resource, AuthReqId));
    }
}
