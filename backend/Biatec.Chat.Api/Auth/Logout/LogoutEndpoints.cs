using System.Security.Cryptography;
using Biatec.Chat.Api.Sessions;
using Biatec.Chat.Api.Sweeper;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Api.Vault;
using Biatec.Chat.Core.Data;
using Microsoft.EntityFrameworkCore;

namespace Biatec.Chat.Api.Auth.Logout;

public static class LogoutRegistration
{
    public static IServiceCollection AddLogoutAndSweeper(this IServiceCollection services, IConfiguration config)
    {
        services.Configure<RevocationOptions>(config.GetSection(RevocationOptions.Section));
        services.Configure<SweeperOptions>(config.GetSection(SweeperOptions.Section));
        services.AddScoped<IRevocationService, RevocationService>();
        services.AddSingleton<IRefreshTokenRetirement, RefreshTokenRetirement>();
        services.AddScoped<SessionSweeper>();
        services.AddHostedService<SweeperHostedService>();
        return services;
    }
}

public static class LogoutEndpoints
{
    private const string Name = "Logout";

    /// <summary>True when routing chose the logout endpoint.</summary>
    internal static bool IsLogout(HttpContext ctx) => ctx.GetEndpoint()?.Metadata.GetMetadata<IEndpointNameMetadata>()?.EndpointName == Name;

    /// <summary>
    /// Logout while the tenant itself cannot be read (database down, <see cref="TenantMiddleware"/>): the browser still forgets the cookie.
    /// Nothing is looked up or revoked, the session and its vault entry stay for the sweeper.
    /// </summary>
    internal static IResult WithoutTenant(HttpContext ctx)
    {
        AuthEndpoints.Harden(ctx);
        if (!AuthEndpoints.NavigationAllowed(ctx.Request)) return Results.StatusCode(StatusCodes.Status403Forbidden);
        ForgetCookie(ctx);
        return Results.NoContent();
    }

    private static void ForgetCookie(HttpContext ctx) => ctx.Response.Cookies.Delete(SessionPolicy.CookieName, new CookieOptions
    {
        HttpOnly = true, Secure = true, SameSite = SameSiteMode.Lax, Path = "/", Domain = null,
    });

    /// <summary>
    /// GET /auth/logout is a top-level navigation, like /auth/login: the ID token must reach the browser only as the
    /// <c>id_token_hint</c> of the redirect to the end-session endpoint (the spec's RP-initiated logout), never in a
    /// body a script can read. Cross-site and subresource requests are refused through Sec-Fetch headers.
    /// Order: read the tokens, revoke the refresh token (or park it), delete the vault entry and the session,
    /// clear the cookie, redirect. Idempotent; with no signed-in session there is nothing to redirect to (204).
    /// </summary>
    public static IEndpointRouteBuilder MapLogout(this IEndpointRouteBuilder app)
    {
        app.MapGet("/auth/logout", async (HttpContext ctx, ChatDbContext db, ITokenVault vault, IRevocationService revocation,
            IOidcMetadataProvider metadata, ILogger<AuthEndpoints.AuthLog> log) =>
        {
            AuthEndpoints.Harden(ctx);
            if (!AuthEndpoints.NavigationAllowed(ctx.Request)) return Results.StatusCode(StatusCodes.Status403Forbidden);

            var tenant = ctx.GetTenant()!;
            var token = SessionEndpoints.ReadCookie(ctx.Request);
            string? idToken = null;
            var ct = CancellationToken.None; // a logout that has started is finished, also when the browser goes away (it may have left already)

            if (SessionService.WellFormed(token))
            {
                var id = SessionService.IdFromToken(token!);
                try
                {
                    if (await db.ChatSessions.AsNoTracking().AnyAsync(s => s.Id == id && s.TenantId == tenant.Id, ct))
                    {
                        var vaultId = id.ToString("N");
                        TokenVaultEntry? entry = null;
                        // Not even parked: the fallback is to destroy the entry and let the token age out.
                        try { entry = await vault.EndAsync(vaultId, e => revocation.TryRevokeOrParkAsync(tenant, e.RefreshToken, log, ct), ct); }
                        catch (CryptographicException)
                        {
                            // Unreadable entry: nothing to revoke or hint with; delete it and let the token age out.
                            log.LogError("A vault entry could not be decrypted at logout; it is deleted without revocation.");
                            await vault.DeleteAsync(vaultId, ct);
                        }
                        idToken = entry?.IdToken;
                        await db.ChatSessions.Where(s => s.Id == id).ExecuteDeleteAsync(ct);
                    }
                }
                catch (Exception ex)
                {
                    // Transient vault/database failure or timeout: the session stays for the sweeper (which retries revocation
                    // and deletion), but the browser still forgets the cookie. No hint, so no redirect.
                    idToken = null;
                    log.LogError("Logout could not end the session, the sweeper will: {ErrorType}", ex.GetType().Name);
                }
            }

            ForgetCookie(ctx);

            if (string.IsNullOrEmpty(idToken)) return Results.NoContent();
            try
            {
                var meta = await metadata.GetAsync(ctx.RequestAborted);
                var q = $"id_token_hint={Uri.EscapeDataString(idToken)}&client_id={Uri.EscapeDataString(tenant.OidcClientId)}";
                return Results.Redirect(new UriBuilder(meta.EndSessionEndpoint) { Query = q }.Uri.AbsoluteUri);
            }
            catch (Exception ex)
            {
                log.LogWarning("Could not build the end-session URL: {ErrorType}", ex.GetType().Name);
                return Results.NoContent();
            }
        }).WithName(Name);

        return app;
    }
}
