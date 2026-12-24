import 'dart:io';
import 'dart:typed_data';

import 'package:biatec_authenticator/clients/clients_screen.dart';
import 'package:biatec_authenticator/config.dart';
import 'package:biatec_authenticator/l10n/texts.dart';
import 'package:biatec_authenticator/privacy/privacy_screen.dart';
import 'package:biatec_authenticator/settings/settings_screen.dart';
import 'package:biatec_authenticator/settings/theme_controller.dart';
import 'package:biatec_authenticator/settings/threshold_screen.dart';
import 'package:biatec_authenticator/theme.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart' show FontLoader;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

import '../clients/support.dart' show TrustRig;
import 'support.dart';

class _MemoryThemeStore implements ThemePreferenceStore {
  String? value;

  @override
  Future<String?> read() async => value;

  @override
  Future<void> write(String v) async => value = v;
}

/// Pumps [screen] on a phone set to Slovak: the device's language and the app's locale.
Future<void> _openInSlovak(WidgetTester tester, Widget screen,
    {Size size = const Size(360, 2400)}) async {
  tester.view.physicalSize = size;
  tester.view.devicePixelRatio = 1.0;
  addTearDown(tester.view.reset);
  tester.platformDispatcher.localesTestValue = const [Locale('sk')];
  addTearDown(tester.platformDispatcher.clearLocalesTestValue);
  await tester.pumpWidget(MaterialApp(
      locale: const Locale('sk'),
      supportedLocales: appLocales,
      localizationsDelegates: GlobalMaterialLocalizations.delegates,
      theme: buildTheme(Brightness.light),
      home: ThemeScope(
          controller: ThemeController(store: _MemoryThemeStore()),
          child: screen)));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('on a phone set to Slovak the Settings tab is Slovak', (tester) async {
    final rig = SettingsRig();
    await _openInSlovak(tester,
        SettingsScreen(services: rig.services, config: AppConfig.resolve('')));
    expect(find.text('Nastavenia'), findsOneWidget);
    for (final title in ['Zabezpečenie', 'Vzhľad', 'O aplikácii']) {
      expect(find.text(title), findsOneWidget, reason: title);
    }
    for (final english in ['Settings', 'Security', 'Appearance', 'About', 'Biometric check', 'Version']) {
      expect(find.text(english), findsNothing, reason: english);
    }
    expect(find.text('Biometrické overenie'), findsOneWidget);
    expect(find.text('Hranica pre schvaľovanie'), findsOneWidget);
    expect(find.text('Podľa systému'), findsOneWidget);
    expect(find.text('Verzia'), findsOneWidget);
    expect(find.text('Súkromie'), findsOneWidget);
  });

  testWidgets('the threshold tile writes the amount the Slovak way, and 0 as always asking', (tester) async {
    final rig = TrustRig();
    rig.oidc.settings['threshold_eur'] = '12500.50';
    await _openInSlovak(tester,
        SettingsScreen(services: rig.services, config: AppConfig.resolve('')));
    expect(find.textContaining('12\u00A0500,50 EUR'), findsOneWidget);
    rig.oidc.settings['threshold_eur'] = '0.00';
    await tester.pumpWidget(const SizedBox());
    await _openInSlovak(tester,
        SettingsScreen(services: rig.services, config: AppConfig.resolve('')));
    expect(find.text('Vždy sa pýtať. Každú žiadosť schvaľujete v tomto zariadení.'), findsOneWidget);
    expect(find.textContaining('0,00 EUR'), findsNothing);
  });

  testWidgets('the longest texts fit a narrow phone with text at 130 %', (tester) async {
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
    final rig = TrustRig();
    // The real font: every letter of the test font is a square, much wider than text is.
    final fonts = Directory('${Platform.environment['FLUTTER_ROOT']}/bin/cache/artifacts/material_fonts');
    final roboto = fonts.listSync().whereType<File>().firstWhere((f) => f.path.toLowerCase().endsWith('roboto-regular.ttf'));
    await tester.runAsync(() => (FontLoader('Roboto')..addFont(Future.value(ByteData.sublistView(roboto.readAsBytesSync())))).load());
    final cut = <String>[];
    for (final screen in [
      SettingsScreen(services: rig.services, config: AppConfig.resolve('')),
      ThresholdScreen(services: rig.services),
      ClientsScreen(services: rig.services),
      const PrivacyScreen(),
    ]) {
      await _openInSlovak(tester, screen, size: const Size(320, 9000));
      expect(tester.takeException(), isNull, reason: '${screen.runtimeType}');
      for (final text in tester.renderObjectList<RenderParagraph>(find.byType(RichText))) {
        if (text.didExceedMaxLines) cut.add(text.text.toPlainText());
      }
      await tester.pumpWidget(const SizedBox());
    }
    expect(cut, isEmpty, reason: 'texts cut off');
  });

  testWidgets('and so is the Privacy screen', (tester) async {
    await _openInSlovak(tester, const PrivacyScreen(),
        size: const Size(360, 6000));
    expect(find.text('Súkromie'), findsOneWidget);
    expect(find.text('Uložené v tomto telefóne'), findsOneWidget);
    expect(find.text('Odosiela sa do Biatec OIDC'), findsOneWidget);
    expect(find.text('Nikdy sa nezbiera'), findsOneWidget);
    expect(find.text('Stored on this phone'), findsNothing);
  });
}
