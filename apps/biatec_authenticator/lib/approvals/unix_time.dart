/// The latest time a [DateTime] can hold, in Unix seconds. The schemas allow more (up to 2^53 - 1).
const maxUnixSeconds = 8640000000000;

/// [seconds] since 1970 in UTC. Never throws: what is outside the range of [DateTime] becomes its first or last second.
DateTime unixTime(int seconds) => DateTime.fromMillisecondsSinceEpoch(
    seconds.clamp(-maxUnixSeconds, maxUnixSeconds) * 1000,
    isUtc: true);

/// The same for a number as JSON has it: whole seconds, a fraction is cut off, and one that is no number of seconds at all (`1e999` reads as infinity) becomes the first or last second.
DateTime unixTimeOf(num seconds) => unixTime(seconds.isFinite
    ? seconds.clamp(-maxUnixSeconds, maxUnixSeconds).toInt()
    : seconds.isNegative
        ? -maxUnixSeconds
        : maxUnixSeconds);

/// Whether [seconds] is a time that can be shown as it is: from 1970 to the last time a [DateTime] can hold.
bool isUnixTime(Object? seconds) =>
    seconds is num && seconds >= 0 && seconds <= maxUnixSeconds;
