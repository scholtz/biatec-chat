import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import '../lock/steady_clock.dart';

/// How far this phone's clock is from Biatec OIDC's, learned from the `Date` header of the calls the app makes anyway (no extra request).
///
/// Time-based codes depend on the clock, so a phone that is off by more than [limit] gets a warning that explains the fix.
class ServerClock extends ChangeNotifier {
  ServerClock({DateTime Function()? clock, SteadyClock? uptime})
      : _now = clock ?? DateTime.now,
        _uptime = uptime ?? deviceUptime;

  /// The clock the whole app reports to; the pinned HTTP client feeds it.
  static final ServerClock instance = ServerClock();

  final DateTime Function() _now;
  final SteadyClock _uptime;

  /// The most the phone may be off before the user is told. A little is network delay and the header's one-second resolution.
  static const limit = Duration(seconds: 5);

  Duration? _offset;

  /// When [_offset] was learned.
  Moment? _learned;

  /// How far the phone's clock was moved since then, by the steady clock, or null when that does not say. The two clocks run a little apart by themselves; that is no move.
  Duration? get _moved {
    final at = _learned;
    final before = at?.steady;
    final uptime = _uptime();
    if (at == null || before == null || uptime == null) return null;
    final real = uptime - before;
    if (real.isNegative) return null;
    final moved = _now().difference(at.wall) - real;
    return moved.abs() <= const Duration(seconds: 2) + real ~/ 10000
        ? Duration.zero
        : moved;
  }

  /// Server time minus phone time, or null before the first answer. Positive: the phone is behind. A phone clock that was set since the last answer counts at once.
  Duration? get offset {
    final learned = _offset;
    return learned == null ? null : learned - (_moved ?? Duration.zero);
  }

  /// The time the phone shows is the server's, give or take [slack]: true, or false for a phone that is further off. Null when the server was not asked since the app started, or it cannot be said whether the clock was set since.
  bool? agrees(Duration slack) {
    final learned = _offset;
    final moved = _moved;
    if (learned == null || moved == null) return null;
    return (learned - moved).abs() <= slack;
  }

  /// True once a call showed the phone more than [limit] away.
  bool get isOff => (offset?.abs() ?? Duration.zero) > limit;

  /// Reads the `Date` header of an answer to a request sent at [sentAt] and received at [receivedAt]. A missing or unreadable header is ignored.
  void observe(String? dateHeader, DateTime sentAt, DateTime receivedAt) {
    if (dateHeader == null) return;
    final DateTime server;
    try {
      server = HttpDate.parse(dateHeader);
    } on Object {
      return;
    }
    // The header has whole seconds: the server was between its value and one second later. The answer was made around the middle of the call.
    final middle = sentAt.add(receivedAt.difference(sentAt) ~/ 2);
    final next =
        server.add(const Duration(milliseconds: 500)).difference(middle);
    final wasOff = isOff;
    final before = offset;
    _offset = next;
    _learned = Moment(_now(), _uptime());
    // Listeners hear of a change of verdict, or of a move of a second or more; a steady stream of the same answer is quiet.
    if (wasOff != isOff ||
        before == null ||
        (before - next).abs() >= const Duration(seconds: 1)) {
      notifyListeners();
    }
  }

  /// Forgets what was learned (a sign-out).
  void reset() {
    if (_offset == null) return;
    _offset = null;
    _learned = null;
    notifyListeners();
  }

  /// A client that reports the `Date` header of every answer to [report].
  http.Client wrap(http.Client inner) => DateObservingClient(inner, this);

  DateTime get now => _now();
}

/// Passes every call through and tells the [ServerClock] when it was sent, received and what the server's `Date` was.
class DateObservingClient extends http.BaseClient {
  DateObservingClient(this._inner, this._clock);

  final http.Client _inner;
  final ServerClock _clock;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final sent = _clock.now;
    final response = await _inner.send(request);
    _clock.observe(response.headers['date'], sent, _clock.now);
    return response;
  }

  @override
  void close() => _inner.close();
}
