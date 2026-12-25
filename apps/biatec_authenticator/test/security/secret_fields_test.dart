// T-282 (BCHAT-086): what is typed into a secret field is not learned by the keyboard, and pasting and screen readers still work there.
import 'dart:io';

import 'package:biatec_authenticator/codes/add/add_account_screen.dart';
import 'package:biatec_authenticator/codes/backup_screen.dart';
import 'package:biatec_authenticator/codes/codes_controller.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../codes/support.dart';
import '../lock/support.dart' show spoken;
import '../totp/backup/backup_service_test.dart' show FakeFiles, serviceOf;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  /// The settings the last focused field gave the keyboard.
  Map<Object?, Object?> keyboard(WidgetTester tester) =>
      tester.testTextInput.setClientArgs!;

  Future<void> check(WidgetTester tester, String key, String label) async {
    final field = find.byKey(Key(key));
    await tester.ensureVisible(field);
    await tester.tap(field);
    await tester.pump();
    expect(keyboard(tester)['enableIMEPersonalizedLearning'], isFalse,
        reason: key);
    expect(keyboard(tester)['enableSuggestions'], isFalse, reason: key);
    expect(keyboard(tester)['autocorrect'], isFalse, reason: key);
    expect(spoken(tester), contains(label), reason: 'a screen reader names it');
    final text = tester
        .widget<EditableText>(find.descendant(
            of: field, matching: find.byType(EditableText)))
        .controller;
    await tester
        .state<EditableTextState>(
            find.descendant(of: field, matching: find.byType(EditableText)))
        .pasteText(SelectionChangedCause.toolbar);
    await tester.pumpAndSettle();
    expect(text.text, 'pasted by the user', reason: key);
  }

  testWidgets('the setup key, the link and the passphrases', (tester) async {
    final semantics = tester.ensureSemantics();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => switch (call.method) {
              'Clipboard.getData' => {'text': 'pasted by the user'},
              'Clipboard.hasStrings' => {'value': true},
              _ => null,
            });
    addTearDown(() => tester.binding.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null));
    tester.view.physicalSize = const Size(400, 2400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final rig = await CodesRig.create();
    final c = CodesController(rig.services);
    addTearDown(c.dispose);
    Future<void> show(Widget screen) => tester
        .pumpWidget(MaterialApp(key: UniqueKey(), home: screen))
        .then((_) => tester.pumpAndSettle());

    await show(AddAccountScreen(controller: c, start: AddMethod.link));
    await check(tester, 'link-field', 'otpauth:// link');
    await show(AddAccountScreen(controller: c, start: AddMethod.key));
    await check(tester, 'key-secret', 'Setup key');
    final service = serviceOf(rig, FakeFiles());
    await show(ExportBackupScreen(service: service));
    await check(tester, 'passphrase', 'Passphrase');
    await check(tester, 'passphrase-confirm', 'Type it again');
    await show(ImportBackupScreen(service: service, controller: c));
    await check(tester, 'passphrase', 'Passphrase');
    semantics.dispose();
  });

  test('every field that hides what is typed, or wants no suggestions, sets it', () {
    final marks = RegExp('obscureText:|enableSuggestions: *false');
    var found = 0;
    for (final f in Directory('lib')
        .listSync(recursive: true)
        .whereType<File>()
        .where((f) => f.path.endsWith('.dart'))) {
      final source = f.readAsStringSync();
      for (final m in RegExp(r'\b(TextField|TextFormField|EditableText)\(')
          .allMatches(source)) {
        // The arguments: up to the bracket that closes the constructor.
        var depth = 0, end = m.end - 1;
        do {
          if (source[end] == '(') depth++;
          if (source[end] == ')') depth--;
          end++;
        } while (depth > 0);
        final field = source.substring(m.start, end);
        if (!marks.hasMatch(field)) continue;
        found++;
        for (final setting in [
          'enableIMEPersonalizedLearning: false',
          'enableSuggestions: false',
          'autocorrect: false',
        ]) {
          expect(field, contains(setting), reason: '${f.path}: $field');
        }
      }
    }
    expect(found, greaterThanOrEqualTo(9));
  });
}
