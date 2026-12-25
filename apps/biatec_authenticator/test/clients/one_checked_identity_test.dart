// T-290 (issue #511): the mark "verified" and the name of a service come from one checked value, so the mark never says more than the name.
import 'package:biatec_authenticator/approvals/consent_request.dart';
import 'package:biatec_authenticator/approvals/widgets/request_card.dart';
import 'package:biatec_authenticator/clients/service_identity.dart';
import 'package:biatec_authenticator/security/settings_client.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../approvals/approval_test.dart' show vectorNow;
import '../approvals/rp_support.dart' show copyOf, rpRequest;

const _bad = <String>['Bank.example', 'bank.example/', 'b\u0430nk.example', '-bank.example', 'bank..example', ''];

ConsentRequest _request(Object? domain) {
  final json = copyOf(rpRequest('payment-approve'));
  (json['client'] as Map)
    ..['domain_proven'] = true
    ..['domain'] = domain;
  return ConsentRequest.received(json, relyingParties: true);
}

void main() {
  Future<void> card(WidgetTester tester, ConsentRequest r) => tester.pumpWidget(MaterialApp(
      theme: buildTheme(Brightness.light),
      home: Scaffold(body: RequestCard(request: r, now: vectorNow(), onOpen: () {}))));

  testWidgets('the list marks a service as proven only when it also shows its domain', (tester) async {
    final handle = tester.ensureSemantics();
    await card(tester, _request('bank.example'));
    expect(find.text('bank.example'), findsOneWidget);
    expect(find.byIcon(Icons.verified), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('nproven')), findsNothing);

    for (final bad in _bad) {
      final r = _request(bad);
      expect(r.client.provenDomain, isNull, reason: bad);
      await card(tester, r);
      expect(find.byIcon(Icons.verified), findsNothing, reason: bad);
      expect(find.byIcon(Icons.warning_amber_rounded), findsOneWidget, reason: bad);
      expect(find.textContaining('Unproven application'), findsOneWidget, reason: bad);
      expect(find.bySemanticsLabel(RegExp('nproven')), findsWidgets, reason: bad);
    }
    handle.dispose();
  });

  test('the list of linked services: a domain that is not one is not proven', () {
    ClientSetting setting(Object? domain) => ClientSetting.fromJson({
          'client_id': 'bank',
          'domain_proven': true,
          'domain': domain,
          'fingerprint': '0123456789abcdef',
        });
    expect(setting('bank.example').domainProven, isTrue);
    expect(setting('bank.example').domain, 'bank.example');
    for (final bad in <Object?>[..._bad, 7, null]) {
      expect(setting(bad).domainProven, isFalse, reason: '$bad');
      expect(setting(bad).domain, isNull, reason: '$bad');
    }
    expect(provenDomainOf(false, 'bank.example'), isNull);
  });
}
