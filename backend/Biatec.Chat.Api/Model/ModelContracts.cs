using Amazon.BedrockRuntime.Model;

namespace Biatec.Chat.Api.Model;

/// <summary>Which configured model a request uses. Anonymous sessions run on the cheaper model.</summary>
public enum ModelProfile
{
    Anonymous,
    Authenticated,
}

/// <summary>
/// One model turn. The system prompt is the two stable parts, in this order, each followed by a cache point:
/// the persona and refusal rules, then the tier's capability catalogue. Volatile data belongs in tool results.
/// </summary>
public sealed record ModelRequest
{
    public required ModelProfile Profile { get; init; }

    /// <summary>A tenant's validated model id (<see cref="TenantModels"/>); replaces the profile's configured model.</summary>
    public string? ModelIdOverride { get; init; }
    public required string Persona { get; init; }
    public required string Catalogue { get; init; }
    public required IReadOnlyList<Message> Messages { get; init; }
    public IReadOnlyList<ToolSpecification> Tools { get; init; } = [];

    /// <summary>Overrides Bedrock:MaxTokens for this call; it can only lower the configured value.</summary>
    public int? MaxTokens { get; init; }

    /// <summary>Filled by the client with what the call used, for a caller that must account for it without a usage event.</summary>
    public ModelCallMeter? Meter { get; init; }
}

/// <summary>
/// What a call used that no <see cref="ModelUsage"/> reports: Bedrock sends usage last, so an aborted, stalled or
/// truncated attempt has none. Every attempt sent to the model counts, except those it refused to run.
/// </summary>
public sealed class ModelCallMeter
{
    private readonly Lock _lock = new();
    private int _attempts;
    private long _earlierBytes, _lastBytes;

    public void AttemptSent()
    {
        lock (_lock)
        {
            _attempts++;
            _earlierBytes += _lastBytes;
            _lastBytes = 0;
        }
    }

    /// <summary>The last attempt failed without running the model (throttled, rejected, not connected).</summary>
    public void AttemptRefused() { lock (_lock) _attempts--; }

    public void Output(int utf8Bytes) { lock (_lock) _lastBytes += utf8Bytes; }

    /// <summary>Attempts without a usage event and the UTF-8 bytes they produced; usage always belongs to the last attempt.</summary>
    public (int Attempts, long OutputBytes) Unreported(bool lastReported)
    {
        lock (_lock) return lastReported ? (Math.Max(0, _attempts - 1), _earlierBytes) : (_attempts, _earlierBytes + _lastBytes);
    }
}

public abstract record ModelStreamEvent;

public sealed record ModelTextDelta(string Text) : ModelStreamEvent;

/// <summary>A complete tool call proposed by the model. <c>InputJson</c> is untrusted until the orchestrator validates it.</summary>
public sealed record ModelToolUse(string ToolUseId, string Name, string InputJson) : ModelStreamEvent;

/// <summary>
/// End of the assistant message. <c>Message</c> is the reconstructed assistant turn (text and tool-use blocks),
/// ready to append to the conversation before sending tool results back, or null when the model returned no content.
/// </summary>
public sealed record ModelMessageStop(string StopReason, Message? Message) : ModelStreamEvent;

public sealed record ModelUsage(
    string ModelId,
    int InputTokens,
    int OutputTokens,
    int CacheReadInputTokens,
    int CacheWriteInputTokens,
    long LatencyMs) : ModelStreamEvent;

public interface IModelClient
{
    IAsyncEnumerable<ModelStreamEvent> StreamAsync(ModelRequest request, CancellationToken ct = default);
}
