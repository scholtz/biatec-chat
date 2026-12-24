/// The latest time a [DateTime] can hold, in Unix seconds. The schemas allow more (up to 2^53 - 1).
const maxUnixSeconds = 8640000000000;

/// [seconds] since 1970 in UTC. Never throws: what is outside the range of [DateTime] becomes its first or last second.
DateTime unixTime(int seconds) => DateTime.fromMillisecondsSinceEpoch(
    seconds.clamp(-maxUnixSeconds, maxUnixSeconds) * 1000,
    isUtc: true);
