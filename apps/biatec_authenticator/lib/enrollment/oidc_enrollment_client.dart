import 'dart:convert';

import 'package:http/http.dart' as http;

import '../approvals/unix_time.dart';
import '../integrity/attestation.dart';
import '../keys/device_key_store.dart';
import '../security/device_proof.dart';
import '../security/pinning/pinned_http.dart';
import 'enrollment_proof.dart';
import 'enrollment_state.dart';
import 'onboarding_texts.dart';

/// The messages of this client are made in English: the screens recognise them by that text and show them in their language (`OnboardingTexts.message`).
const _en = OnboardingTexts.en;

class EnrollmentException implements Exception {
  const EnrollmentException(this.message,
      {this.code,
      this.status,
      this.recoveryCodeSent = false,
      this.refusal,
      this.notReached = false,
      this.keyUnavailable = false});
  final String message;

  /// The HTTP status, when the server answered.
  final int? status;

  /// The login is too old for an enrollment: `401 insufficient_user_authentication` (RFC 9470). The app signs in again, once.
  bool get isStaleLogin => code == 'insufficient_user_authentication';

  /// `403 invalid_recovery_code`: the recovery code at enrollment is wrong.
  bool get isWrongRecoveryCode => code == 'invalid_recovery_code';

  /// A recovery code was part of the request that was refused.
  final bool recoveryCodeSent;

  /// `429 too_many_attempts` for a request that carried a recovery code: too many wrong codes, activation by recovery code is locked for a while. Any other 429 (a rate limit, too many open challenges) is not this.
  bool get isRecoveryLocked =>
      recoveryCodeSent && status == 429 && code == 'too_many_attempts';

  /// The server's `error` member (machine readable), when it sent one: `invalid_challenge` and `invalid_proof` are the ones the app acts on.
  final String? code;

  /// Why Biatec OIDC refused a call made with the device token, when it said so.
  final DeviceRefusal? refusal;

  /// Biatec OIDC gave no answer: it could not be reached, or its connection was not trusted. The message says which.
  final bool notReached;

  /// A device call was not sent, because the device key could not sign its proof.
  final bool keyUnavailable;
  @override
  String toString() => message;
}

/// `POST /devices` against Biatec OIDC (the mock in development).
class OidcEnrollmentClient {
  OidcEnrollmentClient(
      {required this.baseUrl, http.Client? client, required this.proof})
      : _client = client ?? PinnedHttp.clientFor(baseUrl);

  final String baseUrl;
  final http.Client _client;

  /// Adds the proof of possession of the device key to every call made with the device token (BCHAT-076).
  final DeviceProofSigner proof;

  /// Enrolls the two keys of [keys] with the enrollment [proofs]. [loginToken] comes from a fresh full login (rule 7).
  /// [recoveryCode] activates the new device at once (`activation: {kind: recovery_code, code}`). Naming an active device's kid does not (T-242: it proves nothing), so there is no such argument.
  Future<EnrollmentRecord> enroll({
    required DeviceKey key,
    DeviceKey? presenceKey,
    EnrollmentProofs? proofs,
    required String loginToken,
    String? recoveryCode,
    String? name,
    String? challenge,
    AttestationToken? platformAttestation,
  }) async {
    final http.Response res;
    try {
      res = await _client.post(
        Uri.parse('$baseUrl/devices'),
        headers: {
          'Authorization': 'Bearer $loginToken',
          'Content-Type': 'application/json',
        },
        body: jsonEncode({
          'kid': key.kid,
          'public_key': key.toJwk(),
          // Two-key mode (protocol 1.1): the second key and the proof of possession of both. The approval proof is signed by the approval key, the presence proof by the presence key, over the same payload and the server's nonce.
          if (presenceKey != null && proofs != null) ...{
            'presence_kid': presenceKey.kid,
            'presence_public_key': presenceKey.toJwk(),
            'approval_proof': proofs.approvalProof,
            'presence_proof': proofs.presenceProof,
          },
          if (recoveryCode != null)
            'activation': {'kind': 'recovery_code', 'code': recoveryCode},
          if (name != null) 'name': name,
          // The platform's proof that this is the real app on a real device, bound to the nonce Biatec OIDC gave. Sent only when there is one: a missing proof is not replaced by a made-up one.
          if (platformAttestation != null && challenge != null) ...{
            'attestation_challenge': challenge,
            'platform_attestation': _attestationJson(platformAttestation),
          },
        }),
      );
    } on PinningException catch (e) {
      throw EnrollmentException(e.message, notReached: true);
    } on Object catch (e) {
      throw EnrollmentException(_en.text('msgUnreachable', {'why': e}),
          notReached: true);
    }
    return parseResponse(res.statusCode, res.body,
        twoKeys: presenceKey != null, recoverySent: recoveryCode != null);
  }

  static Map<String, Object?> _attestationJson(AttestationToken t) => {
        'kind': t.kind,
        'token': t.token,
        if (t.keyId != null) 'key_id': t.keyId,
      };

  /// A single-use nonce for a platform attestation, from a fresh login (enrollment) or with the device token (refresh). Null when Biatec OIDC does not offer one: the enrollment then goes without an attestation. An enrollment that did not reach Biatec OIDC throws ([EnrollmentException.notReached]), so the user is told about the connection and not about the server; a refresh is quiet and gives null.
  Future<String?> requestChallenge(
      {String? loginToken, String? deviceToken}) async {
    if (loginToken == null && deviceToken == null) return null;
    const path = '/devices/challenge';
    try {
      final http.Response res;
      if (loginToken == null) {
        res = await _deviceCall('POST', path, deviceToken!);
      } else {
        try {
          res = await _client.post(Uri.parse('$baseUrl$path'),
              headers: {'Authorization': 'Bearer $loginToken'});
        } on PinningException catch (e) {
          throw EnrollmentException(e.message, notReached: true);
        } on Object catch (e) {
          throw EnrollmentException(_en.text('msgUnreachable', {'why': e}),
              notReached: true);
        }
      }
      if (res.statusCode == 401) {
        // A login that is too old is not "no challenge": the app signs in again.
        final json = _decodeObject(res.body, res.statusCode);
        if (json['error'] == 'insufficient_user_authentication') {
          throw EnrollmentException('The sign-in is too old (401).',
              code: 'insufficient_user_authentication', status: 401);
        }
      }
      if (res.statusCode != 200) return null;
      final nonce = _decodeObject(res.body, res.statusCode)['nonce'];
      return nonce is String && nonce.isNotEmpty && nonce.length <= 512
          ? nonce
          : null;
    } on EnrollmentException catch (e) {
      if (e.isStaleLogin || (loginToken != null && e.notReached)) rethrow;
      return null;
    } on Object {
      return null;
    }
  }

  /// Sends a new platform attestation for an enrolled device. Returns when Biatec OIDC wants the next one, or null when it was not accepted.
  Future<DateTime?> refreshAttestation({
    required String deviceToken,
    required String challenge,
    required AttestationToken platformAttestation,
  }) async {
    try {
      final res = await _deviceCall('PUT', '/devices/attestation', deviceToken, {
        'attestation_challenge': challenge,
        'platform_attestation': _attestationJson(platformAttestation),
      });
      if (res.statusCode != 200) return null;
      return _refreshAfter(_decodeObject(res.body, res.statusCode));
    } on Object {
      return null;
    }
  }

  static DateTime? _refreshAfter(Map<String, Object?> json) {
    final v = json['attestation_refresh_after'];
    return v is num ? unixTimeOf(v) : null;
  }

  static EnrollmentRecord parseResponse(int status, String body,
      {bool twoKeys = true, bool recoverySent = false}) {
    final json = _decodeObject(body, status);
    if (status != 201) {
      final detail = json['error_description'] ?? json['error'] ?? 'error';
      final code = json['error'];
      throw EnrollmentException(
          _en.text('msgRefused', {'status': status, 'detail': detail}),
          code: code is String ? code : null,
          status: status,
          recoveryCodeSent: recoverySent);
    }
    // The recovery code is deliberately not read here: rule 7 issues it only
    // once the device is active, through [requestRecoveryCode].
    final activeAt = json['active_at'];
    final token = json['device_token'];
    final kid = json['kid'];
    final attestation = json['attestation'];
    final presenceKid = json['presence_kid'];
    final presenceAttestation = json['presence_attestation'];
    if (twoKeys && (presenceKid is! String || presenceAttestation is! String)) {
      throw EnrollmentException(_en.text('msgBothKeys'));
    }
    // Whether the device is active is read from this time, so one that is out of range is not guessed at.
    if (activeAt is! num ||
        !isUnixTime(activeAt) ||
        token is! String ||
        kid is! String ||
        (attestation != null && attestation is! String)) {
      throw EnrollmentException(_en.text('msgMalformed'));
    }
    return EnrollmentRecord(
      kid: kid,
      deviceToken: token,
      attestation: attestation as String?,
      presenceKid: presenceKid is String ? presenceKid : null,
      presenceAttestation:
          presenceAttestation is String ? presenceAttestation : null,
      // The mock reports epoch seconds.
      activeAt: unixTimeOf(activeAt),
      attestationRefreshAfter: _refreshAfter(json),
    );
  }

  static Map<String, Object?> _decodeObject(String body, int status) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) return decoded.cast<String, Object?>();
    } on Object {
      // Falls through to the error below.
    }
    throw EnrollmentException(_en.text('msgUnexpected', {'status': status}));
  }

  /// Every call of this client that is made with the device token. The proof is made here, for this one request.
  Future<http.Response> _deviceCall(
      String method, String path, String deviceToken,
      [Map<String, Object?>? json]) async {
    final request = http.Request(method, Uri.parse('$baseUrl$path'));
    if (json != null) request.body = jsonEncode(json);
    try {
      request.headers.addAll(await deviceCallHeaders(
          proof, method, request.url, deviceToken, {
        if (json != null) 'Content-Type': 'application/json',
      }));
    } on Object {
      throw EnrollmentException(_en.text('msgDeviceKeyUnavailable'),
          keyUnavailable: true);
    }
    final http.Response res;
    try {
      res = await http.Response.fromStream(await _client.send(request));
    } on PinningException catch (e) {
      throw EnrollmentException(e.message);
    } on Object catch (e) {
      throw EnrollmentException(_en.text('msgUnreachable', {'why': e}));
    }
    final refusal = DeviceRefusal.of(res);
    if (refusal == null) return res;
    throw EnrollmentException(
        _en.text(refusal == DeviceRefusal.invalidProof
            ? 'msgDeviceProofRefused'
            : 'msgDeviceUnknown'),
        status: res.statusCode,
        refusal: refusal);
  }

  /// Asks for the one-time recovery code. The server refuses while the device
  /// is still inactive (rule 7), so this is only called once it is active.
  Future<String> requestRecoveryCode(String deviceToken) async {
    final res = await _deviceCall('POST', '/devices/recovery-code', deviceToken);
    final json = _decodeObject(res.body, res.statusCode);
    final code = json['recovery_code'];
    if (res.statusCode != 200 || code is! String || code.isEmpty) {
      final detail = json['error_description'] ?? json['error'] ?? 'error';
      throw EnrollmentException(_en.text('msgRecoveryUnavailable',
          {'status': res.statusCode, 'detail': detail}));
    }
    return code;
  }

  /// Tells the server the user saved the code, so it is never issued again.
  Future<void> acknowledgeRecoveryCode(String deviceToken) async {
    final res =
        await _deviceCall('POST', '/devices/recovery-code/ack', deviceToken);
    if (res.statusCode != 200) {
      throw EnrollmentException(
          _en.text('msgRecoveryAckFailed', {'status': res.statusCode}));
    }
  }
}
