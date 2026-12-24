import 'dart:ui' show Locale;

import 'package:biatec_authenticator/approvals/approval_controller.dart';
import 'package:biatec_authenticator/approvals/jcs.dart';
import 'package:biatec_authenticator/approvals/history_store.dart';
import 'package:biatec_authenticator/approvals/history_widgets/history_shown.dart';
import 'package:flutter_test/flutter_test.dart';

import 'approval_test.dart' show Harness, vectorRequest;

/// T-251: the language changes what is shown, never what is signed, sent or stored.
void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  tearDown(binding.platformDispatcher.clearLocalesTestValue);

  Future<(HistoryEntry, Map<String, Object?>)> approveIn(String language) async {
    binding.platformDispatcher.localesTestValue = [Locale(language)];
    final h = Harness(vectorRequest('stepup-transaction-approve'));
    final c = await h.open();
    await c.approve('483920');
    expect(c.phase, ApprovalPhase.approved, reason: c.error);
    return ((await h.history.read()).single, h.oidc.receipts.single);
  }

  test('a phone in Slovak signs, sends and stores the same as a phone in English', () async {
    final (enStored, enSent) = await approveIn('en');
    final (skStored, skSent) = await approveIn('sk');
    expect(canonicalize(skSent['signed']), canonicalize(enSent['signed']));
    expect(skStored.summary, enStored.summary);
    expect(skStored.summary, contains('5000.000000 USDC'));
    expect(skStored.clientLabel, enStored.clientLabel);
  });

  test('the history is shown in the language of the device now', () async {
    final (entry, _) = await approveIn('en');
    expect(shownSummary(entry, const Locale('en')), entry.summary);
    final slovak = shownSummary(entry, const Locale('sk'));
    expect(slovak, startsWith('5\u00A0000,000000 USDC (4\u00A0612,50 EUR) v sieti '));
  });

  HistoryEntry entry(Map<String, Object?> receipt, {String client = 'bank.example'}) =>
      HistoryEntry(authReqId: 'x', decision: 'deny', summary: 'Stored line 10.00 EUR', clientLabel: client, decidedAt: DateTime(2026), receipt: receipt);

  test('a receipt without details that can be read keeps the stored line', () {
    for (final receipt in <Map<String, Object?>>[
      {'version': '1'},
      {'version': '1', 'signed': 'text'},
      {'version': '1', 'signed': {'authorization_details': <Object?>[]}},
      {'version': '1', 'signed': {'authorization_details': [{'type': 'something_new'}]}},
    ]) {
      expect(shownSummary(entry(receipt), const Locale('sk')), 'Stored line 10.00 EUR');
    }
  });

  test('a link, and an application that is not proven, are named in the language', () {
    expect(shownSummary(entry({'version': 'link'}), const Locale('sk')), 'Prepojenie služby');
    expect(shownClient(entry({}, client: 'Unproven application'), const Locale('sk')), 'Neoverená aplikácia');
    expect(shownClient(entry({}), const Locale('sk')), 'bank.example');
  });
}
