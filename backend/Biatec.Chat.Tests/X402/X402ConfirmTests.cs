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

    /// <summary>Biatec OIDC: signs with the user's account.</summary>
    private sealed class Oidc(Account account) : IWalletSigningClient
    {
        public readonly List<WalletSignRequest> Calls = [];
        public Task<WalletSignOutcome> SignAsync(string bearer, WalletSignRequest request, CancellationToken ct = default)
        {
            Calls.Add(request);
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

    [Fact]
    public async Task X402_the_preview_the_executor_stores_is_signed_and_settled_when_the_user_confirms_it()
    {
        var from = _user.Address.EncodeAsString();
        var prepared = await Executor([from], true, out var sp, () => [BuiltTransfer()]).ExecuteAsync(Ctx(true), Args(from), default);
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
        using var scope = sp.CreateScope();
        var db = scope.ServiceProvider.GetRequiredService<ChatDbContext>();
        db.Tenants.Add(tenant);
        db.ChatSessions.Add(session);
        await db.SaveChangesAsync();
        var vault = new Vault(new TokenVaultEntry
        {
            AccessToken = "access", AccessExpiresAt = now.AddMinutes(10), RefreshToken = "refresh", Scopes = ["openid", "sign"], AbsoluteExpiresAt = session.AbsoluteExpiresAt,
        });
        var oidc = new Oidc(_user);
        var evidence = new Evidence();
        // No Biatec MCP and no confirmer: an x402 payment is settled by the facilitator, so using either fails the test.
        var confirm = new ConfirmService(db, scope.ServiceProvider.GetRequiredService<ActionPreviewService>(), new ScopeGuard(vault, TimeProvider.System), vault, oidc,
            null!, null!, evidence, TimeProvider.System, NullLogger<ConfirmService>.Instance, [new X402SettlementHandler(sp.GetRequiredService<IServiceScopeFactory>())]);

        var result = await confirm.ConfirmAsync(tenant, session, Guid.Parse(card.PreviewId), card.Steps[0].GroupHash, ConfirmService.BackendOrigin(tenant), default);

        Assert.Null(result.ErrorCode);
        Assert.Equal(ConfirmOutcome.Landed, result.Outcome);
        Assert.Equal("premium content", result.ResourceContent);
        var signed = Assert.Single(oidc.Calls);
        Assert.Equal("algorand-testnet", signed.Network);
        Assert.Equal(from, signed.Address);
        var settled = Assert.Single(sp.GetRequiredService<MockX402Facilitator>().Settled);
        Assert.Equal("algorand-testnet", settled.Requirements.Network);
        Assert.Equal(250_000UL, settled.Requirements.MaxAmountRequired);
        Assert.Equal(["action_submitted", "action_receipt"], evidence.Kinds);
        Assert.Equal(StepStatus.Confirmed, (await db.ActionSteps.AsNoTracking().SingleAsync()).Status);
    }
}
