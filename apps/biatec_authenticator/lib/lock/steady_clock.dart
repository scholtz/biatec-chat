import 'dart:ffi';

/// The time since the device was started, the time it slept included. Nobody can set it back or forward, unlike the clock (`DateTime.now`), so the lock measures with it.
///
/// Null when the platform does not say; the lock then locks. A `Stopwatch` will not do: it stands still while a phone sleeps.
typedef SteadyClock = Duration? Function();

/// Reads it straight from the operating system, so a lock decision never waits for a platform channel:
///  - Android and Linux: `clock_gettime(CLOCK_BOOTTIME)`, what `SystemClock.elapsedRealtime()` returns (`CLOCK_MONOTONIC` stands still there while asleep);
///  - iOS and macOS: `clock_gettime(CLOCK_MONOTONIC)`, which there counts the time asleep (`CLOCK_UPTIME_RAW` is the one that does not);
///  - Windows: `GetTickCount64`, sleep and hibernation included.
Duration? deviceUptime() => _read();

final SteadyClock _read = _open();

SteadyClock _open() {
  try {
    final abi = Abi.current().toString();
    if (abi.startsWith('windows')) {
      final ticks = DynamicLibrary.open('kernel32.dll')
          .lookupFunction<Uint64 Function(), int Function()>('GetTickCount64');
      return () => Duration(milliseconds: ticks());
    }
    final int id = switch (abi.split('_').first) {
      'android' || 'linux' => 7, // CLOCK_BOOTTIME
      'ios' || 'macos' => 6, // CLOCK_MONOTONIC
      _ => throw UnsupportedError('no steady clock'),
    };
    final libc = DynamicLibrary.process();
    final gettime = libc.lookupFunction<Int Function(Int, Pointer<_Timespec>),
        int Function(int, Pointer<_Timespec>)>('clock_gettime');
    // One small struct for the life of the app.
    final at = libc.lookupFunction<Pointer<_Timespec> Function(Size),
        Pointer<_Timespec> Function(int)>('malloc')(sizeOf<_Timespec>());
    if (at == nullptr) return () => null;
    return () => gettime(id, at) != 0
        ? null
        : Duration(
            seconds: at.ref.seconds, microseconds: at.ref.nanoseconds ~/ 1000);
  } on Object {
    return () => null;
  }
}

/// `struct timespec`: both fields are a C `long` on every platform here (32 bits on a 32-bit phone).
final class _Timespec extends Struct {
  @Long()
  external int seconds;

  @Long()
  external int nanoseconds;
}

/// A moment, on both clocks.
class Moment {
  const Moment(this.wall, this.steady);

  final DateTime wall;
  final Duration? steady;

  /// Whether [limit] has passed from this moment to [now]: as soon as either clock says so. A clock that went backwards, or a steady one that does not answer, cannot be trusted, and counts as passed.
  ///
  /// The wall clock is not needed to be safe; it is one more reason to lock.
  bool hasPassed(Duration limit, Moment now) {
    final before = steady;
    final after = now.steady;
    if (before == null || after == null) return true;
    final real = after - before;
    final shown = now.wall.difference(wall);
    return real.isNegative ||
        shown.isNegative ||
        real >= limit ||
        shown >= limit;
  }
}
