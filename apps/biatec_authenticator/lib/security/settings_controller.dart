import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';

import '../approvals/approval_client.dart';
import '../approvals/approval_services.dart';
import '../approvals/biometric_gate.dart';
import '../approvals/jcs.dart';
import '../config.dart';
import '../enrollment/enrollment_state.dart';
import '../keys/device_key_store.dart';
import '../keys/prompt_free_key.dart';
import '../links/link_services.dart';
import '../enrollment/enrollment_strings.dart';
import '../enrollment/pairing_code.dart';
import 'security_texts.dart';
import 'settings_client.dart';
import '../enrollment/observable_enrollment_store.dart';

/// Parses a decimal EUR string; null when it is not a number.
double? _eur(String? v) => v == null ? null : double.tryParse(v);

/// True when [change] loosens anything in [current]: a higher threshold, a
/// requirement switched off, or a pause lifted. Only the screens that run without the user-held trust settings ([SettingsServices.trustSettings] off) use it; with them on
/// Biatec OIDC's own answer decides (`403 consent_required`), and the app does not repeat its classifier.
bool isLoosening(ConsentSettings current, Map<String, Object?> change) {
  var loosening = false;
  final threshold = change['threshold_eur'];
  if (threshold != null) {
    final next = _eur(threshold as String?);
    final now = _eur(current.thresholdEur);
    if (next == null || now == null || next > now) loosening = true;
  }
  if (change['biometric_required'] == false && current.biometricRequired) {
    loosening = true;
  }
  // The one name Biatec OIDC knew before the trust settings (`block_unverified_clients`) and the name since.
  if ((change['block_unproven_clients'] == false ||
          change['block_unverified_clients'] == false) &&
      current.blockUnprovenClients) {
    loosening = true;
  }
  if (change['ask_on_test_networks'] == false && current.askOnTestNetworks) {
    loosening = true;
  }
  final clients = change['clients'];
  if (clients is Map) {
    for (final entry in clients.entries) {
      final id = entry.key as String;
      final c = (entry.value as Map).cast<String, Object?>();
      final have = current.client(id);
      if (have == null) {
        loosening = true;
        continue;
      }
      if (c['always_ask'] == false && have.alwaysAsk) loosening = true;
      if (c['paused'] == false && have.pausedUntil != null) loosening = true;
      if (c.containsKey('per_client_threshold_eur')) {
        final account = _eur(current.thresholdEur);
        final now = _eur(have.perClientThresholdEur) ?? account;
        final raw = c['per_client_threshold_eur'] as String?;
        final next = raw == null ? account : _eur(raw);
        if (next == null || now == null || next > now) loosening = true;
      }
    }
  }
  return loosening;
}

enum SettingsPhase { loading, ready, unavailable }

/// Everything the settings screens need, built once and replaced with fakes
/// in tests.
class SettingsServices {
  SettingsServices({
    required this.client,
    required this.keys,
    required this.enrollment,
    required this.gate,
    this.enabled = true,
    this.twoKeys = true,
    this.activationByDevice = true,
    this.trustSettings = false,
    this.links,
    DateTime Function()? clock,
    String Function()? nonce,
  })  : clock = clock ?? DateTime.now,
        nonce = nonce ?? _randomNonce;

  /// Shares the key store, enrollment and biometric gate of the approvals.
  factory SettingsServices.fromConfig(
          AppConfig config, ApprovalServices approvals) =>
      SettingsServices(
        client:
            SettingsClient(baseUrl: config.oidcBaseUrl, proof: approvals.proof),
        keys: approvals.keys,
        enrollment: approvals.enrollment,
        gate: approvals.gate,
        enabled: config.settingsApi,
        twoKeys: approvals.twoKeys,
        activationByDevice: config.activationByDevice,
        trustSettings: config.trustSettings,
        links: LinkServices.fromConfig(config, approvals),
        clock: approvals.clock,
      );

  final SettingsClient client;
  final DeviceKeyStore keys;
  final ObservableEnrollmentStore enrollment;
  final BiometricGate gate;

  /// False when the Biatec OIDC in use has no device and settings API yet
  /// (see `AppConfig.settingsApi`); the screens then say so and call nothing.
  final bool enabled;
  final DateTime Function() clock;
  final String Function() nonce;

  /// `AppConfig.twoKeys`.
  final bool twoKeys;

  /// `AppConfig.activationByDevice` (the in-app login AND two keys): the Devices screen offers "Activate" only then.
  final bool activationByDevice;

  /// `AppConfig.trustSettings`: the user-held trust settings (threshold choices, linked services, trusted applications, the server decides loosening). Off: the screens of before T-245.
  final bool trustSettings;

  /// Linking a service by QR code (protocol 1.2, `AppConfig.relyingPartiesEnabled`): "Link a service" in Linked services and the deep link. Null when Biatec OIDC has no relying-party protocol: there is no
  /// such entry and no link code is acted on.
  final LinkServices? links;

  SettingsController controller() => SettingsController(
        client: client,
        keys: keys,
        enrollment: enrollment,
        gate: gate,
        clock: clock,
        nonce: nonce,
        twoKeys: twoKeys,
        trustSettings: trustSettings,
      );
}

String _randomNonce() {
  final random = Random.secure();
  return [for (var i = 0; i < 16; i++) random.nextInt(256)]
      .map((b) => b.toRadixString(16).padLeft(2, '0'))
      .join();
}

/// Loads the devices and consent settings and applies changes to them.
///
/// Tightening goes straight to Biatec OIDC. Loosening is signed on this
/// device first (biometric check, then the device key signs a
/// `biatec_settings_change`), because an identity-provider-only attacker must
/// not be able to switch the phone off.
class SettingsController extends ChangeNotifier {
  SettingsController({
    required this.client,
    required this.keys,
    required this.enrollment,
    required this.gate,
    this.twoKeys = true,
    this.trustSettings = false,
    DateTime Function()? clock,
    String Function()? nonce,
  })  : _clock = clock ?? DateTime.now,
        _nonce = nonce ?? _randomNonce;

  final SettingsClient client;
  final DeviceKeyStore keys;
  final ObservableEnrollmentStore enrollment;
  final BiometricGate gate;

  /// `AppConfig.twoKeys`. Off: the prompt-free key signs and the app's gate asks first (the behaviour before T-241).
  final bool twoKeys;

  /// `AppConfig.trustSettings`. On, a change is sent as it is and Biatec OIDC says whether it loosens (`403 consent_required`): then, and only then, the approval key signs it
  /// (one biometric prompt) and it is sent again. Nothing in the app classifies a change.
  final bool trustSettings;
  final DateTime Function() _clock;
  final String Function() _nonce;

  DateTime? _activeAt;

  /// False while this device is inactive (rule 7: the first 24 hours): it can read everything and change nothing. True until a load says otherwise.
  bool get deviceActive => _activeAt == null || !_activeAt!.isAfter(now);

  /// When this device becomes active, for the reason shown on a read-only screen.
  DateTime? get activeAt => _activeAt;

  SettingsPhase _phase = SettingsPhase.loading;
  SettingsPhase get phase => _phase;

  List<DeviceInfo> _devices = const [];
  List<DeviceInfo> get devices => _devices;

  ConsentSettings? _settings;
  ConsentSettings? get settings => _settings;

  bool _busy = false;

  /// True while a call or the biometric check runs.
  bool get busy => _busy;

  String? _error;

  /// Why the last step did not go through.
  String? get error => _error;

  /// The last load failed at the list of devices, not at the connection: [error] is about them, and this is the same reason (status and detail) for a screen that shows none.
  String? _settingsError;
  String? get settingsError => _error == null ? null : _settingsError ?? _error;

  String? _notice;

  /// What the last step did, shown as text (never by colour alone).
  String? get notice => _notice;

  bool _offline = false;
  bool get offline => _offline;

  DateTime get now => _clock();

  bool _disposed = false;

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  Future<EnrollmentRecord> _record() async {
    final record = await enrollment.read();
    if (record == null) {
      throw ApprovalException(SecurityTexts.of().text('notEnrolled'));
    }
    return record;
  }

  void _fail(Object e) {
    _settingsError = null;
    if (e is ApprovalException) {
      _error = e.message;
      _offline = e.offline;
    } else {
      _error = '$e';
      _offline = false;
    }
  }

  /// The load that is running, if one is.
  Future<void>? _running;

  /// Bumped when a change starts. A quiet load that began before it drops what it read, which may be older than the change's result.
  int _changes = 0;

  /// Loads devices and settings. Call on open and to retry. A [quiet] load of a screen that is already showing keeps it (and a dialog open over it) and only swaps the data; the controls stay usable meanwhile.
  ///
  /// Asked while a load runs, it waits for that one (a pull to refresh spins until the data is in) instead of starting another: the tabs share this controller, and each would otherwise load again.
  Future<void> load({bool quiet = false}) async {
    if (_busy) return;
    final running = _running;
    if (running != null) return running;
    final future = _load(quiet);
    _running = future;
    try {
      await future;
    } finally {
      if (identical(_running, future)) _running = null;
    }
  }

  Future<void> _load(bool quiet) async {
    final inPlace = quiet && _phase == SettingsPhase.ready;
    final changes = _changes;
    String? settingsError;
    if (!inPlace) {
      _phase = SettingsPhase.loading;
      _error = null;
      _notice = null;
      _changed();
    }
    try {
      final record = await _record();
      final token = record.deviceToken;
      final List<DeviceInfo> devices;
      try {
        devices = await client.devices(token);
      } on ApprovalException catch (e) {
        if (e is DeviceCallException && e.detail != null) {
          settingsError = SecurityTexts.of().text('loadSettingsFailed',
              {'status': '${e.status}', 'detail': e.detail!});
        }
        rethrow;
      }
      final settings = await client.settings(token);
      if (inPlace && changes != _changes) return;
      _devices = devices;
      _settings = settings;
      _activeAt = record.activeAt;
      _phase = SettingsPhase.ready;
      _offline = false;
      if (inPlace) {
        // What the last step did is old news once the data is fresh.
        _error = null;
        _notice = null;
      }
    } on Object catch (e) {
      if (inPlace && changes != _changes) return;
      _fail(e);
      _settingsError = settingsError;
      // What was shown stays, with the problem above it.
      if (!inPlace) _phase = SettingsPhase.unavailable;
    }
    _changed();
  }

  /// The next screen of the tab is told what the last step said: "Unlink" closes the screen it was pressed on.
  void carryStatus() => _carry = true;
  bool _carry = false;

  /// Another screen of the same tab is shown: what the last step said belongs to the one it was done on, unless that one gave it on ([carryStatus]).
  void screenChanged() {
    final carry = _carry;
    _carry = false;
    if (!carry) clearStatus();
  }

  /// Forgets what the last step said. The settings tabs share this controller, so a tab change calls it: "Enrollment cancelled." belongs to Devices, not to the tab shown next.
  void clearStatus() {
    if (_busy || (_error == null && _notice == null)) return;
    // A screen that could not load keeps its reason.
    if (_phase != SettingsPhase.ready) return;
    _error = null;
    _notice = null;
    _changed();
  }

  /// Cancels the pending enrollment [kid]. Cancelling is always allowed: it
  /// shuts a device out and so only tightens.
  Future<void> cancelDevice(String kid) async {
    if (_busy) return;
    _busy = true;
    _changes++;
    _error = null;
    _notice = null;
    _changed();
    try {
      final record = await _record();
      await client.cancelDevice(record.deviceToken, kid);
      if (kid == record.kid) {
        // Signed out, and perhaps enrolled again, while the answer was on its way: what is stored now is not the cancelled enrollment.
        if ((await enrollment.read())?.deviceToken != record.deviceToken) {
          _busy = false;
          _changed();
          return;
        }
        // This device is the cancelled one: it is signed out for good. The alias goes first, so a new enrollment started after the sign-out mints a new one and the key deleted last is never its key. The record is cleared before the key goes, so nothing signs with a key that is gone.
        try {
          await enrollment.clearAlias();
        } on Object {
          // A stale alias would only be reused for the next key.
        }
        // Never fails: the store signs the device out in memory and clears the disk behind (see ObservableEnrollmentStore.clear).
        await enrollment.clear();
        // The new aliases and, for an install from before the two keys, the key under its old alias.
        await deleteDeviceKeys(keys, record);
        _devices = const [];
        _settings = null;
        _phase = SettingsPhase.unavailable;
        _error = SecurityTexts.of().text('cancelledHere');
      } else {
        _devices = _devices.where((d) => d.kid != kid).toList();
        _notice = SecurityTexts.of().text('enrollmentCancelled');
        try {
          _devices = await client.devices(record.deviceToken);
        } on Object {
          // Best effort: the cancel went through; keep the local list.
        }
      }
    } on Object catch (e) {
      _fail(e);
    }
    _busy = false;
    _changed();
  }

  /// The pairing code of the pending device [device], computed here from the keys and nonce Biatec OIDC lists for it (never taken from the server's own code). Null when the
  /// device has no pairing data, or when what Biatec OIDC lists does not give the code it says it does: such a device is not offered for activation.
  static String? pairingCodeOf(DeviceInfo device) {
    final p = device.pairing;
    if (p == null) return null;
    try {
      final code =
          pairingCode(p.approvalThumbprint, p.presenceThumbprint, p.nonce);
      final theirs = p.serverCode;
      return theirs != null && theirs != code ? null : code;
    } on ArgumentError {
      return null;
    }
  }

  /// Activates the pending device [device] after the user compared the pairing code on both phones: signs a `biatec_device_approval` with the APPROVAL key (the one
  /// biometric prompt, which is the user's confirmation) and sends it to `POST /devices/{kid}/activate`. Returns true when the device is active now.
  Future<bool> activateDevice(DeviceInfo device) async {
    if (_busy) return false;
    _busy = true;
    _changes++;
    _error = null;
    _notice = null;
    _changed();
    var done = false;
    final strings = EnrollStrings.of();
    final t = SecurityTexts.of();
    try {
      final record = await _record();
      _checkActive(record);
      final code = pairingCodeOf(device);
      if (code == null) throw ApprovalException(strings.activateMismatch);
      final attestation = record.attestation;
      if (!twoKeys || attestation == null) {
        throw ApprovalException(strings.activateUnavailable);
      }
      final key = await keys.loadApproval();
      if (key == null || key.kid != record.kid) {
        throw ApprovalException(ApprovalKeyInvalidated.message);
      }
      if (key.securityLevel.blocksSigning || !key.gestureRequired) {
        throw ApprovalException(t.text('cannotProtect'));
      }
      final p = device.pairing!;
      final signed = <String, Object?>{
        'type': 'biatec_device_approval',
        'approver_kid': record.kid,
        'new_kid': device.kid,
        'new_approval_jwk_thumbprint': p.approvalThumbprint,
        'new_presence_jwk_thumbprint': p.presenceThumbprint,
        'pairing_code': code,
        'nonce': p.nonce,
        'issued_at': now.toUtc().millisecondsSinceEpoch ~/ 1000,
      };
      final Uint8List signature;
      try {
        // The operating system asks for a strong biometric for this one signature: that is the user's confirmation.
        signature = await keys.signApproval(
            Uint8List.fromList(canonicalBytes(signed)),
            promptTitle: strings.activatePrompt,
            promptSubtitle: strings.activatePromptSubtitle);
      } on KeyPromptCancelled {
        throw ApprovalException(t.text('activationCancelled'));
      } on ApprovalKeyInvalidated {
        throw ApprovalException(ApprovalKeyInvalidated.message);
      } on KeyPromptFailed catch (e) {
        throw ApprovalException(
            t.text('couldNotApprove', {'reason': e.message}));
      }
      if (signature.length != 64) {
        throw StateError('the keystore returned a ${signature.length}-byte '
            'signature; ES256 r||s is 64 bytes');
      }
      await client.activateDevice(record.deviceToken, device.kid, {
        'signed': signed,
        'alg': 'ES256',
        'signature': base64Url.encode(signature).replaceAll('=', ''),
        'device': {
          'kid': record.kid,
          'key_use': 'approve',
          'public_key': key.toJwk(),
          'attestation': attestation,
        },
      });
      _notice = strings
          .activated(strings.deviceName(device.name));
      done = true;
      try {
        _devices = await client.devices(record.deviceToken);
      } on Object {
        // Best effort: the activation went through.
      }
    } on Object catch (e) {
      _fail(e);
    }
    _busy = false;
    _changed();
    return done;
  }

  /// Applies [change] (the `change` object of `PUT /devices/settings`).
  /// Returns true when it was applied.
  Future<bool> apply(Map<String, Object?> change) async {
    final current = _settings;
    if (_busy || current == null) return false;
    _busy = true;
    _changes++;
    _error = null;
    _notice = null;
    _changed();
    var applied = false;
    final t = SecurityTexts.of();
    try {
      final record = await _record();
      if (trustSettings) {
        applied = await _applyServerDecides(record, current, change);
      } else {
        final bool loosening = isLoosening(current, change);
        // An inactive device cannot loosen: said before any prompt.
        if (loosening) _checkActive(record);
        // A fresh biometric for any change to a security setting, tightening included (Secure Area rule 4). A loosening is signed by the approval key, whose OS prompt is that biometric (one prompt, no separate gate); a tightening is not signed, so the app's gate asks.
        if ((!loosening || !twoKeys) &&
            !await gate.confirm(loosening
                ? t.text('approveChange')
                : t.text('changeSetting'))) {
          throw ApprovalException(t.text('biometricFailed'));
        }
        ConsentSettings next;
        if (loosening) {
          next = await _signedChange(record, current, change);
        } else {
          try {
            next = await client.change(record.deviceToken, change);
          } on ConsentRequiredException {
            // Biatec OIDC judged it a loosening after all: ask the device.
            next = await _signedChange(record, current, change);
          }
        }
        _settings = next;
        _notice =
            t.text(loosening ? 'approvedApplied' : 'applied');
        applied = true;
      }
    } on Object catch (e) {
      _fail(e);
    }
    _busy = false;
    _changed();
    return applied;
  }

  /// The change goes to Biatec OIDC as it is. Only `403 consent_required` makes the approval key sign it (one prompt) and send it again; whatever else Biatec OIDC says (a refusal
  /// of the amount, an unknown member, an inactive device) is shown as it is said.
  Future<bool> _applyServerDecides(EnrollmentRecord record,
      ConsentSettings current, Map<String, Object?> change) async {
    // PRODUCT-DESCRIPTION, secure area rule 4: a fresh biometric for ANY change to a security setting. Biatec OIDC alone says whether a change loosens, so it cannot be known before sending
    // whether the approval key's own prompt will follow: the app's gate asks first for every change (one prompt for a tightening), and a loosening is then signed by the approval key, whose
    // prompt is a second one. The signature itself is still made exactly once.
    final t = SecurityTexts.of();
    if (!await gate.confirm(t.text('changeSetting'))) {
      throw ApprovalException(t.text('biometricFailed'));
    }
    var signed = false;
    ConsentSettings next;
    try {
      next = await client.change(record.deviceToken, change);
    } on ConsentRequiredException {
      next = await _signedChange(record, current, change);
      signed = true;
    }
    _settings = next;
    _notice = t.text(signed ? 'approvedApplied' : 'applied');
    return true;
  }

  void _checkActive(EnrollmentRecord record) {
    if (record.activeAt.isAfter(now)) {
      throw ApprovalException(SecurityTexts.of().text('notActive'));
    }
  }

  Future<ConsentSettings> _signedChange(EnrollmentRecord record,
      ConsentSettings current, Map<String, Object?> change) async {
    _checkActive(record);
    final t = SecurityTexts.of();
    final promptFree = PromptFreeKey.of(record);
    final key = twoKeys ? await keys.loadApproval() : await promptFree.load(keys);
    if (key == null || key.kid != record.kid) {
      throw ApprovalException(ApprovalKeyInvalidated.message);
    }
    if (key.securityLevel.blocksSigning || (twoKeys && !key.gestureRequired)) {
      throw ApprovalException(t.text('cannotProtect'));
    }
    final signed = <String, Object?>{
      'type': 'biatec_settings_change',
      'sub': current.sub,
      'kid': record.kid,
      'nonce': _nonce(),
      'issued_at': now.toUtc().millisecondsSinceEpoch ~/ 1000,
      'change': change,
    };
    final Uint8List signature;
    try {
      if (!twoKeys) {
        signature = await promptFree
            .sign(keys, Uint8List.fromList(canonicalBytes(signed)));
      } else {
        // The operating system asks for a strong biometric for this one signature.
        signature = await keys.signApproval(
            Uint8List.fromList(canonicalBytes(signed)),
            promptTitle: t.text('approveChange'),
            promptSubtitle: t.text('approveChangeSubtitle'));
      }
    } on KeyPromptCancelled {
      throw ApprovalException(t.text('approvalCancelled'));
    } on ApprovalKeyInvalidated {
      throw ApprovalException(ApprovalKeyInvalidated.message);
    } on KeyPromptFailed catch (e) {
      throw ApprovalException(t.text('couldNotApprove', {'reason': e.message}));
    }
    if (signature.length != 64) {
      throw StateError('the keystore returned a ${signature.length}-byte '
          'signature; ES256 r||s is 64 bytes');
    }
    return client.change(record.deviceToken, change, consent: {
      'signed': signed,
      'alg': 'ES256',
      'signature': base64Url.encode(signature).replaceAll('=', ''),
      // The full envelope of specification 8.2: the device block with the approval key's attestation, which Biatec OIDC verifies with the statement.
      if (record.attestation != null)
        'device': {
          'kid': record.kid,
          'key_use': 'approve',
          'public_key': key.toJwk(),
          'attestation': record.attestation,
        },
    });
  }
}
