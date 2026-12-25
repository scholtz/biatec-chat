import 'dart:async';

import 'package:flutter/widgets.dart';

import '../approvals/biometric_gate.dart';
import '../integrity/integrity.dart';
import '../integrity/integrity_checker.dart';
import '../keys/device_key_store.dart' show KeyPromptCancelled;
import '../update/update_guard.dart';
import '../security/secure_storage.dart';
import 'biometric_authenticator.dart';
import 'lock_texts.dart';
import 'steady_clock.dart';

/// What the secure area is doing. Only [unlocked] shows it.
enum AppLockState {
  /// Nothing in the secure area is reachable. The state at every start, and after every lock.
  locked,

  /// The biometric prompt is open.
  unlocking,

  /// A strong biometric succeeded and the app is in use.
  unlocked,

  /// No strong biometric is enrolled (or the phone has none): nothing opens, and the screen says how to enroll one.
  noBiometric,

  /// The phone's biometrics changed, so the keys that protect the data stopped working (see [LockController.markBiometricsChanged]).
  biometricsChanged,

  /// The phone cannot be trusted (see [LockController.markCompromised]; set by the integrity check, T-228).
  compromised,

  /// This build is older than the minimum Biatec OIDC accepts, or has passed its expiry date: nothing opens until the app is updated.
  updateRequired,
}

/// How long the app may stay in the background before it locks. There is no "never".
enum LockDelay {
  immediately(Duration.zero),
  seconds30(Duration(seconds: 30)),
  minute1(Duration(minutes: 1)),
  minutes5(Duration(minutes: 5));

  const LockDelay(this.duration);

  final Duration duration;

  /// For the user, in the language of the app (or of [locale]).
  String labelIn([Locale? locale]) => LockTexts.of(locale).text('delay.$name');

  /// The delay inside a sentence ("It locks 30 seconds after you leave it"), in the language of the app (or of [locale]).
  String awayIn([Locale? locale]) => LockTexts.of(locale).text('away.$name');

  /// For the user, in the language of the device.
  String get label => labelIn();

  static const LockDelay standard = seconds30;

  /// A saved value that is not one of these gives the default, never a longer delay.
  static LockDelay fromName(String? name) {
    for (final d in values) {
      if (d.name == name) return d;
    }
    return standard;
  }
}

/// Where the lock delay is kept on this phone.
abstract class LockSettingsStore {
  Future<String?> read();
  Future<void> write(String value);

  /// When the phone first gave no clear answer about the app's keys (see [LockController.unclearLasts]), or null.
  Future<String?> readUnclear();
  Future<void> writeUnclear(String? value);
}

/// Whether somebody's biometrics are the ones the app's keys were made for is not known now: nothing is given up, and trying again may help. The lock screen has the words for it (`unclear`).
class KeysNotOpening extends StateError {
  KeysNotOpening() : super('The keys give no clear answer.'); // l10n-ignore: never shown
}

class SecureLockSettingsStore implements LockSettingsStore {
  const SecureLockSettingsStore();

  static const _key = 'biatec.lock.delay';

  @override
  Future<String?> read() => deviceBoundStorage.read(key: _key);

  @override
  Future<void> write(String value) =>
      deviceBoundStorage.write(key: _key, value: value);

  static const _unclearKey = 'biatec.lock.unclear';

  @override
  Future<String?> readUnclear() => deviceBoundStorage.read(key: _unclearKey);

  @override
  Future<void> writeUnclear(String? value) => value == null
      ? deviceBoundStorage.delete(key: _unclearKey)
      : deviceBoundStorage.write(key: _unclearKey, value: value);
}

/// Decides when the secure area is open.
///
/// There is exactly one way to [unlocked]: [unlock] with a [BiometricOutcome.success] from the strong-biometric authenticator. No PIN, no fallback, no flag. The app locks at start, after the background delay, when the screen locks, and after [idleTimeout] without a touch; locking runs the [addLockListener] hooks so decrypted secrets leave memory.
class LockController extends ChangeNotifier {
  LockController({
    required this.authenticator,
    LockSettingsStore? store,
    DateTime Function()? clock,
    SteadyClock? steady,
    this.idleTimeout = const Duration(minutes: 2),
    this.idleCheckEvery = const Duration(seconds: 5),
    this.integrity,
    this.failClosed = true,
    this.updates,
  })  : _store = store ?? const SecureLockSettingsStore(),
        clock = clock ?? DateTime.now,
        _steady = steady ?? deviceUptime {
    _screenLock = authenticator.screenLocked.listen((_) => lock());
    updates?.monitor.addListener(_onMinimumBuild);
  }

  final BiometricAuthenticator authenticator;
  final LockSettingsStore _store;
  final DateTime Function() clock;

  /// What the delays are measured with, next to [clock], which the user can set.
  final SteadyClock _steady;

  Moment _now() => Moment(clock(), _steady());

  final Duration idleTimeout;
  final Duration idleCheckEvery;

  /// The safety check of the phone and the app. Null only where there is none to run (a screen in a test).
  final IntegrityGuard? integrity;

  /// True: a failed check keeps the secure area closed and says so. The build decides (a release build fails closed; a debug build only warns, so the app can be developed on an emulator or with a debugger). The default is closed.
  final bool failClosed;

  /// Whether this build is still allowed to open (see [UpdateGuard]). Null only where there is nothing to check (a screen in a test).
  final UpdateGuard? updates;

  AppLockState _state = AppLockState.locked;
  AppLockState get state => _state;
  bool get isUnlocked => _state == AppLockState.unlocked;

  LockDelay _delay = LockDelay.standard;
  LockDelay get delay => _delay;

  /// What the lock screen says about the last try, or null.
  BiometricOutcome? _lastOutcome;
  BiometricOutcome? get lastOutcome => _lastOutcome;

  final List<VoidCallback> _listeners = [];
  late final StreamSubscription<void> _screenLock;
  Moment? _lastActivity;
  Moment? _backgroundAt;
  bool _disposed = false;

  Set<IntegrityReason> _warning = const {};

  /// What a debug build found wrong with the phone, shown as a warning (a release build never gets here: it is closed instead). Empty when healthy.
  Set<IntegrityReason> get integrityWarning => _warning;

  bool _compromisedByIntegrity = false;

  /// True when the closed state came from the safety check, so checking again can end it (any other cause stays).
  bool get canRecheckIntegrity =>
      _state == AppLockState.compromised && _compromisedByIntegrity;

  /// Counts unlock attempts, so a late answer of an earlier prompt is never applied to a newer attempt.
  int _attempt = 0;

  /// Re-authentication prompts in flight: the app leaving the screen for the system prompt is not a reason to lock under them.
  int _reauthenticating = 0;

  /// How long a prompt may stay open before it counts as failed (the screen it was on can be destroyed under it).
  static const promptTimeout = Duration(minutes: 2);

  Future<BiometricOutcome> _ask(String reason) => authenticator
      .authenticate(reason)
      .timeout(promptTimeout, onTimeout: () => BiometricOutcome.failed);

  /// Runs [hook] each time the app locks, to clear decrypted seeds, codes and anything else the secure area holds in memory. Returns what removes it.
  VoidCallback addLockListener(VoidCallback hook) {
    _listeners.add(hook);
    return () => _listeners.remove(hook);
  }

  /// Reads the saved delay. A saved value that is not recognised gives the default (30 seconds).
  Future<void> load() async {
    try {
      _delay = LockDelay.fromName(await _store.read());
    } on Object {
      _delay = LockDelay.standard;
    }
    _notify();
  }

  /// Saves the delay. Asks for a fresh biometric first: it is a security setting. Returns false when that was refused.
  Future<bool> setDelay(LockDelay value) async {
    if (!await reauthenticate(LockTexts.of().text('reasonDelay'))) return false;
    _delay = value;
    _notify();
    try {
      await _store.write(value.name);
    } on Object {
      // Not saved: it holds until the app closes, then the default applies.
    }
    return true;
  }

  /// Opens the secure area if a strong biometric succeeds. Every other result leaves it as it was (locked, or one of the screens that say what is wrong).
  Future<void> unlock() async {
    if (_state != AppLockState.locked && _state != AppLockState.noBiometric) {
      return;
    }
    if (!_updateAllows()) return;
    _set(AppLockState.unlocking);
    final attempt = ++_attempt;
    if (!await _integrityAllows()) return;
    final enrolling = _enrolling;
    if (enrolling != null) await enrolling;
    if (_disposed || attempt != _attempt) return;
    final status = await authenticator.status();
    if (_disposed || attempt != _attempt) return;
    if (status == BiometricStatus.changed) {
      // Before the prompt: a finger that was added since would pass it.
      markBiometricsChanged();
      return;
    }
    if (status == BiometricStatus.noneEnrolled ||
        status == BiometricStatus.noHardware) {
      _lastOutcome = null;
      _set(AppLockState.noBiometric);
      return;
    }
    // Unclear is asked all the same: right after a biometric the platform may be able to tell.
    if (status != BiometricStatus.available &&
        status != BiometricStatus.unclear) {
      _lastOutcome = BiometricOutcome.unavailable;
      _set(AppLockState.locked);
      return;
    }
    var outcome = await _ask(LockTexts.of().text('reasonUnlock'));
    if (_disposed) return;
    if (attempt != _attempt) {
      // Locked while the prompt was open. A success that still arrives opens nothing, also not what the platform keeps open after one.
      if (outcome == BiometricOutcome.success && !isUnlocked) _clearMemory();
      return;
    }
    // The state may have moved while the prompt was open (the screen locked, biometrics changed): that wins over a late success.
    if (_state != AppLockState.unlocking) return;
    if (outcome == BiometricOutcome.success ||
        outcome == BiometricOutcome.failed) {
      // The first unlock after an update may show only now that the biometrics changed: say that, and open nothing.
      final after = await authenticator.status();
      if (_disposed) return;
      if (attempt != _attempt) {
        if (outcome == BiometricOutcome.success && !isUnlocked) _clearMemory();
        return;
      }
      if (after == BiometricStatus.changed) return markBiometricsChanged();
      if (outcome == BiometricOutcome.success &&
          after != BiometricStatus.available) {
        outcome = after == BiometricStatus.unclear
            ? BiometricOutcome.unclear
            : BiometricOutcome.unavailable;
        _clearMemory();
      }
    }
    if (outcome == BiometricOutcome.unclear) {
      _unclearLasts = await unclearLasts();
      if (_disposed || attempt != _attempt) return;
    } else if (outcome == BiometricOutcome.success) {
      unawaited(_forgetUnclear());
    }
    _lastOutcome = outcome;
    switch (outcome) {
      case BiometricOutcome.success:
        _lastActivity = _now();
        _set(AppLockState.unlocked);
      case BiometricOutcome.noneEnrolled:
        _set(AppLockState.noBiometric);
      case BiometricOutcome.cancelled:
      case BiometricOutcome.failed:
      case BiometricOutcome.lockout:
      case BiometricOutcome.unavailable:
      case BiometricOutcome.unclear:
        _set(AppLockState.locked);
    }
  }

  bool _unclearLasts = false;

  /// Whether the phone has given no clear answer about the app's keys since before its last restart. The first time it is noted; an unlock ends it.
  ///
  /// A restart is seen by the time since the phone started. A clock that was set forward meanwhile looks the same, which does no harm: it only offers a choice to the user.
  Future<bool> unclearLasts() async {
    try {
      final now = _now();
      final up = now.steady;
      if (up == null) return false;
      final noted = [
        for (final part in (await _store.readUnclear() ?? '').split('|'))
          int.tryParse(part)
      ];
      final wall = now.wall.millisecondsSinceEpoch;
      if (noted case [final int wallThen, final int upThen]) {
        return up.inMilliseconds < upThen ||
            (wall - up.inMilliseconds) - (wallThen - upThen) > 60 * 1000;
      }
      await _store.writeUnclear('$wall|${up.inMilliseconds}');
    } on Object {
      // Not known: the user is told to try again.
    }
    return false;
  }

  Future<void> _forgetUnclear() async {
    try {
      if (await _store.readUnclear() != null) await _store.writeUnclear(null);
    } on Object {
      // The next unlock does it.
    }
  }

  /// The keys still give no clear answer after a restart, so the lock screen offers to go on without them.
  bool get canGoOnWithoutKeys =>
      _state == AppLockState.locked &&
      _lastOutcome == BiometricOutcome.unclear &&
      _unclearLasts;

  bool _withoutKeys = false;

  /// [AppLockState.biometricsChanged] is open because the user chose it ([goOnWithoutKeys]), not because the biometrics are known to have changed.
  bool get withoutKeys =>
      _withoutKeys && _state == AppLockState.biometricsChanged;

  bool _givesUpKeys = false;

  /// The user chose to go on, confirmed it with a biometric, and the keys gave no answer once more: whatever they protect is given up.
  bool get givesUpKeys => _givesUpKeys && withoutKeys;

  /// The user wants to go on although the keys do not open. Only shows the ways on; nothing is given up before one of them is confirmed.
  void goOnWithoutKeys() {
    if (!canGoOnWithoutKeys) return;
    markBiometricsChanged();
    _withoutKeys = true;
    _notify();
  }

  /// Back from [goOnWithoutKeys] to the lock screen.
  Future<void> tryKeysAgain() async {
    if (!withoutKeys) return;
    _withoutKeys = _givesUpKeys = _released = false;
    _lastOutcome = null;
    _set(AppLockState.locked);
    await unlock();
  }

  /// Locks the secure area and clears what it holds in memory. A phone whose biometrics changed or that is compromised stays on its own screen.
  void lock() {
    if (_disposed) return;
    _backgroundAt = null;
    _lastOutcome = null;
    _attempt++;
    // A prompt must not stay above the lock screen: the finger that answers it would act on what is under it.
    authenticator.cancel();
    final wasOpen = _state != AppLockState.locked;
    if (_state == AppLockState.biometricsChanged ||
        _state == AppLockState.compromised ||
        _state == AppLockState.updateRequired) {
      _clearMemory();
      return;
    }
    _clearMemory();
    if (wasOpen || _state == AppLockState.unlocking) _set(AppLockState.locked);
  }

  /// The keys that protect the data stopped working because the phone's biometrics changed. Nothing opens until the data is restored and the device enrolled again.
  ///
  /// [unlock], [reauthenticate] and coming back to the app notice it (see [BiometricStatus.changed]), and so does whoever finds a key dead.
  void markBiometricsChanged() {
    _attempt++;
    _withoutKeys = _givesUpKeys = false;
    _clearMemory();
    _set(AppLockState.biometricsChanged);
  }

  /// The integrity check found the phone cannot be trusted. Nothing opens.
  void markCompromised() {
    _compromisedByIntegrity = false;
    _clearMemory();
    _set(AppLockState.compromised);
  }

  bool _verifying = false;
  Future<void>? _verification;

  /// True while the check after coming back runs: the app covers the secure area, so nothing is readable before the answer.
  bool get verifying => _verifying;

  /// How long the platform may take to say whether the biometrics changed. Longer, and the app locks: the unlock asks again.
  static const statusTimeout = Duration(seconds: 5);

  Future<void> _verifyAfterResume() async {
    if (_state != AppLockState.unlocked) return;
    _verifying = true;
    _notify();
    try {
      await _integrityAllows(force: true);
      if (_disposed || _state != AppLockState.unlocked) return;
      // The phone's settings are left and come back from like any other app: a finger added there must not find the app still open.
      final status = await authenticator.status().timeout(statusTimeout);
      if (_disposed || _state != AppLockState.unlocked) return;
      switch (status) {
        case BiometricStatus.changed:
          markBiometricsChanged();
        case BiometricStatus.noneEnrolled ||
              BiometricStatus.noHardware ||
              BiometricStatus.unclear:
          lock();
        case BiometricStatus.available || BiometricStatus.unavailable:
          break;
      }
    } on TimeoutException {
      if (_state == AppLockState.unlocked) lock();
    } on Object {
      // The guard does not throw; if it ever did, the cover is lifted by the finally and the next check decides.
    } finally {
      _verifying = false;
      _notify();
    }
  }

  UpdateReason? _updateReason;

  /// Why the update screen shows, or null.
  UpdateReason? get updateReason => _updateReason;

  void _onMinimumBuild() => _updateAllows();

  /// False when this build must be updated: the app then goes to the update screen, memory cleared, and stays there (also from the unlocked state: an answer from Biatec OIDC can arrive at any time).
  bool _updateAllows() {
    final reason = updates?.blocked;
    if (reason == null) return true;
    if (_state == AppLockState.updateRequired ||
        _state == AppLockState.biometricsChanged ||
        _state == AppLockState.compromised) {
      return false;
    }
    _updateReason = reason;
    _attempt++;
    _clearMemory();
    _set(AppLockState.updateRequired);
    return false;
  }

  /// Runs the safety check (a cached answer unless [force]). False when the secure area must stay closed: the app then goes to the compromised screen. In a build that only warns the answer is true and the problem is kept in [integrityWarning].
  Future<bool> _integrityAllows({bool force = false}) async {
    final guard = integrity;
    if (guard == null) return true;
    final result = await guard.current(force: force);
    if (_disposed) return true;
    if (!result.compromised) {
      if (_warning.isNotEmpty) {
        _warning = const {};
        _notify();
      }
      return true;
    }
    if (!failClosed) {
      _warning = result.reasons;
      _notify();
      return true;
    }
    // A closed state with its own cause (the biometrics changed, or another reason) is kept as it is; only a state that is open or waiting becomes closed here.
    if (_state == AppLockState.biometricsChanged ||
        _state == AppLockState.compromised ||
        _state == AppLockState.updateRequired) {
      return false;
    }
    _clearMemory();
    _compromisedByIntegrity = true;
    _set(AppLockState.compromised);
    return false;
  }

  /// A fresh biometric for the ways on after the phone's biometrics changed: restoring a backup, or going on without one ([reason] names it). Only in that state (the app is locked then, so [reauthenticate] refuses), and only a success counts.
  ///
  /// Throws [KeysNotOpening] when the keys do not say whose biometric it was, unless the user chose to give them up ([withoutKeys]). Should they answer then after all, it goes on as after any change.
  Future<bool> verifyForRestore([String? reason]) async {
    if (_state != AppLockState.biometricsChanged) return false;
    if (!_updateAllows()) return false;
    if (!await _integrityAllows(force: true)) return false;
    if (_state != AppLockState.biometricsChanged) return false;
    // The system prompt pauses the app: that is not a trip to the background.
    _reauthenticating++;
    _givesUpKeys = false;
    var outcome = BiometricOutcome.failed;
    try {
      outcome = await _ask(reason ?? LockTexts.of().text('reasonRestore'));
      if (_withoutKeys &&
          outcome == BiometricOutcome.success &&
          await authenticator.status() == BiometricStatus.unclear) {
        outcome = BiometricOutcome.unclear;
      }
    } finally {
      _reauthenticating--;
    }
    if (_state != AppLockState.biometricsChanged) return false;
    if (outcome == BiometricOutcome.unclear) {
      if (!_withoutKeys) throw KeysNotOpening();
      return _givesUpKeys = true;
    }
    return outcome == BiometricOutcome.success;
  }

  /// Gives up, before the app opens to the biometrics enrolled now, what only the old ones may reach: the device keys and the history (`DeviceRelease`). When it throws, nothing opens.
  Future<void> Function()? beforeAccepting;

  /// [beforeAccepting] ran for the change the app is closed for.
  bool _released = false;

  /// To be called BEFORE anything that belonged to the old biometrics is given up: on an install that was updated the vault's key may be the only one that shows the change, and once it is gone the phone says "available". Runs [beforeAccepting] if the enrolled set changed. Throws when that cannot be told or done: then nothing may be given up.
  Future<void> prepareToAccept() async {
    if (_state != AppLockState.biometricsChanged || _released) return;
    switch (await authenticator.status()) {
      case BiometricStatus.available when !givesUpKeys:
        return;
      case BiometricStatus.unclear when !givesUpKeys:
        throw KeysNotOpening();
      case BiometricStatus.changed ||
            BiometricStatus.available ||
            BiometricStatus.unclear:
        await beforeAccepting?.call();
        _released = true;
      case _:
        throw StateError('Whether the biometrics changed is not known.'); // l10n-ignore: never shown
    }
  }

  Future<void>? _enrolling;

  /// This phone was just enrolled, which took a sign-in: the biometrics enrolled now are this user's. If they changed since the app last opened (the phone was signed out meanwhile), [forget] first erases what belonged to whoever was enrolled before. An [unlock] that is asked for meanwhile waits for it.
  Future<void> acceptForNewEnrollment(Future<void> Function() forget) {
    return _enrolling = () async {
      try {
        if (await authenticator.status() != BiometricStatus.changed) return;
        await forget();
        await authenticator.acceptChange();
      } on Object {
        // Still "changed": the unlock says so, and the user goes on from there.
      }
    }();
  }

  /// The accounts were restored into a new vault, or given up: the app goes back to its lock screen and asks for the fingerprint as at any start.
  ///
  /// When the phone says that the enrolled set itself changed (and not only that the vault's key stopped working), this is the one place where the new set becomes the known one, and only after [beforeAccepting]. Restoring a backup proves nothing about who is there: anybody can bring a file of their own.
  Future<void> acceptBiometrics() async {
    if (_state != AppLockState.biometricsChanged) return;
    await prepareToAccept();
    if (_released) {
      if (_disposed || _state != AppLockState.biometricsChanged) return;
      await authenticator.acceptChange();
      _released = false;
    }
    if (_disposed || _state != AppLockState.biometricsChanged) return;
    _withoutKeys = _givesUpKeys = false;
    _lastOutcome = null;
    _set(AppLockState.locked);
    unawaited(unlock());
  }

  /// Checks the phone again from the compromised screen. If it passes now (a debugger was detached), the app asks for the fingerprint as at any start.
  Future<void> recheckIntegrity() async {
    if (!canRecheckIntegrity) return;
    final guard = integrity;
    if (guard == null) return;
    final result = await guard.current(force: true);
    if (_disposed || result.compromised || !canRecheckIntegrity) return;
    _compromisedByIntegrity = false;
    _set(AppLockState.locked);
    await unlock();
  }

  /// A fresh biometric for one action (an approval, deleting an account, a backup, a security setting). True only on success. A refusal does not lock the app, but nothing is done; while the app is locked it is always false.
  Future<bool> reauthenticate(String reason) async {
    if (_state != AppLockState.unlocked) return false;
    if (!_updateAllows()) return false;
    // The check is run again before every approval, not only at start.
    if (!await _integrityAllows(force: true)) return false;
    if (_state != AppLockState.unlocked) return false;
    final attempt = _attempt;
    _reauthenticating++;
    final BiometricOutcome outcome;
    try {
      final status = await authenticator.status();
      if (attempt != _attempt) return false;
      if (status == BiometricStatus.changed) {
        markBiometricsChanged();
        return false;
      }
      if (status == BiometricStatus.unclear) {
        lock();
        return false;
      }
      outcome = await _ask(reason);
    } finally {
      _reauthenticating--;
    }
    if (outcome != BiometricOutcome.success) return false;
    // Locked while the prompt was open, perhaps unlocked again since: the success does not count.
    if (attempt != _attempt || _state != AppLockState.unlocked) {
      if (!isUnlocked) _clearMemory();
      return false;
    }
    _lastActivity = _now();
    return true;
  }

  /// Whether the vault may ask for the biometric now: the app is open, or on its way on after the biometrics changed (a restore seals the accounts again).
  bool get mayReadSecrets =>
      isUnlocked || _state == AppLockState.biometricsChanged;

  /// Runs [ask], which opens a prompt of its own. Whoever calls may have waited for the network first: the lock is looked at in the same step as the prompt is asked for, after a check that runs since the app came back. Throws [KeyPromptCancelled] when the app is not open.
  Future<T> whileOpen<T>(Future<T> Function() ask) async {
    while (_verifying) {
      await _verification;
    }
    if (!_disposed && _state == AppLockState.unlocked && _updateAllows()) {
      return ask();
    }
    throw const KeyPromptCancelled();
  }

  // ---- when it locks ----

  /// The app went to the background.
  void appPaused() {
    _backgroundAt ??= _now();
    if (_state == AppLockState.unlocking) {
      // The prompt is the system's own; leaving mid-prompt is a cancel.
      return;
    }
    if (_reauthenticating > 0) return;
    if (_delay == LockDelay.immediately) lock();
  }

  /// The app came back: it locks if it was away longer than the delay.
  void appResumed() {
    _updateAllows();
    // Coming back is when a tool attached in the meantime shows. The secure area stays covered until the answer is in.
    _verification = _verifyAfterResume();
    final at = _backgroundAt;
    _backgroundAt = null;
    if (at == null ||
        _state == AppLockState.unlocking ||
        _reauthenticating > 0) {
      return;
    }
    if (at.hasPassed(_delay.duration, _now())) lock();
  }

  /// Called for every touch. Resets the idle time.
  void userActivity() {
    if (_state == AppLockState.unlocked) _lastActivity = _now();
  }

  /// Locks when nothing was touched for [idleTimeout]. The [AppLockGate] calls it every [idleCheckEvery] while it is on screen (the controller owns no timer, so none outlives the screen).
  void checkIdle() {
    // The expiry date can pass while the app sits open.
    if (_state == AppLockState.unlocked) _updateAllows();
    final at = _lastActivity;
    if (_state != AppLockState.unlocked || at == null) return;
    if (at.hasPassed(idleTimeout, _now())) lock();
  }

  /// Runs the memory-clearing hooks without locking: the codes, the recovery code and anything else the secure area holds in memory go (erase-everything uses it).
  void clearSecretsFromMemory() => _clearMemory();

  void _clearMemory() {
    for (final hook in List.of(_listeners)) {
      try {
        hook();
      } on Object {
        // One hook failing must not stop the others from clearing.
      }
    }
  }

  void _set(AppLockState next) {
    if (_state == next) return;
    _state = next;
    _notify();
  }

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    updates?.monitor.removeListener(_onMinimumBuild);
    _screenLock.cancel();
    super.dispose();
  }
}

/// The approvals and the settings changes ask for their fresh biometric through the lock: while the app is locked the answer is no.
class LockBiometricGate implements BiometricGate {
  const LockBiometricGate(this.lock);

  final LockController lock;

  @override
  Future<bool> confirm(String reason) async {
    try {
      return await lock.reauthenticate(reason);
    } on Object {
      return false;
    }
  }

  @override
  Future<T> whileOpen<T>(Future<T> Function() ask) => lock.whileOpen(ask);
}

/// Makes the [LockController] available to the Settings screen (the lock delay row).
class LockScope extends InheritedNotifier<LockController> {
  const LockScope(
      {super.key, required LockController lock, required super.child})
      : super(notifier: lock);

  /// Null when the app has no lock (a screen shown on its own in a test).
  static LockController? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<LockScope>()?.notifier;
}
