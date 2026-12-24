part of '../consent_request.dart';

const _fiatMembers = {'amount': null, 'currency': null};
const _assetMembers = {'id': null, 'symbol': null, 'decimals': null};
const _limitsMembers = {'per_transaction_eur': null, 'per_day_eur': null};

/// The members of `authorization_details` this app draws, for each type: those of the schemas in `packages/consent-protocol/schemas`, at every depth (a test
/// compares the two). A map holds the members of an object, a list the one shape of its items, and null a plain value.
///
/// The details are signed exactly as they came (rule 1). A member that is not here would be signed without being shown, so it makes the request one that
/// cannot be approved. To add one, draw it first.
const Map<String, Map<String, Object?>> knownDetailMembers = {
  'biatec_transaction': {
    'type': null,
    'network': null,
    'group_hash': null,
    'sender': null,
    'transfers': [
      {
        'receiver': null,
        'asset': _assetMembers,
        'amount': null,
        'fiat_value': _fiatMembers,
      }
    ],
    'applications': [
      {'id': null, 'trusted': null}
    ],
    'value_known': null,
    'fiat_value': _fiatMembers,
    'origin': null,
  },
  'biatec_limits_change': {
    'type': null,
    'current_limits': _limitsMembers,
    'requested_limits': _limitsMembers,
    'request_hash': null,
  },
  'biatec_payment': {
    'type': null,
    'instructed_amount': {'amount': null, 'currency': null},
    'creditor_name': null,
    'creditor_account': {'iban': null, 'identification': null, 'scheme': null},
    'remittance': null,
    'execution_date': null,
    'origin': null,
  },
  'biatec_login': {
    'type': null,
    'context': {'ip': null, 'location': null, 'user_agent': null},
    'origin': null,
  },
  'biatec_action': {
    'type': null,
    'title': null,
    'lines': [
      {'label': null, 'value': null}
    ],
    'origin': null,
  },
};

/// Whether [details], of a type this app knows, holds a member that is not in [knownDetailMembers], at any depth. Names are compared exactly (`Amount` is not
/// `amount`), and a member whose value is null is a member. Not for a transaction of protocol 1.0, which is never approvable: its members are not listed.
bool _hasUnknownMember(Map<String, Object?> details) {
  final members = knownDetailMembers[details['type']];
  if (members == null) return false;
  if (details['type'] == 'biatec_transaction' &&
      !details.containsKey('transfers')) {
    return false;
  }
  return _hasOther(details, members);
}

bool _hasOther(Object? value, Object? shape) {
  if (shape is Map && value is Map) {
    return value.entries
        .any((e) => !shape.containsKey(e.key) || _hasOther(e.value, shape[e.key]));
  }
  if (shape is List && value is List) {
    return value.any((item) => _hasOther(item, shape.single));
  }
  // Another kind of value than expected is the parsers' to refuse.
  return false;
}
