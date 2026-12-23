using System.Net;
using System.Net.Http.Json;
using System.Text.Json;

namespace Biatec.Chat.Tests.Auth;

public sealed partial class ElevationTests
{
    [Fact]
    public async Task AuditC2_signing_in_again_revokes_or_parks_the_previous_refresh_token()
    {
        var first = await LoginAsync();
        var old = Assert.Single(_vault.Items).Value.RefreshToken;
        var start = await SendAsync(HttpMethod.Post, "/auth/popup", first);
        var path = new Uri((await start.Content.ReadFromJsonAsync<JsonElement>()).GetProperty("loginUrl").GetString()!).PathAndQuery;
        var (code, state) = _oidc.Authorize((await SendAsync(HttpMethod.Get, path, first)).Headers.Location!);
        var cb = await SendAsync(HttpMethod.Get, $"/auth/callback?code={Uri.EscapeDataString(code)}&state={Uri.EscapeDataString(state)}", first);
        Assert.Equal(HttpStatusCode.OK, cb.StatusCode);
        Assert.Contains(old, _revocation.Tokens);
    }
}
