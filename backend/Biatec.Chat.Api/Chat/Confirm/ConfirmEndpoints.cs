using SessionTier = Biatec.Chat.Core.Data.SessionTier;
using Biatec.Chat.Api.Auth;
using Biatec.Chat.Api.Config;
using Biatec.Chat.Api.Contracts;
using Biatec.Chat.Api.Sessions;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Previews;
using Biatec.Chat.Tools.Signing;
using Microsoft.Extensions.DependencyInjection.Extensions;
using Microsoft.Extensions.Options;

namespace Biatec.Chat.Api.Chat.Confirm;

public sealed record ConfirmRequest
{
    /// <summary>The group hash of the step being confirmed, exactly as the preview card showed it.</summary>
    public string? GroupHash { get; init; }
}

public sealed record ReconcileRequest
{
    /// <summary>The group hash of the step to ask about. Without it only a submitted or completed preview has an answer; a blank one is refused.</summary>
    public string? GroupHash { get; init; }
}

public sealed record ConfirmResponse
{
    /// <summary>
    /// landed, submitted, consent_pending, sign_in_unavailable, scope_required, sign_in_required or failed; reconcile also answers
    /// awaiting_confirmation (never confirmed, nothing submitted) and in_progress (the outcome is not known yet).
    /// </summary>
    public required string Status { get; init; }
    public required string Message { get; init; }
    public IReadOnlyList<string> TxIds { get; init; } = [];
    /// <summary>Set when Status is consent_pending: the same shape the chat stream's consent_status event carries.</summary>
    public Contracts.ConsentStatus? Consent { get; init; }
    /// <summary>Set when Status is scope_required: the scope to pass to the elevation popup.</summary>
    public string? ReauthorizeScope { get; init; }
    /// <summary>Set after a settled x402 payment: the paid resource's content. Untrusted seller data, shown as data only.</summary>
    public string? ResourceContent { get; init; }
    /// <summary>
    /// Machine-readable reason the widget has its own text for (no_active_device, no_device_daily_cap, client_paused, unproven_client_blocked,
    /// consent_unsupported, too_many_pending, code_failed, preview_expired, resume_failed, receipt_missing, receipt_invalid, action_cancelled, action_failed, ...); null on success.
    /// The message stays the fallback.
    /// </summary>
    public string? ErrorCode { get; init; }
}

public static class ConfirmRegistration
{
    public static IServiceCollection AddConfirm(this IServiceCollection services)
    {
        services.AddOptions<ConfirmationOptions>().BindConfiguration(ConfirmationOptions.Section);
        services.TryAddScoped<ActionPreviewService>();
        services.TryAddScoped<ConfirmService>();
        services.TryAddSingleton<ITransactionConfirmer, AlgodTransactionConfirmer>();
        services.AddHttpClient(AlgodTransactionConfirmer.HttpClientName, c => c.Timeout = TimeSpan.FromSeconds(10));
        // Signing goes straight to Biatec OIDC (the configured issuer), never through Biatec MCP.
        services.AddHttpClient<IWalletSigningClient, WalletSigningClient>((sp, c) =>
        {
            c.BaseAddress = new Uri(sp.GetRequiredService<IOptions<OidcOptions>>().Value.Issuer.TrimEnd('/') + "/");
            c.Timeout = TimeSpan.FromSeconds(30);
        });
        return services;
    }
}

public static class ConfirmEndpoints
{
    /// <summary>
    /// POST /chat/previews/{previewId}/confirm. The global CSRF guard applies (custom header, registered Origin, client
    /// key). Only an authenticated session of the preview's own conversation can confirm. The validated page Origin is
    /// reported to Biatec OIDC with the signing request.
    /// </summary>
    public static IEndpointRouteBuilder MapConfirm(this IEndpointRouteBuilder app)
    {
        app.MapPost("/chat/previews/{previewId:guid}/confirm", async (Guid previewId, ConfirmRequest? body, HttpContext ctx,
            Biatec.Chat.Core.Data.ChatDbContext db, ConfirmService confirm, TimeProvider clock) =>
        {
            ctx.Response.Headers.CacheControl = "no-store";
            var tenant = ctx.GetTenant()!;
            // The page origin reported to Biatec OIDC with the signing request: the canonical, registered Origin the CSRF
            // guard already required, never the raw header. Checked again here so it can never be missing downstream.
            var pageOrigin = Security.OriginPolicy.AllowedOrigin(tenant, ctx.Request);
            if (pageOrigin is null) return Results.StatusCode(StatusCodes.Status403Forbidden);
            var session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
            if (session is null || session.Tier == SessionTier.Anonymous) return Results.Unauthorized();
            if (string.IsNullOrWhiteSpace(body?.GroupHash)) return Results.Problem("groupHash is required.", statusCode: StatusCodes.Status400BadRequest);

            ConfirmResult r;
            try { r = await confirm.ConfirmAsync(tenant, session, previewId, body.GroupHash, pageOrigin, ctx.RequestAborted); }
            catch (PreviewException ex)
            {
                var status = ex.Error switch
                {
                    PreviewError.NotFound => StatusCodes.Status404NotFound,
                    PreviewError.Expired => StatusCodes.Status410Gone,
                    _ => StatusCodes.Status409Conflict,
                };
                return Results.Json(new { error = ex.Error.ToString(), message = ex.Message }, statusCode: status);
            }

            return ToHttp(r);
        }).WithName("ConfirmPreview");

        // POST /chat/previews/{previewId}/reconcile: re-checks a Submitted step on chain (lazy reconciliation). With the group hash of a step it
        // says what became of that step whatever its state, for a caller that lost the answer to its confirm. It never signs or submits.
        app.MapPost("/chat/previews/{previewId:guid}/reconcile", async (Guid previewId, ReconcileRequest? body, HttpContext ctx,
            Biatec.Chat.Core.Data.ChatDbContext db, ConfirmService confirm, TimeProvider clock) =>
        {
            ctx.Response.Headers.CacheControl = "no-store";
            var tenant = ctx.GetTenant()!;
            var session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
            if (session is null || session.Tier == SessionTier.Anonymous) return Results.Unauthorized();
            // A planned step has no hash yet, so nobody can have confirmed it: refused rather than answered for another step.
            if (body?.GroupHash is { } asked && string.IsNullOrWhiteSpace(asked)) return Results.Problem("groupHash must not be blank.", statusCode: StatusCodes.Status400BadRequest);
            try { return ToHttp(await confirm.ReconcileAsync(session, previewId, ctx.RequestAborted, body?.GroupHash)); }
            catch (PreviewException ex)
            {
                var status = ex.Error == PreviewError.NotFound ? StatusCodes.Status404NotFound : StatusCodes.Status409Conflict;
                return Results.Json(new { error = ex.Error.ToString(), message = ex.Message }, statusCode: status);
            }
        }).WithName("ReconcilePreview");

        return app;
    }

    private static IResult ToHttp(ConfirmResult r)
    {
        var code = r.Outcome switch
        {
            ConfirmOutcome.AgentRestricted => StatusCodes.Status403Forbidden,
            ConfirmOutcome.Landed => StatusCodes.Status200OK,
            ConfirmOutcome.Submitted => StatusCodes.Status202Accepted,
            ConfirmOutcome.ConsentPending => StatusCodes.Status202Accepted,
            ConfirmOutcome.AwaitingConfirmation => StatusCodes.Status200OK,
            ConfirmOutcome.InProgress => StatusCodes.Status202Accepted,
            ConfirmOutcome.SignInUnavailable => StatusCodes.Status503ServiceUnavailable,
            ConfirmOutcome.ScopeRequired => StatusCodes.Status403Forbidden,
            ConfirmOutcome.SignInRequired => StatusCodes.Status401Unauthorized,
            _ => StatusCodes.Status422UnprocessableEntity,
        };
        // The body is the one the consent stream sends too (status label, message, errorCode, ...).
        return Results.Json(Consent.ConsentEndpoints.ToResponse(r), Consent.ConsentEndpoints.Json, statusCode: code);
    }
}
