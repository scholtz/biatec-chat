// Audit cycle 2 reproductions for the authenticator. Copied by run-flutter.sh into test/ of an exported copy. Each test states the CORRECT
// behaviour, so it fails while its finding is open. In-memory doubles and synthetic data only.
import 'dart:convert';
import 'dart:typed_data';

import 'package:biatec_authenticator/approvals/consent_request.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/codes/codes_controller.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/totp/core/otp_generator.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:flutter_test/flutter_test.dart';

import 'approvals/approval_test.dart' show vectorRequest;
import 'codes/support.dart';
import 'lock/support.dart';
import 'totp/vault/support.dart' show account;

class _CountingStorage extends FlutterSecureStorage {
  final Map<String, String> items = {};
  int writes = 0;
  @override
  Future<String?> read({required String key, iOptions, aOptions, lOptions, webOptions, mOptions, wOptions}) async => items[key];
  @override
  Future<void> write({required String key, required String? value, iOptions, aOptions, lOptions, webOptions, mOptions, wOptions}) async {
    writes++;
    items[key] = value!;
  }
}

void main() {
  test('AuditC2 unknown_member: an authorization detail with a member the card cannot show is refused', () {
    final good = vectorRequest('stepup-transaction-approve');
    ConsentRequest.fromJson(good); // valid-use case: must not throw
    final bad = (jsonDecode(jsonEncode(good)) as Map).cast<String, Object?>();
    ((bad['authorization_details'] as List).first as Map)['rekey_to'] = 'SYNTHETIC-MARKER';
    expect(() => ConsentRequest.fromJson(bad), throwsA(isA<FormatException>()));
  });

  test('AuditC2 history_read: reading a history that holds no binding code does not write', () async {
    final storage = _CountingStorage();
    final store = SecureHistoryStore(storage);
    await store.add(HistoryEntry(
        authReqId: 'r1', decision: 'approve', summary: 's', clientLabel: 'c', decidedAt: DateTime.utc(2030),
        receipt: {'signature': 'x', 'signed': {'auth_req_id': 'r1', 'binding_code': '000000'}}));
    final before = storage.writes;
    await store.read();
    await store.read();
    expect(storage.writes, before);
  });

  test('AuditC2 clock_back: setting the clock back does not keep the app open past its lock delay', () async {
    var now = DateTime.utc(2030, 1, 1, 12);
    final lock = LockController(authenticator: FakeAuthenticator(), store: MemoryLockStore()..value = LockDelay.values.last.name, clock: () => now);
    addTearDown(lock.dispose);
    await lock.load();
    await lock.unlock();
    expect(lock.state, AppLockState.unlocked);
    lock.appPaused();
    now = now.subtract(const Duration(hours: 1));
    lock.appResumed();
    expect(lock.state, AppLockState.locked);
  });

  test('AuditC2 damaged_vault: accounts can be added again after the vault file was damaged', () async {
    final rig = await CodesRig.create();
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    await rig.addAccount(account(seed: 1));
    rig.storage.bytes = Uint8List.fromList(utf8.encode('damaged'));
    await c.load();
    expect(c.phase, CodesPhase.failed);
    // The app says "Restore them from your backup file"; a restore adds the accounts one by one.
    await expectLater(c.add(account(seed: 1)), completes);
  });

  test('AuditC2 clock_corrected: codes are shown again once a clock that ran 20 days ahead is corrected', () async {
    final rig = await CodesRig.create();
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    rig.prefs.seen = rig.now.add(const Duration(days: 20));
    await c.load();
    expect(OtpGenerator.clockIsPlausible(rig.now, notBefore: c.latestSeen), isTrue);
  });
}
