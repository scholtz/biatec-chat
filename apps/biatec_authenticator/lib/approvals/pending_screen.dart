import 'dart:async';

import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../l10n/common_texts.dart';
import '../theme.dart';
import '../ui/ui.dart';
import 'approval_client.dart';
import 'approval_screen.dart';
import 'approval_services.dart';
import 'approval_texts.dart';
import '../text/rp_strings.dart';
import 'consent_request.dart';
import 'widgets/request_card.dart';

/// Pending requests for this device's user. Refreshes when [pushes] fires and
/// polls while open as the fallback for lost pushes.
class PendingScreen extends StatefulWidget {
  const PendingScreen({
    super.key,
    required this.services,
    this.pollEvery = const Duration(seconds: 5),
    this.pushes,
    this.onCount,
    this.active,
    this.refreshOn,
    this.backgroundEvery = const Duration(seconds: 30),
    this.foreground,
  });

  /// False while the app is in the background: no polling then. Null means always in the foreground.
  final ValueListenable<bool>? foreground;

  final ApprovalServices services;
  final Duration pollEvery;

  /// Told how many requests are pending each time the list loads (the badge on the Approvals tab).
  final ValueChanged<int>? onCount;

  /// False while another tab is showing: polling slows to [backgroundEvery] (the Approvals badge still has to notice a request), and the list refreshes when it turns true again. Null means always active.
  final ValueListenable<bool>? active;

  /// Refreshes the list whenever it notifies (a card opened from outside the list was closed).
  final Listenable? refreshOn;

  /// Poll interval while [active] is false.
  final Duration backgroundEvery;

  /// Fires when a push announced a new request.
  final Stream<void>? pushes;

  @override
  State<PendingScreen> createState() => _PendingScreenState();
}

class _PendingScreenState extends State<PendingScreen> {
  List<ConsentRequest>? _requests;
  String? _error;
  bool _offline = false;

  /// The device has no enrollment any more: nothing can be pending for it.
  bool _signedOut = false;
  Timer? _poll;
  StreamSubscription<void>? _pushSub;

  /// Redraws the time left on the cards (see [_tickClock]). Ten seconds keeps "4 min left" within a few seconds of the truth.
  Timer? _clockTick;

  /// A refresh was asked for while one was running (for example a push
  /// arrived mid-request); it runs again once the current one ends.
  bool _again = false;

  @override
  void initState() {
    super.initState();
    _refresh();
    _startPolling();
    _clockTick =
        Timer.periodic(const Duration(seconds: 10), (_) => _tickClock());
    _pushSub = widget.pushes?.listen((_) => _refresh());
    widget.active?.addListener(_onActive);
    widget.foreground?.addListener(_startPolling);
    widget.refreshOn?.addListener(_onRefreshSignal);
  }

  /// What the list shows: not a request the user dismissed.
  List<ConsentRequest> _visible(Iterable<ConsentRequest> list) {
    widget.services.dismissed.prune(widget.services.clock());
    return _visibleNow(list);
  }

  List<ConsentRequest> _visibleNow(Iterable<ConsentRequest> list) => [
        for (final r in list)
          if (!widget.services.dismissed.contains(r.authReqId)) r
      ];

  /// The badge counts what the user can act on: a request this app cannot show is not one.
  int _countOf(List<ConsentRequest> list) =>
      list.where((r) => r.detail is! UnsupportedDetail).length;

  /// Hides a request this app cannot show until it runs out. Local only: no call is made.
  void _dismiss(ConsentRequest r) {
    widget.services.dismissed
      ..prune(widget.services.clock())
      ..add(r.authReqId, r.expiresAt);
    final left = _visible(_requests ?? const []);
    setState(() => _requests = left);
    _tell(_countOf(left));
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(
          key: const Key('dismissed'),
          content: Text(RpStrings.of(Localizations.maybeLocaleOf(context))
              .t('dismissed'))));
  }

  /// A failing listener is that listener's problem, not a failed load.
  void _tell(int count) {
    try {
      widget.onCount?.call(count);
    } on Object {
      // Ignored on purpose.
    }
  }

  /// Redraws the time left and drops a request that has run out, so it is not offered after it expired.
  void _tickClock() {
    final known = _requests;
    if (!mounted || known == null || known.isEmpty) return;
    final now = widget.services.clock();
    final alive = known.where((r) => !r.isExpired(now)).toList();
    final changed = alive.length != known.length;
    setState(() => _requests = alive);
    if (changed) _tell(_countOf(alive));
  }

  /// A card that covers the list asks for nothing; the list loads when the card closes.
  void _onRefreshSignal() {
    if (!_covered) _refresh();
  }

  bool get _isActive => widget.active?.value ?? true;

  /// Something (an approval card opened from a notification, say) is on top of the list.
  bool get _covered => _route?.isCurrent == false;

  /// Looked up with the dependencies, not from timers and callbacks.
  ModalRoute<Object?>? _route;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _route = ModalRoute.of(context);
    // The route tells when a screen goes on top of the list or comes off it (this runs on that change): the timer restarts at the rate that fits, instead of counting skipped ticks.
    final covered = _covered;
    if (covered != _wasCovered) {
      _wasCovered = covered;
      _startPolling();
    }
  }

  bool _wasCovered = false;

  void _onActive() {
    _startPolling();
    // Nothing is loaded for a list nobody sees: another tab, a card on top, or the app in the background.
    if (_isActive && !_covered && (widget.foreground?.value ?? true)) {
      _refresh();
    }
  }

  /// Under a screen on top, or in a tab that is not showing, nobody sees the list but the badge still counts: it loads at the slower rate.
  Duration get _rate =>
      _isActive && !_covered ? widget.pollEvery : widget.backgroundEvery;

  void _startPolling() {
    _poll?.cancel();
    _poll = null;
    // Coming back after a long break refreshes through [refreshOn]; a short one waits for the next tick.
    if (!(widget.foreground?.value ?? true)) return;
    _poll = Timer.periodic(_rate, (_) {
      // A tick during a slow load is skipped, not queued: on a slow network the loads would never settle.
      if (_running != null) return;
      _refresh();
    });
  }

  /// A parent that passes new signals is listened to from then on.
  @override
  void didUpdateWidget(PendingScreen old) {
    super.didUpdateWidget(old);
    if (old.active != widget.active) {
      old.active?.removeListener(_onActive);
      widget.active?.addListener(_onActive);
    }
    if (old.foreground != widget.foreground) {
      old.foreground?.removeListener(_startPolling);
      widget.foreground?.addListener(_startPolling);
    }
    if (old.refreshOn != widget.refreshOn) {
      old.refreshOn?.removeListener(_onRefreshSignal);
      widget.refreshOn?.addListener(_onRefreshSignal);
    }
    if (old.pushes != widget.pushes) {
      _pushSub?.cancel();
      _pushSub = widget.pushes?.listen((_) => _refresh());
    }
    if (old.active != widget.active ||
        old.foreground != widget.foreground ||
        old.pollEvery != widget.pollEvery ||
        old.backgroundEvery != widget.backgroundEvery) {
      _startPolling();
    }
  }

  @override
  void dispose() {
    widget.active?.removeListener(_onActive);
    widget.foreground?.removeListener(_startPolling);
    widget.refreshOn?.removeListener(_onRefreshSignal);
    _poll?.cancel();
    _clockTick?.cancel();
    _pushSub?.cancel();
    super.dispose();
  }

  /// Loads the list. A call while a load runs makes it run once more and returns when that is done, so a pull to refresh spins until fresh data is in.
  Future<void> _refresh() {
    final running = _running;
    if (running != null) {
      _again = true;
      return running;
    }
    return _running = _loadUntilSettled().whenComplete(() => _running = null);
  }

  Future<void>? _running;

  Future<void> _loadUntilSettled() async {
    do {
      _again = false;
      await _loadOnce();
    } while (_again && mounted);
  }

  Future<void> _loadOnce() async {
    try {
      final record = await widget.services.enrollment.read();
      if (record == null) {
        // Signed out: nothing is pending for this device any more.
        if (mounted) {
          setState(() {
            _requests = const [];
            _error = null;
            _offline = false;
            _signedOut = true;
          });
          _tell(0);
        }
        return;
      }
      final list = await widget.services.client.pending(record.deviceToken);
      final now = widget.services.clock();
      if (!mounted) return;
      setState(() {
        _requests = _visible(list.where((r) => !r.isExpired(now))).toList();
        _error = null;
        _offline = false;
        _signedOut = false;
      });
      _tell(_countOf(_requests!));
    } on Object catch (e) {
      if (!mounted) return;
      final now = widget.services.clock();
      setState(() {
        _error = e is ApprovalException
            ? e.message
            : CommonTexts.of().text('somethingWrong');
        _offline = e is ApprovalException && e.offline;
        if (_signedOut) {
          // The empty list was the signed-out one; nothing is known now.
          _signedOut = false;
          _requests = null;
        }
        // The last known list stays, but a request that has expired meanwhile is gone.
        _requests = _requests?.where((r) => !r.isExpired(now)).toList();
      });
      final known = _requests;
      if (known != null) _tell(_countOf(known));
    }
  }

  Future<void> _open(ConsentRequest r) async {
    // No polling for a list nobody sees while a request is open.
    _poll?.cancel();
    await Navigator.of(context)
        .push(ApprovalScreen.route(widget.services, r.authReqId));
    if (!mounted) return;
    _startPolling();
    // The card may have been replaced by one on top (a tapped notification); the list loads when that one closes.
    if (!_covered) await _refresh();
  }

  @override
  Widget build(BuildContext context) {
    final t = ApprovalTexts.ofContext(context);
    final requests = _requests;
    final error = _error;
    final Widget content;
    // Nothing to show and the last load failed: only the failure is known, not that nothing waits.
    final failed =
        error != null && (requests == null || (requests.isEmpty && !_signedOut));
    if (requests == null || failed) {
      content = error == null
          ? const LoadingSkeleton()
          : ErrorState(
              key: const Key('pending-error'),
              title: t.text(_offline ? 'offlineTitle' : 'loadFailed'),
              message: error,
              offline: _offline,
              retryLabel: t.text('tryAgain'),
              onRetry: _refresh,
            );
    } else if (_signedOut) {
      content = EmptyState(
        key: const Key('pending-signed-out'),
        icon: Icons.link_off,
        title: t.text('notEnrolledTitle'),
        message: t.text('notEnrolledBody'),
      );
    } else if (requests.isEmpty) {
      content = EmptyState(
        icon: Icons.fact_check_outlined,
        title: t.text('noPendingTitle'),
        message: t.text('noPendingBody'),
        actionLabel: t.text('checkAgain'),
        onAction: _refresh,
      );
    } else {
      final now = widget.services.clock();
      content = ListView(
        padding: const EdgeInsets.all(AppSpacing.m),
        children: [
          for (final r in requests)
            Padding(
              padding: const EdgeInsets.only(bottom: AppSpacing.s),
              child: RequestCard(
                  request: r,
                  now: now,
                  onOpen: () => _open(r),
                  onDismiss:
                      r.detail is UnsupportedDetail ? () => _dismiss(r) : null),
            ),
        ],
      );
    }
    return Scaffold(
      appBar: AppBar(title: Text(t.text('pendingTitle')), actions: [
        IconButton(
            onPressed: _refresh,
            tooltip: t.text('refresh'),
            icon: const Icon(Icons.refresh)),
      ]),
      // The same two slots in every state, so a banner that comes or goes does not rebuild the list under it.
      body: Column(children: [
        // A failed refresh over a list that is still shown is a banner above it.
        if (error != null && !failed)
          Padding(
            key: const Key('pending-stale'),
            padding: const EdgeInsets.all(AppSpacing.s),
            child: _offline
                ? OfflineBanner(onRetry: _refresh)
                : StatusBanner(
                    severity: StatusSeverity.warning,
                    title: t.text('loadFailed'),
                    message: error,
                    actionLabel: t.text('tryAgain'),
                    onAction: _refresh),
          )
        else
          const SizedBox.shrink(),
        // Pull to refresh in every state (the states scroll, see ScrollableCenter); the first load's skeleton does not scroll, so it has none in effect.
        Expanded(child: RefreshIndicator(onRefresh: _refresh, child: content)),
      ]),
    );
  }
}
