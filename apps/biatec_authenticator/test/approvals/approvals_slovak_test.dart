import 'dart:async';

import 'package:biatec_authenticator/approvals/approval_client.dart';
import 'package:biatec_authenticator/approvals/approval_screen.dart';
import 'package:biatec_authenticator/approvals/approval_services.dart';
import 'package:biatec_authenticator/approvals/approval_texts.dart';
import 'package:biatec_authenticator/approvals/history_screen.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/approvals/pending_screen.dart';
import 'package:biatec_authenticator/enrollment/enrollment_state.dart';
import 'package:biatec_authenticator/enrollment/enrollment_store.dart';
import 'package:biatec_authenticator/enrollment/observable_enrollment_store.dart';
import 'package:biatec_authenticator/keys/device_key_store.dart';
import 'package:biatec_authenticator/keys/key_texts.dart';
import 'package:biatec_authenticator/l10n/common_texts.dart';
import 'package:biatec_authenticator/l10n/texts.dart';
import 'package:biatec_authenticator/security/device_proof.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:material_ui/material_ui.dart';

import 'approval_test.dart' show Harness, vectorRequest;

/// A device set to Slovak (T-251): the app's texts and Flutter's own follow it.
Future<void> _pumpSlovak(WidgetTester tester, Widget home) async {
  tester.view.physicalSize = const Size(400, 2000);
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.localesTestValue = const [Locale('sk')];
  addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  await tester.pumpWidget(MaterialApp(
    theme: buildTheme(Brightness.light),
    locale: const Locale('sk'),
    supportedLocales: appLocales,
    localizationsDelegates: GlobalMaterialLocalizations.delegates,
    home: home,
  ));
  await tester.pump();
  await tester.pump();
}

Future<void> _end(WidgetTester tester) => tester.pumpWidget(const SizedBox());

class _BrokenStore extends MemoryEnrollmentStore {
  @override
  Future<EnrollmentRecord?> read() async => throw StateError('no storage');
}

class _Refuses implements DeviceProofSigner {
  const _Refuses(this.error);
  final Object error;
  @override
  Future<Map<String, String>> headers(String method, Uri url, String deviceToken) async => throw error;
}

void main() {
  testWidgets('a pending list that fails for a reason of the app shows no technical text', (tester) async {
    final h = Harness(vectorRequest('stepup-transaction-approve'));
    final services = ApprovalServices(
      client: h.services.client,
      keys: h.keys,
      enrollment: ObservableEnrollmentStore(_BrokenStore()),
      gate: h.gate,
      history: h.history,
      touchGuard: h.services.touchGuard,
      clock: h.services.clock,
    );
    await _pumpSlovak(tester, PendingScreen(services: services, pollEvery: const Duration(hours: 1)));
    expect(find.text(CommonTexts.sk.text('somethingWrong')), findsOneWidget);
    expect(find.textContaining('Bad state'), findsNothing);
    await _end(tester);
  });

  // A refusal of the key store says what helps, and only that (#524).
  for (final (error, key) in [
    (const ApprovalKeysMissing(), 'missing'),
    (KeyPromptFailed('phone_locked', KeyTexts.sk.text('phoneLocked')), 'phoneLocked'),
    (StateError('no key'), 'couldNotSign'),
  ]) {
    testWidgets('a proof that cannot be made says why in Slovak: $key', (tester) async {
      tester.platformDispatcher.localesTestValue = const [Locale('sk')];
      addTearDown(tester.platformDispatcher.clearLocalesTestValue);
      final client = ApprovalClient(proof: _Refuses(error), baseUrl: 'http://oidc', client: Harness(vectorRequest('stepup-transaction-approve')).oidc.client);
      await expectLater(
          client.pending('t'),
          throwsA(isA<ApprovalException>().having(
              (e) => e.message, 'message', ApprovalTexts.sk.text('proofFailed', {'why': KeyTexts.sk.text(key)}))));
    });
  }

  testWidgets('the pending list is Slovak on a Slovak device', (tester) async {
    final h = Harness(vectorRequest('stepup-transaction-approve'));
    await _pumpSlovak(
        tester,
        PendingScreen(
            services: h.services, pollEvery: const Duration(hours: 1)));
    expect(find.text('Čakajúce schválenia'), findsOneWidget);
    expect(find.byTooltip('Obnoviť'), findsOneWidget);
    // The time left on the card.
    expect(find.text('Zostávajú 4 min'), findsOneWidget);
    expect(find.text('Pending approvals'), findsNothing);
    await _end(tester);
  });

  // The exception's own text is English and technical (#521).
  for (final (error, text) in [
    (TimeoutException('Future not completed', const Duration(seconds: 15)), 'Biatec OIDC neodpovedal včas.'),
    (http.ClientException('network is unreachable'), 'Biatec OIDC nie je dostupný.'),
  ]) {
    testWidgets('a pending list that cannot be loaded says why in Slovak: $text', (tester) async {
      final h = Harness(vectorRequest('stepup-transaction-approve'))..oidc.failWith = error;
      await _pumpSlovak(tester, PendingScreen(services: h.services, pollEvery: const Duration(hours: 1)));
      expect(find.text('Ste offline'), findsOneWidget);
      expect(find.text(text), findsOneWidget);
      expect(find.textContaining(RegExp('Exception|not completed|unreachable')), findsNothing);
      await _end(tester);
    });
  }

  testWidgets(
      'the approval screen, its buttons and a message of the controller are Slovak',
      (tester) async {
    final h = Harness(vectorRequest('stepup-transaction-approve'));
    await _pumpSlovak(
        tester,
        ApprovalScreen(
            services: h.services,
            authReqId: h.oidc.request['auth_req_id'] as String));
    expect(find.text('Schválenie'), findsOneWidget);
    expect(find.text('Schváliť'), findsOneWidget);
    expect(find.text('Zamietnuť'), findsOneWidget);
    expect(find.text('Schvaľujete'), findsOneWidget);
    expect(find.text('Kód z miesta, kde ste túto akciu spustili'),
        findsOneWidget);
    expect(find.textContaining(RegExp(r'^Zostáva \d+:\d\d$')), findsOneWidget);
    expect(find.text('Approve'), findsNothing);

    // Every digit of the amount, written the Slovak way.
    expect(find.text('5\u00A0000,000000 USDC'), findsWidgets);
    expect(find.text('4\u00A0612,50 EUR'), findsWidgets);
    expect(find.textContaining('5000.0'), findsNothing);

    // A code that is not six digits.
    await tester.enterText(find.byKey(const Key('binding-code')), '12');
    await tester.tap(find.byKey(const Key('approve')));
    await tester.pump();
    expect(find.text('Akciu sa nepodarilo dokončiť'), findsOneWidget);
    expect(find.textContaining(ApprovalTexts.of().text('enterCode')),
        findsOneWidget);
    expect(h.oidc.receipts, isEmpty);
    await _end(tester);
  });

  testWidgets('the history writes its days and statuses in Slovak',
      (tester) async {
    final store = MemoryHistoryStore();
    await store.add(HistoryEntry(
      authReqId: 'older',
      decision: 'deny',
      summary: 'Platba: 10.00 EUR',
      clientLabel: 'bank.example',
      decidedAt: DateTime(2026, 10, 22, 9, 5),
      receipt: const {'version': '1', 'alg': 'ES256'},
    ));
    await store.add(HistoryEntry(
      authReqId: 'today',
      decision: 'approve',
      summary: 'Platba: 5.00 EUR',
      clientLabel: 'bank.example',
      decidedAt: DateTime(2026, 10, 24, 9, 5),
      receipt: const {'version': '1', 'alg': 'ES256'},
    ));
    await _pumpSlovak(tester,
        HistoryScreen(history: store, clock: () => DateTime(2026, 10, 24, 15)));
    expect(find.text('História schválení'), findsOneWidget);
    expect(find.text('Dnes'), findsOneWidget);
    // The date of an older day comes from Flutter's Slovak texts.
    expect(find.text('štvrtok 22. októbra 2026'), findsOneWidget);
    expect(find.text('Všetky'), findsOneWidget);
    expect(find.text('Schválené'), findsWidgets);
    expect(find.text('Zamietnuté'), findsWidgets);
    expect(find.text('Today'), findsNothing);
    await _end(tester);
  });
}
