import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import '../keys/device_key_store.dart';
import '../keys/prompt_free_key.dart';
import '../security/secure_storage.dart';
import 'enrollment_state.dart';
import 'enrollment_store.dart';

/// What the enrollment gives up when the phone's fingerprints or faces changed and the user goes on (`LockController.beforeAccepting`).
///
/// The new finger may be a stranger's who knows the phone's PIN. The two-factor codes are safe by themselves: their key is dead. The device keys and the history are not, so before the app opens again the device keys are deleted (nothing can be approved, refused, listed or changed in the owner's name any more) and the history is set aside: it is kept, and shown again only after the phone was enrolled anew by the same person, which takes a sign-in. Somebody else's enrollment erases it.
class DeviceRelease {
  DeviceRelease({
    required this.keys,
    required this.enrollment,
    FlutterSecureStorage storage = deviceBoundStorage,
  }) : _storage = storage;

  final DeviceKeyStore keys;
  final EnrollmentStore enrollment;
  final FlutterSecureStorage _storage;

  /// The person of an enrollment, or null when its attestation does not say. A digest: who it was need not be readable here.
  static String? ownerOf(EnrollmentRecord record) {
    try {
      final claims = jsonDecode(utf8.decode(base64Url.decode(
          base64Url.normalize(record.attestation!.split('.')[1])))) as Map;
      final issuer = claims['iss'], subject = claims['sub'];
      if (subject is! String || subject.isEmpty) return null;
      return sha256
          .convert(utf8.encode(jsonEncode([issuer, subject])))
          .toString();
    } on Object {
      return null;
    }
  }

  /// The enrollment that [pending] found was given up because the phone did not open its keys any more, not because the biometrics are known to have changed.
  bool withoutKeys = false;

  /// Throws when any part of it failed: the app then stays closed, and trying again starts over. [withoutKeys]: the user went on without keys that the phone does not open (`LockController.givesUpKeys`).
  Future<void> release({bool withoutKeys = false}) async {
    final record = await enrollment.read();
    // First the note, so that whatever is interrupted, the history does not show.
    await _storage.write(
        key: releasedStorageKey,
        value: jsonEncode({
          'kid': record?.kid,
          'owner': record == null ? null : ownerOf(record),
          if (withoutKeys) 'withoutKeys': true,
        }));
    await keys.deleteKeys();
    if (record == null) return;
    final key = PromptFreeKey.of(record);
    if (key.legacy) await keys.deleteLegacyKey(key.kid);
  }

  /// True while [record] is the enrollment that was given up: this phone has to be enrolled again. The first call after a new enrollment settles what was set aside: the history shows again for the same person, and is erased for anybody else.
  Future<bool> pending(EnrollmentRecord record) async {
    final raw = await _storage.read(key: releasedStorageKey);
    if (raw == null) return false;
    Map<Object?, Object?> note;
    try {
      note = jsonDecode(raw) as Map<Object?, Object?>;
    } on Object {
      note = const {};
    }
    if (note['kid'] == record.kid) {
      withoutKeys = note['withoutKeys'] == true;
      return true;
    }
    final before = note['owner'];
    if (before == null || before != ownerOf(record)) await _eraseHistory();
    await _storage.delete(key: releasedStorageKey);
    return false;
  }

  /// For an enrollment on a phone whose biometrics changed while nobody was enrolled. Who was before is not known then, so the history goes, unless [release] noted whose it is: [pending] settles that.
  Future<void> forgetHistory() async {
    if (await _storage.read(key: releasedStorageKey) == null) {
      await _eraseHistory();
    }
  }

  Future<void> _eraseHistory() => SecureStorageQueue.of(_storage)
      .erase(() => _storage.delete(key: historyStorageKey));
}
