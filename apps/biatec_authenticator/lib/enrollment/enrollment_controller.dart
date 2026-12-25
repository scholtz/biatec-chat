import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart' show MissingPluginException, PlatformException;

import '../integrity/attestation.dart';
import '../config.dart';
import '../keys/device_key_store.dart';
import '../security/device_proof.dart';
import '../keys/key_security_level.dart';
import '../keys/prompt_free_key.dart';
import '../security/settings_client.dart';
import 'auth_client.dart';
import 'enrollment_proof.dart';
import 'enrollment_strings.dart';
import 'onboarding_texts.dart';
import 'pairing_code.dart';
import 'recovery_code_format.dart';
import 'enrollment_state.dart';
import 'observable_enrollment_store.dart';
import 'oidc_enrollment_client.dart';

/// How one [EnrollmentController.enroll] ended.
enum EnrollResult {
  /// The device is enrolled (active, or waiting for its activation).
  enrolled,

  /// Nothing was enrolled; [EnrollmentState.error] says why.
  failed,

  /// Biatec OIDC says the login is too old (`401 insufficient_user_authentication`, `max_age`): nothing was enrolled and a new sign-in is needed.
  staleLogin,

  /// Not started: this device is already enrolling or enrolled.
  ignored,
}

/// Why a waiting device cannot learn from Biatec OIDC whether it is active.
enum WaitingProblem {
  /// Biatec OIDC did not accept the proof of the device key: usually a wrong clock.
  proofRefused,

  /// Biatec OIDC does not know this device (any more).
  notRecognised,

  /// The device key could not sign.
  keyUnavailable,
}

/// Drives the enrollment state machine. Time is injected so the 24 h delay is
/// testable.
class EnrollmentController extends ChangeNotifier {
  EnrollmentController({
    required this.keys,
    required this.store,
    required this.client,
    DateTime Function()? clock,
    this.attestation = const PlatformAttestationProvider(),
    this.attestationTimeout = const Duration(seconds: 30),
    this.twoKeys = true,
    this.auth,
    this.loginRequest,
    this.devices,
  }) : _clock = clock ?? DateTime.now;

  /// The one way the app builds its controller from [config] (the app gate and the enrollment screen both use it): the in-app login and the waiting device's calls exist
  /// only against a Biatec OIDC that has them (`AppConfig.inAppLogin`), and the calls carry the proof of possession of the device key ([proof], by default the keystore's).
  factory EnrollmentController.forConfig(
    AppConfig config, {
    required DeviceKeyStore keys,
    required ObservableEnrollmentStore store,
    DeviceProofSigner? proof,
    AuthClient? authClient,
    bool? twoKeys,
  }) {
    final signer =
        proof ?? KeystoreDeviceProofSigner(keys: keys, enrollment: store);
    return EnrollmentController(
      keys: keys,
      store: store,
      client: OidcEnrollmentClient(baseUrl: config.oidcBaseUrl, proof: signer),
      twoKeys: twoKeys ?? config.twoKeys,
      auth: config.signIn ? (authClient ?? authClientFor(config)) : null,
      loginRequest: config.signIn ? AuthRequest.forConfig(config) : null,
      devices: SettingsClient(baseUrl: config.oidcBaseUrl, proof: signer),
    );
  }

  /// The system browser login (null: no in-app login, `AppConfig.inAppLogin` is off and the token comes from outside) and what it asks for.
  final AuthClient? auth;
  final AuthRequest? loginRequest;

  /// The device list and cancel calls, for the waiting device to learn that it was activated and to cancel itself. Null: no polling.
  final SettingsClient? devices;

  /// The state error of a cancelled sign-in, a failed one, and of the recovery code at enrollment (English; the screen shows the phone's language).
  static String get loginCancelledError => EnrollStrings.en.loginCancelled;
  static const loginFailedPrefix = 'Sign-in failed:';

  /// The state error on a platform without a key store (see [enroll]).
  static String get noKeyStoreError => EnrollStrings.en.noKeyStore;

  /// The state error of a computer with no TPM.
  static String get noTpmError => EnrollStrings.en.noTpm;
  static String get recoveryWrongError => EnrollStrings.en.recoveryWrong;
  static String get recoveryLockedError => EnrollStrings.en.recoveryLocked;
  static String get staleLoginError => EnrollStrings.en.staleLoginAgain;
  static String get recoveryFormatError => EnrollStrings.en.recoveryFormat;

  final DeviceKeyStore keys;

  /// Two-key enrollment (`AppConfig.twoKeys`): both keys, the server's nonce and the enrollment proofs. Off (against a Biatec OIDC without them) one key is enrolled, the one that needs no prompt, and a challenge is asked for only when the platform attestation needs one.
  final bool twoKeys;

  /// The observable store: it keeps an enrollment whose write failed, which this controller relies on.
  final ObservableEnrollmentStore store;

  /// How long enrolling waits for the disk to confirm the new record before it says the save is still pending.
  static const storeSettleTime = Duration(seconds: 2);
  final OidcEnrollmentClient client;

  /// Asks the platform for the proof that this is the real app (Play Integrity, App Attest) at enrollment and when Biatec OIDC asks for a fresh one.
  final AttestationProvider attestation;

  /// How long getting the challenge and the platform's token may take together. The attestation is optional: past this the enrollment goes ahead without one, so a stalled Play service never holds the enrollment (and the login token and the challenge expire).
  final Duration attestationTimeout;
  final DateTime Function() _clock;

  EnrollmentState _state = EnrollmentState.notEnrolled;
  EnrollmentState get state => _state;

  KeySecurityLevel? _keyLevel;
  String? _keyLevelKid;
  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    // A desktop sign-in that waits for the browser is ended with its screen: the listener is closed and no code is redeemed for a controller that is gone.
    if (_waitingForBrowser) auth?.cancel();
    super.dispose();
  }

  /// A refresh that was still running when the controller was replaced or closed ends quietly.
  @override
  void notifyListeners() {
    if (_disposed) return;
    super.notifyListeners();
  }

  /// Where the enrolled device key lives, once known (null before enrollment,
  /// or when the keystore cannot be read).
  KeySecurityLevel? get keyLevel => _keyLevel;

  DateTime get now => _clock();

  /// A controller that was disposed (its screen left while the browser was open) changes nothing any more.
  void _set(EnrollmentState s) {
    if (_disposed) return;
    _state = s;
    notifyListeners();
  }

  bool _readFailed = false;

  /// The last [refresh] could not read the store (and so reports not enrolled). The app then offers a retry rather than the enrollment flow, which would replace a valid enrollment.
  bool get readFailed => _readFailed;

  /// Bumped by [signOut]. Work that started before (a refresh, a recovery code fetch) checks it after each wait and drops what it got, so a sign-out is never undone by a slow read.
  int _session = 0;

  /// This device signed itself out (its stored enrollment was cleared on purpose): it is not enrolled from now on, without reading anything, so a storage failure cannot keep a signed-out device in the app. The record held in memory is dropped and never written back; a new enrollment found in the store by a later [refresh] is picked up as usual.
  void signOut() {
    _session++;
    // A refresh still running ends without effect; the next one starts afresh.
    _refreshing = null;
    _recoveryCode = null;
    _recoveryCodeError = null;
    _problem = null;
    _cancelError = null;
    _cancelRequested = false;
    // A fetch for the old enrollment that is still running must not stop the next enrollment's.
    _fetchingCode = false;
    _keyLevel = null;
    _keyLevelKid = null;
    _set(EnrollmentState.notEnrolled);
  }

  /// Restores the persisted state. Call at startup and on a timer or resume
  /// so the inactive state turns active once the delay has passed.
  ///
  /// An enrollment whose write failed is kept and saved again by the store (see `ObservableEnrollmentStore`), which also keeps a sign-out from being undone by a late write; the controller only reports what the store says.
  ///
  /// Every call reads again (a retry must not wait on a read that hangs); a caller that repeats itself, like the enrollment screen's ticker, checks [refreshing] first.
  Future<void> refresh() {
    final next = _refresh();
    _refreshing = next;
    return next.whenComplete(() {
      if (identical(_refreshing, next)) _refreshing = null;
    });
  }

  Future<void>? _refreshing;

  /// A refresh is running.
  bool get refreshing => _refreshing != null;

  Future<void> _refresh() async {
    final p = _state.phase;
    if (p == EnrollmentPhase.generatingKey || p == EnrollmentPhase.enrolling) {
      return;
    }
    final session = _session;
    EnrollmentRecord? record;
    try {
      record = await store.read();
      _readFailed = false;
    } on Object {
      record = null; // an unreadable record counts as not enrolled
      _readFailed = true;
    }
    if (session != _session) return;
    // An enrollment started while the store was read is not undone by what the read found.
    final now = _state.phase;
    if (now == EnrollmentPhase.generatingKey ||
        now == EnrollmentPhase.enrolling) {
      return;
    }
    if (record == null) {
      // A read that failed says nothing: an enrolled device stays as it is (a locked or busy keystore), and only a store that answers "nothing" means not enrolled.
      if (_readFailed && _state.record != null) return;
      // (A device that was just cancelled keeps the notice that says so.)
      if (p != EnrollmentPhase.failed && p != EnrollmentPhase.notEnrolled) {
        _set(EnrollmentState.notEnrolled);
      }
      return;
    }
    if (twoKeys && !record.hasTwoKeys) {
      // From before the two keys: its one key is not bound to the biometrics. Treated as having no keys; the device enrolls again (no silent migration). A failed attempt keeps its own error.
      if (p != EnrollmentPhase.failed) {
        _set(EnrollmentState(EnrollmentPhase.notEnrolled,
            error: legacyKeyNotice));
      }
      return;
    }
    _set(EnrollmentState.fromRecord(record, _clock()));
    await _ensureRecoveryCode();
    await _loadKeyLevel(record.kid);
    await _refreshAttestationIfDue(record);
  }

  /// Said on the enrollment screen for an install from before the two keys.
  static String get legacyKeyNotice => _en.text('msgLegacyKey');

  /// The messages of this controller are made in English: the screen recognises them by that text and shows them in its language
  /// (`OnboardingTexts.message`).
  static const _en = OnboardingTexts.en;

  bool _attesting = false;

  /// After a failed attempt the next one waits this long, so a rejected or unavailable attestation does not repeat on every resume (Play Integrity is rate-limited).
  static const attestationRetryAfter = Duration(hours: 1);
  DateTime? _attestationRetryAt;

  /// When Biatec OIDC asked for a fresh attestation by a date that has passed, sends one. Best effort and quiet: a platform that cannot attest, or a server that is out of reach, leaves things as they are, and the next try waits [attestationRetryAfter].
  Future<void> _refreshAttestationIfDue(EnrollmentRecord record) async {
    final due = record.attestationRefreshAfter;
    final now = _clock();
    if (due == null || now.isBefore(due) || _attesting) return;
    final retry = _attestationRetryAt;
    if (retry != null && now.isBefore(retry)) return;
    _attesting = true;
    final session = _session;
    var done = false;
    try {
      if (!await attestation.supported()) return;
      final challenge =
          await client.requestChallenge(deviceToken: record.deviceToken);
      if (challenge == null) return;
      final proof =
          await attestation.token(challenge).timeout(attestationTimeout);
      if (proof == null) return;
      final next = await client.refreshAttestation(
          deviceToken: record.deviceToken,
          challenge: challenge,
          platformAttestation: proof);
      if (next == null || _disposed || session != _session) return;
      // The record may have changed while this waited (the recovery code was confirmed, say): the new date goes on the current one.
      final current = await store.read();
      if (current == null || current.kid != record.kid) return;
      await store.write(current.withAttestationRefreshAfter(next));
      done = true;
    } on Object {
      // Quiet by design.
    } finally {
      if (!done) _attestationRetryAt = _clock().add(attestationRetryAfter);
      _attesting = false;
    }
  }

  /// Reads where the key of [kid] lives, for display (after the rest of the
  /// refresh, so a slow keystore delays nothing else).
  Future<void> _loadKeyLevel(String kid) async {
    // Asked once per key, also when the keystore had nothing to say.
    if (_keyLevelKid == kid) {
      return;
    }
    final session = _session;
    try {
      final record = await store.read();
      final key = twoKeys || record == null
          ? await keys.loadApproval()
          : await PromptFreeKey.of(record).load(keys);
      final level = key?.securityLevel;
      if (_disposed || session != _session) return;
      _keyLevel = level;
      _keyLevelKid = kid;
      notifyListeners();
    } on Object {
      // The level is for display; an unreadable keystore does not stop the app.
    }
  }

  /// What a new device calls itself, for the other devices to show ("Activate Android phone?"). Nothing personal: the platform only.
  ///
  /// Always English, whatever the language of this device: Biatec OIDC stores the name and the user's other devices show it, each in its own language
  /// (`EnrollStrings.deviceName` knows these names).
  static String get defaultDeviceName => switch (defaultTargetPlatform) {
        TargetPlatform.android => 'Android phone',
        TargetPlatform.iOS => 'iPhone',
        TargetPlatform.windows => 'Windows computer',
        _ => 'Biatec Authenticator',
      };

  /// What the user is told when the native key store refuses to make the keys. The codes come from KeystorePlugin.kt, KeystorePlugin.swift and key_channels.cpp.
  String _keyCreationError(PlatformException e) => switch (e.code) {
        'no_tpm' => noTpmError,
        // A Windows computer without Windows Hello asks for a new PIN of the app, and the user closed that dialog.
        'cancelled' => _en.text('msgNoPin'),
        'prompt_active' => _en.text('msgPromptActive'),
        'no_biometrics' => _en.text('msgNoBiometrics'),
        'insecure_key' || 'no_secure_enclave' => const _CannotProtectApprovals().message,
        'key_generation_failed' || 'key_failed' || 'keystore_error' => _en.text('msgKeysFailed'),
        // The code only: the words of the platform are English and for the log.
        _ => _en.text('msgKeysError', {'why': e.code}),
      };

  /// Key generation on a platform with no native key store: the channel has no implementation. Only that call is read this way; a missing plugin anywhere else is an ordinary failure.
  static Future<T> _made<T>(Future<T> Function() generate) async {
    try {
      return await generate();
    } on MissingPluginException {
      throw const _NoKeyStore();
    }
  }

  bool _signingIn = false;

  /// The browser is open for the sign-in (or the enrollment that follows it runs).
  bool get signingIn => _signingIn;

  bool _waitingForBrowser = false;

  /// The sign-in waits for the browser and can be stopped with [cancelSignIn] (the desktop login; a phone's browser session ends when it is closed).
  bool get canCancelSignIn => _waitingForBrowser && (auth?.canCancel ?? false);

  /// Stops waiting for the browser: the sign-in ends as cancelled and nothing is enrolled.
  void cancelSignIn() {
    if (_waitingForBrowser) auth?.cancel();
  }

  /// Signs the user in with the system browser and enrolls this device with the token that gives. The token lives in a local variable for the enrollment calls and is dropped; it is not written to any store, and no refresh token is asked for. A login Biatec OIDC finds too old starts the sign-in again, once.
  Future<EnrollResult> signInAndEnroll(
      {String? recoveryCode, String? deviceName}) async {
    final signIn = auth;
    final request = loginRequest;
    if (signIn == null || request == null) {
      throw StateError('no in-app login is configured');
    }
    final p = _state.phase;
    if (_signingIn ||
        (p != EnrollmentPhase.notEnrolled && p != EnrollmentPhase.failed)) {
      return EnrollResult.ignored;
    }
    // A recovery code that cannot be one is refused before the browser opens: nothing is spent, and no second login is needed because of a typo.
    final typed = recoveryCode?.trim();
    final code = typed == null || typed.isEmpty ? null : normalizeRecoveryCode(typed);
    if (typed != null && typed.isNotEmpty && code == null) {
      _set(EnrollmentState(EnrollmentPhase.failed, error: recoveryFormatError));
      return EnrollResult.failed;
    }
    recoveryCode = code;
    // The guard against a second sign-in is set first: the probe below waits for native code, and a second press in that time must not start a second sign-in.
    _signingIn = true;
    notifyListeners();
    try {
      // A computer that has no key store is told so before the browser opens: a sign-in that can only end in "cannot be enrolled" is not asked of the user. The probe
      // reads what the key store can do (no prompt, nothing is made); only a missing channel and a missing TPM count, any other failure is left to the enrollment itself.
      try {
        final status = await _made<KeyStoreStatus>(keys.status);
        // The screen may be gone while the probe waited for the TPM.
        if (_disposed) return EnrollResult.ignored;
        switch (status) {
          case KeyStoreStatus.ready:
            break;
          case KeyStoreStatus.noTpm:
            _set(EnrollmentState(EnrollmentPhase.failed, error: noTpmError));
            return EnrollResult.failed;
        }
      } on _NoKeyStore {
        if (_disposed) return EnrollResult.ignored;
        _set(EnrollmentState(EnrollmentPhase.failed, error: noKeyStoreError));
        return EnrollResult.failed;
      } on Object {
        // The probe could not read the keys for another reason; the enrollment shows what is wrong, if anything is.
      }
      for (var attempt = 0;; attempt++) {
        String? token;
        try {
          _waitingForBrowser = true;
          notifyListeners();
          try {
            token = await signIn.signIn(request);
          } finally {
            _waitingForBrowser = false;
          }
          if (!_disposed) notifyListeners();
        } on LoginCancelled {
          if (_disposed) return EnrollResult.ignored;
          _set(EnrollmentState(EnrollmentPhase.failed,
              error: loginCancelledError));
          return EnrollResult.failed;
        } on LoginFailed catch (e) {
          if (_disposed) return EnrollResult.ignored;
          _set(EnrollmentState(EnrollmentPhase.failed,
              error: '$loginFailedPrefix ${e.message}'));
          return EnrollResult.failed;
        }
        // The browser flow outlived the screen: nothing is enrolled for a screen that is gone, and the token is dropped.
        if (_disposed) return EnrollResult.ignored;
        final result = await enroll(
            loginToken: token,
            recoveryCode: recoveryCode,
            deviceName: deviceName ?? defaultDeviceName);
        token = null; // dropped: the enrollment is over
        if (result != EnrollResult.staleLogin) return result;
        if (_disposed) return result;
        if (attempt >= 1) {
          _set(EnrollmentState(EnrollmentPhase.failed, error: staleLoginError));
          return EnrollResult.failed;
        }
        // The state now says "Sign in again" (a notice); the login restarts once.
      }
    } finally {
      _signingIn = false;
      if (!_disposed) notifyListeners();
    }
  }

  /// Generates the key and enrolls it. [loginToken] is from a fresh login. [recoveryCode] activates the device at once.
  Future<EnrollResult> enroll({
    required String loginToken,
    String? recoveryCode,
    String? deviceName,
  }) async {
    final p = _state.phase;
    if (p != EnrollmentPhase.notEnrolled && p != EnrollmentPhase.failed) {
      return EnrollResult.ignored;
    }
    if (loginToken.trim().isEmpty) {
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: _en.text('msgFreshLogin')));
      return EnrollResult.failed;
    }
    final typed = recoveryCode?.trim();
    if (typed != null && typed.isNotEmpty) {
      final code = normalizeRecoveryCode(typed);
      if (code == null) {
        _set(EnrollmentState(EnrollmentPhase.failed, error: recoveryFormatError));
        return EnrollResult.failed;
      }
      recoveryCode = code;
    } else {
      recoveryCode = null;
    }
    _set(const EnrollmentState(EnrollmentPhase.generatingKey));
    DeviceKeys? deviceKeys;
    final DeviceKey enrolled;
    try {
      // An install from before the two keys: its single unprotected key is removed when a NEW enrollment starts, never migrated.
      final legacy = await store.readAlias();
      if (legacy != null) {
        try {
          await keys.deleteLegacyKey(legacy);
        } on Object {
          // Best effort: the key is useless without its enrollment.
        }
        await store.clearAlias();
      }
      if (twoKeys) {
        final made = deviceKeys = await _made<DeviceKeys>(keys.generateKeys);
        if (!made.approval.securityLevel.isEnrollable ||
            !made.approval.gestureRequired) {
          throw const _CannotProtectApprovals();
        }
        if (!made.presence.securityLevel.isEnrollable) {
          throw _NotInHardware(made.presence.securityLevel);
        }
        enrolled = made.approval;
      } else {
        // Single-key mode: ONLY the prompt-free key is made (no approval key, no biometric requirement), exactly as before T-241.
        enrolled = await _made<DeviceKey>(keys.generatePresenceKey);
        if (!enrolled.securityLevel.isEnrollable) {
          throw _NotInHardware(enrolled.securityLevel);
        }
      }
    } on _CannotProtectApprovals catch (e) {
      // Not what this app promises: the keys are removed instead of enrolled.
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed, error: e.message));
      return EnrollResult.failed;
    } on _NotInHardware catch (e) {
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed, error: e.message));
      return EnrollResult.failed;
    } on PlatformException catch (e) {
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed, error: _keyCreationError(e)));
      return EnrollResult.failed;
    } on _NoKeyStore {
      // A platform this app has no key store for (a desktop build): there is no protected place for a device key, so nothing is enrolled.
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed, error: noKeyStoreError));
      return EnrollResult.failed;
    } on Object catch (e) {
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: _en.text('msgKeysError', {'why': e})));
      return EnrollResult.failed;
    }
    _keyLevel = enrolled.securityLevel;
    _keyLevelKid = enrolled.kid;
    _set(const EnrollmentState(EnrollmentPhase.enrolling));
    var attest = false;
    try {
      attest = await attestation.supported();
    } on Object {
      attest = false;
    }
    final EnrollmentRecord record;
    try {
      record = await _enrollOnServer(
        loginToken: loginToken.trim(),
        recoveryCode: recoveryCode,
        deviceName: deviceName,
        enrolled: enrolled,
        deviceKeys: deviceKeys,
        attest: attest,
      );
    } on KeyPromptCancelled {
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: _en.text('msgEnrollCancelled')));
      return EnrollResult.failed;
    } on _NoChallenge {
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: _en.text('msgNoChallenge')));
      return EnrollResult.failed;
    } on _ProofFailed catch (e) {
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: _en.text('msgProofFailed', {'why': e.cause})));
      return EnrollResult.failed;
    } on EnrollmentException catch (e) {
      // Nothing was enrolled, so the unused keys are removed.
      await _discardKeys();
      if (e.isStaleLogin) {
        // `401 insufficient_user_authentication` with `max_age`: not a failure of this device, the login has to be done again.
        _set(EnrollmentState(EnrollmentPhase.notEnrolled,
            notice: EnrollStrings.of().staleLoginNotice));
        return EnrollResult.staleLogin;
      }
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: e.isWrongRecoveryCode
              ? recoveryWrongError
              : e.isRecoveryLocked
                  ? recoveryLockedError
                  : e.message));
      return EnrollResult.failed;
    } on Object catch (e) {
      // Nothing was enrolled, so the unused keys are removed.
      await _discardKeys();
      _set(EnrollmentState(EnrollmentPhase.failed,
          error: _en.text('msgEnrollFailed', {'why': e})));
      return EnrollResult.failed;
    }
    // The server now has the device. Never lose it over a storage hiccup: keep
    // the key, retry the write, and fall back to working from memory (refresh
    // retries the write).
    String? warning;
    var saved = false;
    try {
      await store.write(record);
      // The store works from memory and saves behind it, again and again: give the disk a moment to say whether it took it now.
      await store.flush().timeout(storeSettleTime, onTimeout: () {});
      saved = !store.unsaved;
      if (!saved) warning = _en.text('msgNotSaved');
    } on Object catch (e) {
      warning = _en.text('msgNotSavedWhy', {'why': e});
    }
    _set(EnrollmentState.fromRecord(record, _clock(),
        error: saved ? null : warning));
    await _ensureRecoveryCode();
    return EnrollResult.enrolled;
  }

  /// A challenge older than this is not used (Biatec OIDC lets one live 300 s; the platform's token and the biometric prompt both wait for something outside the app).
  static const challengeMaxAge = Duration(seconds: 240);

  /// Asks for the challenge, the platform's token and (two-key mode) the enrollment proofs, and enrolls. The proofs are built last, so their `iat` is fresh after the platform's wait; if the challenge may have expired meanwhile (older than [challengeMaxAge], or the server says so) a fresh one is fetched and the proofs are made again, once.
  Future<EnrollmentRecord> _enrollOnServer({
    required String loginToken,
    required String? recoveryCode,
    required String? deviceName,
    required DeviceKey enrolled,
    required DeviceKeys? deviceKeys,
    required bool attest,
  }) async {
    for (var attempt = 0;; attempt++) {
      String? challenge;
      // Single-key mode asks for a challenge only when the platform attestation needs one (a Biatec OIDC without the two keys has no use for it otherwise).
      if (twoKeys || attest) {
        try {
          challenge = await client.requestChallenge(loginToken: loginToken);
        } on EnrollmentException catch (e) {
          // A login that is too old, and a server that was not reached, are told to the caller; any other failure is "no challenge".
          if (e.isStaleLogin || e.notReached) rethrow;
          challenge = null;
        } on Object {
          challenge = null;
        }
      }
      if (twoKeys && challenge == null) throw const _NoChallenge();
      var challengeAt = _clock();
      // The platform's proof, bound to the nonce. Any failure here means no proof is sent, never a made-up one.
      AttestationToken? proof;
      try {
        if (attest && challenge != null) {
          proof =
              await attestation.token(challenge).timeout(attestationTimeout);
        }
      } on Object {
        proof = null;
      }
      // A slow platform: the nonce may be too old to use now (nothing was signed yet, so no prompt has been shown).
      if (_clock().difference(challengeAt) > challengeMaxAge && attempt == 0) {
        continue;
      }
      EnrollmentProofs? proofs;
      if (twoKeys) {
        try {
          // The one biometric prompt of an enrollment: the approval key signs the proof.
          proofs = await buildEnrollmentProofs(
            keys: keys,
            deviceKeys: deviceKeys!,
            nonce: challenge!,
            now: _clock(),
            // Shown by the platform, in the device's language.
            promptTitle: OnboardingTexts.of().text(defaultTargetPlatform == TargetPlatform.windows ? 'promptTitleComputer' : 'promptTitlePhone'),
            promptSubtitle: OnboardingTexts.of().text(defaultTargetPlatform == TargetPlatform.windows
                ? 'promptSubtitleComputer'
                : 'promptSubtitlePhone'),
          );
        } on KeyPromptCancelled {
          rethrow;
        } on Object catch (e) {
          throw _ProofFailed(e);
        }
        // The user took long at the prompt. The proof's `iat` is set when it is built, BEFORE the prompt (signing and then stamping is impossible: the
        // iat is part of what is signed), so it is only good for the server's window. Only when more than [challengeMaxAge] passed is it made again with a fresh
        // challenge, and the user is told that the biometric is asked a second time.
        if (_clock().difference(challengeAt) > challengeMaxAge &&
            attempt == 0) {
          _set(EnrollmentState(EnrollmentPhase.enrolling,
              notice: _en.text('msgConfirmingAgain')));
          continue;
        }
      }
      try {
        final record = await client.enroll(
          key: enrolled,
          presenceKey: twoKeys ? deviceKeys!.presence : null,
          proofs: proofs,
          loginToken: loginToken,
          recoveryCode: recoveryCode,
          name: deviceName,
          challenge: proof == null ? null : challenge,
          platformAttestation: proof,
        );
        // The code this device shows while it waits for another device: from its own keys and the nonce it enrolled with, never from what the server says.
        return twoKeys && challenge != null && isPairingNonce(challenge)
            ? record.copyWith(
                pairingCode: pairingCode(deviceKeys!.approval.thumbprint,
                    deviceKeys.presence.thumbprint, challenge))
            : record;
      } on EnrollmentException catch (e) {
        // The server says, by its machine-readable error code, that the challenge or the proof is no good (expired, used): one more try with a fresh
        // challenge. The user is told that the biometric is asked again (never silently).
        if (twoKeys &&
            attempt == 0 &&
            (e.code == 'invalid_challenge' || e.code == 'invalid_proof')) {
          _set(EnrollmentState(EnrollmentPhase.enrolling,
              notice: _en.text('msgConfirmingAgain')));
          continue;
        }
        rethrow;
      }
    }
  }

  bool _polling = false;

  WaitingProblem? _problem;

  /// Why the waiting device gets no answer about its activation, for the screen; null when all is well. Biatec OIDC being out of reach is not one.
  WaitingProblem? get waitingProblem => _state.record?.refused ?? false
      ? WaitingProblem.notRecognised
      : _problem;

  /// A device call was refused, or not sent. Only [DeviceRefusal.cancelled] removes the keys; anything else keeps them and says what is wrong.
  Future<void> _onRefusal(EnrollmentRecord record, int session,
      {DeviceRefusal? refusal,
      bool keyUnavailable = false,
      bool? askedHere}) async {
    if (_disposed || session != _session) return;
    switch (refusal) {
      case DeviceRefusal.cancelled:
        // Who cancelled is only said when it was not (or may not have been) the user on this device.
        final strings = EnrollStrings.of();
        await _removeHere(
            record,
            askedHere ?? _cancelRequested
                ? strings.removedHere
                : strings.deviceCancelled);
      case DeviceRefusal.unknownToken:
        await _setRefused(record, session);
      case DeviceRefusal.invalidProof:
        _problem = WaitingProblem.proofRefused;
        notifyListeners();
      case null:
        if (!keyUnavailable) return;
        _problem = WaitingProblem.keyUnavailable;
        notifyListeners();
    }
  }

  /// Biatec OIDC does not know this device: it is not shown as active, whatever its own clock says, until Biatec OIDC lists it again.
  Future<void> _setRefused(EnrollmentRecord record, int session) async {
    if (record.refused) return;
    final next = record.copyWith(refused: true);
    try {
      await store.write(next);
    } on Object {
      // Kept in memory; the store writes it again.
    }
    if (_disposed || session != _session) return;
    _recoveryCode = null;
    _set(EnrollmentState.fromRecord(next, _clock()));
  }

  /// A device that is waiting can be activated by another device. Asks Biatec OIDC whether this one is active now (call about every 5 seconds while the enrollment screen is open); when it is, the record says so and the app opens. Quiet when Biatec OIDC cannot be reached; a refusal is in [waitingProblem].
  Future<void> pollActivation() async {
    final record = _state.record;
    final api = devices;
    if (api == null ||
        _state.phase != EnrollmentPhase.inactive ||
        record == null ||
        _polling) {
      return;
    }
    _polling = true;
    final session = _session;
    try {
      final list = await api.devices(record.deviceToken);
      if (_disposed || session != _session) return;
      _problem = null;
      final me = list.where((d) => d.kid == record.kid).firstOrNull;
      // Not a cancellation: Biatec OIDC refuses the token of a cancelled device, so a list without the device that asked is a fault.
      if (me == null) {
        await _setRefused(record, session);
        return;
      }
      if (!me.active && !record.refused) return;
      // A server clock a little ahead of the phone's must not leave an activated device "inactive".
      final now = _clock();
      final done = record.copyWith(
          activeAt: me.active && me.activeAt.isAfter(now) ? now : me.activeAt,
          refused: false);
      try {
        await store.write(done);
      } on Object {
        // Kept in memory; refresh writes it again.
      }
      if (_disposed || session != _session) return;
      _set(EnrollmentState.fromRecord(done, _clock()));
      await _ensureRecoveryCode();
    } on DeviceCallException catch (e) {
      await _onRefusal(record, session,
          refusal: e.refusal, keyUnavailable: e.keyUnavailable);
    } on Object {
      // Quiet: the next poll tries again.
    } finally {
      _polling = false;
    }
  }

  /// Removes the stored enrollment [record] and its keys and signs this device out; the start screen shows [notice]. Does nothing when this device signed out of [record] meanwhile: what is stored may be a new enrollment. A failure to remove is not allowed to stop the sign-out.
  Future<void> _removeHere(EnrollmentRecord record, String? notice) async {
    if (_state.record?.deviceToken != record.deviceToken) return;
    try {
      await store.clearAlias();
    } on Object {
      // A stale alias would only be reused for the next key.
    }
    if (_state.record?.deviceToken != record.deviceToken) return;
    try {
      await store.clear();
    } on Object {
      // Cleared in memory; the disk is retried by the store.
    }
    try {
      await deleteDeviceKeys(keys, record);
    } on Object {
      // The keys are useless without the enrollment; a new enrollment removes them again.
    }
    // The app gate signs out by itself when the store is cleared.
    if (_state.record?.kid == record.kid) signOut();
    if (notice != null && _state.phase == EnrollmentPhase.notEnrolled) {
      _set(EnrollmentState(EnrollmentPhase.notEnrolled, notice: notice));
    }
  }

  /// The user takes the enrollment off this device without Biatec OIDC (offered when it does not recognise the device, or cannot be asked to cancel it).
  Future<void> removeFromThisDevice() async {
    final record = _state.record;
    if (record == null) return;
    await _removeHere(record, EnrollStrings.of().removedHere);
  }

  String? _cancelError;

  /// The user asked here to cancel this enrollment, and the answer may have been lost: a cancellation found later may be this one.
  bool _cancelRequested = false;

  /// Why [cancelThisDevice] did not work.
  String? get cancelError => _cancelError;

  /// "Cancel this device": the pending enrollment is cancelled at Biatec OIDC (`POST /devices/{kid}/cancel`), this device's keys and record are removed and the app is back at the start. Returns false (and says why in [cancelError]) when Biatec OIDC did not confirm it; [removeFromThisDevice] is then what is left.
  Future<bool> cancelThisDevice() async {
    final record = _state.record;
    final api = devices;
    if (record == null || api == null) return false;
    _cancelError = null;
    final session = _session;
    final askedBefore = _cancelRequested;
    _cancelRequested = true;
    try {
      await api.cancelDevice(record.deviceToken, record.kid);
    } on DeviceCallException catch (e) {
      if (session != _session) return true;
      // Certainly not cancelled by this request: nothing was sent, or Biatec OIDC refused it. What is found later is then somebody else's doing. An answer
      // of 5xx or none leaves it open.
      final status = e.status ?? 0;
      if (e.keyUnavailable || (status >= 400 && status < 500)) {
        _cancelRequested = askedBefore;
      }
      // Already cancelled elsewhere: the same end, with the notice that says so.
      if (e.refusal != DeviceRefusal.cancelled) _cancelError = e.message;
      await _onRefusal(record, session,
          refusal: e.refusal,
          keyUnavailable: e.keyUnavailable,
          askedHere: askedBefore);
      notifyListeners();
      return e.refusal == DeviceRefusal.cancelled;
    } on Object catch (e) {
      if (session != _session) return true;
      _cancelError = '$e';
      notifyListeners();
      return false;
    }
    // Signed out while the answer was on its way (the poll found the cancellation first): the user may have enrolled again, and that enrollment stays.
    if (session != _session) return true;
    // The server cancelled it: whatever the local clean-up meets, the device ends signed out (the store signs out in memory first, see ObservableEnrollmentStore.clear).
    await _removeHere(record, null);
    return true;
  }

  Future<void> _discardKeys() async {
    _keyLevel = null;
    _keyLevelKid = null;
    try {
      await keys.deleteKeys();
    } on Object {
      // Best effort.
    }
  }

  String? _recoveryCode;
  bool _fetchingCode = false;
  String? _recoveryCodeError;

  /// Why the recovery code could not be fetched, if it could not.
  String? get recoveryCodeError => _recoveryCodeError;

  /// Fetches the recovery code from Biatec OIDC. The server issues it only
  /// after the device is active (rule 7), and it is held in memory only.
  Future<void> _ensureRecoveryCode() async {
    final record = _state.record;
    if (_state.phase != EnrollmentPhase.activeRecoveryPending ||
        record == null ||
        _recoveryCode != null ||
        _fetchingCode) {
      return;
    }
    _fetchingCode = true;
    final session = _session;
    try {
      final code = await client.requestRecoveryCode(record.deviceToken);
      // A code for a device that signed out meanwhile is not kept.
      if (session == _session) {
        _recoveryCode = code;
        _recoveryCodeError = null;
      }
    } on Object catch (e) {
      if (session == _session) {
        _recoveryCodeError = e is EnrollmentException ? e.message : '$e';
        // A device whose waiting time ran out here may have been cancelled meanwhile: this is its first call as an active one.
        if (e is EnrollmentException) {
          await _onRefusal(record, session, refusal: e.refusal);
        }
      }
    } finally {
      if (session == _session) _fetchingCode = false;
    }
    notifyListeners();
  }

  /// Drops the recovery code from memory without acknowledging it (the app locked). It is fetched again when the screen needs it.
  void forgetRecoveryCode() {
    if (_recoveryCode == null) return;
    _recoveryCode = null;
    notifyListeners();
  }

  /// Retry after a failed recovery code fetch.
  Future<void> loadRecoveryCode() => _ensureRecoveryCode();

  /// The one-time recovery code, only while the device is active and the code
  /// has not been acknowledged. Null otherwise (so never while inactive).
  String? get recoveryCodeToShow =>
      _state.phase == EnrollmentPhase.activeRecoveryPending
          ? _recoveryCode
          : null;

  /// The user confirmed they saved the code: the server is told, the code is
  /// dropped from memory and it is never shown again.
  Future<void> acknowledgeRecoveryCode() async {
    final record = _state.record;
    if (_state.phase != EnrollmentPhase.activeRecoveryPending ||
        record == null) {
      return;
    }
    final session = _session;
    try {
      await client.acknowledgeRecoveryCode(record.deviceToken);
    } on Object catch (e) {
      if (session != _session) return;
      _recoveryCodeError = e is EnrollmentException ? e.message : '$e';
      if (e is EnrollmentException) {
        await _onRefusal(record, session, refusal: e.refusal);
      }
      notifyListeners();
      return;
    }
    // Signed out meanwhile: the cleared enrollment is not written back.
    if (session != _session) return;
    _recoveryCode = null;
    _recoveryCodeError = null;
    final done = record.withCodeShown();
    String? warning;
    try {
      await store.write(done);
    } on Object catch (e) {
      warning = _en.text('msgSaveLocalFailed', {'why': e});
    }
    // A write that landed after a sign-out was taken out again by the store.
    if (session != _session) return;
    _set(EnrollmentState.fromRecord(done, _clock(), error: warning));
  }
}

class _NoChallenge implements Exception {
  const _NoChallenge();
}

class _ProofFailed implements Exception {
  const _ProofFailed(this.cause);
  final Object cause;
}

/// The approval key could not be made hardware-backed and bound to the biometrics.
class _CannotProtectApprovals implements Exception {
  const _CannotProtectApprovals();
  String get message => OnboardingTexts.en.text(
      defaultTargetPlatform == TargetPlatform.windows
          ? 'msgCannotProtectComputer'
          : 'msgCannotProtect');
}

/// The keystore holds the key somewhere other than secure hardware.
class _NotInHardware implements Exception {
  _NotInHardware(KeySecurityLevel level)
      : message = level == KeySecurityLevel.unknown
            ? OnboardingTexts.en.text('msgLevelUnknown')
            : OnboardingTexts.en.text('msgNotInHardware', {'level': level.label});

  final String message;
}

class _NoKeyStore implements Exception {
  const _NoKeyStore();
}
