using System.Text.RegularExpressions;

namespace Biatec.Chat.Tests.Auth;

/// <summary>
/// Finds a JWT by its shape. The bare text "eyJ" also occurs by chance in a random nonce, state or cookie; those never contain a dot.
/// There is deliberately no boundary on the left, so a token glued to a prefix is found too.
/// </summary>
internal static partial class JwtLeak
{
    [GeneratedRegex(@"eyJ[A-Za-z0-9_-]+\.[A-Za-z0-9_-]+")]
    private static partial Regex Shape();

    public static void AssertNone(string text) => Assert.DoesNotMatch(Shape(), text);
}

public class JwtLeakTests
{
    [Theory]
    [InlineData("https://chat.biatec.io/cb?id_token={0}&state=x")]
    [InlineData("Set-Cookie: s={0}; Path=/; HttpOnly")]
    [InlineData("{{\"idToken\":\"{0}\"}}")]
    [InlineData("<script>opener.postMessage('{0}')</script>")]
    [InlineData("Authorization: Bearer {0}")]
    [InlineData("prefix_{0}")]
    public void A_real_token_of_the_mock_is_found(string where)
    {
        var text = string.Format(where, new MockOidc().IdToken("n"));
        Assert.ThrowsAny<Xunit.Sdk.XunitException>(() => JwtLeak.AssertNone(text));
    }

    [Fact]
    public void A_random_nonce_with_the_same_letters_is_not_a_token() =>
        JwtLeak.AssertNone("https://oidc.example/authorize?nonce=WeyJqkp_eZiozDBjC2YSA9&state=eyJabc");
}
