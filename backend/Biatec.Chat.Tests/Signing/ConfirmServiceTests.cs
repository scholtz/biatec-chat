using System.Text;
using System.Text.Json;
using System.Text.Json.Nodes;
using Algorand;
using Algorand.Algod.Model;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Api.Auth.Elevation;
using Biatec.Chat.Api.Chat.Cancel;
using Biatec.Chat.Api.Chat.Confirm;
using Biatec.Chat.Api.Data;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Mcp;
using Biatec.Chat.Tools.Signing;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.Logging.Abstractions;
using Npgsql;
using AlgoEncoder = Algorand.Utils.Encoder;

namespace Biatec.Chat.Tests.Signing;

/// <summary>
/// Confirm, sign at Biatec OIDC and submit (T-022). Needs the docker-compose postgres. Biatec OIDC, Biatec MCP,
/// algod and the evidence log are fakes: no network is touched.
/// </summary>
public sealed class ConfirmServiceTests : IAsyncLifetime
{
    private static readonly string AdminCs = Environment.GetEnvironmentVariable("Postgres__AdminConnectionString")
        ?? "Host=127.0.0.1;Port=5432;Database=postgres;Username=biatec;Password=biatec-dev-only";

    private const string Network = "algorand-testnet";

    private sealed class TestClock(DateTimeOffset start) : TimeProvider
    {
        public DateTimeOffset Now { get; set; } = start;
        public override DateTimeOffset GetUtcNow() => Now;
    }

    private sealed class MemoryVault : ITokenVault
    {
        public readonly Dictionary<string, TokenVaultEntry> Items = new();
        public bool RefreshFails;
        public bool Explodes;
        public bool ReadFails;
        public Task PutAsync(string id, TokenVaultEntry e, CancellationToken ct = default) { Items[id] = e; return Task.CompletedTask; }
        public Task<TokenVaultEntry?> GetAsync(string id, CancellationToken ct = default) =>
            ReadFails ? throw new InvalidOperationException("redis is down") : Task.FromResult(Items.GetValueOrDefault(id));
        public Task DeleteAsync(string id, CancellationToken ct = default) { Items.Remove(id); return Task.CompletedTask; }
        public Action? OnToken;
        public Task<string?> GetAccessTokenAsync(string id, CancellationToken ct = default) => Token(id, OnToken);
        private Task<string?> Token(string id, Action? seen)
        {
            seen?.Invoke();
            return Explodes ? throw new InvalidOperationException("boom") : RefreshFails ? throw new VaultRefreshException("down") : Task.FromResult(Items.GetValueOrDefault(id)?.AccessToken);
        }
    }

    /// <summary>Biatec OIDC: signs what it is handed with the user's account, unless told otherwise.</summary>
    private sealed class FakeOidc(Account account) : IWalletSigningClient
    {
        public readonly List<(string Bearer, WalletSignRequest Request)> Calls = [];
        public Func<WalletSignRequest, WalletSignOutcome>? Override;
        public Task<WalletSignOutcome> SignAsync(string bearer, WalletSignRequest request, CancellationToken ct = default)
        {
            Calls.Add((bearer, request));
            if (Override is not null) return Task.FromResult(Override(request));
            var signed = request.Transactions.Select(t => Convert.ToBase64String(AlgoEncoder.EncodeToMsgPackOrdered(
                Transaction.FromBase64String(t).Sign(account)))).ToList();
            return Task.FromResult<WalletSignOutcome>(new WalletSignOutcome.Signed(signed, "12.00"));
        }
    }

    /// <summary>Biatec MCP: the typed interface has no signing method; only submit is recorded, everything else fails the test.</summary>
    private sealed class FakeMcp : IBiatecMcpClient
    {
        public readonly List<(McpCallContext Ctx, string Network, string Blob)> Submits = [];
        public bool SubmitFails;
        public bool SubmitThrows;
        public Func<Task>? DuringSubmit;
        public async Task<McpToolResult> SubmitTransactionToBlockchainAsync(McpCallContext ctx, string network, string signedTransactionBase64, CancellationToken ct = default)
        {
            Submits.Add((ctx, network, signedTransactionBase64));
            if (DuringSubmit is not null) await DuringSubmit();
            if (SubmitThrows) throw new TimeoutException("submit timed out");
            return (new McpToolResult(SubmitFails, "", null));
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
        public TxConfirmation Result = new(TxConfirmationState.Confirmed, 4242);
        public Func<Task>? DuringWait;
        public async Task<TxConfirmation> WaitAsync(string network, string txId, ulong lastValid, CancellationToken ct = default)
        {
            LastValidSeen = lastValid;
            if (DuringWait is not null) await DuringWait();
            return Result;
        }
        public ulong LastValidSeen;
    }

    private sealed class FakeEvidence : IEvidenceLog
    {
        public readonly List<(string Kind, JsonObject Payload)> Entries = [];
        public Action<string>? BeforeAppend;
        public Task<EvidenceEntry> AppendAsync(Guid conversationId, string kind, JsonObject payload, string? anchorRef = null, CancellationToken ct = default)
        {
            BeforeAppend?.Invoke(kind);
            ct.ThrowIfCancellationRequested();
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
    private readonly Account _other = new();
    private readonly MemoryVault _vault = new();
    private readonly FakeMcp _mcp = new();
    private readonly FakeConfirmer _confirmer = new();
    private readonly FakeEvidence _evidence = new();
    private FakeOidc _oidc = null!;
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
        _oidc = new FakeOidc(_user);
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
        GrantScopes("openid", "sign");
    }

    public async Task DisposeAsync() => await AdminAsync($"DROP DATABASE IF EXISTS \"{_dbName}\" WITH (FORCE)");

    private void GrantScopes(params string[] scopes) =>
        _vault.Items[_session.Id.ToString("N")] = new TokenVaultEntry
        {
            AccessToken = "ACCESS-TOKEN-SECRET", AccessExpiresAt = _clock.Now.AddMinutes(10), RefreshToken = "REFRESH-TOKEN-SECRET",
            Scopes = scopes, AbsoluteExpiresAt = _session.AbsoluteExpiresAt,
        };

    private static PaymentTransaction Pay(Address sender, ulong amount) => new()
    {
        Sender = sender,
        Receiver = new Address("KV2XGKMXGYJ6PWYQA5374BYIQBL3ONRMSIARPCFCJEAMAHQEVYPB7PL3KU"),
        Amount = amount, Fee = 1000, FirstValid = 710399, LastValid = 711399,
        GenesisId = "testnet-v1.0",
        GenesisHash = new Digest(Convert.FromBase64String("SGO1GKSzyE7IEPItTxCByw9x8FmnrCDexi9/cOUJOiI=")),
        Note = Encoding.UTF8.GetBytes("t"),
    };

    private sealed record Built(GroupedTransactions Group, Guid PreviewId);

    /// <summary>Persists a one-step preview whose step holds the grouped unsigned transactions.</summary>
    private async Task<Built> BuildPreviewAsync(Address? sender = null, int expiresInSeconds = 1500, Func<GroupedTransactions, string>? storedGroup = null)
    {
        var group = AlgorandGroup.Ensure([Pay(sender ?? _user.Address, 5_000_000)]);
        await using var db = NewContext();
        var svc = new ActionPreviewService(db, _clock);
        var stored = storedGroup?.Invoke(group) ?? JsonSerializer.Serialize(group.ToBase64());
        var snap = await svc.CreateAsync(new NewPreviewSpec(_session.ConversationId, "wallet.transfer", "{\"intent\":\"send\"}",
        [
            new NewStepSpec(ActionStepKind.Sign, group.GroupHash, _clock.Now.AddSeconds(expiresInSeconds), UnsignedGroup: stored,
                SenderAddress: _user.Address.EncodeAsString(), Network: Network),
        ]));
        return new Built(group, snap.Preview.Id);
    }

    private async Task<ConfirmResult> ConfirmAsync(Guid previewId, string groupHash, IWalletSigningClient? signer = null, IEnumerable<ISettlementHandler>? handlers = null,
        string? pageOrigin = null, IEvidenceRecorder? recorder = null)
    {
        await using var db = NewContext();
        var svc = NewService(db, signer, handlers, recorder);
        return await svc.ConfirmAsync(_tenant, _session, previewId, groupHash, pageOrigin ?? ConfirmService.BackendOrigin(_tenant), CancellationToken.None);
    }

    private ConfirmService NewService(ChatDbContext db, IWalletSigningClient? signer = null, IEnumerable<ISettlementHandler>? handlers = null, IEvidenceRecorder? recorder = null) =>
        new(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, signer ?? _oidc, _mcp, _confirmer, _evidence, _clock,
            NullLogger<ConfirmService>.Instance, handlers, recorder: recorder);

    private sealed class CapturingRecorder : IEvidenceRecorder
    {
        public readonly List<(string Kind, JsonObject Payload)> Entries = [];
        public Task RecordAsync(Guid conversationId, string kind, JsonObject payload, CancellationToken ct = default)
        {
            Entries.Add((kind, payload));
            return Task.CompletedTask;
        }
    }

    /// <summary>Saves the request's own context, as the real evidence log does: a stale tracked status must not be written over another request's change.</summary>
    private sealed class SavingRecorder(ChatDbContext db) : IEvidenceRecorder
    {
        public Task RecordAsync(Guid conversationId, string kind, JsonObject payload, CancellationToken ct = default) => db.SaveChangesAsync(ct);
    }

    /// <summary>A change made by another request: on its own context, so only the database sees it.</summary>
    private async Task InAnotherRequestAsync(Func<ChatDbContext, Task> change)
    {
        await using var db = NewContext();
        await change(db);
    }

    private async Task<(ActionPreview Preview, ActionStep Step)> LoadAsync(Guid previewId)
    {
        await using var db = NewContext();
        return (await db.ActionPreviews.AsNoTracking().SingleAsync(p => p.Id == previewId), await db.ActionSteps.AsNoTracking().SingleAsync(s => s.PreviewId == previewId));
    }

    [Fact]
    public async Task HappyPath_SignsTheExactPreviewedBytesAtOidc_SubmitsThemAndRecordsTheReceipt()
    {
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Equal(b.Group.TxIds, r.TxIds);

        // Biatec OIDC got the previewed unsigned bytes unchanged, the group ID, the vaulted bearer, and one sender.
        var (bearer, req) = Assert.Single(_oidc.Calls);
        Assert.Equal("ACCESS-TOKEN-SECRET", bearer);
        Assert.Equal(b.Group.ToBase64(), req.Transactions);
        Assert.Equal(b.Group.GroupHash, Convert.ToHexStringLower(req.GroupId));
        Assert.Equal(_user.Address.EncodeAsString(), req.Address);
        Assert.Equal(Network, req.Network);
        Assert.Equal("https://chat.biatec.io", req.Origin);
        Assert.InRange(req.MaxConsentSeconds!.Value, 1, 1500);

        // The submitted bytes are the signed transactions OIDC returned, and they embed the previewed group (hash check).
        var (ctx, net, blob) = Assert.Single(_mcp.Submits);
        Assert.Equal(Network, net);
        Assert.Equal(_tenant.Id, ctx.TenantId);
        var signedBytes = Convert.FromBase64String(blob);
        var expected = b.Group.Transactions.SelectMany(t => AlgoEncoder.EncodeToMsgPackOrdered(t.Sign(_user))).ToArray();
        Assert.Equal(expected.Length, signedBytes.Length);
        var decoded = AlgoEncoder.DecodeFromMsgPack<SignedTransaction>(signedBytes);
        Assert.Equal(b.Group.GroupHash, AlgorandGroup.ComputeGroupHash([decoded.Tx]));

        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Confirmed, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(ActionPreviewStatus.Completed, preview.Status);
        Assert.Equal(["action_submitted", "action_receipt"], _evidence.Entries.Select(e => e.Kind));
        Assert.Equal("12.00", _evidence.Entries[0].Payload["valuedEur"]!.GetValue<string>());
        Assert.Equal("4242", _evidence.Entries[1].Payload["confirmedRound"]!.GetValue<string>());
        // No token ever reaches evidence.
        Assert.DoesNotContain("SECRET", string.Concat(_evidence.Entries.Select(e => e.Payload.ToJsonString())));
    }

    private const string X402Url = "https://shop.example.com/premium";

    private async Task<Built> BuildX402PreviewAsync()
    {
        _tenant.X402Enabled = true;
        await InAnotherRequestAsync(db => db.Tenants.ExecuteUpdateAsync(u => u.SetProperty(t => t.X402Enabled, true)));
        var group = AlgorandGroup.Ensure([Pay(_user.Address, 250_000)]);
        await using var db = NewContext();
        var canonical = new JsonObject
        {
            ["capability"] = "x402.pay", ["network"] = "testnet", ["resourceUrl"] = X402Url,
            ["from"] = _user.Address.EncodeAsString(), ["payTo"] = Pay(_user.Address, 1).Receiver.EncodeAsString(),
            ["assetId"] = "10458941", ["amount"] = "250000", ["groupHash"] = group.GroupHash,
        }.ToJsonString();
        var snap = await new ActionPreviewService(db, _clock).CreateAsync(new NewPreviewSpec(_session.ConversationId, "x402.pay", canonical,
        [
            new NewStepSpec(ActionStepKind.Sign, group.GroupHash, _clock.Now.AddSeconds(1500), UnsignedGroup: JsonSerializer.Serialize(group.ToBase64()),
                SenderAddress: _user.Address.EncodeAsString(), Network: Network),
        ]));
        return new Built(group, snap.Preview.Id);
    }

    private static (Biatec.Chat.Api.X402.X402SettlementHandler Handler, Biatec.Chat.Tests.X402.StubResource Resource, Biatec.Chat.Tools.X402.MockX402Facilitator Facilitator) X402Handler(
        Func<HttpRequestMessage, HttpResponseMessage>? resource = null)
    {
        var options = new Biatec.Chat.Tools.X402.X402Options { Enabled = true, AllowedHosts = ["shop.example.com"] };
        var stub = new Biatec.Chat.Tests.X402.StubResource(resource ?? (r => r.Headers.Contains("X-PAYMENT")
            ? new HttpResponseMessage(System.Net.HttpStatusCode.OK) { Content = new StringContent("premium content") }
            : new HttpResponseMessage(System.Net.HttpStatusCode.PaymentRequired)));
        var facilitator = new Biatec.Chat.Tools.X402.MockX402Facilitator();
        var services = new Microsoft.Extensions.DependencyInjection.ServiceCollection();
        Microsoft.Extensions.DependencyInjection.ServiceCollectionServiceExtensions.AddTransient(services, _ => new Biatec.Chat.Tools.X402.X402PayService(
            new Biatec.Chat.Tools.X402.X402HostPolicy(options, new Biatec.Chat.Tests.X402.FakeResolver("93.184.216.34")), new HttpClient(stub), null!, facilitator, options));
        var sp = Microsoft.Extensions.DependencyInjection.ServiceCollectionContainerBuilderExtensions.BuildServiceProvider(services);
        return (new Biatec.Chat.Api.X402.X402SettlementHandler(Microsoft.Extensions.DependencyInjection.ServiceProviderServiceExtensions.GetRequiredService<Microsoft.Extensions.DependencyInjection.IServiceScopeFactory>(sp)), stub, facilitator);
    }

    [Fact]
    public async Task X402_confirm_settles_through_the_facilitator_instead_of_the_mcp_broadcast_and_returns_the_resource()
    {
        var b = await BuildX402PreviewAsync();
        var (handler, resource, facilitator) = X402Handler();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler]);

        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Equal("premium content", r.ResourceContent);
        Assert.Empty(_mcp.Submits);
        var settled = Assert.Single(facilitator.Settled);
        Assert.Single(settled.Payment.SignedGroup);
        Assert.Equal(250000UL, settled.Requirements.MaxAmountRequired);
        Assert.Equal(10458941UL, settled.Requirements.Asset);
        Assert.Equal("algorand-testnet", settled.Requirements.Network);
        Assert.Contains(resource.Seen, q => q.Headers.Contains("X-PAYMENT"));

        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Completed, preview.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(["action_submitted", "action_receipt"], _evidence.Entries.Select(e => e.Kind));
        Assert.DoesNotContain("premium content", string.Concat(_evidence.Entries.Select(e => e.Payload.ToJsonString())));
    }

    [Fact]
    public async Task X402_confirm_is_refused_before_signing_when_the_tenant_disabled_x402_after_the_preview()
    {
        var b = await BuildX402PreviewAsync();
        var (handler, resource, facilitator) = X402Handler();
        _tenant.X402Enabled = false;
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler]);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal("feature_disabled", r.ErrorCode);
        Assert.Empty(_oidc.Calls);
        Assert.Empty(_mcp.Submits);
        Assert.Empty(facilitator.Settled);
        Assert.Empty(resource.Seen);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.NotEqual(ActionPreviewStatus.Completed, preview.Status);
        Assert.NotEqual(ActionPreviewStatus.InProgress, preview.Status);
        Assert.Empty(step.TxIds ?? []);
    }

    [Fact]
    public async Task X402_confirm_fails_closed_when_no_settlement_handler_is_registered()
    {
        var b = await BuildX402PreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: null);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal("settlement_unavailable", r.ErrorCode);
        Assert.Empty(_oidc.Calls); // refused before anything was signed
        Assert.Empty(_mcp.Submits);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.NotEqual(ActionPreviewStatus.Completed, preview.Status);
        Assert.NotEqual(ActionPreviewStatus.InProgress, preview.Status);
        Assert.Empty(step.TxIds ?? []);
    }

    [Fact]
    public async Task X402_confirm_fails_cleanly_when_the_facilitator_refuses_to_verify()
    {
        var b = await BuildX402PreviewAsync();
        var (handler, _, facilitator) = X402Handler();
        facilitator.RejectVerify = true;
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler]);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Null(r.ResourceContent);
        Assert.Empty(_mcp.Submits);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Failed, preview.Status);
        Assert.Empty(step.TxIds);
    }

    [Fact]
    public async Task X402_confirm_keeps_the_step_submitted_when_settlement_is_unknown()
    {
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildX402PreviewAsync();
        var (handler, _, facilitator) = X402Handler();
        facilitator.RejectSettle = true;
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler]);

        Assert.Equal(ConfirmOutcome.Submitted, r.Outcome);
        var (_, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
    }

    [Fact]
    public async Task X402_confirm_lands_the_step_when_paid_but_the_resource_returns_no_content()
    {
        var b = await BuildX402PreviewAsync();
        var (handler, _, _) = X402Handler(_ => new HttpResponseMessage(System.Net.HttpStatusCode.InternalServerError));
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler]);

        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Null(r.ResourceContent);
        Assert.Equal("resource_failed", r.ErrorCode);
        Assert.Equal(ActionPreviewStatus.Completed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task CancelledDuringSubmit_LeavesTheStepSubmittedWithTxIds_SoReconcileCanResolveIt()
    {
        using var cts = new CancellationTokenSource();
        _mcp.DuringSubmit = () => { cts.Cancel(); throw new OperationCanceledException(cts.Token); };
        var b = await BuildPreviewAsync();
        await using (var aborted = NewContext())
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() =>
                NewService(aborted).ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, ConfirmService.BackendOrigin(_tenant), cts.Token));

        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(ActionPreviewStatus.InProgress, preview.Status);
        Assert.Equal("cancelled", Assert.Single(_evidence.Entries, e => e.Kind == "submission_unknown").Payload["error"]!.GetValue<string>());

        // Reconcile finds it on chain.
        await using var db = NewContext();
        var svc = new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp, _confirmer, _evidence, _clock,
            NullLogger<ConfirmService>.Instance);
        var r = await svc.ReconcileAsync(_session, b.PreviewId, CancellationToken.None);
        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Equal(ActionPreviewStatus.Completed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task NotYetConfirmedOnChain_ReportsSubmitted_AndKeepsTheTxIds()
    {
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Submitted, r.Outcome);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(ActionPreviewStatus.InProgress, preview.Status);
    }

    [Fact]
    public async Task SignedGroupThatDiffersFromThePreview_IsNeverSubmitted()
    {
        var b = await BuildPreviewAsync();
        // A hostile or buggy signer returns a validly signed but different payment (another amount).
        _oidc.Override = _ =>
        {
            var other = AlgorandGroup.Ensure([Pay(_user.Address, 9_000_000)]);
            return new WalletSignOutcome.Signed(other.Transactions.Select(t => Convert.ToBase64String(AlgoEncoder.EncodeToMsgPackOrdered(t.Sign(_user)))).ToList(), null);
        };
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal("signed_group_mismatch", r.ErrorCode);
        Assert.Empty(_mcp.Submits);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(ActionPreviewStatus.Failed, preview.Status);
        Assert.Equal(StepStatus.Failed, step.Status);
    }

    [Fact]
    public async Task UnsignedReturnedTransactions_AreNeverSubmitted()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = req => new WalletSignOutcome.Signed(
            req.Transactions.Select(t => Convert.ToBase64String(AlgoEncoder.EncodeToMsgPackOrdered(new SignedTransaction { Tx = Transaction.FromBase64String(t) }))).ToList(), null);
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Empty(_mcp.Submits);
    }

    [Fact]
    public async Task StoredGroupThatNoLongerMatchesItsHash_IsNeverSentToOidc()
    {
        var b = await BuildPreviewAsync(storedGroup: _ =>
            JsonSerializer.Serialize(AlgorandGroup.Ensure([Pay(_user.Address, 9_000_000)]).ToBase64()));
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal("group_mismatch", r.ErrorCode);
        Assert.Empty(_oidc.Calls);
        Assert.Empty(_mcp.Submits);
        // Refused before the preview was confirmed: the preview ends with its step, so it is not offered again.
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal((StepStatus.Failed, ActionPreviewStatus.Failed), (step.Status, preview.Status));
    }

    [Fact]
    public async Task GroupWithAnotherSender_IsRefusedBeforeSigning()
    {
        var b = await BuildPreviewAsync(sender: _other.Address); // step says the user's address; the group is from another account
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Empty(_oidc.Calls);
    }

    [Fact]
    public async Task ConfirmedHashThatIsNotThePreviewHash_IsRefused_AndNothingIsSigned()
    {
        var b = await BuildPreviewAsync();
        var ex = await Assert.ThrowsAsync<PreviewException>(() => ConfirmAsync(b.PreviewId, new string('a', 64)));
        Assert.Equal(PreviewError.HashMismatch, ex.Error);
        Assert.Empty(_oidc.Calls);
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    // T-079: the page origin (web vs dex on one backend host) is what Biatec OIDC scopes pending slots and pauses by.
    [Theory]
    [InlineData("https://dex.biatec.io")]
    [InlineData("https://web.biatec.io")]
    public async Task PageOrigin_IsReportedToOidc_AndRecordedInSigningRequested(string pageOrigin)
    {
        var recorder = new CapturingRecorder();
        var b = await BuildPreviewAsync();
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash, pageOrigin: pageOrigin, recorder: recorder)).Outcome);

        Assert.Equal(pageOrigin, Assert.Single(_oidc.Calls).Request.Origin);
        var requested = Assert.Single(recorder.Entries, e => e.Kind == EvidenceKinds.SigningRequested).Payload;
        Assert.Equal(pageOrigin, requested["origin"]!.GetValue<string>());
    }

    [Theory]
    [InlineData("https://evil.example")]
    [InlineData("https://dex.biatec.io.evil.example")]
    [InlineData("https://dex.biatec.io/path")]
    [InlineData("null")]
    [InlineData(null)]
    public async Task PageOrigin_NotRegisteredForTheTenant_IsNeverReported(string? pageOrigin)
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash, pageOrigin: pageOrigin);
        Assert.Equal("https://chat.biatec.io", Assert.Single(_oidc.Calls).Request.Origin);
    }

    [Fact]
    public async Task PageOrigin_IsCanonicalized_BeforeItIsReported()
    {
        var b = await BuildPreviewAsync();
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash, pageOrigin: "https://DEX.biatec.io:443");
        Assert.Equal("https://dex.biatec.io", Assert.Single(_oidc.Calls).Request.Origin);
    }

    [Fact]
    public async Task ResumeAfterConsent_ReportsTheOriginStoredOnTheConsentRequest()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_dex", "4821", 300, 2);
        Assert.Equal(ConfirmOutcome.ConsentPending, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash, pageOrigin: "https://dex.biatec.io")).Outcome);
        _oidc.Override = null;
        await using (var db = NewContext())
            Assert.Equal("https://dex.biatec.io", (await db.ConsentRequests.AsNoTracking().SingleAsync()).Origin);

        // Evidence is not consulted: an empty or erased log does not change what the resume reports.
        await using (var db = NewContext())
            Assert.Equal(ConfirmOutcome.Landed, (await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None)).Outcome);
        Assert.Equal(2, _oidc.Calls.Count);
        Assert.All(_oidc.Calls, c => Assert.Equal("https://dex.biatec.io", c.Request.Origin));
    }

    /// <summary>Holds the sign call open so a test can act while a resumed confirm is "in the OIDC round trip".</summary>
    private sealed class GatedSigner(IWalletSigningClient inner) : IWalletSigningClient
    {
        public readonly TaskCompletionSource Entered = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public readonly TaskCompletionSource Release = new(TaskCreationOptions.RunContinuationsAsynchronously);
        public async Task<WalletSignOutcome> SignAsync(string bearer, WalletSignRequest request, CancellationToken ct = default)
        {
            Entered.SetResult();
            await Release.Task;
            return await inner.SignAsync(bearer, request, ct);
        }
    }

    // BCHAT-002: once the resumed confirm has claimed the step for signing, a cancel must not report success.
    [Fact]
    public async Task Cancel_WhileAnApprovedConsentIsBeingSigned_IsRefused_AndTheGroupIsStillSubmittedOnce()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_race", "4821", 300, 2);
        Assert.Equal(ConfirmOutcome.ConsentPending, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        _oidc.Override = null;

        var gate = new GatedSigner(_oidc);
        var resume = Task.Run(async () =>
        {
            await using var db = NewContext();
            return await NewService(db, gate).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);
        });
        await gate.Entered.Task.WaitAsync(TimeSpan.FromSeconds(10));

        CancelResult cancel;
        await using (var db = NewContext())
            cancel = await new Biatec.Chat.Api.Chat.Cancel.CancelService(db, _clock, NullLogger<Biatec.Chat.Api.Chat.Cancel.CancelService>.Instance)
                .CancelAsync(_session, b.PreviewId, b.Group.GroupHash, CancellationToken.None);
        Assert.Equal(CancelOutcome.NotCancellable, cancel.Outcome);

        gate.Release.SetResult();
        Assert.Equal(ConfirmOutcome.Landed, (await resume.WaitAsync(TimeSpan.FromSeconds(10))).Outcome);
        Assert.Single(_mcp.Submits);
        Assert.NotEqual(ActionPreviewStatus.Cancelled, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    private sealed class ThrowingSigner : IWalletSigningClient
    {
        public Task<WalletSignOutcome> SignAsync(string bearer, WalletSignRequest request, CancellationToken ct = default) => throw new InvalidOperationException("boom");
    }

    // The claimed step must not stay Signed when the sign call fails: it ends like an expired consent.
    [Fact]
    public async Task ResumeAfterConsent_WhenSigningThrows_EndsTheClaimedStepAndPreview()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_boom", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = null;

        await using (var db = NewContext())
        {
            var r = await NewService(db, new ThrowingSigner()).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);
            Assert.Equal("resume_failed", r.ErrorCode);
        }
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Expired, step.Status);
        Assert.Equal(ActionPreviewStatus.Expired, preview.Status);
        Assert.Empty(_mcp.Submits);
    }

    // Review of #490: the vault is read before the step is stored as Submitted, so its failure never leaves a step waiting for a group nobody sent.
    [Fact]
    public async Task VaultReadFailure_OnConfirm_SignsNothing_AndThePreviewStaysConfirmable()
    {
        var b = await BuildPreviewAsync();
        _vault.OnToken = () => _vault.ReadFails = true; // the scope check still worked
        await Assert.ThrowsAsync<InvalidOperationException>(() => ConfirmAsync(b.PreviewId, b.Group.GroupHash));
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal((ActionPreviewStatus.Proposed, StepStatus.Pending), (preview.Status, step.Status));
        Assert.Empty(step.TxIds);
        Assert.Empty(_oidc.Calls);

        (_vault.OnToken, _vault.ReadFails) = (null, false);
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        Assert.Equal(["openid", "sign"], Assert.Single(_mcp.Submits).Ctx.Scopes);
    }

    [Fact]
    public async Task VaultReadFailure_AfterConsent_EndsTheStepWithNothingSigned()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_vault", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = null;
        _oidc.Calls.Clear();
        _vault.ReadFails = true;
        await using (var db = NewContext())
            Assert.Equal("resume_failed", (await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None)).ErrorCode);
        Assert.Equal(StepStatus.Expired, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.Empty(_oidc.Calls);
        Assert.Empty(_mcp.Submits);
    }

    // BCHAT-011: the gates ConfirmAsync enforces are enforced again when an approved consent resumes.
    [Theory]
    [InlineData("paused")]
    [InlineData("analyze")]
    public async Task ResumeAfterConsent_WhenTheSessionWasPausedOrSetToAnalyzeDuringThePhoneWait_SignsNothing(string restriction)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_gate", "4821", 300, 2);
        Assert.Equal(ConfirmOutcome.ConsentPending, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;

        // Set by PUT /session/agent in another request: only the row changes, never the copy the resume was called with (BCHAT-057).
        await InAnotherRequestAsync(db => restriction == "paused"
            ? db.ChatSessions.ExecuteUpdateAsync(u => u.SetProperty(s => s.Paused, true))
            : db.ChatSessions.ExecuteUpdateAsync(u => u.SetProperty(s => s.AgentMode, AgentMode.Analyze)));
        ConfirmResult r;
        await using (var db = NewContext())
            r = await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);

        Assert.Equal(ConfirmOutcome.AgentRestricted, r.Outcome);
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Cancelled, step.Status);
        Assert.Equal(ActionPreviewStatus.Cancelled, preview.Status);
    }

    // BCHAT-057: a logout deletes the session row, the sweeper and the absolute lifetime end it; the approval is then not used.
    [Theory]
    [InlineData("logout")]
    [InlineData("absolute_expiry")]
    public async Task ResumeAfterConsent_WhenTheSessionEndedDuringThePhoneWait_SignsNothing(string how)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_out", "4821", 300, 2);
        Assert.Equal(ConfirmOutcome.ConsentPending, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;
        await InAnotherRequestAsync(db => how == "logout"
            ? db.ChatSessions.ExecuteDeleteAsync()
            : db.ChatSessions.ExecuteUpdateAsync(u => u.SetProperty(s => s.AbsoluteExpiresAt, _clock.Now)));

        ConfirmResult r;
        await using (var db = NewContext())
            r = await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);

        Assert.Equal(ConfirmOutcome.SignInRequired, r.Outcome);
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(StepStatus.Cancelled, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.Equal("session_ended", (string?)Assert.Single(_evidence.Entries, e => e.Kind == "signing_refused").Payload["reason"]);
    }

    /// <summary>A gate that awaits (Bitcoin asks a node); something else happens in another request meanwhile.</summary>
    private sealed class SlowGate(Func<Task> meanwhile) : IPreviewFreshnessGate
    {
        public async Task<string?> CheckAsync(ActionPreview preview, ActionStep pendingStep, CancellationToken ct) { await meanwhile(); return null; }
    }

    // BCHAT-057: the re-read is the last thing before the claim, so a pause set while a freshness gate waits is still seen.
    [Fact]
    public async Task ResumeAfterConsent_WhenPausedWhileAFreshnessGateWaits_SignsNothing()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_slow", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;
        await using var db = NewContext();
        var gate = new SlowGate(() => InAnotherRequestAsync(o => o.ChatSessions.ExecuteUpdateAsync(u => u.SetProperty(s => s.Paused, true))));
        var svc = new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp, _confirmer, _evidence, _clock,
            NullLogger<ConfirmService>.Instance, freshnessGates: [gate]);
        Assert.Equal(ConfirmOutcome.AgentRestricted, (await svc.ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None)).Outcome);
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
    }

    // BCHAT-048: a context that still remembers AwaitingConsent never overwrites what another request made of the step.
    [Theory]
    [InlineData(StepStatus.Signed, ActionPreviewStatus.Confirmed)]
    [InlineData(StepStatus.Submitted, ActionPreviewStatus.InProgress)]
    [InlineData(StepStatus.Confirmed, ActionPreviewStatus.Completed)]
    [InlineData(StepStatus.Cancelled, ActionPreviewStatus.Cancelled)]
    public async Task EndConsent_OnAStaleContext_NeverOverwritesAStepThatMovedOn(StepStatus moved, ActionPreviewStatus previewMoved)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_stale2", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var stale = NewContext();
        await stale.ActionPreviews.ToListAsync();
        await stale.ActionSteps.ToListAsync(); // tracked as AwaitingConsent
        await InAnotherRequestAsync(async db =>
        {
            await db.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, moved));
            await db.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, previewMoved));
        });
        var recorded = _evidence.Entries.Count;

        foreach (var denied in new[] { false, true })
            await Assert.ThrowsAsync<PreviewException>(() => NewService(stale).EndConsentAsync(_session, b.PreviewId, denied, "window_elapsed", CancellationToken.None));
        await stale.SaveChangesAsync(); // what the evidence log does on the same context: nothing stale is flushed

        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(moved, step.Status);
        Assert.Equal(previewMoved, preview.Status);
        Assert.Equal(recorded, _evidence.Entries.Count);
    }

    // The same overwrite one step earlier: a parallel /reconcile saw the group land while the submit call was out, and the call then answers with an error.
    [Fact]
    public async Task ASubmitError_NeverOverwritesALandingAnotherRequestRecorded()
    {
        var b = await BuildPreviewAsync();
        _mcp.SubmitFails = true;
        _mcp.DuringSubmit = () => InAnotherRequestAsync(async o =>
        {
            await o.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Confirmed));
            await o.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Completed));
        });
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Equal(b.Group.TxIds, r.TxIds);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Confirmed, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(ActionPreviewStatus.Completed, preview.Status);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "submission_failed");
    }

    // The caller goes away right after the new round is stored: the round stays open, because the phone is asked for it.
    [Fact]
    public async Task ACallerThatDisconnectsWhileANewConsentRoundIsRecorded_DoesNotAbortTheRound()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_first", "482193", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = r => r.RequireConsent
            ? new WalletSignOutcome.StepUp("ar_second", "193820", 300, 2)
            : new WalletSignOutcome.Rejected(401, WalletSigningClient.ConsentNotUsableError);
        using var caller = new CancellationTokenSource();
        _evidence.BeforeAppend = kind => { if (kind == "consent_requested") caller.Cancel(); };
        await using (var db = NewContext())
            Assert.Equal(ConfirmOutcome.ConsentPending, (await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", caller.Token)).Outcome);
        Assert.Equal(StepStatus.AwaitingConsent, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.Equal(2, _evidence.Entries.Count(e => e.Kind == "consent_requested"));
    }

    /// <summary>A follower whose node lags: while it waits, another request sees the group land and settles the step.</summary>
    private sealed class LaggingConfirmer(TxConfirmationState state, Func<Task> meanwhile) : ITransactionConfirmer
    {
        public async Task<TxConfirmation> WaitAsync(string network, string txId, ulong lastValid, CancellationToken ct = default) { await meanwhile(); return new TxConfirmation(state, 0); }
    }

    // BCHAT-048, the same overwrite one step later: two requests follow one submitted step.
    [Theory]
    [InlineData(TxConfirmationState.Expired)]
    [InlineData(TxConfirmationState.Rejected)]
    public async Task AStepAnotherRequestSawLand_IsNeverOverwrittenAsFailed(TxConfirmationState late)
    {
        var b = await BuildPreviewAsync();
        await using var db = NewContext();
        var confirmer = new LaggingConfirmer(late, () => InAnotherRequestAsync(async o =>
        {
            await o.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, StepStatus.Confirmed));
            await o.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Completed));
        }));
        var r = await new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp, confirmer, _evidence, _clock, NullLogger<ConfirmService>.Instance)
            .ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, ConfirmService.BackendOrigin(_tenant), CancellationToken.None);

        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Equal(b.Group.TxIds, r.TxIds);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Confirmed, step.Status);
        Assert.Equal(ActionPreviewStatus.Completed, preview.Status);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "submission_failed");
    }

    [Fact]
    public async Task ResumeAfterConsent_WhenX402WasDisabledDuringThePhoneWait_SignsNothing()
    {
        var b = await BuildX402PreviewAsync();
        var (handler, _, facilitator) = X402Handler();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_x402", "4821", 300, 2);
        Assert.Equal(ConfirmOutcome.ConsentPending, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler])).Outcome);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;

        await InAnotherRequestAsync(db => db.Tenants.ExecuteUpdateAsync(u => u.SetProperty(t => t.X402Enabled, false)));
        ConfirmResult r;
        await using (var db = NewContext())
            r = await NewService(db, handlers: [handler]).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal("feature_disabled", r.ErrorCode);
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
        Assert.Empty(facilitator.Settled);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Failed, step.Status);
        Assert.Equal(ActionPreviewStatus.Failed, preview.Status);
    }

    /// <summary>An evidence key store whose check of the active key ends the given way (BCHAT-053).</summary>
    private sealed class CheckedKeys(Exception? error) : IEvidenceKeyStore
    {
        public Task EnsureActiveKeyMatchesAsync(CancellationToken ct) => error is null ? Task.CompletedTask : Task.FromException(error);
        public Task<string> GetActiveKidAsync(CancellationToken ct) => throw new NotSupportedException();
        public Task<byte[]> SignAsync(string kid, byte[] data, CancellationToken ct) => throw new NotSupportedException();
        public Task<IReadOnlyList<EvidencePublicKey>> GetPublicKeysAsync(CancellationToken ct) => throw new NotSupportedException();
        public Task<string> RotateAsync(CancellationToken ct) => throw new NotSupportedException();
    }

    private ConfirmService WithKeys(ChatDbContext db, Exception? error, bool knownMismatch = false) => new(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp,
        _confirmer, _evidence, _clock, NullLogger<ConfirmService>.Instance, evidenceKeys: new CheckedKeys(error),
        evidenceKeyStatus: new Biatec.Chat.Api.Evidence.Keys.EvidenceKeyStatus { Mismatched = knownMismatch });

    [Fact]
    public async Task Confirm_WithAMismatchedEvidenceKey_SignsNothing_AndThePreviewCanBeConfirmedLater()
    {
        var b = await BuildPreviewAsync();
        await using (var db = NewContext())
        {
            var r = await WithKeys(db, new EvidenceKeyMismatchException("ev-1", "test")).ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, "https://chat.biatec.io", CancellationToken.None);
            Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
            Assert.Equal(ConfirmService.EvidenceUnavailableCode, r.ErrorCode);
        }
        Assert.Empty(_oidc.Calls);
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);

        // Known to be wrong, and the comparison cannot be made now: still refused.
        await using (var db = NewContext())
            Assert.Equal(ConfirmService.EvidenceUnavailableCode, (await WithKeys(db, new TimeoutException(), knownMismatch: true).ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, "https://chat.biatec.io", CancellationToken.None)).ErrorCode);
        Assert.Empty(_oidc.Calls);

        // A check that could not be made is not a mismatch: evidence stays best effort, as for every other failure.
        await using (var db = NewContext())
            Assert.Equal(ConfirmOutcome.Landed, (await WithKeys(db, new TimeoutException()).ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, "https://chat.biatec.io", CancellationToken.None)).Outcome);
    }

    [Fact]
    public async Task ResumeAfterConsent_WithAMismatchedEvidenceKey_SignsNothing()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_key", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;

        await using (var db = NewContext())
            Assert.Equal(ConfirmService.EvidenceUnavailableCode, (await WithKeys(db, new EvidenceKeyMismatchException("ev-1", "test"))
                .ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None)).ErrorCode);
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(StepStatus.Failed, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    private sealed class StaleGate : IPreviewFreshnessGate
    {
        public Task<string?> CheckAsync(ActionPreview preview, ActionStep pendingStep, CancellationToken ct) => Task.FromResult<string?>("The fee rate moved.");
    }

    [Fact]
    public async Task ResumeAfterConsent_WhenThePreviewWentStaleDuringThePhoneWait_SignsNothing()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_stale", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;

        ConfirmResult r;
        await using (var db = NewContext())
        {
            var svc = new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp, _confirmer, _evidence, _clock,
                NullLogger<ConfirmService>.Instance, freshnessGates: [new StaleGate()]);
            r = await svc.ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);
        }
        Assert.Equal("preview_stale", r.ErrorCode);
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(StepStatus.Failed, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    [Fact]
    public async Task ResumeAfterConsent_WhenTheStepWasCancelledMeanwhile_ARefusalDoesNotOverwriteIt()
    {
        var b = await BuildX402PreviewAsync();
        var (handler, _, _) = X402Handler();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_race2", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash, handlers: [handler]);
        _oidc.Override = null;
        await using (var db = NewContext())
            Assert.Equal(CancelOutcome.Cancelled, (await new CancelService(db, _clock, NullLogger<CancelService>.Instance).CancelAsync(_session, b.PreviewId, b.Group.GroupHash, CancellationToken.None)).Outcome);

        await InAnotherRequestAsync(db => db.Tenants.ExecuteUpdateAsync(u => u.SetProperty(t => t.X402Enabled, false)));
        await using (var db = NewContext())
            await Assert.ThrowsAsync<PreviewException>(() => NewService(db, handlers: [handler]).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None));
        Assert.Equal(StepStatus.Cancelled, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    // BCHAT-002: a cancel that won the step row means nothing is ever signed or submitted.
    [Fact]
    public async Task Cancel_BeforeTheApprovalIsRedeemed_MeansNothingIsSignedOrSubmitted()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_race", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        _oidc.Override = null;
        var signsBefore = _oidc.Calls.Count;

        await using (var db = NewContext())
            Assert.Equal(CancelOutcome.Cancelled, (await new Biatec.Chat.Api.Chat.Cancel.CancelService(db, _clock, NullLogger<Biatec.Chat.Api.Chat.Cancel.CancelService>.Instance)
                .CancelAsync(_session, b.PreviewId, b.Group.GroupHash, CancellationToken.None)).Outcome);
        await using (var db = NewContext())
            await Assert.ThrowsAsync<PreviewException>(() => NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None));
        Assert.Equal(signsBefore, _oidc.Calls.Count);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(ActionPreviewStatus.Cancelled, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Theory]
    [InlineData(null)]
    [InlineData("https://evil.example")]
    public async Task ResumeAfterConsent_WithoutAValidStoredOrigin_ReportsTheBackendOrigin(string? stored)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_x", "4821", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash, pageOrigin: "https://dex.biatec.io");
        _oidc.Override = null;
        // A row written before the column existed (null), or one that no longer matches the tenant's registered origins.
        await using (var db = NewContext())
            await db.ConsentRequests.ExecuteUpdateAsync(u => u.SetProperty(c => c.Origin, stored));

        await using (var db = NewContext())
            await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);
        Assert.Equal("https://chat.biatec.io", _oidc.Calls[^1].Request.Origin);
    }

    [Fact]
    public async Task SessionWithoutSignScope_GetsReauthorize_AndIsNeverSigned()
    {
        GrantScopes("openid");
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.ScopeRequired, r.Outcome);
        Assert.Equal("sign", r.ReauthorizeScope);
        Assert.Empty(_oidc.Calls);
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status); // can confirm again after elevation
    }

    [Fact]
    public async Task StepUpChallenge_StoresAConsentRequest_AndReportsConsentPending()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_8f2c", "4821", 300, 2);
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.ConsentPending, r.Outcome);
        Assert.Equal(Biatec.Chat.Api.Contracts.ConsentState.Pending, r.Consent!.State);
        Assert.Equal("4821", r.Consent.BindingCode);
        Assert.Equal(b.PreviewId.ToString(), r.Consent.PreviewId);
        Assert.Equal(_clock.Now.AddSeconds(300), r.Consent.ExpiresAt);
        Assert.Empty(_mcp.Submits);

        await using var db = NewContext();
        var consent = await db.ConsentRequests.SingleAsync();
        Assert.Equal("ar_8f2c", consent.AuthReqId);
        Assert.Equal(b.Group.GroupHash, consent.SubjectHash);
        Assert.Equal(Biatec.Chat.Core.Data.ConsentStatus.Pending, consent.Status);
        Assert.Equal(StepStatus.AwaitingConsent, (await LoadAsync(b.PreviewId)).Step.Status);
        Assert.Contains(_evidence.Entries, e => e.Kind == "consent_requested");
        // The challenge id and binding code are kept out of evidence payloads.
        Assert.DoesNotContain("ar_8f2c", string.Concat(_evidence.Entries.Select(e => e.Payload.ToJsonString())));
    }

    [Fact]
    public async Task OidcOutage_SaysSignInServiceUnavailable_KeepsSessionAndVault_AndRecordsAnOutageEvent_ThenRetrySucceeds()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.Unavailable("HttpRequestException");
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.SignInUnavailable, r.Outcome);
        Assert.Contains("sign-in service is unavailable", r.Message);
        Assert.Empty(_mcp.Submits);
        Assert.Contains(_evidence.Entries, e => e.Kind == "oidc_outage");

        // Still Authenticated, vault untouched (tokens and scopes), preview awaiting confirmation again.
        await using (var db = NewContext())
            Assert.Equal(SessionTier.Authenticated, (await db.ChatSessions.AsNoTracking().SingleAsync()).Tier);
        Assert.Equal(["openid", "sign"], _vault.Items[_session.Id.ToString("N")].Scopes);
        Assert.Equal("ACCESS-TOKEN-SECRET", _vault.Items[_session.Id.ToString("N")].AccessToken);
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);

        _oidc.Override = null;
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
    }

    [Fact]
    public async Task TokenRefreshOutage_IsTreatedAsSignInServiceUnavailable()
    {
        _vault.RefreshFails = true;
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.SignInUnavailable, r.Outcome);
        Assert.Empty(_oidc.Calls);
        Assert.Single(_vault.Items);
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task OidcRefusal_FailsThePreview_WithoutSubmitting()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.Rejected(403, "some_other_refusal");
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Contains("Signing was refused", r.Message);
        Assert.Equal("some_other_refusal", r.ErrorCode);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(ActionPreviewStatus.Failed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task SubmitFailure_FailsThePreview_AndRecordsIt()
    {
        _mcp.SubmitFails = true;
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal("submit_failed", r.ErrorCode);
        Assert.Contains(_evidence.Entries, e => e.Kind == "submission_failed");
        Assert.Equal(ActionPreviewStatus.Failed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task SubmitThatThrows_IsUnknown_StepStaysSubmittedWithTxIds_AndIsTrackedOnChain()
    {
        _mcp.SubmitThrows = true;
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        // The group did land even though the submit call timed out.
        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Contains(_evidence.Entries, e => e.Kind == "submission_unknown");
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "submission_failed");
        Assert.Equal(ActionPreviewStatus.Completed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    // HttpClient reports its own timeout as a cancellation, although the caller is still waiting: the group may have been broadcast.
    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task SubmitThatTimesOut_IsReportedAsSubmittedWithAnUnknownOutcome(bool afterPhoneApproval)
    {
        _mcp.DuringSubmit = () => throw new TaskCanceledException("The request was canceled due to the configured HttpClient.Timeout.", new TimeoutException());
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildPreviewAsync();
        if (afterPhoneApproval) _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_timeout", "4821", 300, 2);
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        if (afterPhoneApproval)
        {
            Assert.Equal(ConfirmOutcome.ConsentPending, r.Outcome);
            _oidc.Override = null;
            await using var db = NewContext();
            r = await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None);
        }

        Assert.Equal(ConfirmOutcome.Submitted, r.Outcome);
        Assert.Equal(b.Group.TxIds, r.TxIds);
        Assert.Equal("TaskCanceledException", Assert.Single(_evidence.Entries, e => e.Kind == "submission_unknown").Payload["error"]!.GetValue<string>());
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(ActionPreviewStatus.InProgress, preview.Status);
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task ATimeoutBeforeAnythingIsHandedOver_StaysAPlainFailure(bool afterPhoneApproval)
    {
        var b = await BuildPreviewAsync();
        if (afterPhoneApproval)
        {
            _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_early", "4821", 300, 2);
            await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        }
        _oidc.Override = _ => throw new TaskCanceledException("timeout", new TimeoutException());
        if (afterPhoneApproval)
        {
            await using var db = NewContext();
            Assert.Equal("resume_failed", (await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None)).ErrorCode);
        }
        else await Assert.ThrowsAsync<TaskCanceledException>(() => ConfirmAsync(b.PreviewId, b.Group.GroupHash));

        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(afterPhoneApproval ? StepStatus.Expired : StepStatus.Pending, step.Status);
        Assert.Equal(afterPhoneApproval ? ActionPreviewStatus.Expired : ActionPreviewStatus.Proposed, preview.Status);
        Assert.Empty(step.TxIds);
        Assert.Empty(_mcp.Submits);
        Assert.DoesNotContain(_evidence.Entries, e => e.Kind == "submission_unknown");
    }

    [Fact]
    public async Task SubmitThatThrows_AndNotSeenOnChain_StaysSubmitted_NeverFailed_ThenReconcileLandsIt()
    {
        _mcp.SubmitThrows = true;
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildPreviewAsync();
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Submitted, r.Outcome);
        Assert.DoesNotContain("Nothing moved", r.Message);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.Equal(b.Group.TxIds, step.TxIds);
        Assert.Equal(ActionPreviewStatus.InProgress, preview.Status);

        _confirmer.Result = new TxConfirmation(TxConfirmationState.Confirmed, 777);
        await using (var db = NewContext())
        {
            var svc = new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp, _confirmer, _evidence, _clock, NullLogger<ConfirmService>.Instance);
            var rec = await svc.ReconcileAsync(_session, b.PreviewId, CancellationToken.None);
            Assert.Equal(ConfirmOutcome.Landed, rec.Outcome);
        }
        (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Confirmed, step.Status);
        Assert.Equal(ActionPreviewStatus.Completed, preview.Status);
        Assert.Contains(_evidence.Entries, e => e.Kind == "action_receipt" && e.Payload["confirmedRound"]!.GetValue<string>() == "777");
    }

    // BCHAT-059, BCHAT-060: a caller that lost the answer asks about the step it confirmed and gets what is stored, never a guess.
    [Theory]
    [InlineData(StepStatus.Pending, ActionPreviewStatus.Proposed, null, ConfirmOutcome.AwaitingConfirmation, null)]
    [InlineData(StepStatus.Pending, ActionPreviewStatus.Confirmed, null, ConfirmOutcome.InProgress, null)]
    [InlineData(StepStatus.AwaitingConsent, ActionPreviewStatus.Confirmed, ConsentStatus.Approved, ConfirmOutcome.InProgress, null)]
    [InlineData(StepStatus.Signed, ActionPreviewStatus.Confirmed, ConsentStatus.Approved, ConfirmOutcome.InProgress, null)]
    [InlineData(StepStatus.Confirmed, ActionPreviewStatus.InProgress, null, ConfirmOutcome.Landed, null)] // a landed step of a longer action
    [InlineData(StepStatus.Failed, ActionPreviewStatus.Failed, null, ConfirmOutcome.Failed, "action_failed")]
    [InlineData(StepStatus.Cancelled, ActionPreviewStatus.Cancelled, null, ConfirmOutcome.Failed, "action_cancelled")]
    [InlineData(StepStatus.Cancelled, ActionPreviewStatus.Cancelled, ConsentStatus.Denied, ConfirmOutcome.Failed, "consent_denied")]
    [InlineData(StepStatus.Expired, ActionPreviewStatus.Expired, null, ConfirmOutcome.Failed, "preview_expired")]
    [InlineData(StepStatus.Expired, ActionPreviewStatus.Expired, ConsentStatus.Expired, ConfirmOutcome.Failed, "consent_expired")]
    public async Task ReconcileWithAGroupHash_ReportsWhatIsStoredOnThatStep(StepStatus step, ActionPreviewStatus preview, ConsentStatus? consent, ConfirmOutcome outcome, string? code)
    {
        var b = await BuildPreviewAsync();
        await using var db = NewContext();
        if (consent is { } c)
        {
            var stepId = (await LoadAsync(b.PreviewId)).Step.Id;
            db.ConsentRequests.Add(new ConsentRequest { Id = Guid.NewGuid(), StepId = stepId, SubjectHash = b.Group.GroupHash, AuthReqId = "ar_1", BindingCode = "4821", ExpiresAt = _clock.Now.AddMinutes(5), Status = c });
            await db.SaveChangesAsync();
        }
        await db.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, step));
        await db.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, preview));

        var r = await NewService(db).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, b.Group.GroupHash.ToUpperInvariant());

        Assert.Equal((outcome, code), (r.Outcome, r.ErrorCode));
        Assert.Empty(_oidc.Calls);
        Assert.Empty(_mcp.Submits);
        Assert.Empty(_evidence.Entries);
        var after = await LoadAsync(b.PreviewId);
        Assert.Equal((step, preview), (after.Step.Status, after.Preview.Status));
    }

    // "Submitted" is stored before the broadcast: past the expiry (and a margin) an unfinished confirm can never land, and says so instead of "in progress" for ever.
    [Theory]
    [InlineData(StepStatus.Pending, null)]
    [InlineData(StepStatus.Signed, ConsentStatus.Approved)]
    [InlineData(StepStatus.AwaitingConsent, ConsentStatus.Approved)]
    public async Task ReconcileOfAConfirmThatNeverFinished_IsExpired_OnlyWellAfterTheExpiry(StepStatus stuck, ConsentStatus? consent)
    {
        var b = await BuildPreviewAsync(expiresInSeconds: 1500);
        await using (var seed = NewContext())
        {
            if (consent is { } c)
                seed.ConsentRequests.Add(new ConsentRequest { Id = Guid.NewGuid(), StepId = (await LoadAsync(b.PreviewId)).Step.Id, SubjectHash = b.Group.GroupHash, AuthReqId = "ar_1", BindingCode = "4821", ExpiresAt = _clock.Now.AddMinutes(5), Status = c });
            await seed.SaveChangesAsync();
            await seed.ActionSteps.ExecuteUpdateAsync(u => u.SetProperty(s => s.Status, stuck));
            await seed.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.Status, ActionPreviewStatus.Confirmed));
        }
        async Task<ConfirmResult> AskAsync()
        {
            await using var db = NewContext();
            return await NewService(db).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, b.Group.GroupHash);
        }

        _clock.Now = _clock.Now.AddSeconds(1500) + ConfirmService.LapsedAfter - TimeSpan.FromSeconds(1);
        Assert.Equal(ConfirmOutcome.InProgress, (await AskAsync()).Outcome);
        Assert.Equal(stuck, (await LoadAsync(b.PreviewId)).Step.Status);

        _clock.Now = _clock.Now.AddSeconds(1);
        var r = await AskAsync();
        Assert.Equal((ConfirmOutcome.Failed, "preview_expired"), (r.Outcome, r.ErrorCode));
        var after = await LoadAsync(b.PreviewId);
        Assert.Equal((StepStatus.Expired, ActionPreviewStatus.Expired), (after.Step.Status, after.Preview.Status));
        Assert.Single(_evidence.Entries, e => e.Kind == "confirm_aborted");
        Assert.Equal(ConfirmOutcome.Failed, (await AskAsync()).Outcome); // and it stays an end
        Assert.Empty(_mcp.Submits);
    }

    // The answer "nothing was submitted" holds even against a request that is still running after all.
    [Theory]
    [InlineData(false, "signed")]
    [InlineData(true, "signed")]
    [InlineData(false, "step_up")]
    [InlineData(true, "step_up")]
    [InlineData(true, "new_round")]
    [InlineData(false, "unavailable")]
    [InlineData(true, "unavailable")]
    [InlineData(false, "rejected")]
    [InlineData(true, "rejected")]
    [InlineData(false, "invalid_token")]
    [InlineData(false, "throws")]
    [InlineData(true, "throws")]
    public async Task AStepGivenUpAsExpiredWhileItIsBeingSigned_IsNeverSubmitted_WhateverBiatecOidcAnswers(bool afterPhoneApproval, string answer)
    {
        var b = await BuildPreviewAsync();
        if (afterPhoneApproval)
        {
            _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_late", "4821", 300, 2);
            await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        }
        var signing = new FakeOidc(_user);
        signing.Override = request =>
        {
            _clock.Now = _clock.Now.AddHours(1);
            using (var other = NewContext())
                Assert.Equal("preview_expired", NewService(other).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, b.Group.GroupHash).GetAwaiter().GetResult().ErrorCode);
            signing.Override = answer == "new_round" ? _ => new WalletSignOutcome.StepUp("ar_round2", "1111", 300, 2) : null;
            return answer switch
            {
                "signed" => signing.SignAsync("x", request).GetAwaiter().GetResult(),
                "step_up" => new WalletSignOutcome.StepUp("ar_again", "1111", 300, 2),
                "new_round" => new WalletSignOutcome.Rejected(403, WalletSigningClient.ConsentNotUsableError),
                "unavailable" => new WalletSignOutcome.Unavailable("down"),
                "throws" => throw new InvalidOperationException("boom"),
                _ => new WalletSignOutcome.Rejected(403, answer),
            };
        };

        await using var db = NewContext();
        var svc = NewService(db, signing, recorder: new SavingRecorder(db));
        Task<ConfirmResult> RunAsync() => afterPhoneApproval
            ? svc.ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None)
            : svc.ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, ConfirmService.BackendOrigin(_tenant), CancellationToken.None);
        if (answer == "throws") await Assert.ThrowsAsync<InvalidOperationException>(RunAsync);
        else
        {
            var r = await RunAsync();
            Assert.DoesNotContain(r.Outcome, new[] { ConfirmOutcome.Landed, ConfirmOutcome.Submitted, ConfirmOutcome.ConsentPending });
            if (answer is "signed" or "new_round") Assert.Equal("preview_expired", r.ErrorCode);
        }
        await db.SaveChangesAsync(); // nothing stale is left on the context either

        // Neither a second confirm nor a second approval brings the step back.
        await using var later = NewContext();
        await Assert.ThrowsAsync<PreviewException>(() => NewService(later).ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, ConfirmService.BackendOrigin(_tenant), CancellationToken.None));
        await Assert.ThrowsAsync<PreviewException>(() => NewService(later).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED", CancellationToken.None));
        Assert.Empty(_mcp.Submits);
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal((StepStatus.Expired, ActionPreviewStatus.Expired), (step.Status, preview.Status));
        Assert.Empty(step.TxIds);
    }

    // The second step of a two-step action is planned, not built: its hash on the card is blank. Asking about it must not be answered with step 1's landing.
    [Theory]
    [InlineData("")]
    [InlineData("  ")]
    public async Task ReconcileWithABlankHash_IsRefused_NeverAnsweredForAnotherStep(string blank)
    {
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildPreviewAsync();
        await using var db = NewContext();
        await db.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.CanonicalJson, "{\"intent\":\"send\",\"totalSteps\":2}"));
        Assert.Equal(ConfirmOutcome.Submitted, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Confirmed, 777);
        var ex = await Assert.ThrowsAsync<PreviewException>(() => NewService(db).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, blank));
        Assert.Equal(PreviewError.HashMismatch, ex.Error);
        Assert.Equal(StepStatus.Submitted, (await LoadAsync(b.PreviewId)).Step.Status);
    }

    [Fact]
    public async Task ReconcileWithABlankHash_AfterStepOneLanded_IsRefused_NotReportedAsLanded()
    {
        var b = await BuildPreviewAsync();
        await using var db = NewContext();
        await db.ActionPreviews.ExecuteUpdateAsync(u => u.SetProperty(p => p.CanonicalJson, "{\"intent\":\"send\",\"totalSteps\":2}"));
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        Assert.Equal(ActionPreviewStatus.InProgress, (await LoadAsync(b.PreviewId)).Preview.Status); // step 2 is planned, not built
        var ex = await Assert.ThrowsAsync<PreviewException>(() => NewService(db).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, ""));
        Assert.Equal(PreviewError.HashMismatch, ex.Error);
    }

    [Fact]
    public async Task ReconcileWithTheHashOfNoStep_IsRefused()
    {
        var b = await BuildPreviewAsync();
        await using var db = NewContext();
        var ex = await Assert.ThrowsAsync<PreviewException>(() => NewService(db).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, new string('b', 64)));
        Assert.Equal(PreviewError.HashMismatch, ex.Error);
    }

    // The widget reconciles while the confirm may still be following the same transaction: both see it land, one receipt is recorded.
    [Fact]
    public async Task AReconcileThatSeesALandingAlreadyRecorded_ReportsIt_AndRecordsNoSecondReceipt()
    {
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildPreviewAsync();
        Assert.Equal(ConfirmOutcome.Submitted, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Confirmed, 777);
        _confirmer.DuringWait = async () =>
        {
            _confirmer.DuringWait = null;
            await using var other = NewContext();
            Assert.Equal(ConfirmOutcome.Landed, (await NewService(other).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, b.Group.GroupHash)).Outcome);
        };
        await using var db = NewContext();
        var r = await NewService(db).ReconcileAsync(_session, b.PreviewId, CancellationToken.None, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Landed, r.Outcome);
        Assert.Equal(b.Group.TxIds, r.TxIds);
        Assert.Single(_evidence.Entries, e => e.Kind == "action_receipt");
    }

    [Fact]
    public async Task SubmittedStepThatNeverLands_ExpiresOnReconcile_AndFailsThePreviewSoItCanBeRebuilt()
    {
        _mcp.SubmitThrows = true;
        _confirmer.Result = new TxConfirmation(TxConfirmationState.Pending);
        var b = await BuildPreviewAsync();
        Assert.Equal(ConfirmOutcome.Submitted, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        Assert.Equal(711399UL, _confirmer.LastValidSeen);

        _confirmer.Result = new TxConfirmation(TxConfirmationState.Expired, Error: "last_valid_passed");
        await using (var db = NewContext())
        {
            var svc = new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, _oidc, _mcp, _confirmer, _evidence, _clock, NullLogger<ConfirmService>.Instance);
            var rec = await svc.ReconcileAsync(_session, b.PreviewId, CancellationToken.None);
            Assert.Equal(ConfirmOutcome.Failed, rec.Outcome);
            Assert.Equal("expired", rec.ErrorCode);
        }
        var (preview, step) = await LoadAsync(b.PreviewId);
        Assert.Equal(StepStatus.Failed, step.Status);
        Assert.Equal(ActionPreviewStatus.Failed, preview.Status);
        Assert.Contains(_evidence.Entries, e => e.Kind == "submission_failed" && e.Payload["reason"]!.GetValue<string>() == "expired");
    }

    [Fact]
    public async Task UnexpectedErrorAfterConfirm_RevertsThePreview_SoItCanBeConfirmedAgain()
    {
        var b = await BuildPreviewAsync();
        _vault.Explodes = true;
        await Assert.ThrowsAsync<InvalidOperationException>(() => ConfirmAsync(b.PreviewId, b.Group.GroupHash));
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);
        Assert.Contains(_evidence.Entries, e => e.Kind == "confirm_aborted");

        _vault.Explodes = false;
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
    }

    [Fact]
    public async Task AbortedRequestDuringSigning_RevertsThePreview_AndRecordsTheAbort()
    {
        var b = await BuildPreviewAsync();
        using var cts = new CancellationTokenSource();
        var aborting = new FakeOidc(_user) { Override = _ => { cts.Cancel(); throw new OperationCanceledException(cts.Token); } };
        await using (var db = NewContext())
        {
            var svc = new ConfirmService(db, new ActionPreviewService(db, _clock), new ScopeGuard(_vault, _clock), _vault, aborting, _mcp, _confirmer, _evidence, _clock, NullLogger<ConfirmService>.Instance);
            await Assert.ThrowsAnyAsync<OperationCanceledException>(() => svc.ConfirmAsync(_tenant, _session, b.PreviewId, b.Group.GroupHash, Biatec.Chat.Api.Chat.Confirm.ConfirmService.BackendOrigin(_tenant), cts.Token));
        }
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);
        Assert.Contains(_evidence.Entries, e => e.Kind == "confirm_aborted" && e.Payload["reason"]!.GetValue<string>() == "cancelled");
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
    }

    [Fact]
    public async Task InvalidToken_RevertsThePreview_SoItCanBeConfirmedAfterReauth()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.Rejected(401, "invalid_token");
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.SignInRequired, r.Outcome);
        Assert.Equal(ActionPreviewStatus.Proposed, (await LoadAsync(b.PreviewId)).Preview.Status);

        _oidc.Override = null;
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
    }

    [Fact]
    public async Task ConcurrentConfirms_OfTheSameGroup_SignAndSubmitOnce()
    {
        var b = await BuildPreviewAsync();
        var results = await Task.WhenAll(
            Enumerable.Range(0, 4).Select(async _ =>
            {
                try { return (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome.ToString(); }
                catch (PreviewException) { return "refused"; }
            }));

        Assert.Equal(1, results.Count(x => x == "Landed"));
        Assert.Single(_oidc.Calls);
        Assert.Single(_mcp.Submits);
    }

    [Fact]
    public async Task SecondConfirm_OfTheSameGroup_IsRefused_NoDoubleSigning()
    {
        var b = await BuildPreviewAsync();
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);
        await Assert.ThrowsAsync<PreviewException>(() => ConfirmAsync(b.PreviewId, b.Group.GroupHash));
        Assert.Single(_oidc.Calls);
        Assert.Single(_mcp.Submits);
    }

    [Fact]
    public async Task ExpiredOrTooCloseToExpiry_IsRefused_BeforeSigning()
    {
        var b = await BuildPreviewAsync(expiresInSeconds: 300); // under the 600 second Confirm gate
        var ex = await Assert.ThrowsAsync<PreviewException>(() => ConfirmAsync(b.PreviewId, b.Group.GroupHash));
        Assert.Equal(PreviewError.TooCloseToExpiry, ex.Error);
        Assert.Empty(_oidc.Calls);
    }

    [Fact]
    public async Task MultiStepAction_CompletesOnlyOnTheFinalStep()
    {
        var group = AlgorandGroup.Ensure([Pay(_user.Address, 1_000_000)]);
        Guid previewId;
        await using (var db = NewContext())
        {
            var snap = await new ActionPreviewService(db, _clock).CreateAsync(new NewPreviewSpec(_session.ConversationId, "wallet.transfer",
                "{\"totalSteps\":2}",
                [new NewStepSpec(ActionStepKind.Sign, group.GroupHash, _clock.Now.AddSeconds(1500), JsonSerializer.Serialize(group.ToBase64()),
                    SenderAddress: _user.Address.EncodeAsString(), Network: Network)]));
            previewId = snap.Preview.Id;
        }
        Assert.Equal(ConfirmOutcome.Landed, (await ConfirmAsync(previewId, group.GroupHash)).Outcome);
        Assert.Equal(ActionPreviewStatus.InProgress, (await LoadAsync(previewId)).Preview.Status);
    }

    // ---- T-240: the refusals of the real signing endpoint, as codes the widget renders ----

    [Theory]
    [InlineData(403, "consent_unavailable", "no_active_device", null, "no_active_device", true)]
    [InlineData(403, "daily_cap_exceeded", null, "100.00", "no_device_daily_cap", true)]
    [InlineData(403, "client_paused", null, null, "client_paused", true)]
    [InlineData(403, "unproven_client_blocked", null, null, "unproven_client_blocked", false)]
    [InlineData(403, "consent_unsupported_operation", null, null, "consent_unsupported", false)]
    [InlineData(403, "consent_unsupported_network", null, null, "consent_unsupported", false)]
    [InlineData(429, "too_many_pending_requests", null, null, "too_many_pending", true)]
    [InlineData(429, "rate_limited", null, null, "too_many_pending", true)]
    public async Task OidcNamedRefusals_AreMappedToTheUserFacingCode(int status, string error, string? reason, string? capEur, string code, bool confirmable)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.Rejected(status, error, reason, capEur);
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);

        Assert.Equal(ConfirmOutcome.Failed, r.Outcome);
        Assert.Equal(code, r.ErrorCode);
        Assert.Contains("Nothing was signed", r.Message);
        if (capEur is not null) Assert.Contains("100.00 EUR", r.Message);
        Assert.Empty(_mcp.Submits);
        Assert.Equal(confirmable ? ActionPreviewStatus.Proposed : ActionPreviewStatus.Failed, (await LoadAsync(b.PreviewId)).Preview.Status);
        // The wire body carries the code (the confirm endpoint and the consent stream both build it this way).
        Assert.Equal(code, Biatec.Chat.Api.Consent.ConsentEndpoints.ToResponse(r).ErrorCode);
    }

    [Fact]
    public async Task ConsentUnavailableForAnotherReason_IsNotTakenForNoDevice()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.Rejected(403, "consent_unavailable", "something_else");
        var r = await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        Assert.Equal("consent_unavailable", r.ErrorCode);
        Assert.Equal(ActionPreviewStatus.Failed, (await LoadAsync(b.PreviewId)).Preview.Status);
    }

    [Fact]
    public async Task ConsentNotUsableOnResume_StartsExactlyOneNewRound_ThenStops()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_first", "482193", 300, 2);
        Assert.Equal(ConfirmOutcome.ConsentPending, (await ConfirmAsync(b.PreviewId, b.Group.GroupHash)).Outcome);

        // The first approval's elevated token is refused as "consent not usable": one new challenge, the same group, asking for consent.
        _oidc.Override = r => r.RequireConsent
            ? new WalletSignOutcome.StepUp("ar_second", "193820", 300, 2)
            : new WalletSignOutcome.Rejected(401, WalletSigningClient.ConsentNotUsableError);
        ConfirmResult second;
        await using (var db = NewContext())
            second = await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED-1", CancellationToken.None);
        Assert.Equal(ConfirmOutcome.ConsentPending, second.Outcome);
        Assert.Equal("193820", second.Consent!.BindingCode);
        await using (var db = NewContext())
        {
            var requests = await db.ConsentRequests.AsNoTracking().OrderBy(c => c.ExpiresAt).ToListAsync();
            Assert.Equal(["ar_first", "ar_second"], requests.Select(c => c.AuthReqId).OrderBy(x => x));
            Assert.Equal(StepStatus.AwaitingConsent, (await db.ActionSteps.AsNoTracking().SingleAsync()).Status);
        }
        Assert.Equal(3, _oidc.Calls.Count);
        Assert.True(_oidc.Calls[2].Request.RequireConsent);
        Assert.Equal("ACCESS-TOKEN-SECRET", _oidc.Calls[2].Bearer); // the session's own token, not the spent elevated one

        // The second approval fails the same way: no third round, the preview ends.
        _oidc.Override = _ => new WalletSignOutcome.Rejected(401, WalletSigningClient.ConsentNotUsableError);
        ConfirmResult third;
        await using (var db = NewContext())
            third = await NewService(db).ResumeAfterConsentAsync(_tenant, _session, b.PreviewId, "ELEVATED-2", CancellationToken.None);
        Assert.Equal(ConfirmOutcome.Failed, third.Outcome);
        Assert.Equal(WalletSigningClient.ConsentNotUsableError, third.ErrorCode);
        Assert.Equal(ActionPreviewStatus.Failed, (await LoadAsync(b.PreviewId)).Preview.Status);
        Assert.Equal(4, _oidc.Calls.Count);
        await using (var db = NewContext()) Assert.Equal(2, await db.ConsentRequests.CountAsync());
    }

    [Fact]
    public async Task ADenialForAWrongBindingCode_CarriesCodeFailed()
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_code", "482193", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        ConfirmResult r;
        await using (var db = NewContext())
            r = await NewService(db).EndConsentAsync(_session, b.PreviewId, denied: true, "code_failed", CancellationToken.None);
        Assert.Equal("code_failed", r.ErrorCode);
        Assert.Equal("code_failed", Biatec.Chat.Api.Consent.ConsentEndpoints.ToResponse(r).ErrorCode);
    }

    [Theory]
    [InlineData("deny")]
    [InlineData(null)]
    public async Task APlainDenial_KeepsConsentDenied(string? reason)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_deny", "482193", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        Assert.Equal("consent_denied", (await NewService(db).EndConsentAsync(_session, b.PreviewId, denied: true, reason, CancellationToken.None)).ErrorCode);
    }

    [Theory]
    [InlineData("preview_expired")]
    [InlineData("receipt_missing")]
    [InlineData("receipt_invalid")]
    [InlineData("resume_failed")]
    public async Task EndedConsent_CarriesItsErrorCodeOnTheWire(string code)
    {
        var b = await BuildPreviewAsync();
        _oidc.Override = _ => new WalletSignOutcome.StepUp("ar_end", "482193", 300, 2);
        await ConfirmAsync(b.PreviewId, b.Group.GroupHash);
        await using var db = NewContext();
        var r = await NewService(db).EndConsentAsync(_session, b.PreviewId, denied: false, code, CancellationToken.None, code);
        Assert.Equal(code, Biatec.Chat.Api.Consent.ConsentEndpoints.ToResponse(r).ErrorCode);
    }

    [Fact]
    public void TheConfirmBody_CarriesTheErrorCodeAsCamelCaseJson()
    {
        var json = JsonSerializer.Serialize(Biatec.Chat.Api.Consent.ConsentEndpoints.ToResponse(
            new ConfirmResult(ConfirmOutcome.Failed, "m", [], ErrorCode: "client_paused")), new JsonSerializerOptions(JsonSerializerDefaults.Web));
        Assert.Equal("client_paused", JsonDocument.Parse(json).RootElement.GetProperty("errorCode").GetString());
        Assert.Equal("failed", JsonDocument.Parse(json).RootElement.GetProperty("status").GetString());
    }

    [Theory]
    [InlineData(403, "{\"error\":\"consent_unavailable\",\"reason\":\"no_active_device\"}", "consent_unavailable", "no_active_device", null)]
    [InlineData(403, "{\"error\":\"daily_cap_exceeded\",\"cap_eur\":\"100.00\"}", "daily_cap_exceeded", null, "100.00")]
    [InlineData(403, "{\"error\":\"daily_cap_exceeded\",\"cap_eur\":100}", "daily_cap_exceeded", null, "100")]
    [InlineData(403, "{\"error\":\"daily_cap_exceeded\",\"cap_eur\":\"not a number\"}", "daily_cap_exceeded", null, null)]
    [InlineData(403, "{\"error\":\"client_paused\"}", "client_paused", null, null)]
    [InlineData(403, "{\"error\":\"unproven_client_blocked\"}", "unproven_client_blocked", null, null)]
    [InlineData(403, "{\"error\":\"consent_unsupported_operation\"}", "consent_unsupported_operation", null, null)]
    [InlineData(403, "{\"error\":\"consent_unsupported_network\"}", "consent_unsupported_network", null, null)]
    [InlineData(403, "{\"error\":\"consent_hash_mismatch\"}", "consent_hash_mismatch", null, null)]
    [InlineData(429, "{\"error\":\"too_many_pending_requests\"}", "too_many_pending_requests", null, null)]
    [InlineData(429, "{\"error\":\"rate_limited\"}", "rate_limited", null, null)]
    [InlineData(401, "{\"error\":\"invalid_grant\",\"error_description\":\"consent not usable\"}", "consent_not_usable", null, null)]
    [InlineData(401, "{\"error\":\"insufficient_user_authentication\",\"error_description\":\"consent not usable\"}", "consent_not_usable", null, null)]
    public async Task WalletSigningClient_ParsesTheRefusalIntoATypedOutcome(int status, string body, string error, string? reason, string? capEur)
    {
        var r = Assert.IsType<WalletSignOutcome.Rejected>(await ClientFor(new StubHandler(_ => Task.FromResult(Json(status, body)))).SignAsync("B", SampleRequest()));
        Assert.Equal((status, error, reason, capEur), (r.Status, r.Error, r.Reason, r.CapEur));
    }

    [Fact]
    public async Task WalletSigningClient_An429WithoutANamedRefusal_StaysAnOutage_SoTheUserIsToldToTryLater()
    {
        Assert.IsType<WalletSignOutcome.Unavailable>(await ClientFor(new StubHandler(_ => Task.FromResult(Json(429, "{\"error\":\"slow_down\"}")))).SignAsync("B", SampleRequest()));
    }

    // ---- the HTTP client that talks to Biatec OIDC ----

    private sealed class StubHandler(Func<HttpRequestMessage, Task<HttpResponseMessage>> respond) : HttpMessageHandler
    {
        public HttpRequestMessage? Last;
        public string? LastBody;
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            Last = request;
            LastBody = request.Content is null ? null : await request.Content.ReadAsStringAsync(ct);
            return await respond(request);
        }
    }

    private static WalletSigningClient ClientFor(StubHandler h) => new(new HttpClient(h) { BaseAddress = new Uri("https://oidc.example.test/") });

    private static HttpResponseMessage Json(int status, string json) =>
        new((System.Net.HttpStatusCode)status) { Content = new StringContent(json, Encoding.UTF8, "application/json") };

    private static WalletSignRequest SampleRequest() => new(Network, "ADDR", ["AAAA"], new byte[32], MaxConsentSeconds: 900, Origin: "https://chat.biatec.io");

    [Fact]
    public async Task WalletSigningClient_PostsToTheOidcWalletSignEndpoint_NeverToMcp()
    {
        var h = new StubHandler(_ => Task.FromResult(Json(200, "{\"signedTransactions\":[\"QQ==\"],\"valuedEur\":\"10000.00\"}")));
        var r = await ClientFor(h).SignAsync("BEARER", SampleRequest());

        var signed = Assert.IsType<WalletSignOutcome.Signed>(r);
        Assert.Equal(["QQ=="], signed.SignedTransactions);
        Assert.Equal("10000.00", signed.ValuedEur);
        Assert.Equal(HttpMethod.Post, h.Last!.Method);
        Assert.Equal("https://oidc.example.test/wallet/algorand-testnet/ADDR/sign", h.Last.RequestUri!.ToString());
        Assert.Equal("Bearer BEARER", h.Last.Headers.Authorization!.ToString());
        var body = JsonDocument.Parse(h.LastBody!).RootElement;
        Assert.Equal("AAAA", body.GetProperty("transactions")[0].GetString());
        Assert.Equal(Convert.ToBase64String(new byte[32]), body.GetProperty("grp").GetString());
        Assert.False(body.GetProperty("requireConsent").GetBoolean());
        Assert.Equal(900, body.GetProperty("maxConsentSeconds").GetInt32());
        Assert.Equal("https://chat.biatec.io", body.GetProperty("origin").GetString());
    }

    [Fact]
    public async Task WalletSigningClient_ParsesTheStepUpChallenge()
    {
        var h = new StubHandler(_ => Task.FromResult(Json(401,
            "{\"error\":\"insufficient_user_authentication\",\"error_description\":\"consent required\",\"acr_values\":\"biatec:consent\",\"auth_req_id\":\"ar_8f2c\",\"binding_code\":\"4821\",\"expires_in\":300,\"interval\":2}")));
        var r = Assert.IsType<WalletSignOutcome.StepUp>(await ClientFor(h).SignAsync("B", SampleRequest()));
        Assert.Equal(("ar_8f2c", "4821", 300, 2), (r.AuthReqId, r.BindingCode, r.ExpiresInSeconds, r.IntervalSeconds));
    }

    [Fact]
    public async Task WalletSigningClient_StepUpWithoutAnAuthReqId_IsARefusal()
    {
        var h = new StubHandler(_ => Task.FromResult(Json(401, "{\"error\":\"insufficient_user_authentication\"}")));
        Assert.IsType<WalletSignOutcome.Rejected>(await ClientFor(h).SignAsync("B", SampleRequest()));
    }

    [Theory]
    [InlineData(500)]
    [InlineData(502)]
    [InlineData(503)]
    [InlineData(504)]
    [InlineData(429)]
    public async Task WalletSigningClient_ServerFailures_AreAnOutage(int status)
    {
        var h = new StubHandler(_ => Task.FromResult(Json(status, "{}")));
        Assert.IsType<WalletSignOutcome.Unavailable>(await ClientFor(h).SignAsync("B", SampleRequest()));
    }

    [Fact]
    public async Task WalletSigningClient_NetworkFailureAndTimeout_AreAnOutage()
    {
        Assert.IsType<WalletSignOutcome.Unavailable>(await ClientFor(new StubHandler(_ => throw new HttpRequestException("down"))).SignAsync("B", SampleRequest()));
        Assert.IsType<WalletSignOutcome.Unavailable>(await ClientFor(new StubHandler(_ => throw new TaskCanceledException("timeout"))).SignAsync("B", SampleRequest()));
    }

    [Theory]
    [InlineData(400)]
    [InlineData(401)]
    [InlineData(403)]
    [InlineData(422)]
    public async Task WalletSigningClient_ClientErrors_AreRefusals_NotOutages(int status)
    {
        var h = new StubHandler(_ => Task.FromResult(Json(status, "{\"error\":\"daily_cap_exceeded\"}")));
        var r = Assert.IsType<WalletSignOutcome.Rejected>(await ClientFor(h).SignAsync("B", SampleRequest()));
        Assert.Equal(status, r.Status);
        Assert.Equal("daily_cap_exceeded", r.Error);
    }

    [Theory]
    [InlineData("not json")]
    [InlineData("{}")]
    [InlineData("{\"signedTransactions\":[]}")]
    [InlineData("{\"signedTransactions\":[1]}")]
    public async Task WalletSigningClient_MalformedSuccess_IsRefused(string body)
    {
        var h = new StubHandler(_ => Task.FromResult(Json(200, body)));
        Assert.IsType<WalletSignOutcome.Rejected>(await ClientFor(h).SignAsync("B", SampleRequest()));
    }

    [Fact]
    public void MarkingSignTransactionAsBlocked_StillHolds_ForTheMcpClient()
    {
        // Signing is never delegated to Biatec MCP: the tool is blocked by name and the typed client has no method for it.
        Assert.True(McpToolNames.IsBlocked(McpToolNames.SignTransaction));
        Assert.DoesNotContain(typeof(IBiatecMcpClient).GetMethods(), m => m.Name.Contains("Sign", StringComparison.OrdinalIgnoreCase));
    }
}
