import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import '../enrollment/enrollment_store.dart';
import '../keys/device_key_store.dart';
import '../keys/prompt_free_key.dart';

/// Header that carries the proof of possession of the device key.
const deviceProofHeader = 'X-Device-Proof';

/// `typ` of the proof JWS.
const deviceProofType = 'biatec-device-proof+jwt';

/// Adds a proof of possession of the device key to a device call (BCHAT-030).
///
/// `Authorization: Device <token>` is a long-lived bearer: whoever copies it can list the user's requests and re-point the push target.
/// With a proof every call also carries a short-lived ES256 JWS signed by the device key, bound to the method, the URL and the token, and
/// used once (the DPoP idea, RFC 9449). Without the key the token is no longer enough.
abstract class DeviceProofSigner {
  /// The proof header for one call. Throws when it cannot be made (no device key, the keystore refused).
  Future<Map<String, String>> headers(String method, Uri url, String deviceToken);
}

/// The headers of one device call: the device token and, when there is a [proof] signer, a proof made for exactly this call. Ask for them for every attempt: a proof
/// is good for one request, so a repeated one is refused. Throws when the signer cannot make a proof; the token is never sent alone then.
///
/// `test/security/device_calls_test.dart` fails when a file writes the `Device` scheme in another way.
Future<Map<String, String>> deviceCallHeaders(DeviceProofSigner? proof, String method, Uri url, String deviceToken,
        [Map<String, String> extra = const {}]) async =>
    {
      'Authorization': 'Device $deviceToken',
      ...extra,
      ...?await proof?.headers(method, url, deviceToken),
    };

/// What Biatec OIDC says about a refused device call: `401` with `WWW-Authenticate: Device error="..."`. A gateway, a captive portal or a maintenance page
/// that answers 401, 403 or 404 does not say it.
enum DeviceRefusal {
  /// The proof was not accepted: usually the clock of this device is wrong.
  invalidProof,

  /// The server does not know the token. Not a cancellation: another deployment or a lost record answers the same.
  unknownToken,

  /// This device, the one of the token, was cancelled. The only answer that may remove its keys.
  cancelled;

  static final _challenge = RegExp(r'(?:^|,)\s*Device\s+error="([a-z_]+)"', caseSensitive: false);

  /// Read from [res]; null when it is not such an answer.
  static DeviceRefusal? of(http.Response res) {
    if (res.statusCode != 401) return null;
    return switch (_challenge.firstMatch(res.headers['www-authenticate'] ?? '')?.group(1)) {
      'invalid_proof' => invalidProof,
      'invalid_token' => unknownToken,
      'device_cancelled' => cancelled,
      _ => null,
    };
  }
}

/// Signs the proof with the presence key in the keystore (protocol 1.1): it needs no prompt, which a proof on every HTTP call could not have. The approval key never signs a proof.
class KeystoreDeviceProofSigner implements DeviceProofSigner {
  KeystoreDeviceProofSigner({
    required this.keys,
    required this.enrollment,
    DateTime Function()? clock,
    Random? random,
  })  : _clock = clock ?? DateTime.now,
        _random = random ?? Random.secure();

  final DeviceKeyStore keys;
  final EnrollmentStore enrollment;
  final DateTime Function() _clock;
  final Random _random;
  // One entry is enough: the key that signs for the current device token. A new enrollment has a new token and replaces it.
  String? _cachedToken;
  PromptFreeKey? _cachedKey;

  static String _b64(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');

  @override
  Future<Map<String, String>> headers(String method, Uri url, String deviceToken) async {
    // The kid is cached by device token (a new enrollment has a new token), so the record is not decoded on every call.
    var key = _cachedToken == deviceToken ? _cachedKey : null;
    if (key == null) {
      final record = await enrollment.read();
      // The one rule for which key signs without a prompt (two-key record, single-key record, or the old alias of an install from before the two keys).
      if (record != null) {
        key = PromptFreeKey.of(record);
        if (record.deviceToken == deviceToken) {
          _cachedToken = deviceToken;
          _cachedKey = key;
        }
      }
    }
    // No record means no device key to prove with: a configured signer never silently falls back to the bearer token alone.
    if (key == null) throw StateError('this install has no device key to prove with');
    final header = {'alg': 'ES256', 'typ': deviceProofType, 'kid': key.kid};
    final payload = {
      'htm': method.toUpperCase(),
      'htu': url.toString(),
      'iat': _clock().toUtc().millisecondsSinceEpoch ~/ 1000,
      'jti': _b64(List<int>.generate(16, (_) => _random.nextInt(256))),
      'ath': _b64(sha256.convert(utf8.encode(deviceToken)).bytes),
    };
    final input = '${_b64(utf8.encode(jsonEncode(header)))}.${_b64(utf8.encode(jsonEncode(payload)))}';
    final signature = await key.sign(keys, Uint8List.fromList(utf8.encode(input)));
    if (signature.length != 64) {
      throw StateError('the keystore returned a ${signature.length}-byte signature, expected r||s of 64');
    }
    return {deviceProofHeader: '$input.${_b64(signature)}'};
  }
}
