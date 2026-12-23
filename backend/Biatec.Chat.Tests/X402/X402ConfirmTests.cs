using System.Text.Json.Nodes;
using Algorand;
using Algorand.Algod.Model;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Api.Auth.Elevation;
using Biatec.Chat.Api.Chat.Confirm;
using Biatec.Chat.Api.Orchestration;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Api.X402;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Mcp;
using Biatec.Chat.Tools.Signing;
using Biatec.Chat.Tools.X402;
using Microsoft.EntityFrameworkCore;
using Microsoft.Extensions.DependencyInjection;
using Microsoft.Extensions.Logging.Abstractions;
using AlgoEncoder = Algorand.Utils.Encoder;

namespace Biatec.Chat.Tests.X402;

/// <summary>
/// BCHAT-062: the preview <see cref="X402PayExecutor"/> stores is the one <see cref="ConfirmService"/> confirms. No step is built
/// by hand here, so a difference between what the executor writes and what the confirm step accepts fails these tests.
/// Needs the docker-compose postgres.
/// </summary>
public sealed class X402ConfirmTests : X402ExecutorDatabaseBase
{
    private readonly Account _user = new();

    private sealed class Vault(TokenVaultEntry entry) : ITokenVault
    {
        public Task PutAsync(string id, TokenVaultEntry e, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<TokenVaultEntry?> GetAsync(string id, CancellationToken ct = default) => Task.FromResult<TokenVaultEntry?>(entry);
        public Task DeleteAsync(string id, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<string?> GetAccessTokenAsync(string id, CancellationToken ct = default) => Task.FromResult<string?>(entry.AccessToken);
    }

    /// <summary>Biatec OIDC: signs with the user's account, or asks for the phone first.</summary>
    private sealed class Oidc(Account account) : IWalletSigningClient
    {
        public readonly List<WalletSignRequest> Calls = [];
        public bool AsksForThePhone;
        public Task<WalletSignOutcome> SignAsync(string bearer, WalletSignRequest request, CancellationToken ct = default)
        {
            Calls.Add(request);
            if (AsksForThePhone) return Task.FromResult<WalletSignOutcome>(new WalletSignOutcome.StepUp("ar_x402", "4821", 300, 2));
            return Task.FromResult<WalletSignOutcome>(new WalletSignOutcome.Signed(
                request.Transactions.Select(t => Convert.ToBase64String(AlgoEncoder.EncodeToMsgPackOrdered(Transaction.FromBase64String(t).Sign(account)))).ToList(), "0.25"));
        }
    }

    private sealed class Evidence : IEvidenceLog
    {
        public readonly List<string> Kinds = [];
        public Task<EvidenceEntry> AppendAsync(Guid conversationId, string kind, JsonObject payload, string? anchorRef = null, CancellationToken ct = default)
        {
            Kinds.Add(kind);
            return Task.FromResult(new EvidenceEntry());
        }
        public Task<bool> DeletePayloadAsync(Guid conversationId, long seq, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<int> DeleteAllPayloadsAsync(Guid conversationId, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<IReadOnlyList<EvidenceEntry>> GetChainAsync(Guid conversationId, CancellationToken ct = default) => throw new NotSupportedException();
        public Task<EvidenceVerification> VerifyAsync(Guid conversationId, CancellationToken ct = default) => throw new NotSupportedException();
    }

    private string BuiltTransfer() => Convert.ToBase64String(AlgoEncoder.EncodeToMsgPackOrdered(new AssetTransferTransaction
    {
        Sender = _user.Address, AssetReceiver = new Address(X402Fixtures.PayTo), XferAsset = X402Fixtures.Usdc, AssetAmount = 250_000,
        Fee = 1000, FirstValid = 1000, LastValid = 2000,
        GenesisId = "testnet-v1.0", GenesisHash = new Digest(Convert.FromBase64String("SGO1GKSzyE7IEPItTxCByw9x8FmnrCDexi9/cOUJOiI=")),
    }));

    /// <summary>The user's side of a prepared payment: a live session that confirms the preview the executor stored.</summary>
    private sealed record Flow(ConfirmService Confirm, Tenant Tenant, ChatSession Session, Guid PreviewId, string GroupHash, Oidc Oidc, Evidence Evidence, ChatDbContext Db, IServiceProvider Services, string From)
    {
        public Task<ConfirmResult> ConfirmAsync(CancellationToken ct = default) =>
            Confirm.ConfirmAsync(Tenant, Session, PreviewId, GroupHash, ConfirmService.BackendOrigin(Tenant), ct);
        public Task<ActionStep> StepAsync() => Db.ActionSteps.AsNoTracking().SingleAsync();
    }

    private async Task<Flow> PrepareAsync(IX402Facilitator? facilitator = null)
    {
        var from = _user.Address.EncodeAsString();
        var prepared = await Executor([from], true, out var root, () => [BuiltTransfer()], facilitator).ExecuteAsync(Ctx(true), Args(from), default);
        Assert.False(prepared.IsError, prepared.Content);
        var card = Assert.IsType<Biatec.Chat.Api.Contracts.PreviewCardEvent>(Assert.Single(prepared.Events!)).Preview;

        var now = DateTimeOffset.UtcNow;
        var tenant = TenantSeed.BiatecChat();
        tenant.X402Enabled = true;
        var session = new ChatSession
        {
            Id = Guid.NewGuid(), ConversationId = _conversation, Tier = SessionTier.Authenticated, TenantId = tenant.Id, OidcSub = "user-1",
            CreatedAt = now, LastActivityAt = now, AbsoluteExpiresAt = now.AddHours(8),
        };
        var sp = root.CreateScope().ServiceProvider;
        var db = sp.GetRequiredService<ChatDbContext>();
        db.Tenants.Add(tenant);
        db.ChatSessions.Add(session);
        await db.SaveChangesAsync();
        var vault = new Vault(new TokenVaultEntry
        {
            AccessToken = "access", AccessExpiresAt = now.AddMinutes(10), RefreshToken = "refresh", Scopes = ["openid", "sign"], AbsoluteExpiresAt = session.AbsoluteExpiresAt,
        });
        var oidc = new Oidc(_user);
        var evidence = new Evidence();
        // No Biatec MCP: an x402 payment is settled by the facilitator, so a broadcast fails the test.
        var confirm = new ConfirmService(db, sp.GetRequiredService<ActionPreviewService>(), new ScopeGuard(vault, TimeProvider.System), vault, oidc,
            null!, new NotOnChainYet(), evidence, TimeProvider.System, NullLogger<ConfirmService>.Instance, [new X402SettlementHandler(root.GetRequiredService<IServiceScopeFactory>())]);
        return new Flow(confirm, tenant, session, Guid.Parse(card.PreviewId), card.Steps[0].GroupHash, oidc, evidence, db, root, from);
    }

    private sealed class NotOnChainYet : ITransactionConfirmer
    {
        public Task<TxConfirmation> WaitAsync(string network, string txId, ulong lastValid, CancellationToken ct = default) =>
            Task.FromResult(new TxConfirmation(TxConfirmationState.Pending));
    }

    /// <summary>A facilitator that answers /verify and never answers <paramref name="slow"/>.</summary>
    private sealed class SlowFacilitator(string slow, Action? onSlow = null) : HttpMessageHandler
    {
        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken ct)
        {
            if (request.RequestUri!.AbsolutePath.EndsWith(slow, StringComparison.Ordinal))
            {
                onSlow?.Invoke();
                await Task.Delay(Timeout.Infinite, ct);
            }
            return new HttpResponseMessage(System.Net.HttpStatusCode.OK) { Content = new StringContent("""{"isValid":true}""") };
        }
    }

    /// <summary>The real facilitator client, so a timeout has the form HttpClient gives it.</summary>
    private static HttpX402Facilitator Facilitator(HttpMessageHandler handler, TimeSpan timeout) =>
        new(new HttpClient(handler) { Timeout = timeout }, new X402Options { Enabled = true, FacilitatorUrl = "https://facilitator.example.com" });

    [Fact]
    public async Task X402_the_preview_the_executor_stores_is_signed_and_settled_when_the_user_confirms_it()
    {
        var f = await PrepareAsync();
        var result = await f.ConfirmAsync();

        Assert.Null(result.ErrorCode);
        Assert.Equal(ConfirmOutcome.Landed, result.Outcome);
        Assert.Equal("premium content", result.ResourceContent);
        var signed = Assert.Single(f.Oidc.Calls);
        Assert.Equal("algorand-testnet", signed.Network);
        Assert.Equal(f.From, signed.Address);
        var settled = Assert.Single(f.Services.GetRequiredService<MockX402Facilitator>().Settled);
        Assert.Equal("algorand-testnet", settled.Requirements.Network);
        Assert.Equal(250_000UL, settled.Requirements.MaxAmountRequired);
        Assert.Equal(["action_submitted", "action_receipt"], f.Evidence.Kinds);
        Assert.Equal(StepStatus.Confirmed, (await f.StepAsync()).Status);
    }

    // The signed payment is with the facilitator from /verify on, so a timeout of either call must never read as "nothing was signed".
    [Theory]
    [InlineData("settle", false)]
    [InlineData("settle", true)]
    [InlineData("verify", false)]
    public async Task X402_a_facilitator_timeout_leaves_the_payment_submitted_with_an_unknown_outcome(string slow, bool afterPhoneApproval)
    {
        var f = await PrepareAsync(Facilitator(new SlowFacilitator(slow), TimeSpan.FromMilliseconds(500)));
        f.Oidc.AsksForThePhone = afterPhoneApproval;
        var result = await f.ConfirmAsync();
        if (afterPhoneApproval)
        {
            Assert.Equal(ConfirmOutcome.ConsentPending, result.Outcome);
            f.Oidc.AsksForThePhone = false;
            result = await f.Confirm.ResumeAfterConsentAsync(f.Tenant, f.Session, f.PreviewId, "elevated", default);
        }

        Assert.Equal(ConfirmOutcome.Submitted, result.Outcome);
        Assert.NotEmpty(result.TxIds);
        Assert.Contains("submission_unknown", f.Evidence.Kinds);
        var step = await f.StepAsync();
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.Equal(result.TxIds, step.TxIds);
    }

    [Fact]
    public async Task X402_a_caller_that_leaves_during_settlement_ends_the_request_and_leaves_the_step_submitted()
    {
        using var caller = new CancellationTokenSource();
        var f = await PrepareAsync(Facilitator(new SlowFacilitator("settle", caller.Cancel), TimeSpan.FromSeconds(30)));
        await Assert.ThrowsAnyAsync<OperationCanceledException>(() => f.ConfirmAsync(caller.Token));

        var step = await f.StepAsync();
        Assert.Equal(StepStatus.Submitted, step.Status);
        Assert.NotEmpty(step.TxIds);
        Assert.DoesNotContain("submission_unknown", f.Evidence.Kinds);
    }
}
