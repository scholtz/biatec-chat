/// Persisted result of a successful enrollment.
class EnrollmentRecord {
  const EnrollmentRecord({
    required this.kid,
    required this.deviceToken,
    required this.activeAt,
    this.attestation,
    this.presenceKid,
    this.presenceAttestation,
    this.recoveryCodeShown = false,
    this.attestationRefreshAfter,
    this.pairingCode,
    this.refused = false,
  });

  final String kid;

  /// Opaque token that authenticates this device to Biatec OIDC.
  final String deviceToken;

  /// When the device becomes active (a time in the past means active).
  final DateTime activeAt;

  /// Biatec OIDC's attestation JWS binding this device key, returned at
  /// enrollment and presented again in every consent receipt (rule 6). Null
  /// for records saved before it was kept; such a device must re-enroll to
  /// approve.
  final String? attestation;

  /// The presence key (protocol 1.1: the second device key, usable without a prompt) and its attestation. [kid] and [attestation] are the approval key's. Null for a record saved before the two keys: such an install has only the one unprotected key and must enroll again (no silent migration).
  final String? presenceKid;
  final String? presenceAttestation;

  /// Both keys are enrolled. A record without them is not usable: the device enrolls again.
  bool get hasTwoKeys => presenceKid != null && presenceAttestation != null;

  /// Whether the user has confirmed saving the recovery code. The code itself
  /// is never part of the record: the server issues it only once the device is
  /// active (rule 7) and the app holds it in memory while it is on screen.
  final bool recoveryCodeShown;

  /// When Biatec OIDC wants the platform attestation (Play Integrity, App Attest) sent again, or null for a device enrolled without one.
  final DateTime? attestationRefreshAfter;

  /// The six digit pairing code this device computed from its own two keys and the enrollment nonce (spec 8.3), shown while the device waits for another device to activate it. Not a secret, and null for a device that was not enrolled to wait for an approval.
  final String? pairingCode;

  /// Biatec OIDC last said it does not know this device's token (it may have been cancelled). Kept across restarts, so the waiting time that runs out on this
  /// device's own clock does not make it look active. Taken back when Biatec OIDC lists the device again.
  final bool refused;

  EnrollmentRecord copyWith(
          {bool? recoveryCodeShown,
          DateTime? attestationRefreshAfter,
          DateTime? activeAt,
          String? pairingCode,
          bool? refused}) =>
      EnrollmentRecord(
        kid: kid,
        deviceToken: deviceToken,
        activeAt: activeAt ?? this.activeAt,
        attestation: attestation,
        presenceKid: presenceKid,
        presenceAttestation: presenceAttestation,
        recoveryCodeShown: recoveryCodeShown ?? this.recoveryCodeShown,
        attestationRefreshAfter:
            attestationRefreshAfter ?? this.attestationRefreshAfter,
        pairingCode: pairingCode ?? this.pairingCode,
        refused: refused ?? this.refused,
      );

  EnrollmentRecord withCodeShown() => copyWith(recoveryCodeShown: true);

  EnrollmentRecord withAttestationRefreshAfter(DateTime when) =>
      copyWith(attestationRefreshAfter: when);

  Map<String, Object?> toJson() => {
        'kid': kid,
        'device_token': deviceToken,
        'active_at': activeAt.toUtc().millisecondsSinceEpoch,
        if (attestation != null) 'attestation': attestation,
        if (presenceKid != null) 'presence_kid': presenceKid,
        if (presenceAttestation != null)
          'presence_attestation': presenceAttestation,
        'recovery_code_shown': recoveryCodeShown,
        if (attestationRefreshAfter != null)
          'attestation_refresh_after':
              attestationRefreshAfter!.toUtc().millisecondsSinceEpoch,
        if (pairingCode != null) 'pairing_code': pairingCode,
        if (refused) 'refused': true,
      };

  factory EnrollmentRecord.fromJson(Map<String, Object?> json) =>
      EnrollmentRecord(
        kid: json['kid'] as String,
        deviceToken: json['device_token'] as String,
        activeAt: DateTime.fromMillisecondsSinceEpoch(json['active_at'] as int,
            isUtc: true),
        attestation: json['attestation'] as String?,
        presenceKid: json['presence_kid'] as String?,
        presenceAttestation: json['presence_attestation'] as String?,
        recoveryCodeShown: json['recovery_code_shown'] as bool? ?? false,
        attestationRefreshAfter: json['attestation_refresh_after'] is int
            ? DateTime.fromMillisecondsSinceEpoch(
                json['attestation_refresh_after'] as int,
                isUtc: true)
            : null,
        pairingCode: json['pairing_code'] as String?,
        refused: json['refused'] == true,
      );
}

/// Where the enrollment flow stands.
enum EnrollmentPhase {
  /// No device key or enrollment yet.
  notEnrolled,

  /// Generating the hardware key.
  generatingKey,

  /// Calling Biatec OIDC.
  enrolling,

  /// Enrolled, but inactive during the 24 h delay (rule 7), or not recognised by Biatec OIDC ([EnrollmentRecord.refused]).
  inactive,

  /// Active; the recovery code has not been shown yet.
  activeRecoveryPending,

  /// Active and nothing left to show.
  active,

  /// The last attempt failed; [EnrollmentState.error] says why.
  failed,
}

class EnrollmentState {
  const EnrollmentState(this.phase, {this.record, this.error, this.notice});

  final EnrollmentPhase phase;
  final EnrollmentRecord? record;
  final String? error;

  /// What the app is doing that the user should know (not an error): "Confirming again..." when the biometric prompt is asked a second time.
  final String? notice;

  static const notEnrolled = EnrollmentState(EnrollmentPhase.notEnrolled);

  /// The state a stored [record] means at time [now].
  static EnrollmentState fromRecord(EnrollmentRecord record, DateTime now,
      {String? error}) {
    if (record.refused || record.activeAt.isAfter(now)) {
      return EnrollmentState(EnrollmentPhase.inactive,
          record: record, error: error);
    }
    return EnrollmentState(
      record.recoveryCodeShown
          ? EnrollmentPhase.active
          : EnrollmentPhase.activeRecoveryPending,
      record: record,
      error: error,
    );
  }

  /// Time left until activation, or zero.
  Duration remaining(DateTime now) {
    final at = record?.activeAt;
    if (at == null || !at.isAfter(now)) return Duration.zero;
    return at.difference(now);
  }
}
