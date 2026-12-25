// T-282 (BCHAT-083): what the user sees and can do when the saved accounts are damaged.
import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:biatec_authenticator/codes/add/add_account_screen.dart';
import 'package:biatec_authenticator/codes/backup_screen.dart';
import 'package:biatec_authenticator/codes/codes_controller.dart';
import 'package:biatec_authenticator/codes/codes_screen.dart';
import 'package:biatec_authenticator/codes/codes_services.dart';
import 'package:biatec_authenticator/codes/widgets/code_tile.dart';
import 'package:biatec_authenticator/lock/biometric_authenticator.dart';
import 'package:biatec_authenticator/lock/lock_controller.dart';
import 'package:biatec_authenticator/totp/backup/backup_service.dart';
import 'package:biatec_authenticator/totp/core/otp_account.dart';
import 'package:biatec_authenticator/totp/vault/totp_vault.dart';
import 'package:biatec_authenticator/totp/vault/vault_key_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../totp/backup/backup_service_test.dart'
    show FakeFiles, cheapCodec, pass, serviceOf;
import '../totp/vault/damaged_vault_test.dart' as vaults show Rig;
import '../totp/vault/support.dart' show account;
import 'codes_screen_test.dart' show base, leave, pumpCodes, settle;
import 'support.dart';

/// Two accounts, the first damaged.
Future<CodesRig> damaged() async {
  final rig = await CodesRig.create(now: base);
  await rig.addAccount(account(issuer: 'Broken', seed: 1));
  await rig.addAccount(account(issuer: 'Good', seed: 2));
  // The same three parts, so that the helper of the vault tests damages this one.
  final helper = VaultHelper(rig);
  await helper.damageRecord(0);
  return rig;
}

class VaultHelper extends vaults.Rig {
  VaultHelper(this.rig);
  final CodesRig rig;
  @override
  TotpVault get vault => rig.vault;
  @override
  // ignore: overridden_fields
  late final storage = rig.storage;
}

/// Remembers the accounts it gave out, to see whether they are wiped.
class WatchingVault extends TotpVault {
  WatchingVault(CodesRig rig)
      : super(keys: rig.keys, storage: rig.storage, versions: rig.versions);
  final read = <OtpAccount>[];
  @override
  Future<List<OtpAccount>> readable() async {
    final accounts = await super.readable();
    read.addAll(accounts);
    return accounts;
  }
}

Future<void> _slow(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester
        .runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump(const Duration(milliseconds: 20));
  }
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  Finder key(String k) => find.byKey(Key(k));

  Future<void> goOn(WidgetTester tester, {bool confirm = true}) async {
    await tester.tap(key('damaged-go-on'));
    await tester.pumpAndSettle();
    await tester.tap(key(confirm ? 'confirm-go-on' : 'keep-damaged'));
    await tester.pumpAndSettle();
  }

  testWidgets('the ways on are offered, and going on keeps what still opens',
      (tester) async {
    final rig = await damaged();
    await pumpCodes(tester, rig);
    expect(key('codes-failed'), findsOneWidget);
    expect(key('damaged-restore'), findsOneWidget);
    final before = rig.storage.bytes;

    // Nothing before the warning was confirmed.
    await tester.tap(key('damaged-go-on'));
    await tester.pumpAndSettle();
    expect(find.textContaining('cannot be undone'), findsOneWidget);
    expect(rig.storage.bytes, before);
    await tester.tap(key('keep-damaged'));
    await tester.pumpAndSettle();
    expect(rig.storage.bytes, before);

    // Nor when the fingerprint is refused.
    rig.auth.outcome = BiometricOutcome.cancelled;
    await goOn(tester);
    expect(rig.storage.bytes, before);
    expect(find.textContaining('did not pass'), findsOneWidget);

    rig.auth.outcome = BiometricOutcome.success;
    final asked = rig.auth.prompts;
    await goOn(tester);
    expect(rig.auth.prompts, asked + 1);
    expect(find.byType(CodeTile), findsOneWidget);
    expect((await rig.vault.list()).single.issuer, 'Good');
    await leave(tester);
  });

  testWidgets('a keystore that does not answer now offers only another try',
      (tester) async {
    final rig = await damaged();
    rig.keys.platform.notOpening = true;
    // Both: the damage is found first, and the key does not open when the user goes on.
    await pumpCodes(tester, rig);
    final before = rig.storage.bytes;
    await goOn(tester);
    expect(rig.storage.bytes, before);
    expect(find.textContaining('Nothing was deleted'), findsOneWidget);
    await leave(tester);

    final whole = await CodesRig.create(now: base);
    await whole.addAccount(account(seed: 1));
    whole.keys.platform.notOpening = true;
    await pumpCodes(tester, whole);
    expect(key('codes-failed'), findsOneWidget);
    expect(key('damaged-restore'), findsNothing);
    expect(key('damaged-go-on'), findsNothing);
    await leave(tester);
  });

  testWidgets('a restore says what happens, repairs the vault and adds',
      (tester) async {
    final rig = await damaged();
    final files = FakeFiles()
      ..next = await cheapCodec().encrypt([
        account(issuer: 'Good', seed: 2),
        account(issuer: 'Broken', seed: 1),
      ], pass);
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    await c.load();
    expect(c.damaged, isTrue);
    tester.view.physicalSize = const Size(400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        home: ImportBackupScreen(
            service: serviceOf(rig, files), controller: c)));
    await tester.enterText(key('passphrase'), pass);
    await tester.pump();
    final before = rig.storage.bytes;
    await tester.tap(key('restore-choose'));
    await _slow(tester);
    expect(find.textContaining('Accounts on this phone are damaged'),
        findsOneWidget);
    expect(find.text('This account will be added'), findsOneWidget,
        reason: 'the one that still opens is not counted');
    expect(rig.storage.bytes, before, reason: 'only a preview');
    await tester.tap(key('restore-apply'));
    await _slow(tester);
    expect(key('restore-done'), findsOneWidget);
    expect([for (final i in await rig.vault.list()) i.issuer],
        ['Good', 'Broken']);
  });

  testWidgets('the whole file is garbage: the way that is offered brings the accounts back',
      (tester) async {
    final files = FakeFiles();
    final rig = await CodesRig.create(now: base);
    await rig.addAccount(account(issuer: 'Mine', seed: 1));
    final services = CodesServices(
        vault: rig.vault,
        lock: rig.lock,
        clipboard: rig.clipboard,
        serverClock: rig.serverClock,
        clock: () => rig.now,
        prefs: rig.prefs,
        files: files,
        codec: cheapCodec());
    await services.backup.export(pass, pass);
    files.next = files.shared.single.$1;
    rig.storage.bytes = Uint8List.fromList(utf8.encode('damaged'));

    tester.view.physicalSize = const Size(400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(home: CodesScreen(services: services)));
    await settle(tester);
    expect(find.byType(CodeTile), findsNothing);
    await tester.tap(key('damaged-restore'));
    await tester.pumpAndSettle();
    await tester.enterText(key('passphrase'), pass);
    await tester.pump();
    await tester.tap(key('restore-choose'));
    await _slow(tester);
    await tester.tap(key('restore-apply'));
    await _slow(tester);
    expect(key('restore-done'), findsOneWidget);
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.byType(CodeTile), findsOneWidget);
    final back = (await rig.vault.list()).single;
    expect(back.issuer, 'Mine');
    expect((await rig.vault.readSecret(back.id)).copySecret(),
        account(seed: 1).copySecret());
    await leave(tester);
  });

  testWidgets('accounts of a newer version of the app: update, and nothing that deletes',
      (tester) async {
    final rig = await CodesRig.create(now: base);
    await rig.addAccount(account(seed: 1));
    final file = (jsonDecode(utf8.decode(rig.storage.bytes!)) as Map)
        .cast<String, Object?>();
    final newer = rig.storage.bytes = Uint8List.fromList(
        utf8.encode(jsonEncode({...file, 'format': 2})));
    await pumpCodes(tester, rig);
    expect(find.textContaining('Update the app'), findsOneWidget);
    expect(key('damaged-restore'), findsNothing);
    expect(key('damaged-go-on'), findsNothing);
    expect(rig.storage.bytes, newer);
    await leave(tester);
  });

  test('no secret of this phone is in memory while the file is picked', () async {
    final rig = await damaged();
    final vault = WatchingVault(rig);
    final files = FakeFiles()..waiting = Completer();
    final service = BackupService(
        lock: rig.lock, vault: vault, files: files, codec: cheapCodec());
    final done = service.open(pass, repairs: true);
    await pumpEventQueue();
    expect(files.picks, 1);
    expect(vault.read, hasLength(1));
    expect(vault.read.every((a) => a.isWiped), isTrue);
    rig.lock.lock();
    files.waiting!.complete(await cheapCodec()
        .encrypt([account(issuer: 'Good', seed: 2), account(seed: 1)], pass));
    final preview = (await done)!;
    expect((preview.toAdd.length, preview.duplicates), (1, 1));
    preview.wipe();
  });

  test('a restore that finds the biometrics changed closes the app', () async {
    final rig = await damaged();
    rig.keys.invalidated = true;
    final files = FakeFiles();
    await expectLater(serviceOf(rig, files).open(pass, repairs: true),
        throwsA(isA<VaultBiometricsChanged>()));
    expect(rig.lock.state, AppLockState.biometricsChanged);
    expect(files.picks, 0);
  });

  testWidgets('damage that shows only after the preview stops the restore',
      (tester) async {
    final rig = await CodesRig.create(now: base);
    await rig.addAccount(account(issuer: 'Here', seed: 1));
    final files = FakeFiles()
      ..next = await cheapCodec().encrypt([account(issuer: 'N', seed: 2)], pass);
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    await c.load();
    tester.view.physicalSize = const Size(400, 3000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
        home: ImportBackupScreen(
            service: serviceOf(rig, files), controller: c)));
    await tester.enterText(key('passphrase'), pass);
    await tester.pump();
    await tester.tap(key('restore-choose'));
    await _slow(tester);
    final bad = rig.storage.bytes = Uint8List.fromList([1, 2]);
    await c.load();
    await tester.tap(key('restore-apply'));
    await _slow(tester);
    expect(key('restore-problem'), findsOneWidget);
    expect(find.textContaining('turned out to be damaged'), findsOneWidget);
    expect(rig.storage.bytes, bad);
  });

  testWidgets('an account that is being added does not replace a damaged vault without a word',
      (tester) async {
    final rig = await damaged();
    final before = rig.storage.bytes;
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    await c.load();
    await tester.pumpWidget(
        MaterialApp(home: AddAccountScreen(controller: c, start: AddMethod.link)));
    await tester.enterText(key('link-field'),
        'otpauth://totp/X:me?secret=JBSWY3DPEHPK3PXPJBSWY3DPEHPK3PXP');
    await tester.pump();
    await tester.tap(find.text('Continue'));
    await tester.pumpAndSettle();
    await tester.ensureVisible(find.widgetWithText(FilledButton, 'Add account'));
    await tester.tap(find.widgetWithText(FilledButton, 'Add account'));
    await settle(tester);
    expect(find.textContaining('nothing can be added'), findsOneWidget);
    expect(rig.storage.bytes, before);
  });
}
