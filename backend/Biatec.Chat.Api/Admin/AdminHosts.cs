using Biatec.Chat.Api.Admin.Dashboard;
using Biatec.Chat.Api.Hosting;
using Biatec.Chat.Api.Onboarding;
using Biatec.Chat.Api.Tenancy;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Api.Admin;

/// <summary>
/// The hosts (<c>Admin:Hosts</c>) that serve the platform-wide surfaces: the administrator dashboard with its sign-in
/// (<c>/admin/**</c>) and the operator API (<c>/onboarding/operator/**</c>). Both reach the data of every tenant, while a tenant
/// controls the DNS of its own host and could put a reverse proxy in front of it, so neither may accept a cookie or a bearer
/// key there. The host is the <c>Host</c> header, exactly as for the tenant: no forwarded header is read. An empty list means no
/// host (fail closed). An unusable entry never widens the list: it is logged and ignored, so a typo does not stop the chat.
/// </summary>
public sealed class AdminHosts
{
    private readonly HashSet<string> _hosts = new(StringComparer.Ordinal);

    public AdminHosts(IOptions<AdminOptions> options, IOptions<HostingOptions> hosting, AdminAllowList admins, OperatorKeyring operators, ILogger<AdminHosts> log)
    {
        foreach (var raw in options.Value.Hosts)
        {
            var host = (raw ?? "").Trim().TrimEnd('.').ToLowerInvariant();
            if (host.Length == 0) continue;
            if (!HostingOptionsValidator.IsHostName(host))
                log.LogError("Admin:Hosts: '{Host}' is not a plain host name (no scheme, port, path or wildcard) and was ignored.", OperatorAuth.Clean(host));
            else if (hosting.Value.Mounts.Any(m => m.Host == host))
                log.LogError("Admin:Hosts: '{Host}' is a mounted host (Hosting:Mounts), which serves the widget only, and was ignored.", host);
            else
                _hosts.Add(host);
        }

        if (!admins.Enabled && !operators.Enabled) return;
        if (_hosts.Count == 0)
            log.LogError("Administrators or operator keys are configured but Admin:Hosts names no usable host: the administrator dashboard and the operator API answer 404 everywhere. Set Admin__Hosts__0 to the host administrators use.");
        else
            log.LogInformation("The administrator dashboard and the operator API are served only on: {Hosts}.", string.Join(", ", _hosts.Order(StringComparer.Ordinal)));
    }

    public bool Allows(HttpRequest request) => TenantHost.Normalize(request.Host) is { } host && _hosts.Contains(host);

    /// <summary>Case-insensitive, like routing.</summary>
    internal static bool IsPlatformPath(PathString path) => Security.OriginPolicy.IsAdmin(path) || Security.OriginPolicy.IsOperatorOnboarding(path);
}

public static class AdminHostsMiddleware
{
    /// <summary>
    /// 404 for the platform-wide surfaces on every host that is not on the list, before a cookie, a bearer key or a body is read.
    /// Runs after the host mounts, so the path is the one routing sees. The admin sign-in returns through the shared
    /// <c>/auth/callback</c>, which every host serves and which checks the host itself.
    /// </summary>
    public static IApplicationBuilder UseAdminHosts(this IApplicationBuilder app)
    {
        var hosts = app.ApplicationServices.GetRequiredService<AdminHosts>(); // resolved at start, so a missing list is in the start-up log
        return app.Use((ctx, next) =>
        {
            if (!AdminHosts.IsPlatformPath(ctx.Request.Path) || hosts.Allows(ctx.Request)) return next(ctx);
            ctx.Response.StatusCode = StatusCodes.Status404NotFound;
            return Task.CompletedTask;
        });
    }
}
