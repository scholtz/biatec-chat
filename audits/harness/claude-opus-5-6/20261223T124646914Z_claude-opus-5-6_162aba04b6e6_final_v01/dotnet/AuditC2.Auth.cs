using Biatec.Chat.Api.Data;
using Biatec.Chat.Api.Sessions;
using Microsoft.EntityFrameworkCore;

namespace Biatec.Chat.Tests.Auth;

public sealed partial class AuthTests
{
    [Fact]
    public async Task AuditC2_signing_in_as_another_account_does_not_hand_over_the_previous_users_conversation()
    {
        _oidc.Sub = "sub-a";
        var c1 = await NewSessionAsync();
        var (_, l1) = await StartPopupAsync(c1);
        var c2 = TokenOf(SetCookie(await SendAsync(HttpMethod.Get, await LoginToOidcAsync(c1, l1), c1))!);
        Guid conversation;
        await using (var db = NewContext()) conversation = await db.Conversations.Where(c => c.OidcSub == "sub-a").Select(c => c.Id).SingleAsync();

        _oidc.Sub = "sub-b";
        var (_, l2) = await StartPopupAsync(c2);
        await SendAsync(HttpMethod.Get, await LoginToOidcAsync(c2, l2), c2);

        await using var after = NewContext();
        Assert.Equal("sub-a", await after.Conversations.Where(c => c.Id == conversation).Select(c => c.OidcSub).SingleAsync());
    }
}
