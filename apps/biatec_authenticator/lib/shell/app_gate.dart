import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../approvals/approval_services.dart';
import '../codes/backup_screen.dart';
import '../codes/codes_services.dart';
import '../config.dart';
import '../enrollment/device_release.dart';
import '../enrollment/enrollment_controller.dart';
import '../enrollment/enrollment_screen.dart';
import '../enrollment/enrollment_state.dart';
import '../enrollment/observable_enrollment_store.dart';
import '../lock/lock_controller.dart';
import '../channel/stay_connected.dart';
import '../push/device_event_controller.dart';
import '../security/settings_frame.dart' show confirmSheet;
import '../security/settings_controller.dart';
import '../security/windows_secure_storage.dart' show ClosedStorage, DamagedStorage, SavedData, UnreadableStorage;
import '../theme.dart';
import '../ui/ui.dart';
import 'app_lock_gate.dart';
import 'app_shell.dart';
import 'lock_cover.dart';
import 'shell_controller.dart';
import '../l10n/common_texts.dart';

/// Decides what the app opens on: the enrollment flow until this device is enrolled, active and has shown its recovery code, then the navigation shell.
class AppGate extends StatefulWidget {
  const AppGate({
    super.key,
    required this.config,
    required this.approvals,
    required this.settings,
    required this.codes,
    required this.shell,
    required this.lock,
    this.push,
    this.stayConnected,
    this.enrollment,
    this.savedData = const SavedData(),
    this.startupTimeout = const Duration(seconds: 8),
  });

  final AppConfig config;
  final ApprovalServices approvals;
  final SettingsServices settings;
  final CodesServices codes;
  final ShellController shell;

  /// Decides when the secure area (the shell) is open. The enrollment screens are the first-run explanation, not the secure area.
  final LockController lock;
  final DeviceEventController? push;

  /// The Android "Stay connected for approvals" setting; null when not wired (tests).
  final StayConnectedController? stayConnected;

  /// Injected in tests; built from [approvals] and [config] otherwise.
  final EnrollmentController? enrollment;

  /// Asked when the stored enrollment cannot be read: whether the stored data is damaged, or Windows does not decrypt it.
  final SavedData savedData;

  /// How long to wait for the stored enrollment before offering a retry, so a keystore that never answers is not an endless spinner.
  final Duration startupTimeout;

  @override
  State<AppGate> createState() => _AppGateState();
}

enum _Startup { loading, ready, stuck, unreadable }

class _AppGateState extends State<AppGate> {
  late final EnrollmentController _enrollment;
  late AppLifecycleListener _lifecycle;
  VoidCallback? _removeLockHook;

  /// What this device gives up when the phone's biometrics changed (see [DeviceRelease]).
  late final DeviceRelease _release = DeviceRelease(
      keys: widget.approvals.keys, enrollment: widget.approvals.enrollment);

  /// The enrollment was given up: approvals and the history need a new one.
  bool _released = false;

  /// This phone was seen without an enrollment: one that appears now was just made.
  bool _wasWithout = false;

  /// Whether the lock was open at its last change.
  bool _wasOpen = false;

  void _onLock() {
    final open = widget.lock.isUnlocked;
    if (open && !_wasOpen) {
      _checkRelease();
      // The recovery code was cleared with the lock: a screen that was showing it needs it again.
      if (_enrollment.state.phase == EnrollmentPhase.activeRecoveryPending) {
        _refresh();
      }
    }
    _wasOpen = open;
  }

  Future<void> _checkRelease() async {
    if (!mounted) return;
    final record = _enrollment.state.record;
    if (record == null) return;
    bool released;
    try {
      released = await _release.pending(record);
    } on Object {
      return; // The next unlock asks again. The history stays hidden meanwhile.
    }
    if (mounted && released != _released) setState(() => _released = released);
  }

  /// Why the stored data is not known ([_Startup.unreadable]), when that is more than "not now". Nothing is deleted unless the user says so.
  UnreadableStorage? _problem;

  /// The user gave the data up, but it could not be deleted.
  bool _dataStays = false;

  /// Deletes the data after a confirmation, so that this device can be enrolled again. Nothing in it can be read, so there is nothing to protect with a biometric.
  Future<void> _discardData() async {
    final problem = _problem;
    if (problem == null) return;
    final t = CommonTexts.of(Localizations.maybeLocaleOf(context));
    final (title, text) = switch (problem) {
      DamagedStorage() => (
          t.text('damagedConfirmTitle'),
          t.text('damagedConfirmText')
        ),
      ClosedStorage() => (
          t.text('closedConfirmTitle'),
          t.text('closedConfirmText')
        ),
    };
    final yes = await confirmSheet(
      context,
      title: title,
      message: '$text\n\n${t.text('setUpAgainKeeps')}',
      confirmLabel: t.text('setUpAgainConfirm'),
      cancelLabel: t.text('notNow'),
      confirmKey: const Key('confirm-discard-data'),
      icon: Icons.delete_forever_outlined,
    );
    if (!yes || !mounted || _startup != _Startup.unreadable) return;
    setState(() => _startup = _Startup.loading);
    try {
      await widget.savedData.discard(problem);
      _dataStays = false;
      // The lowest build Biatec OIDC accepts: what was learned since the start could not be saved until now.
      await widget.lock.updates?.monitor.persist().catchError((Object _) {});
    } on Object {
      _dataStays = true;
    }
    if (mounted) _begin();
  }

  Timer? _timeout;
  _Startup _startup = _Startup.loading;

  /// Counts start-ups (the first and each retry), so a slow earlier one cannot cancel or finish a later one.
  int _attempt = 0;

  /// The store, which announces changes (see [ObservableEnrollmentStore]).
  ObservableEnrollmentStore get _store => widget.approvals.enrollment;

  /// Clears of the store this gate has dealt with.
  int _clearsSeen = 0;

  EnrollmentController _build() => EnrollmentController.forConfig(
        widget.config,
        keys: widget.approvals.enrollmentKeys,
        store: widget.approvals.enrollment,
        proof: widget.approvals.proof,
        twoKeys: widget.approvals.twoKeys,
      );

  @override
  void initState() {
    super.initState();
    _enrollment = widget.enrollment ?? _build();
    // Locking clears what the secure area holds in memory: the recovery code, which is shown once.
    _removeLockHook =
        widget.lock.addLockListener(_enrollment.forgetRecoveryCode);
    // Coming back to the app is when a delay that ran out becomes visible, or a cancelled enrollment is noticed.
    widget.lock.addListener(_onLock);
    widget.lock.beforeAccepting =
        () => _release.release(withoutKeys: widget.lock.givesUpKeys);
    _lifecycle = AppLifecycleListener(
      // Hidden comes first on desktop and Android; paused on iOS. Either marks the start of a break.
      onHide: widget.shell.appPaused,
      onPause: widget.shell.appPaused,
      onResume: () async {
        widget.shell.appResumed();
        await _refresh();
        _recheckUnreadable();
      },
    );
    // The store says when the enrollment goes (this device cancelled itself in Devices).
    _clearsSeen = _store.clearCount;
    _store.addListener(_onStoreChanged);
    _enrollment.addListener(_onPhase);
    _begin();
  }

  void _retry() {
    _dataStays = false;
    setState(() => _startup = _Startup.loading);
    _begin();
  }

  void _begin() {
    final attempt = ++_attempt;
    _timeout?.cancel();
    _timeout = Timer(widget.startupTimeout, () {
      if (mounted && attempt == _attempt && _startup == _Startup.loading) {
        setState(() => _startup = _Startup.stuck);
      }
    });
    _open(attempt).whenComplete(() {
      if (attempt == _attempt) _timeout?.cancel();
    });
  }

  /// The device is enrolled and past its activation delay: the app is usable (a recovery code not yet saved is a notice, not a lock).
  bool get _usable =>
      _enrollment.state.phase == EnrollmentPhase.active ||
      _enrollment.state.phase == EnrollmentPhase.activeRecoveryPending;

  /// A launch that ends in enrollment must not keep a tapped notification for later, and one that will show the shell must. Also asks for push registration once per activation, and closes the recovery code screen when the code was saved.
  void _onPhase() {
    final active = _usable;
    final enrolled = _enrollment.state.record != null;
    if (enrolled && _wasWithout) {
      // The app may still be open from before (it was signed out a moment ago), so what was set aside is settled here too, not only at the next unlock.
      widget.lock
          .acceptForNewEnrollment(_release.forgetHistory)
          .whenComplete(_checkRelease);
    }
    // Only a store that answered "nothing" counts, not a start that has not read it yet.
    _wasWithout = !enrolled &&
        _startup == _Startup.ready &&
        !_enrollment.readFailed;
    if (_enrollment.state.phase == EnrollmentPhase.active) _closeRecoveryCode();
    // The shell (and the screen inside it) is gone when the device is no longer usable.
    if (!active) _recoveryRoute = null;
    // The stored enrollment is known; do not wait for network work in the rest of the refresh (the recovery code) to show it.
    // Also from "still checking" or "could not read": storage answered late or on a later try (a resume after unlocking), but it answered.
    if (_startup != _Startup.ready &&
        _enrollment.state.phase != EnrollmentPhase.notEnrolled) {
      setState(() => _startup = _Startup.ready);
    }
    if (_startup != _Startup.ready) return;
    widget.shell.canQueue = active;
    if (!active) widget.shell.dropQueuedOpen();
  }

  /// Lets the controller read the stored enrollment before deciding what to show. A read that fails is not "not enrolled": the user gets a retry instead of the enrollment flow, which would replace a valid enrollment. The timer runs until the gate is ready, so a store that never answers ends in a retry too.
  Future<void> _open(int attempt) async {
    await _refresh();
    // Already showing the app (the state was known before the refresh's network work ended): what happened since, a sign-out say, is not a start-up problem.
    if (!mounted || attempt != _attempt || _startup == _Startup.ready) return;
    if (_enrollment.readFailed &&
        _enrollment.state.phase == EnrollmentPhase.notEnrolled) {
      UnreadableStorage? problem;
      try {
        problem = await widget.savedData.problem();
      } on Object {
        // Not known: trying again is all there is.
      }
      // Meanwhile a resume may have read it.
      if (!mounted || attempt != _attempt || _startup == _Startup.ready) return;
      setState(() {
        _problem = problem;
        _startup = _Startup.unreadable;
      });
      return;
    }
    setState(() => _startup = _Startup.ready);
    _onPhase();
  }

  /// A resume that reads the store successfully and finds nothing means the device was never enrolled: the "could not read" screen goes and enrollment starts. (A resume that finds an enrollment leaves it through [_onPhase].)
  void _recheckUnreadable() {
    if (!mounted || _startup != _Startup.unreadable) return;
    if (_enrollment.readFailed) return;
    setState(() => _startup = _Startup.ready);
    _onPhase();
  }

  /// A failed refresh leaves the state as it was (the controller already treats an unreadable record as not enrolled), so it never becomes an unhandled error.
  Future<void> _refresh() async {
    try {
      await _enrollment.refresh();
    } on Object {
      // Nothing to show; the next resume or the enrollment screen's own refresh tries again.
    }
  }

  /// The stored enrollment was cleared on purpose (this device cancelled itself in Devices): the device is signed out at once, without reading the store, so a read that fails cannot keep it in the shell. A record that is merely missing is not a sign-out: it may be an enrollment kept in memory after a failed write.
  void _onStoreChanged() {
    final clears = _store.clearCount;
    if (clears == _clearsSeen) return;
    _clearsSeen = clears;
    _released = false;
    // Any enrollment the controller holds goes, also one still waiting for its activation.
    if (_enrollment.state.record == null) return;
    _enrollment.signOut();
    // Enrolled again meanwhile: the controller learns what is stored.
    _refresh();
  }

  @override
  void dispose() {
    _timeout?.cancel();
    _removeLockHook?.call();
    widget.lock.removeListener(_onLock);
    widget.lock.beforeAccepting = null;
    _lifecycle.dispose();
    _store.removeListener(_onStoreChanged);
    _enrollment.removeListener(_onPhase);
    if (!identical(_enrollment, widget.enrollment)) _enrollment.dispose();
    super.dispose();
  }

  /// A build pointed at the mock Biatec OIDC says so on every screen, also before the shell exists.
  Widget _noticed(Widget screen) {
    if (!widget.config.isMock) return screen;
    return Column(children: [
      // The strip is outside any Scaffold: its own Material keeps its text styled.
      Material(
          type: MaterialType.transparency,
          child: SafeArea(
              bottom: false, child: MockNotice(config: widget.config))),
      Expanded(
          child: MediaQuery.removePadding(
              context: context, removeTop: true, child: screen)),
    ]);
  }

  @override
  Widget build(BuildContext context) {
    switch (_startup) {
      case _Startup.loading:
        return _noticed(Scaffold(
          body: Center(
            child: Semantics(
                label: CommonTexts.of(Localizations.maybeLocaleOf(context)).text('loading'), child: const CircularProgressIndicator()),
          ),
        ));
      case _Startup.stuck:
        return _noticed(Scaffold(
          body: ErrorState(
            title: CommonTexts.of(Localizations.maybeLocaleOf(context)).text('stuckTitle'),
            message: CommonTexts.of(Localizations.maybeLocaleOf(context)).text('stuckMessage'),
            onRetry: _retry,
          ),
        ));
      case _Startup.unreadable:
        final t = CommonTexts.of(Localizations.maybeLocaleOf(context));
        return _noticed(Scaffold(
          body: ErrorState(
            title: switch (_problem) {
              null => t.text('unreadableTitle'),
              DamagedStorage() => t.text('damagedTitle'),
              ClosedStorage() => t.text('closedTitle'),
            },
            message: switch (_problem) {
              null => t.text('unreadableMessage'),
              _ when _dataStays => t.text('dataStays'),
              DamagedStorage() => t.text('damagedMessage'),
              ClosedStorage() => t.text('closedMessage'),
            },
            actions: [
              if (_problem != null)
                TextButton(
                  key: const Key('discard-data'),
                  onPressed: _discardData,
                  child: Text(t.text('setUpAgain')),
                ),
            ],
            onRetry: _retry,
          ),
        ));
      case _Startup.ready:
        break;
    }
    return ListenableBuilder(
      listenable: _enrollment,
      builder: (context, _) {
        if (_usable) {
          // Until the first unlock the shell is not built at all: no screen of the secure area exists to read. After that the lock lies over it.
          return AppLockGate(
            lock: widget.lock,
            changed: ChangedBiometricsActions(
              restoreBuilder: (_) => ImportBackupScreen(
                  service: widget.codes.backup, afterBiometricsChanged: true),
              onContinue: widget.codes.backup.continueWithoutBackup,
            ),
            child: AppShell(
              config: widget.config,
              approvals: widget.approvals,
              settings: widget.settings,
              codes: widget.codes,
              controller: widget.shell,
              push: widget.push,
              stayConnected: widget.stayConnected,
              banner: _released
                  ? _releasedNotice()
                  : _enrollment.state.phase ==
                      EnrollmentPhase.activeRecoveryPending
                  ? _recoveryNotice()
                  : null,
            ),
          );
        }
        return _noticed(
            EnrollmentScreen(config: widget.config, controller: _enrollment));
      },
    );
  }

  /// The recovery code screen, while it is open inside the Approvals tab.
  Route<void>? _recoveryRoute;

  void _showRecoveryCode() {
    final navigator = widget.shell.navigators[AppTab.approvals]?.currentState;
    if (navigator == null) return;
    // Inside the tab, so the bar stays and a tapped notification still lands where the user is.
    widget.shell.focusApprovals();
    // The banner stays tappable while the screen is open: one screen at a time.
    if (_recoveryRoute?.isActive ?? false) return;
    final route = MaterialPageRoute<void>(
      settings: const RouteSettings(name: ShellController.recoveryCodeRoute),
      builder: (_) =>
          EnrollmentScreen(config: widget.config, controller: _enrollment),
    );
    _recoveryRoute = route;
    navigator.push(route).whenComplete(() {
      if (identical(_recoveryRoute, route)) _recoveryRoute = null;
    });
  }

  void _closeRecoveryCode() {
    final route = _recoveryRoute;
    _recoveryRoute = null;
    if (route != null && route.isActive) {
      widget.shell.navigators[AppTab.approvals]?.currentState
          ?.removeRoute(route);
    }
  }

  /// Shown above every tab while this phone has no device keys because its biometrics changed.
  Widget _releasedNotice() {
    final t = CommonTexts.of(Localizations.maybeLocaleOf(context));
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.s),
      child: StatusBanner(
        key: const Key('enroll-again'),
        severity: StatusSeverity.warning,
        title: t.text('releasedTitle'),
        message: t.text(_release.withoutKeys
            ? 'releasedWithoutKeys'
            : 'releasedMessage'),
        actionLabel: t.text('releasedAction'),
        onAction: _enrollAgain,
      ),
    );
  }

  Future<void> _enrollAgain() async {
    final t = CommonTexts.of(Localizations.maybeLocaleOf(context));
    final yes = await confirmSheet(
      context,
      title: t.text('releasedTitle'),
      message: t.text('enrollAgainText'),
      confirmLabel: t.text('releasedAction'),
      cancelLabel: t.text('notNow'),
      confirmKey: const Key('confirm-enroll-again'),
      icon: Icons.phone_android,
    );
    if (!yes || !mounted) return;
    // The keys are gone already. Clearing the enrollment leads to the enrollment screen.
    await _store.clear();
  }

  /// Shown above every tab while the recovery code has not been saved. It opens the enrollment screen, which shows the code once.
  Widget _recoveryNotice() {
    return Padding(
      padding: const EdgeInsets.all(AppSpacing.s),
      child: StatusBanner(
        severity: StatusSeverity.warning,
        title: CommonTexts.of(Localizations.maybeLocaleOf(context)).text('recoveryTitle'),
        message: CommonTexts.of(Localizations.maybeLocaleOf(context)).text('recoveryMessage'),
        actionLabel: CommonTexts.of(Localizations.maybeLocaleOf(context)).text('showCode'),
        onAction: _showRecoveryCode,
      ),
    );
  }
}
