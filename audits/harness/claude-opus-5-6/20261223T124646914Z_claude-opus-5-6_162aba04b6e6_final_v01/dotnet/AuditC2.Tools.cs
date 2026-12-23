using System.Buffers.Binary;
using System.Text.Json;
using Algorand;
using Algorand.Algod.Model.Transactions;
using Biatec.Chat.Api.Dex.Liquidity;
using Biatec.Chat.Tools.Algod;
using Biatec.Chat.Tools.Builders;
using Biatec.Chat.Tools.Dex.Liquidity;
using Biatec.Chat.Tools.Dex.Swap;
using Biatec.Chat.Tools.Safe.Create;
using Microsoft.Extensions.DependencyInjection;

namespace Biatec.Chat.Tests.Dex.Liquidity
{
    public sealed partial class LiquidityTests
    {
        /// <summary>A sidecar that answers every pool query with the facts of pool 1002.</summary>
        private sealed class OtherPoolBuilders(FakeBuilders inner) : IBuildersClient
        {
            public Task<bool> IsHealthyAsync(CancellationToken ct = default) => inner.IsHealthyAsync(ct);
            public Task<BuildResult> BuildAsync(string builder, string network, object? parameters, CancellationToken ct = default) => inner.BuildAsync(builder, network, parameters, ct);
            public Task<JsonElement> QueryAsync(string query, string network, object? parameters, CancellationToken ct = default) => inner.QueryAsync(query, network, new { poolAppId = "1002" }, ct);
        }

        [Fact]
        public async Task AuditC2_a_pool_other_than_the_one_the_user_named_is_never_previewed()
        {
            _mcp.BalancesJson = Balances;
            var add = new DexAddLiquidityExecutor(new LiquidityBuilder(new OtherPoolBuilders(_builders)), _mcp, _sp.GetRequiredService<IServiceScopeFactory>(), _clock);
            var r = await add.ExecuteAsync(Ctx("dex.addLiquidity"), AddArgs(1001, _builderSender), CancellationToken.None);
            Assert.Equal(0, await PreviewCountAsync());
            Assert.True(r.IsError);
        }

        [Fact]
        public async Task AuditC2_a_liquidity_group_built_for_another_network_is_never_previewed()
        {
            _mcp.BalancesJson = Balances;
            _builders.MutateTxs = (txs, _, _) => txs.ForEach(t => { t.GenesisId = "mainnet-v1.0"; t.GenesisHash = new Digest(Convert.FromBase64String("wGHE2Pwdvd7S12BL5FaOP20EGYesN73ktiC1qzkkit8=")); });
            await _add.ExecuteAsync(Ctx("dex.addLiquidity"), AddArgs(1001, _builderSender), CancellationToken.None);
            Assert.Equal(0, await PreviewCountAsync());
        }
    }
}

namespace Biatec.Chat.Tests.Safe.Create
{
    public sealed partial class SafeCreateBuilderTests
    {
        [Fact]
        public async Task AuditC2_the_validator_pin_is_checked_against_the_signed_bytes()
        {
            var deploy = Fx.GetProperty("deploy");
            var tx = (ApplicationCreateTransaction)Transaction.FromBase64String(deploy.GetProperty("transactions")[0].GetString()!);
            var other = new byte[8];
            BinaryPrimitives.WriteUInt64BigEndian(other, 666666);
            var args = tx.ApplicationArgs.ToList();
            Assert.Equal(4242UL, BinaryPrimitives.ReadUInt64BigEndian(args[2]));
            args[2] = other;
            tx.ApplicationArgs = args;
            tx.Group = null;
            var honest = SidecarFixture.Result(deploy);
            var builder = new SafeBuilder(new OneShot((_, _) => honest with { Transactions = [Convert.ToBase64String(Algorand.Utils.Encoder.EncodeToMsgPackOrdered(tx))] }),
                Microsoft.Extensions.Options.Options.Create(new SafeDeploymentOptions { Pins = new() { ["testnet"] = new SafeDeploymentPin { ValidatorAppId = 4242 } } }));
            await Assert.ThrowsAsync<SafeBuildException>(() => builder.BuildDeployAsync("testnet", Alice, "Team Safe"));
        }
    }
}

namespace Biatec.Chat.Tests.Dex.Swap
{
    public sealed class AuditC2SwapTests
    {
        [Fact]
        public void AuditC2_a_swap_group_that_also_calls_an_unrelated_application_is_refused()
        {
            var user = new Address("KV2XGKMXGYJ6PWYQA5374BYIQBL3ONRMSIARPCFCJEAMAHQEVYPB7PL3KU");
            T S<T>(T t) where T : Transaction
            {
                t.Sender = user; t.Fee = 1000; t.FirstValid = 100; t.LastValid = 1100; t.GenesisId = "testnet-v1.0";
                t.GenesisHash = new Digest(Convert.FromBase64String("SGO1GKSzyE7IEPItTxCByw9x8FmnrCDexi9/cOUJOiI="));
                return t;
            }
            Transaction[] txs =
            [
                S(new AssetTransferTransaction { AssetReceiver = Address.ForApplication(5001), XferAsset = 31566704, AssetAmount = 1000000 }),
                S(new ApplicationNoopTransaction { ApplicationId = 5001 }),
                S(new ApplicationNoopTransaction { ApplicationId = 424242, ApplicationArgs = [[9, 9, 9, 9]] }),
            ];
            var decoded = AlgorandGroup.Decode(txs.Select(t => Convert.ToBase64String(Algorand.Utils.Encoder.EncodeToMsgPackOrdered(t))).ToList());
            Assert.Throws<GroupException>(() => SwapGroupVerifier.Verify(decoded, user.EncodeAsString(), 31566704, 1000000, 5001));
        }
    }
}
