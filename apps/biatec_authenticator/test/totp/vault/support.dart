import 'dart:math';

import 'package:biatec_authenticator/totp/core/otp_account.dart';
import 'package:biatec_authenticator/totp/vault/vault_key_store.dart';
import 'package:biatec_authenticator/totp/vault/vault_storage.dart';
import 'package:flutter/services.dart';
import 'package:pointycastle/export.dart';

/// An in-memory stand-in for the phone's vault key code, with real AES-256-GCM so a changed byte, a wrong associated data or a swapped record fails the way it does on a phone.
///
/// It stands below the platform channel, not in place of [PlatformVaultKeyStore]: every test that uses it goes through the app's own channel code, and gets what a phone gives it. Above all, the bytes of a reply are a view that cannot be modified (#510: wiping it threw on a phone, while a fake that returned an ordinary list passed).
class FakeVaultKeyStore extends PlatformVaultKeyStore {
  factory FakeVaultKeyStore([Random? random]) =>
      FakeVaultKeyStore._(FakeVaultPlatform(random ?? Random.secure()));

  FakeVaultKeyStore._(this.platform)
      : super(MethodChannel('io.biatec.authenticator/vault',
            const StandardMethodCodec(), platform));

  final FakeVaultPlatform platform;

  /// The phone's biometrics changed: every secret operation reports it.
  bool get invalidated => platform.invalidated;
  set invalidated(bool value) => platform.invalidated = value;

  /// The user cancels the prompt.
  bool get denyAuth => platform.denyAuth;
  set denyAuth(bool value) => platform.denyAuth = value;

  /// How many biometric prompts were asked.
  int get prompts => platform.prompts;

  /// The nonce of every sealed value.
  List<String> get nonces => platform.nonces;

  /// The associated data of every open call, in order.
  List<String> get openedAad => platform.openedAad;

  /// How many times the app told the key store it locked.
  int get sessionsEnded => platform.sessionsEnded;

  /// When set, sealing a secret waits for it (a fingerprint prompt that is still open).
  Future<void>? get sealGate => platform.sealGate;
  set sealGate(Future<void>? value) => platform.sealGate = value;

  /// The plaintext buffers the vault handed in, and the ones handed back, to check they are wiped.
  final List<Uint8List> sealedPlain = [];
  final List<Uint8List> openedPlain = [];

  @override
  Future<Uint8List> seal(
      VaultKeyPurpose purpose, Uint8List plaintext, Uint8List aad) {
    if (purpose == VaultKeyPurpose.secret) sealedPlain.add(plaintext);
    return super.seal(purpose, plaintext, aad);
  }

  @override
  Future<Uint8List> open(
      VaultKeyPurpose purpose, Uint8List sealed, Uint8List aad) async {
    final plain = await super.open(purpose, sealed, aad);
    if (purpose == VaultKeyPurpose.secret) openedPlain.add(plain);
    return plain;
  }
}

/// The native side of [FakeVaultKeyStore]: it answers the channel's messages as `VaultPlugin.kt` does, and hands every reply over the way the engine does, as an unmodifiable view.
class FakeVaultPlatform implements BinaryMessenger {
  FakeVaultPlatform(this._random) {
    _newKeys();
  }

  static const _codec = StandardMethodCodec();

  final Random _random;
  final Map<VaultKeyPurpose, Uint8List> _keys = {};
  bool invalidated = false;
  bool denyAuth = false;
  int prompts = 0;
  int sessionsEnded = 0;
  Future<void>? sealGate;
  final List<String> nonces = [];
  final List<String> openedAad = [];

  /// The title and the cancel button given with the last call.
  (String, String)? words;

  Uint8List _bytes(int n) =>
      Uint8List.fromList(List<int>.generate(n, (_) => _random.nextInt(256)));

  void _newKeys() {
    for (final p in VaultKeyPurpose.values) {
      _keys[p] = _bytes(32);
    }
  }

  @override
  Future<ByteData?> send(String channel, ByteData? message) async {
    ByteData reply;
    try {
      reply = _codec
          .encodeSuccessEnvelope(await _handle(_codec.decodeMethodCall(message)));
    } on PlatformException catch (e) {
      reply = _codec.encodeErrorEnvelope(code: e.code, message: e.message);
    }
    return reply.asUnmodifiableView();
  }

  Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case 'endSession':
        sessionsEnded++;
        return null;
      case 'deleteKeys':
        // The real store makes new keys on first use, and they are not tied to the old biometric set.
        invalidated = false;
        _newKeys();
        return null;
    }
    final args = call.arguments as Map<Object?, Object?>;
    final purpose = VaultKeyPurpose.values.byName(args['purpose'] as String);
    final data = args['data'] as Uint8List;
    final aad = args['aad'] as Uint8List;
    final title = args['title'], cancel = args['cancel'];
    // As `VaultPlugin.kt`: the system refuses a prompt with an empty title or button.
    if (title is! String || title.trim().isEmpty || cancel is! String || cancel.trim().isEmpty) {
      throw PlatformException(code: 'bad_args', message: 'title and cancel are required');
    }
    words = (title, cancel);
    if (purpose == VaultKeyPurpose.secret) {
      prompts++;
      if (invalidated) throw PlatformException(code: 'biometrics_changed');
      if (denyAuth) throw PlatformException(code: 'auth_failed');
    }
    return switch (call.method) {
      'seal' => _seal(purpose, data, aad),
      'open' => _open(purpose, data, aad),
      _ => throw MissingPluginException(call.method),
    };
  }

  Future<Uint8List> _seal(
      VaultKeyPurpose purpose, Uint8List plaintext, Uint8List aad) async {
    if (purpose == VaultKeyPurpose.secret) await sealGate;
    final nonce = _bytes(12);
    nonces.add(nonce.join(','));
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
          true, AEADParameters(KeyParameter(_keys[purpose]!), 128, nonce, aad));
    return Uint8List.fromList([...nonce, ...cipher.process(plaintext)]);
  }

  Future<Uint8List> _open(
      VaultKeyPurpose purpose, Uint8List sealed, Uint8List aad) async {
    openedAad.add(String.fromCharCodes(aad));
    if (sealed.length < 12 + 16) throw PlatformException(code: 'bad_data');
    final cipher = GCMBlockCipher(AESEngine())
      ..init(
          false,
          AEADParameters(KeyParameter(_keys[purpose]!), 128,
              Uint8List.sublistView(sealed, 0, 12), aad));
    try {
      return cipher.process(Uint8List.sublistView(sealed, 12));
    } on InvalidCipherTextException {
      throw PlatformException(code: 'bad_data');
    }
  }

  // The vault only calls the platform; the platform never calls the vault.
  @override
  Future<void> handlePlatformMessage(String channel, ByteData? data,
          PlatformMessageResponseCallback? callback) =>
      throw UnsupportedError('not used');

  @override
  void setMessageHandler(String channel, MessageHandler? handler) =>
      throw UnsupportedError('not used');
}

class MemoryVaultStorage implements VaultStorage {
  Uint8List? bytes;

  /// Makes every write fail.
  bool failWrites = false;

  @override
  Future<Uint8List?> read() async =>
      bytes == null ? null : Uint8List.fromList(bytes!);

  @override
  Future<void> write(Uint8List value) async {
    if (failWrites) throw StateError('disk full');
    bytes = Uint8List.fromList(value);
  }

  @override
  Future<void> delete() async => bytes = null;
}

class MemoryVersionStore implements VaultVersionStore {
  int version = 0;

  @override
  Future<int> read() async => version;

  @override
  Future<void> write(int v) async => version = v;
}

/// A valid account whose secret bytes are 20 distinct values starting at [seed].
OtpAccount account(
    {String issuer = 'GitHub',
    String label = 'alice@example.com',
    int seed = 1,
    OtpType type = OtpType.totp,
    int counter = 0}) {
  return OtpAccount(
    issuer: issuer,
    label: label,
    secret: Uint8List.fromList(
        List<int>.generate(20, (i) => seed * 7 + i * 11 + 3)),
    type: type,
    counter: counter,
  );
}
