// T-280 (BCHAT-077, BCHAT-071): what is signed is what the card shows. A request with anything in its details that the card does not show can be denied, never approved.
import 'dart:convert';
import 'dart:io';

import 'package:biatec_authenticator/approvals/approval_card.dart';
import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_controller.dart';
import 'package:biatec_authenticator/approvals/approval_screen.dart';
import 'package:biatec_authenticator/approvals/consent_request.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/approvals/jcs.dart';
import 'package:biatec_authenticator/approvals/models/link_request.dart';
import 'package:biatec_authenticator/approvals/pending_screen.dart';
import 'package:biatec_authenticator/approvals/receipt.dart';
import 'package:biatec_authenticator/clients/service_identity.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

import '../security/fake_proof.dart';
import 'approval_test.dart' show Harness, vectorRequest, vectorRequest10;
import 'rp_support.dart' show RpRig, copyOf, rpRequest, withDetail;
import 'support.dart';

const _transfer = 'stepup-transaction-approve';
const _limits = 'stepup-limits-change-approve';

typedef _Change = void Function(Map<String, Object?>);

const _schemas = '../../packages/consent-protocol/schemas';

Map<String, Object?> _schema(String file) =>
    (jsonDecode(File('$_schemas/$file').readAsStringSync()) as Map).cast();

/// The members a schema describes, in the form of [knownDetailMembers].
Object? _membersOf(Map<String, Object?> node, String file) {
  if (node[r'$ref'] case final String ref) {
    final [name, ...pointer] = ref.split('#');
    final target = name.isEmpty ? file : name;
    Object? at = _schema(target);
    for (final step in pointer.join().split('/').where((s) => s.isNotEmpty)) {
      at = (at as Map)[step];
    }
    return _membersOf((at as Map).cast(), target);
  }
  if (node['oneOf'] case final List branches) {
    return {
      for (final b in branches)
        ...(_membersOf((b as Map).cast(), file) as Map)
    };
  }
  if (node['items'] case final Map items) {
    return [_membersOf(items.cast(), file)];
  }
  if (node['properties'] case final Map properties) {
    expect(node['additionalProperties'], isFalse, reason: file);
    return {
      for (final e in properties.entries)
        e.key: _membersOf((e.value as Map).cast(), file)
    };
  }
  return null;
}

/// Every object inside [value], with its path.
Iterable<(String, Map)> _objects(Object? value, [String path = 'details']) sync* {
  if (value is Map) {
    yield (path, value);
    for (final e in value.entries) {
      yield* _objects(e.value, '$path.${e.key}');
    }
  } else if (value is List) {
    for (var i = 0; i < value.length; i++) {
      yield* _objects(value[i], '$path[$i]');
    }
  }
}

Map<String, Object?> _detailOf(Map<String, Object?> request) =>
    ((request['authorization_details'] as List).single as Map).cast();

/// [request] is refused by the strict form, cannot be approved, and can be denied with exactly the details that came.
void _onlyDeniable(Map<String, Object?> request, String reason,
    {bool relyingParties = false}) {
  expect(() => ConsentRequest.fromJson(request, relyingParties: relyingParties),
      throwsFormatException,
      reason: reason);
  final r = ConsentRequest.received(request, relyingParties: relyingParties);
  expect(r.detail, isA<UnshownDetail>(), reason: reason);
  expect(r.isShowable, isFalse, reason: reason);
  expect(() => signedObject(r, code: '483920', decision: Decision.approve),
      throwsStateError,
      reason: reason);
  final denied = signedObject(r, code: '', decision: Decision.deny);
  expect(canonicalize(denied['authorization_details']),
      canonicalize(request['authorization_details']),
      reason: reason);
  expect(denied['binding_message'], request['binding_message'], reason: reason);
}

void main() {
  test('the members the app knows are those of the schemas, at every depth', () {
    final fromSchemas = {
      for (final (type, file, ref) in [
        ('biatec_transaction', 'transaction', r'#/$defs/v1_1'),
        ('biatec_limits_change', 'limits-change', '#'),
        ('biatec_payment', 'payment', '#'),
        ('biatec_login', 'login', '#'),
        ('biatec_action', 'action', '#'),
      ])
        type: _membersOf(
            {r'$ref': ref}, 'authorization-details-$file.schema.json')
    };
    expect(knownDetailMembers, fromSchemas);
  });

  test('every request of the 1.1 and 1.2 vectors is shown in full', () {
    var n = 0;
    for (final (file, rp) in [('receipts.json', false), ('receipts-1.2.json', true)]) {
      for (final v in vectors(file)) {
        final request = (v['request'] as Map).cast<String, Object?>();
        final r = ConsentRequest.fromJson(request, relyingParties: rp);
        expect(r.isShowable, isTrue, reason: '${v['name']}');
        n++;
      }
    }
    expect(n, greaterThan(15));
  });

  group('a member the app does not know (BCHAT-077)', () {
    for (final (name, rp) in [
      (_transfer, false),
      (_limits, false),
      ('payment-approve', true),
      ('payment-account-identification-approve', true),
      ('login-approve', true),
      ('action-approve', true),
    ]) {
      test('$name: at any depth, whatever its value, it is not approvable and can be denied', () {
        final good = rp ? rpRequest(name) : vectorRequest(name);
        final places = _objects(_detailOf(good)).map((o) => o.$1).toList();
        expect(places.length, greaterThan(name == 'login-approve' ? 1 : 2));
        for (final place in places) {
          for (final (key, value) in <(String, Object?)>[
            ('rekey_to', 'AAAA'),
            ('note', null),
            ('Type', 'biatec_login'), // names are compared exactly
            ('amount ', '1'),
            ('extra', {'type': 'x'}),
          ]) {
            final bad = copyOf(good);
            _objects(_detailOf(bad)).firstWhere((o) => o.$1 == place).$2[key] = value;
            if (rp) bad['bound_hash'] = computeDetailsHash(_detailOf(bad));
            _onlyDeniable(bad, '$place: $key', relyingParties: rp);
          }
        }
      });
    }

    test('members of protocol 1.0 beside those of 1.1 are not known either', () {
      _onlyDeniable(withDetail(vectorRequest(_transfer), (d) => d['amount'] = '1'), 'amount');
      _onlyDeniable(withDetail(vectorRequest(_transfer), (d) => d['receiver'] = 'X'), 'receiver');
    });

    test('in the request or the client it is ignored: that is not signed', () {
      final request = copyOf(vectorRequest(_transfer))..['queue_position'] = 3;
      (request['client'] as Map)['category'] = 'bank';
      final r = ConsentRequest.fromJson(request);
      expect(r.isShowable, isTrue);
      expect(
          canonicalize(signedObject(r, code: '1', decision: Decision.approve)),
          canonicalize(signedObject(ConsentRequest.fromJson(vectorRequest(_transfer)),
              code: '1', decision: Decision.approve)));
    });

    test('a name that comes twice in the JSON: what is shown is what is signed', () async {
      final request = vectorRequest(_transfer);
      final receiver = ((_detailOf(request)['transfers'] as List).single as Map)['receiver'];
      final body = jsonEncode(request)
          .replaceFirst('"receiver":', '"receiver":"HIDDEN","receiver":');
      expect(body, contains('HIDDEN'));
      final client = ApprovalClient(proof: const FakeDeviceProof(), 
          baseUrl: 'http://oidc',
          client: MockClient((_) async => http.Response(body, 200)));
      final r = await client.fetch('t', request['auth_req_id'] as String);
      expect((r.detail as TransactionDetail).group!.transfers.single.receiver, receiver);
      expect(jsonEncode(signedObject(r, code: '1', decision: Decision.approve)),
          isNot(contains('HIDDEN')));
    });

    test('a relying party\'s request that states another hash cannot be denied either: no receipt over it could be valid', () {
      final bad = withDetail(rpRequest('payment-approve'), (d) => d['fee'] = '1.00');
      expect(ConsentRequest.received(bad, relyingParties: true).detail, isA<UnsupportedDetail>());
    });
  });

  group('a value the schema does not allow', () {
    Map transfer(Map<String, Object?> d) => (d['transfers'] as List).single as Map;
    void untrusted(Map<String, Object?> d) =>
        d['applications'] = [{'id': 7, 'trusted': false}];
    final cases = <(String, String, _Change)>[
      ('a number for the amount', _transfer, (d) => transfer(d)['amount'] = 5000),
      ('an amount that is not a decimal string', _transfer, (d) => transfer(d)['amount'] = '5 000'),
      ('an amount with an exponent', _transfer, (d) => transfer(d)['amount'] = '5e3'),
      ('a number for the receiver', _transfer, (d) => transfer(d)['receiver'] = 1),
      ('no receiver', _transfer, (d) => transfer(d).remove('receiver')),
      ('a receiver with an invisible character', _transfer, (d) => transfer(d)['receiver'] = 'A\u200BB'),
      ('null for the value of a transfer', _transfer, (d) => transfer(d)['fiat_value'] = null),
      ('null for the total', _transfer, (d) => d..['value_known'] = false..['fiat_value'] = null),
      ('a value in another currency', _transfer, (d) => (d['fiat_value'] as Map)['currency'] = 'USD'),
      ('a known value with a transfer that has none', _transfer, (d) => transfer(d).remove('fiat_value')),
      ('a known value with an application that is not trusted', _transfer, untrusted),
      ('a trusted application 0', _transfer, (d) => d['applications'] = [{'id': 0, 'trusted': true}]),
      ('an application id that is a string', _transfer, (d) => d['applications'] = [{'id': '7', 'trusted': true}]),
      ('too many decimals', _transfer, (d) => (transfer(d)['asset'] as Map)['decimals'] = 20),
      ('no transfer and no application', _transfer, (d) => d..['transfers'] = []..['applications'] = []),
      ('17 applications', _transfer, (d) => d['applications'] = [for (var i = 1; i < 18; i++) {'id': i, 'trusted': true}]),
      ('an object for the network', _transfer, (d) => d['network'] = {'name': 'x'}),
      ('a network with a line break', _transfer, (d) => d['network'] = 'algorand-mainnet\nTo: X'),
      ('an origin with a direction control', _transfer, (d) => d['origin'] = 'https://a.example\u202E'),
      ('a number for a limit', _limits, (d) => (d['requested_limits'] as Map)['per_day_eur'] = 5000),
      ('a limit that is not a decimal string', _limits, (d) => (d['requested_limits'] as Map)['per_day_eur'] = 'none'),
      ('no current limits', _limits, (d) => d.remove('current_limits')),
    ];
    for (final (what, name, change) in cases) {
      test('$what: not approvable, can be denied', () {
        _onlyDeniable(withDetail(vectorRequest(name), change), what);
      });
    }

    test('what a server may send stays approvable', () {
      for (final (what, change) in <(String, _Change)>[
        ('an untrusted application, value unknown', (d) {
          untrusted(d);
          d..['value_known'] = false..remove('fiat_value');
        }),
        ('a transfer without a price', (d) {
          transfer(d).remove('fiat_value');
          d..['value_known'] = false..remove('fiat_value');
        }),
        ('only an application call', (d) => d
          ..['transfers'] = []
          ..['applications'] = [{'id': 7, 'trusted': true}]
          ..['fiat_value'] = {'amount': '0.00', 'currency': 'EUR'}),
        ('an application creation', (d) => d
          ..['applications'] = [{'id': 0, 'trusted': false}]
          ..['value_known'] = false
          ..remove('fiat_value')),
        ('a symbol with a character that cannot be seen', (d) =>
            (transfer(d)['asset'] as Map)['symbol'] = 'U\u200BSDC'),
        ('an asset without decimals', (d) => (transfer(d)['asset'] as Map)['decimals'] = 0),
      ]) {
        final r = ConsentRequest.fromJson(withDetail(vectorRequest(_transfer), change));
        expect(r.isShowable, isTrue, reason: what);
      }
    });

    test('a bound hash or an origin that is not the one of the details can only be denied', () {
      _onlyDeniable(copyOf(vectorRequest(_transfer))..['bound_hash'] = 'X', 'bound_hash');
      _onlyDeniable(copyOf(vectorRequest(_transfer))..remove('origin'), 'no origin');
      _onlyDeniable(copyOf(vectorRequest(_limits))..['origin'] = 'https://a.example\nTo: X', 'origin');
    });

    test('a request no receipt could be made for is not a request', () {
      for (final key in ['auth_req_id', 'expiry', 'sub', 'client', 'binding_message', 'bound_hash']) {
        expect(() => ConsentRequest.received(copyOf(vectorRequest(_transfer))..[key] = null),
            throwsFormatException, reason: key);
      }
    });

    test('a protocol 1.0 request with more in it can still be denied', () {
      final r = ConsentRequest.received(withDetail(vectorRequest10(_transfer), (d) => d['rekey_to'] = 'A'));
      expect(r.isShowable, isFalse);
      expect(signedObject(r, code: '', decision: Decision.deny), contains('client_entity_id'));
    });
  });

  group('what is signed or named from outside the details', () {
    const proven = 'direct-transaction-approve-verified';
    Map<String, Object?> withClient(Map<String, Object?> request, _Change change) {
      final r = copyOf(request);
      change((r['client'] as Map).cast<String, Object?>());
      return r;
    }

    final badFingerprints = ['NOT-A-FINGERPRINT', '', 'b70156d0932b809', 'B70156D0932B8095', 'b701-56d0-932b-8095', 'b70156d0932b8095\n'];
    final badDomains = <Object?>['b\u0430nk.example', 'bank.example\nTo: X', 'Bank.example', 'bank.example/', '-bank.example', 'bank..example', '', 'a' * 254, 7, null];

    test('a fingerprint or a proven domain that is not of the form of the schema can only be denied', () {
      for (final name in [_transfer, _limits, proven]) {
        for (final bad in badFingerprints) {
          _onlyDeniable(withClient(vectorRequest(name), (c) => c['fingerprint'] = bad), 'fingerprint ${jsonEncode(bad)}');
        }
      }
      for (final bad in badDomains) {
        _onlyDeniable(withClient(vectorRequest(proven), (c) => c['domain'] = bad), 'domain ${jsonEncode(bad)}');
      }
    });

    test('of a relying party too, with the hash in the receipt', () {
      for (final change in <_Change>[
        for (final bad in badFingerprints) (c) => c['fingerprint'] = bad,
        for (final bad in badDomains) (c) => c..['domain_proven'] = true..['domain'] = bad,
      ]) {
        final request = withClient(rpRequest('payment-approve'), change);
        _onlyDeniable(request, '${request['client']}', relyingParties: true);
        final r = ConsentRequest.received(request, relyingParties: true);
        expect(signedObject(r, code: '', decision: Decision.deny)['details_hash'], request['bound_hash']);
        expect(() => ConsentRequest.received(copyOf(request)..['bound_hash'] = 'A', relyingParties: true), throwsFormatException);
      }
    });

    test('a domain that is not one is never named, in the banner, the list or the heading', () {
      for (final bad in badDomains.whereType<String>()) {
        expect(provenDomainOf(true, bad), isNull, reason: bad);
      }
      expect(provenDomainOf(true, 'xn--bnk-7cd.example'), 'xn--bnk-7cd.example');
    });

    test('a time no clock can hold: it can be denied, and nothing throws', () {
      for (final expiry in [8640000000001, 9007199254740991]) {
        final request = copyOf(vectorRequest(_transfer))..['expiry'] = expiry;
        _onlyDeniable(request, '$expiry');
        expect(ConsentRequest.received(request).isExpired(DateTime.utc(2030)), isFalse);
        _onlyDeniable(copyOf(rpRequest('payment-approve'))..['expiry'] = expiry, '$expiry', relyingParties: true);
      }
      _onlyDeniable(copyOf(vectorRequest(_transfer))..['expiry'] = -9007199254740991, 'negative');
      expect(ConsentRequest.fromJson(copyOf(vectorRequest(_transfer))..['expiry'] = 8640000000000).expiresAt.year, 275760);
    });

    test('a link with such a time is refused', () {
      Map<String, Object?> link(Object? expires) => {
            'link_id': 'lnk_6f24862262c182126431e3a6',
            'client': {'fingerprint': 'b70156d0932b8095', 'domain_proven': false},
            'nonce': 'link-nonce-d3a69547bc93fba9dff105d9',
            'expires_at': expires,
          };
      for (final bad in [9007199254740991, 8640000000001, -1, '1']) {
        expect(() => LinkRequest.fromJson(link(bad)), throwsFormatException);
      }
      expect(LinkRequest.fromJson(link(8640000000000)).expiresAtTime.year, 275760);
    });

    for (final (what, request) in [
      ('expiry', copyOf(vectorRequest(_transfer))..['expiry'] = 9007199254740991),
      ('fingerprint', withClient(vectorRequest(_transfer), (c) => c['fingerprint'] = 'NOT-A-FINGERPRINT')),
      ('look-alike domain', withClient(vectorRequest(proven), (c) => c['domain'] = 'b\u0430nk.example')),
      ('domain with a second line', withClient(vectorRequest(proven), (c) => c['domain'] = 'bank.example\nMARKER')),
    ]) {
      testWidgets('$what: the list and the screen are drawn, and Deny works', (tester) async {
        tester.view.physicalSize = const Size(400, 2000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final h = Harness(request);
        await tester.pumpWidget(_app(const Locale('en'),
            PendingScreen(services: h.services, pollEvery: const Duration(hours: 1))));
        for (var i = 0; i < 4; i++) {
          await tester.pump();
        }
        expect(find.text('This request cannot be shown'), findsOneWidget);
        expect(find.textContaining('MARKER'), findsNothing);
        await tester.pumpWidget(_app(const Locale('en'),
            ApprovalScreen(services: h.services, authReqId: h.oidc.request['auth_req_id'] as String)));
        for (var i = 0; i < 4; i++) {
          await tester.pump();
        }
        expect(find.textContaining('MARKER'), findsNothing);
        expect(find.textContaining('b\u0430nk'), findsNothing);
        expect(tester.widget<FilledButton>(find.byKey(const Key('approve'))).onPressed, isNull);
        await tester.tap(find.byKey(const Key('deny')));
        for (var i = 0; i < 6; i++) {
          await tester.pump();
        }
        expect(h.oidc.status, 'denied');
        await tester.pumpWidget(const SizedBox());
      });
    }

    for (final (locale, title, notice) in [
      (const Locale('en'), 'Denied.', 'could not be saved in the history'),
      (const Locale('sk'), 'Zamietnuté.', 'nepodarilo uložiť do histórie'),
    ]) {
      testWidgets('a history that never answers: the result is on the screen at once, then that it is not saved: $locale', (tester) async {
        final h = Harness(vectorRequest(_transfer), history: StuckHistory());
        await tester.pumpWidget(_app(locale,
            ApprovalScreen(services: h.services, authReqId: h.oidc.request['auth_req_id'] as String)));
        for (var i = 0; i < 4; i++) {
          await tester.pump();
        }
        await tester.tap(find.byKey(const Key('deny')));
        for (var i = 0; i < 6; i++) {
          await tester.pump();
        }
        expect(find.text(title), findsOneWidget);
        expect(find.byKey(const Key('result-notice')), findsNothing);
        await tester.pump(HistoryRecorder.patience);
        expect(find.textContaining(notice), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      });
    }
  });

  group('the binding message (BCHAT-071)', () {
    const proven = 'direct-transaction-approve-verified';
    Map<String, Object?> withMessage(String message) =>
        copyOf(vectorRequest(proven))..['binding_message'] = message;

    test('text that breaks the text rules is refused, never cleaned', () {
      for (final bad in [
        'Refund\n\nAmount\u202e: RUE 00.1',
        'Refund\nTo: X',
        'Refund\u2028To: X',
        'Refund\tTo: X',
        'Refund   Amount: 1',
        ' Refund',
        'Re\u200Bfund',
        'Refund \u2066x\u2069',
        'Refund\u00A01',
        '\u3164',
        'a' * 141,
      ]) {
        _onlyDeniable(withMessage(bad), jsonEncode(bad));
      }
    });

    test('ordinary text is approved, and signed byte for byte', () {
      for (final good in [
        '',
        'Invoice 2026-0042',
        'Faktúra č. 7, ďakujeme: „Žltý kôň“',
        '日本語の支払先',
        'Ọjọ́ ìsanwó, Ẹ̀bùn',
        '😀' * 140,
      ]) {
        final r = ConsentRequest.fromJson(withMessage(good));
        expect(signedObject(r, code: '1', decision: Decision.approve)['binding_message'], good);
      }
    });

    test('a client without a proven domain: the message is checked too, and not signed', () {
      final r = ConsentRequest.received(
          copyOf(vectorRequest('direct-transaction-approve-unverified'))
            ..['binding_message'] = 'a\nb');
      expect(r.detail, isA<UnshownDetail>());
      expect(signedObject(r, code: '', decision: Decision.deny)['binding_message'], '');
    });

    for (final (locale, message) in [
      (const Locale('en'), 'To: ATTACKER Network: algorand-mainnet From: YOU'),
      (const Locale('sk'), 'Komu: ÚTOČNÍK Sieť: algorand-mainnet Od: VY'),
    ]) {
      testWidgets('words of the card in it stay in the area of the client: $locale', (tester) async {
        await tester.pumpWidget(_app(locale,
            SingleChildScrollView(child: ApprovalCard(request: ConsentRequest.fromJson(withMessage(message))))));
        await tester.pump();
        final box = find.byKey(const Key('written-by-service'));
        final text = find.byKey(const Key('binding-message'));
        expect(tester.widget<Text>(text).data, message);
        expect(find.descendant(of: box, matching: text), findsOneWidget);
        final heading = tester.widget<Text>(find.byKey(const Key('written-by-service-heading')));
        expect(heading.data, contains('bank.example'));
        for (final fact in ['fact-sender', 'fact-network', 'fact-hash', 'fact-origin']) {
          expect(find.descendant(of: box, matching: find.byKey(Key(fact))), findsNothing);
        }
      });
    }
  });

  group('on the screen', () {
    Map<String, Object?> unknown() =>
        withDetail(vectorRequest(_transfer), (d) => d['rekey_to'] = 'MARKER');

    for (final (locale, title, body) in [
      (const Locale('en'), 'This request cannot be shown; update the app', 'You can deny it.'),
      (const Locale('sk'), 'Túto žiadosť nemožno zobraziť; aktualizujte aplikáciu', 'Môžete ju zamietnuť.'),
    ]) {
      testWidgets('it says so, shows nothing of it, and only Deny works: $locale', (tester) async {
        tester.view.physicalSize = const Size(400, 2000);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final h = Harness(unknown());
        await tester.pumpWidget(_app(locale,
            ApprovalScreen(services: h.services, authReqId: h.oidc.request['auth_req_id'] as String)));
        for (var i = 0; i < 4; i++) {
          await tester.pump();
        }
        expect(find.text(title), findsOneWidget);
        expect(find.textContaining(body), findsOneWidget);
        expect(find.textContaining('MARKER'), findsNothing);
        expect(find.textContaining('5000'), findsNothing);
        expect(tester.widget<FilledButton>(find.byKey(const Key('approve'))).onPressed, isNull);
        await tester.tap(find.byKey(const Key('deny')));
        for (var i = 0; i < 6; i++) {
          await tester.pump();
        }
        expect(h.oidc.status, 'denied');
        await tester.pumpWidget(const SizedBox());
      });
    }

    testWidgets('it is in the pending list and counted, with none of its details', (tester) async {
      final h = Harness(unknown());
      final counts = <int>[];
      await tester.pumpWidget(_app(const Locale('en'),
          PendingScreen(services: h.services, pollEvery: const Duration(hours: 1), onCount: counts.add)));
      for (var i = 0; i < 4; i++) {
        await tester.pump();
      }
      expect(find.text('This request cannot be shown'), findsOneWidget);
      expect(find.textContaining('5000'), findsNothing);
      expect(counts.last, 1);
      await tester.pumpWidget(const SizedBox());
    });
  });

  group('the controller', () {
    test('approve does nothing, deny posts a receipt over the details as they came', () async {
      final request = withDetail(vectorRequest(_transfer), (d) => d['close_remainder_to'] = 'X');
      final h = Harness(request);
      final c = await h.open();
      expect(c.phase, ApprovalPhase.ready, reason: c.error);
      await c.approve('483920');
      expect(h.oidc.receipts, isEmpty);
      expect(h.keys.prompts, isEmpty);
      await c.deny();
      expect(c.phase, ApprovalPhase.denied, reason: c.error);
      final receipt = h.oidc.receipts.single;
      expect(receipt['version'], '1.1');
      expect((receipt['signed'] as Map)['authorization_details'], request['authorization_details']);
      expect((await h.history.read()).single.summary, 'Request that cannot be shown');
    });

    test('a member that appears between the card and the approval stops the approval', () async {
      final h = Harness(vectorRequest(_transfer));
      final c = await h.open();
      h.oidc.request = withDetail(vectorRequest(_transfer), (d) => d['rekey_to'] = 'X');
      await c.approve('483920');
      expect(h.keys.prompts, isEmpty);
      expect(h.oidc.receipts, isEmpty);
      expect(c.request!.isShowable, isFalse);
    });

    test('a deny the server refuses is told, and nothing is recorded as decided', () async {
      final request = withDetail(vectorRequest(_transfer), (d) => d['rekey_to'] = 'X');
      final h = Harness(request);
      final c = await h.open();
      h.oidc.status = 'code_failed'; // the scripted server answers a deny with 403
      await c.deny();
      expect(c.phase, isNot(ApprovalPhase.denied));
      expect(await h.history.read(), isEmpty);
    });

    test('a relying party\'s request is denied with a 1.2 receipt and the hash of what came', () async {
      final request = withDetail(rpRequest('payment-approve'), (d) => d['fee'] = '1.00');
      request['bound_hash'] = computeDetailsHash(_detailOf(request));
      final rig = RpRig(request);
      final c = rig.services.controllerFor(request['auth_req_id'] as String);
      await c.load();
      await c.deny();
      expect(c.phase, ApprovalPhase.denied, reason: c.error);
      final receipt = rig.oidc.receipts.single;
      expect(receipt['version'], '1.2');
      expect((receipt['signed'] as Map)['details_hash'], request['bound_hash']);
    });
  });
}

Widget _app(Locale locale, Widget home) => MaterialApp(
      theme: buildTheme(Brightness.light),
      locale: locale,
      supportedLocales: const [Locale('en'), Locale('sk')],
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      home: Scaffold(body: home),
    );
