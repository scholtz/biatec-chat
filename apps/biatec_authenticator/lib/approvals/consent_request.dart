import 'dart:convert';
import 'dart:ui' show Locale;

import 'package:crypto/crypto.dart';

import '../clients/client_rules.dart';
import '../l10n/formats.dart';
import '../text/text_rules.dart';
import 'approval_texts.dart';
import 'jcs.dart';
import 'models/transfer_models.dart';
import 'unix_time.dart';

export 'models/transfer_models.dart' hide decimalText, shownText;

part 'models/known_members.dart';
part 'models/relying_party_models.dart';

/// The consent request object fetched from Biatec OIDC
/// (`schemas/consent-request.schema.json`). It never carries the binding code.
///
/// The card is rendered from this object only, and the receipt signs
/// [authorizationDetails] exactly as fetched (rule 1: what you see is what you
/// sign), so the raw JSON is kept alongside the parsed view.
class ConsentRequest {
  ConsentRequest._({
    required this.json,
    required this.authReqId,
    required this.entry,
    required this.authorizationDetails,
    required this.client,
    required this.bindingMessage,
    required this.expiry,
    required this.boundHash,
    required this.origin,
    required this.sub,
    required this.relyingParties,
  });

  /// The object as received.
  final Map<String, Object?> json;

  final String authReqId;

  /// `step-up` or `direct`.
  final String entry;

  /// Exactly one authorization detail, as received.
  final List<Object?> authorizationDetails;

  final ConsentClient client;

  /// Client text to render, or the empty string. Biatec OIDC sends the empty
  /// string for unverified clients; the app also never renders it for them.
  final String bindingMessage;

  /// Unix seconds.
  final int expiry;
  final String boundHash;

  /// The request's `origin`. Empty when the server had none, which only a relying-party request (protocol 1.2) can have.
  final String origin;
  final String sub;

  /// `AppConfig.relyingPartiesEnabled`: the payment, login and action types are shown. Off, a request of one of them is an [UnsupportedDetail]: it cannot be shown or approved.
  final bool relyingParties;

  DateTime get expiresAt => unixTime(expiry);

  /// Whether the card can show this request in full: a protocol 1.1 request
  /// (transfers, applications, value) or a relying-party request of protocol 1.2 whose
  /// text passed the text rules. A 1.0 request, or any request whose
  /// client or detail is of the 1.0 shape, an unknown type or a request that fails its schema is refused and never approvable. Nor is an [UnshownDetail].
  bool get isShowable {
    if (client.legacy) return false;
    final d = detail;
    return d is LimitsChangeDetail ||
        d is RelyingPartyDetail ||
        (d is TransactionDetail && !d.isLegacy);
  }

  bool isExpired(DateTime now) => !expiresAt.isAfter(now);

  /// A receipt's `remember` holds at most this many application ids (the schema's `maxItems`).
  static const maxRemembered = 16;

  /// Every application of this request that could be offered, before the cap: untrusted, id 1 or more (0 is an application creation, never trusted), and listed once (a verifier refuses an id
  /// that is ambiguous). A 1.0 request offers none.
  late final List<ApplicationEntry> _offerable = () {
    final d = detail;
    if (!isShowable || d is! TransactionDetail) return const <ApplicationEntry>[];
    final apps = d.group!.applications;
    return [
      for (final a in apps)
        if (!a.trusted &&
            (int.tryParse(a.id) ?? 0) >= 1 &&
            apps.where((o) => o.id == a.id).length == 1)
          a
    ];
  }();

  /// What the card offers to trust ("don't ask again"): at most [maxRemembered] applications. Computed once.
  late final List<ApplicationEntry> rememberable =
      _offerable.length <= maxRemembered
          ? _offerable
          : _offerable.sublist(0, maxRemembered);

  /// More applications could be trusted than the card offers (the cap); the card says so.
  bool get rememberableTruncated => _offerable.length > maxRemembered;

  /// Whether [a] is one the card offers to trust.
  bool canRemember(ApplicationEntry a) => rememberable.any((o) => o.id == a.id);

  /// The single detail, parsed for display. A relying-party request is also checked as a whole (spec 6, 8.4 step 5): a direct request, no binding message, a linked client and an
  /// `origin` equal to the one inside the details; one that is not is an [UnsupportedDetail].
  ///
  /// The details are signed as they came, so a wallet request of which any part would not be on the card is an [UnshownDetail]: not approvable, and still deniable.
  late final AuthorizationDetail detail = _detailOf();

  /// The hash a relying-party receipt (1.2) signs, computed by this app from the details; null for a wallet request.
  String? get detailsHash => switch (detail) {
        RelyingPartyDetail(:final detailsHash) => detailsHash,
        UnshownDetail(:final detailsHash) => detailsHash,
        _ => null,
      };

  /// The longest `binding_message`, in code points.
  static const maxBindingMessage = 140;

  AuthorizationDetail _detailOf() {
    final json = (authorizationDetails.single as Map).cast<String, Object?>();
    final AuthorizationDetail d;
    try {
      d = AuthorizationDetail.parse(json, relyingParties: relyingParties);
    } on FormatException catch (e) {
      return UnshownDetail(e.message);
    }
    switch (d) {
      case RelyingPartyDetail(:final detailsHash):
        if (!_fitsRelyingParty(d.origin)) {
          return const UnsupportedDetail('inconsistent request');
        }
        final why = _aroundNotShown();
        return why == null ? d : UnshownDetail(why, detailsHash: detailsHash);
      case UnsupportedDetail():
        // A type this app shows, with a member it does not know. It can be denied when the receipt could be a valid one: the hash is the hash of what came.
        if (relyingParties &&
            _hasUnknownMember(json) &&
            _fitsRelyingParty(json['origin']) &&
            computeDetailsHash(json) == boundHash) {
          return UnshownDetail('unknown member', detailsHash: boundHash);
        }
        return d;
      case UnshownDetail():
        return d;
      case TransactionDetail() || LimitsChangeDetail():
        final why = _aroundNotShown() ?? _whyNotShown(json, d);
        return why == null ? d : UnshownDetail(why);
    }
  }

  /// A relying party's request as a whole: a direct one of a linked client, with no binding message and the origin of its details.
  bool _fitsRelyingParty(Object? inside) =>
      entry == 'direct' &&
      bindingMessage.isEmpty &&
      !client.legacy &&
      client.linked &&
      (inside ?? '') == origin;

  /// What is signed (or named on the card) from outside the details and is not of the form the card shows; null when all of it is. Spec 3.7 lists every signed member.
  String? _aroundNotShown() {
    // A 1.0 request is never approvable, and its client is signed as it came.
    if (!client.legacy) {
      if (!isClientFingerprint(client.fingerprint)) return 'client.fingerprint';
      if (client.domainProven && !isClientDomain(client.domain)) {
        return 'client.domain';
      }
    }
    if (expiry < 0 || expiry > maxUnixSeconds) return 'expiry';
    return null;
  }

  /// What of a wallet request the card would not show, or show wrongly; null when it shows all of it.
  String? _whyNotShown(Map<String, Object?> details, AuthorizationDetail d) {
    if (_hasUnknownMember(details)) return 'unknown member';
    if (d.boundHash != boundHash) {
      return 'bound_hash differs from the detail hash';
    }
    // A wallet request always names its origin; only a relying party's request may have none.
    if (json['origin'] == null || visibleText(origin) != origin) return 'origin';
    // Spec 5 and 15, whether or not it is drawn: the phone does not trust the server to have checked it. Refused and never cleaned, because it is signed as it came.
    if (bindingMessage.isNotEmpty &&
        !isRelyingPartyText(bindingMessage, maxBindingMessage)) {
      return 'binding_message';
    }
    return null;
  }

  /// [ConsentRequest.received], and only a request of which every signed member can be shown: throws [FormatException] for an [UnshownDetail] too.
  factory ConsentRequest.fromJson(Map<String, Object?> json,
      {bool relyingParties = false}) {
    final request =
        ConsentRequest.received(json, relyingParties: relyingParties);
    if (request.detail case UnshownDetail(:final reason)) {
      throw FormatException('consent request: $reason');
    }
    return request;
  }

  /// The request as Biatec OIDC sent it. Throws [FormatException] when no receipt could be made for it (a member of the request itself is missing or
  /// has the wrong type), so it can be neither shown nor decided. A request that can be decided and not shown in full has an [UnshownDetail].
  ///
  /// A member of the request or of `client` that this app does not know is ignored: it is not signed (spec 3.7).
  ///
  /// [relyingParties] says whether the three relying-party types are shown (`AppConfig.relyingPartiesEnabled`); off, they are not approvable.
  factory ConsentRequest.received(Map<String, Object?> json,
      {bool relyingParties = false}) {
    String str(String key) {
      final v = json[key];
      if (v is! String) throw FormatException('consent request: $key');
      return v;
    }

    final details = json['authorization_details'];
    if (details is! List || details.length != 1 || details.single is! Map) {
      throw const FormatException(
          'consent request: exactly one authorization detail is required');
    }
    final expiry = json['expiry'];
    if (expiry is! int) throw const FormatException('consent request: expiry');
    final client = json['client'];
    if (client is! Map) throw const FormatException('consent request: client');
    final request = ConsentRequest._(
      json: json,
      authReqId: str('auth_req_id'),
      entry: str('entry'),
      authorizationDetails: details,
      client: ConsentClient.fromJson(client.cast<String, Object?>()),
      bindingMessage: str('binding_message'),
      expiry: expiry,
      boundHash: str('bound_hash'),
      origin: json['origin'] == null ? '' : str('origin'),
      sub: str('sub'),
      relyingParties: relyingParties,
    );
    try {
      // A string the receipt could not sign must not reach the card.
      canonicalize(json);
    } on ArgumentError catch (e) {
      throw FormatException('consent request: ${e.message}');
    }
    // The hash the app computed itself from the object it renders (spec 3.6), never one copied from the request: a request that states another is refused.
    if (request.detailsHash case final hash? when hash != request.boundHash) {
      throw const FormatException(
          'consent request: bound_hash differs from the detail hash');
    }
    return request;
  }
}

/// The requesting client. Protocol 1.1: `{ fingerprint, domain_proven,
/// domain?, linked }`; only a proven domain says who it is, and nothing here
/// is a name (rule 3). The 1.0 shape (`entity_id`, `verified`, `display_name`)
/// still parses so an old request can be recognised and refused; of it only the
/// `entity_id` is kept, because a deny receipt of a 1.0 request names the client by it, and none of it is ever shown.
class ConsentClient {
  const ConsentClient({
    this.entityId,
    required this.domainProven,
    this.domain,
    this.fingerprint,
    this.linked = false,
    this.legacy = false,
    this.legacyVerified = false,
  });

  /// 1.0 only, signed into a 1.0 receipt and never rendered.
  final String? entityId;

  /// The client proved control of [domain]. A 1.0 client is never proven.
  final bool domainProven;

  /// What was sent as the host of a client that is said to be proven. Not checked: a screen takes [provenDomain].
  final String? domain;
  final String? fingerprint;

  /// The proven ASCII host, or null for a client that is shown as unproven: the one value the name of the client and its icon come from.
  String? get provenDomain => provenDomainOf(domainProven, domain);

  /// This user already linked the client on their phone.
  final bool linked;

  /// A 1.0 client object.
  final bool legacy;

  /// 1.0 only: the `verified` flag, kept because a 1.0 receipt signs the binding message only for such a client. Never rendered.
  final bool legacyVerified;

  /// `xxxx-xxxx-xxxx-xxxx` for the 16 hex characters, otherwise as received.
  String? get fingerprintShown {
    final f = fingerprint;
    if (f == null || f.length != 16) return f;
    return [for (var i = 0; i < 16; i += 4) f.substring(i, i + 4)].join('-');
  }

  factory ConsentClient.fromJson(Map<String, Object?> json) {
    String? opt(String key) {
      final v = json[key];
      if (v != null && v is! String) {
        throw FormatException('consent request: client.$key');
      }
      return v as String?;
    }

    if (json.containsKey('domain_proven')) {
      final proven = json['domain_proven'];
      final linked = json['linked'];
      final fingerprint = json['fingerprint'];
      // Of the right types here; their form is checked with the details ([ConsentRequest.detail]), so a request with a wrong one can still be denied.
      if (proven is! bool || linked is! bool || fingerprint is! String) {
        throw const FormatException('consent request: client');
      }
      final domain = json['domain'];
      return ConsentClient(
        domainProven: proven,
        // No domain claim is taken from a client that did not prove it.
        domain: proven && domain is String ? domain : null,
        fingerprint: fingerprint,
        linked: linked,
      );
    }
    final entityId = json['entity_id'];
    final verified = json['verified'];
    if (entityId is! String || verified is! bool) {
      throw const FormatException('consent request: client');
    }
    return ConsentClient(
      entityId: entityId,
      domainProven: false,
      fingerprint: opt('fingerprint'),
      legacy: true,
      legacyVerified: verified,
    );
  }
}

/// One parsed authorization detail.
sealed class AuthorizationDetail {
  const AuthorizationDetail();

  /// The hash the consent is bound to (`group_hash` or `request_hash`).
  String get boundHash;

  /// An unknown type, a relying-party type of a build that does not have them, or a relying-party detail that fails its schema or the text rules is an [UnsupportedDetail]: nothing of it is
  /// drawn and it cannot be approved. A wallet type that is malformed throws. Members this app does not know are not looked for here (see [ConsentRequest.detail]): the history reads its stored details with this too.
  static AuthorizationDetail parse(Map<String, Object?> json,
      {bool relyingParties = false}) {
    switch (json['type']) {
      case 'biatec_transaction':
        return TransactionDetail.fromJson(json);
      case 'biatec_limits_change':
        return LimitsChangeDetail.fromJson(json);
      case 'biatec_payment' || 'biatec_login' || 'biatec_action':
        if (!relyingParties) return const UnsupportedDetail('not enabled');
        return RelyingPartyDetail.tryParse(json) ??
            const UnsupportedDetail('schema or text rules');
      default:
        return const UnsupportedDetail('unknown type');
    }
  }
}

String _req(Map<String, Object?> json, String key) => shownText(json[key], key);

Map<String, Object?> _obj(Map<String, Object?> json, String key) {
  final v = json[key];
  if (v is! Map) throw FormatException('detail: $key');
  return v.cast<String, Object?>();
}

class TransactionDetail extends AuthorizationDetail {
  const TransactionDetail({
    required this.network,
    required this.groupHash,
    required this.sender,
    this.group,
    this.receiver,
    this.applicationId,
    this.assetId,
    this.assetSymbol,
    this.assetDecimals,
    this.amount,
    this.fiatAmount,
    this.fiatCurrency,
  });

  final String network;
  final String groupHash;
  final String sender;

  /// Protocol 1.1: every transfer and application. Null for a 1.0 detail,
  /// which this app cannot show and therefore refuses.
  final GroupFacts? group;

  // The 1.0 single-transfer members.
  final String? receiver;
  final int? applicationId;
  final String? assetId;
  final String? assetSymbol;
  final int? assetDecimals;
  final String? amount;
  final String? fiatAmount;
  final String? fiatCurrency;

  /// A 1.0 detail: no `transfers`.
  bool get isLegacy => group == null;

  @override
  String get boundHash => groupHash;

  /// The amount line for lists and history, in the device's language.
  String get headline => headlineIn(null);

  /// The amount line in the language of [locale] (the device's when null).
  String headlineIn(Locale? locale) {
    final g = group;
    if (g == null) return amountWithUnit(amount!, assetSymbol!, locale);
    if (g.transfers.length == 1) {
      final t = g.transfers.single;
      return amountWithUnit(t.amount, t.asset.symbol, locale);
    }
    final texts = ApprovalTexts.of(locale);
    if (g.transfers.isEmpty) return texts.text('noTransfers');
    return texts.count('transfers', g.transfers.length);
  }

  /// The value line: the group total, or "Value unknown", in the device's language.
  String get valueText => valueTextIn(null);

  /// The value line in the language of [locale] (the device's when null).
  String valueTextIn(Locale? locale) {
    final g = group;
    if (g == null) return amountWithUnit(fiatAmount!, fiatCurrency!, locale);
    return g.valueKnown
        ? g.total!.textIn(locale)
        : ApprovalTexts.of(locale).text('valueUnknown');
  }

  factory TransactionDetail.fromJson(Map<String, Object?> json) {
    if (json.containsKey('transfers')) {
      return TransactionDetail(
        network: _req(json, 'network'),
        groupHash: _req(json, 'group_hash'),
        sender: _req(json, 'sender'),
        group: GroupFacts.fromJson(json),
      );
    }
    final asset = _obj(json, 'asset');
    final fiat = _obj(json, 'fiat_value');
    final receiver = json['receiver'];
    final app = json['application_id'];
    final decimals = asset['decimals'];
    if ((receiver != null && (receiver is! String || receiver.isEmpty)) ||
        (app != null && app is! int) ||
        decimals is! int) {
      throw const FormatException('detail: receiver, application or asset');
    }
    return TransactionDetail(
      network: _req(json, 'network'),
      groupHash: _req(json, 'group_hash'),
      sender: _req(json, 'sender'),
      receiver: receiver as String?,
      applicationId: app as int?,
      assetId: _req(asset, 'id'),
      assetSymbol: _req(asset, 'symbol'),
      assetDecimals: decimals,
      amount: _req(json, 'amount'),
      fiatAmount: _req(fiat, 'amount'),
      fiatCurrency: _req(fiat, 'currency'),
    );
  }
}

class Limits {
  const Limits({required this.perTransactionEur, required this.perDayEur});
  final String perTransactionEur;
  final String perDayEur;

  factory Limits.fromJson(Map<String, Object?> json) => Limits(
        perTransactionEur:
            decimalText(json['per_transaction_eur'], 'per_transaction_eur'),
        perDayEur: decimalText(json['per_day_eur'], 'per_day_eur'),
      );
}

class LimitsChangeDetail extends AuthorizationDetail {
  const LimitsChangeDetail({
    required this.current,
    required this.requested,
    required this.requestHash,
  });

  final Limits current;
  final Limits requested;
  final String requestHash;

  @override
  String get boundHash => requestHash;

  factory LimitsChangeDetail.fromJson(Map<String, Object?> json) =>
      LimitsChangeDetail(
        current: Limits.fromJson(_obj(json, 'current_limits')),
        requested: Limits.fromJson(_obj(json, 'requested_limits')),
        requestHash: _req(json, 'request_hash'),
      );
}
