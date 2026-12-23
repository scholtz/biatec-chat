using Biatec.Chat.Api.Vault;
using StackExchange.Redis;

namespace Biatec.Chat.Tests.Vault;

public partial class VaultTests
{
    [RedisFact]
    public async Task AuditC2_a_session_ended_during_a_refresh_leaves_no_vault_entry()
    {
        using var mux = await ConnectionMultiplexer.ConnectAsync(RedisFactAttribute.Conn);
        var vault = NewVault(mux, new CountingRefresher(TimeSpan.FromMilliseconds(800)));
        var sid = "audit-c2-" + Guid.NewGuid();
        await vault.PutAsync(sid, Entry(DateTimeOffset.UtcNow.AddHours(8), accessExp: DateTimeOffset.UtcNow.AddSeconds(-5)));
        var refresh = vault.GetAccessTokenAsync(sid);
        await Task.Delay(250);
        await vault.DeleteAsync(sid); // what logout and the sweeper do
        try { await refresh; } catch (VaultRefreshException) { }
        var left = await vault.GetAsync(sid);
        await vault.DeleteAsync(sid);
        Assert.Null(left);
    }
}
