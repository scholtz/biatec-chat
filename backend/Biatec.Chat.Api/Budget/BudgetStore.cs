using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Biatec.Chat.Api.Model;
using Amazon.BedrockRuntime;
using StackExchange.Redis;

namespace Biatec.Chat.Api.Budget;

/// <summary>Spend so far in the current window, in micro-USD.</summary>
public readonly record struct BudgetSpend(long TenantMicroUsd, long GlobalMicroUsd);

/// <summary>Spend counters per fixed window. Shared by every pod, so it lives in Redis.</summary>
public interface IBudgetLedger
{
    Task<BudgetSpend> GetAsync(string tenantId, DateTimeOffset now, CancellationToken ct);
    /// <summary>Adds to the window of <paramref name="now"/>; a negative amount gives back part of an earlier reservation.</summary>
    Task AddAsync(string tenantId, long microUsd, DateTimeOffset now, CancellationToken ct);
}

/// <summary>Anonymous answers served while the breaker is open. Keyed by <see cref="AnswerKey.For"/>.</summary>
public interface IAnswerCache
{
    Task<string?> GetAsync(string key, CancellationToken ct);
    Task PutAsync(string key, string answer, CancellationToken ct);
}

public sealed class RedisBudgetLedger(IConnectionMultiplexer redis, Microsoft.Extensions.Options.IOptions<BudgetOptions> options) : IBudgetLedger
{
    private readonly TimeSpan _window = TimeSpan.FromMinutes(options.Value.WindowMinutes);

    public async Task<BudgetSpend> GetAsync(string tenantId, DateTimeOffset now, CancellationToken ct)
    {
        var bucket = Bucket(now);
        var values = await redis.GetDatabase().StringGetAsync([TenantKey(tenantId, bucket), GlobalKey(bucket)]);
        return new BudgetSpend(ToLong(values[0]), ToLong(values[1]));
    }

    public async Task AddAsync(string tenantId, long microUsd, DateTimeOffset now, CancellationToken ct)
    {
        if (microUsd == 0) return;
        var bucket = Bucket(now);
        var batch = redis.GetDatabase().CreateBatch();
        // The key outlives its window by one window, so a late increment still lands and nothing piles up.
        var ttl = _window * 2;
        var tasks = new List<Task>();
        foreach (var key in new RedisKey[] { TenantKey(tenantId, bucket), GlobalKey(bucket) })
        {
            tasks.Add(batch.StringIncrementAsync(key, microUsd));
            tasks.Add(batch.KeyExpireAsync(key, ttl));
        }
        batch.Execute();
        await Task.WhenAll(tasks);
    }

    private long Bucket(DateTimeOffset now) => now.ToUnixTimeSeconds() / (long)_window.TotalSeconds;
    private static RedisKey TenantKey(string tenantId, long bucket) => $"biatec:budget:tenant:{tenantId}:{bucket}";
    private static RedisKey GlobalKey(long bucket) => $"biatec:budget:global:{bucket}";
    private static long ToLong(RedisValue v) => v.HasValue && long.TryParse(v.ToString(), out var n) ? n : 0;
}

public sealed class RedisAnswerCache(IConnectionMultiplexer redis, Microsoft.Extensions.Options.IOptions<BudgetOptions> options) : IAnswerCache
{
    /// <summary>v2: entries without a version may hold an answer to more than their question, so they are never read and expire.</summary>
    private const string Prefix = "biatec:budget:answer:v2:";

    private readonly TimeSpan _ttl = TimeSpan.FromMinutes(options.Value.CachedAnswerTtlMinutes);

    public async Task<string?> GetAsync(string key, CancellationToken ct)
    {
        var v = await redis.GetDatabase().StringGetAsync(Prefix + key);
        return v.HasValue ? v.ToString() : null;
    }

    public Task PutAsync(string key, string answer, CancellationToken ct) =>
        redis.GetDatabase().StringSetAsync(Prefix + key, answer, _ttl);
}

public static class AnswerKey
{
    /// <summary>
    /// The key an answer is shared under, or null when it must not be shared. Only a request whose whole conversation is
    /// one text block qualifies: earlier turns, an unanswered message merged into this one, host page context and tool
    /// results all shape the answer, but another visitor asking the same question would not see them. The rest of the
    /// model input is part of the key. All of it is hashed, so Redis never holds what a visitor typed.
    /// </summary>
    public static string? For(string tenantId, ModelRequest request, string modelId)
    {
        if (request.Profile != ModelProfile.Anonymous
            || request.Messages is not [{ Content: [{ Text: { } question }] } message] || message.Role != ConversationRole.User
            || string.IsNullOrWhiteSpace(question))
            return null;
        string[] input = [tenantId, modelId, request.Persona, request.Catalogue,
            JsonSerializer.Serialize(request.Tools.Select(t => new[] { t.Name, t.Description })), Normalize(question)];
        return Convert.ToHexStringLower(SHA256.HashData(JsonSerializer.SerializeToUtf8Bytes(input)));
    }

    /// <summary>Case, surrounding whitespace, repeated spaces and trailing punctuation don't make a different question.</summary>
    public static string Normalize(string question) =>
        string.Join(' ', question.Trim().TrimEnd('?', '!', '.', ' ').ToLowerInvariant().Split((char[]?)null, StringSplitOptions.RemoveEmptyEntries));
}
