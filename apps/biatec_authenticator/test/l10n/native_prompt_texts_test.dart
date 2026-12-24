import 'package:biatec_authenticator/keys/device_key_store.dart';
import 'package:biatec_authenticator/keys/key_texts.dart';
import 'package:biatec_authenticator/security/biometric_policy.dart';
import 'package:biatec_authenticator/totp/vault/vault_key_store.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show Locale;
import 'package:flutter_test/flutter_test.dart';

/// T-251: the prompts the operating system draws get their words from Dart, in the language of the app.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  final messenger = binding.defaultBinaryMessenger;

  Future<Map<Object?, Object?>> argumentsOf(String channel, Object? answer, Future<void> Function() call) async {
    final c = MethodChannel('io.biatec.authenticator/$channel');
    Object? seen;
    messenger.setMockMethodCallHandler(c, (m) async {
      seen = m.arguments;
      return answer;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(c, null));
    await call();
    return seen! as Map<Object?, Object?>;
  }

  for (final (language, cancel, unlock) in [
    ('sk', 'Zrušiť', 'Odomknúť dvojfaktorové účty'),
    ('en', 'Cancel', 'Unlock your two-factor accounts'),
  ]) {
    group('on a device set to $language', () {
      setUp(() => binding.platformDispatcher.localesTestValue = [Locale(language)]);
      tearDown(binding.platformDispatcher.clearLocalesTestValue);

      test('the app lock names its cancel button', () async {
        final a = await argumentsOf('biometric', 'success', () async {
          await PlatformBiometricAuthenticator().authenticate('why');
        });
        expect(a, {'reason': 'why', 'cancel': cancel});
      });

      test('the two-factor vault gives the title and the cancel button', () async {
        for (final open in [true, false]) {
          final a = await argumentsOf('vault', Uint8List(1), () async {
            const store = PlatformVaultKeyStore();
            await (open ? store.open : store.seal)(VaultKeyPurpose.secret, Uint8List(1), Uint8List(1));
          });
          expect(a['title'], unlock);
          expect(a['cancel'], cancel);
        }
      });

      test('an approval gives its cancel button', () async {
        final a = await argumentsOf('keystore', Uint8List(64), () async {
          await const PlatformDeviceKeyStore().signApproval(Uint8List(1), promptTitle: 't', promptSubtitle: 's');
        });
        expect(a['title'], 't');
        expect(a['subtitle'], 's');
        expect(a['cancel'], cancel);
      });

      test('a refused prompt is explained in the language of the app, never with the words of the platform', () async {
        const c = MethodChannel('io.biatec.authenticator/keystore');
        addTearDown(() => messenger.setMockMethodCallHandler(c, null));
        final messages = <String>{};
        for (final code in ['no_biometrics', 'locked_out', 'no_activity', 'prompt_active', 'auth_failed']) {
          messenger.setMockMethodCallHandler(c, (_) async => throw PlatformException(code: code, message: 'platform words'));
          try {
            await const PlatformDeviceKeyStore().signApproval(Uint8List(1), promptTitle: 't', promptSubtitle: 's');
            fail('refused');
          } on KeyPromptFailed catch (e) {
            expect(e.code, code);
            expect(KeyTexts.of(Locale(language)).values.values, contains(e.message));
            messages.add(e.message);
          }
        }
        expect(messages, hasLength(5));
      });
    });
  }
}
