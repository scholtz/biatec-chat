using System.Text.Json.Nodes;
using System.Text.Json.Serialization;
using Biatec.Chat.Api.Auth;
using Biatec.Chat.Api.Sessions;
using Biatec.Chat.Api.Tenancy;
using Biatec.Chat.Core.Data;
using Biatec.Chat.Core.Evidence;
using Microsoft.EntityFrameworkCore;

namespace Biatec.Chat.Api.Agent;

/// <summary>Wire form of the agent mode: <c>analyze</c> or <c>prepare</c>.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<AgentModeValue>))]
public enum AgentModeValue
{
    [JsonStringEnumMemberName("analyze")] Analyze,
    [JsonStringEnumMemberName("prepare")] Prepare,
}

/// <summary>One of the two is enough: what is left out stays as it is stored, so a page that shows an old state cannot change it by accident.</summary>
public sealed record AgentSettingsRequest
{
    public AgentModeValue? Mode { get; init; }
    public bool? Paused { get; init; }
}

public sealed record AgentSettings
{
    public required AgentModeValue AgentMode { get; init; }
    public required bool Paused { get; init; }
}

/// <summary>Typed refusal for fund-moving paths while the agent is restricted.</summary>
public sealed record AgentRefusal(string Code, string Message);

public static class AgentModePolicy
{
    public const string Paused = "agent_paused";
    public const string AnalyzeOnly = "agent_analyze_only";

    /// <summary>The mode the session effectively runs in: anonymous is always analyze.</summary>
    public static Core.Data.AgentMode Effective(ChatSession s) =>
        s.Tier == Core.Data.SessionTier.Anonymous ? Core.Data.AgentMode.Analyze : s.AgentMode;

    public static AgentModeValue ToWire(Core.Data.AgentMode m) => m == Core.Data.AgentMode.Analyze ? AgentModeValue.Analyze : AgentModeValue.Prepare;

    /// <summary>True when neither the mode nor the pause flag becomes looser. A change that tightens one and loosens the other is not a restriction.</summary>
    public static bool OnlyRestricts(ChatSession old, Core.Data.AgentMode mode, bool paused) =>
        (mode == Core.Data.AgentMode.Analyze || old.AgentMode == Core.Data.AgentMode.Prepare) && (paused || !old.Paused);

    /// <summary>Non-null when confirming or elevating must be refused for this session.</summary>
    public static AgentRefusal? ConfirmRefusal(ChatSession s)
    {
        if (s.Paused) return new AgentRefusal(Paused, "Biatec AI is paused. Resume it in the permissions dialog to continue.");
        if (Effective(s) == Core.Data.AgentMode.Analyze)
            return new AgentRefusal(AnalyzeOnly, "Biatec AI is set to analyze only. Allow it to prepare actions in the permissions dialog to continue.");
        return null;
    }
}

public static class AgentModeEndpoints
{
    public const string EvidenceKind = "agent_mode_changed";
    private static readonly TimeSpan EvidenceTimeout = TimeSpan.FromSeconds(10);

    /// <summary>
    /// PUT /session/agent. Set only by the user (never a model tool). The global CSRF guard requires the custom header,
    /// a registered Origin and a client key. Anonymous sessions get 403. A change that only restricts the agent always takes effect,
    /// also when its evidence entry cannot be written; any other change is refused with 503 then, and with 409 when the settings changed meanwhile.
    /// </summary>
    public static IEndpointRouteBuilder MapAgentMode(this IEndpointRouteBuilder app)
    {
        app.MapPut("/session/agent", async (AgentSettingsRequest? body, HttpContext ctx, ChatDbContext db, TimeProvider clock, ILogger<AgentSettings> log) =>
        {
            ctx.Response.Headers.CacheControl = "no-store";
            var tenant = ctx.GetTenant()!;
            var session = await AuthEndpoints.FindLiveAsync(db, tenant, SessionEndpoints.ReadCookie(ctx.Request), clock.GetUtcNow(), ctx.RequestAborted);
            if (session is null) return Results.Unauthorized();
            if (session.Tier == Core.Data.SessionTier.Anonymous)
                return Results.Json(new { error = "anonymous_always_analyze", message = "Sign in to change what Biatec AI may do." }, statusCode: StatusCodes.Status403Forbidden);
            if (body is null or { Mode: null, Paused: null })
                return Results.Problem("mode or paused is required.", statusCode: StatusCodes.Status400BadRequest);

            var newMode = body.Mode switch
            {
                null => session.AgentMode,
                AgentModeValue.Analyze => Core.Data.AgentMode.Analyze,
                _ => Core.Data.AgentMode.Prepare,
            };
            var newPaused = body.Paused ?? session.Paused;
            if (newMode != session.AgentMode || newPaused != session.Paused)
            {
                var row = db.ChatSessions.Where(s => s.Id == session.Id);
                if (AgentModePolicy.OnlyRestricts(session, newMode, newPaused))
                {
                    // The user's safety control: stored and in force before its evidence entry is tried, and never undone by it (BCHAT-053).
                    // Only the tightened fields are written, so a pause made by another request meanwhile is kept.
                    var (toAnalyze, toPaused) = (newMode != session.AgentMode, newPaused != session.Paused);
                    await row.ExecuteUpdateAsync(u => u.SetProperty(s => s.AgentMode, s => toAnalyze ? Core.Data.AgentMode.Analyze : s.AgentMode)
                        .SetProperty(s => s.Paused, s => toPaused || s.Paused), ctx.RequestAborted);
                    var stored = await row.AsNoTracking().Select(s => new { s.AgentMode, s.Paused }).SingleOrDefaultAsync(CancellationToken.None);
                    if (stored is null) return Results.Unauthorized();
                    (newMode, newPaused) = (stored.AgentMode, stored.Paused);
                    try
                    {
                        // Not tied to the caller: the change is made, so its entry is written even when the page is closed.
                        using var limit = new CancellationTokenSource(EvidenceTimeout);
                        await RecordAsync(ctx, session, newMode, newPaused, limit.Token);
                    }
                    catch (Exception ex)
                    {
                        log.LogError("The agent was restricted to {Mode}, paused {Paused}, in conversation {ConversationId}, but the evidence entry of this change is missing: {ErrorType}",
                            Name(newMode), newPaused, session.ConversationId, ex.GetType().Name);
                    }
                }
                else
                {
                    // Anything that lets the agent do more needs its evidence entry: both are stored, or neither. The entry comes first, so that
                    // the session row is not locked while a slow key service signs: a pause or a logout never waits for this request.
                    using var limit = CancellationTokenSource.CreateLinkedTokenSource(ctx.RequestAborted);
                    limit.CancelAfter(EvidenceTimeout);
                    int changed;
                    await using (var tx = await db.Database.BeginTransactionAsync(ctx.RequestAborted))
                    {
                        try { await RecordAsync(ctx, session, newMode, newPaused, limit.Token); }
                        catch (Exception ex) when (!ctx.RequestAborted.IsCancellationRequested)
                        {
                            log.LogError("The agent keeps its restrictions, because the evidence entry of the change could not be written: {ErrorType}", ex.GetType().Name);
                            return Results.Problem("This change cannot be recorded right now, so Biatec AI keeps its current restrictions. Please try again later.",
                                statusCode: StatusCodes.Status503ServiceUnavailable);
                        }
                        // Only from the state this request has read: a pause made meanwhile is never overwritten.
                        changed = await row.Where(s => s.AgentMode == session.AgentMode && s.Paused == session.Paused)
                            .ExecuteUpdateAsync(u => u.SetProperty(s => s.AgentMode, newMode).SetProperty(s => s.Paused, newPaused), ctx.RequestAborted);
                        if (changed == 1) await tx.CommitAsync(ctx.RequestAborted);
                    }
                    if (changed != 1) // rolled back, with its evidence entry
                        return await row.AsNoTracking().AnyAsync(ctx.RequestAborted)
                            ? Results.Json(new { error = "agent_changed", message = "The permissions were changed meanwhile, so this change was not made. Please check them and try again." }, statusCode: StatusCodes.Status409Conflict)
                            : Results.Unauthorized();
                }
            }
            return Results.Ok(new AgentSettings { AgentMode = AgentModePolicy.ToWire(newMode), Paused = newPaused });
        }).WithName("SetAgentMode").Produces<AgentSettings>();
        return app;
    }

    // The log is resolved here, not injected, so that a key store that cannot even be built does not stop a restriction.
    private static Task RecordAsync(HttpContext ctx, ChatSession old, Core.Data.AgentMode mode, bool paused, CancellationToken ct) =>
        ctx.RequestServices.GetRequiredService<IEvidenceLog>().AppendAsync(old.ConversationId, EvidenceKind, new JsonObject
        {
            ["old"] = new JsonObject { ["mode"] = Name(old.AgentMode), ["paused"] = old.Paused },
            ["new"] = new JsonObject { ["mode"] = Name(mode), ["paused"] = paused },
        }, ct: ct);

    private static string Name(Core.Data.AgentMode m) => m == Core.Data.AgentMode.Analyze ? "analyze" : "prepare";
}
