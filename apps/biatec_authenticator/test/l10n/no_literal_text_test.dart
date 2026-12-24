import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'source_scan.dart';

/// T-251: a text the user sees is never written into a widget in one language. It comes from a group of texts with an English and a Slovak map
/// (`lib/l10n/texts.dart`). This test reads every file under `lib/` and fails on a word written straight into a `Text`, or into a label, title, tooltip,
/// hint, message, content, subtitle, prompt or semantics label, in single or double quotes, also as either side of `condition ? 'a' : 'b'`.
///
/// What it lets through: an interpolation only (`'$n'`), brand names and technical words that are the same in both languages ([_allowed]), the
/// files that hold the texts themselves, and a line marked `// l10n-ignore: <why>` (a text that is never shown).
///
/// Two more ways a text can escape: the native code (a prompt or a notification drawn by the system, [findNativeLiterals]) and an amount written into a text
/// as it was received, without the form of the language ([findRawAmounts]).
void main() {
  test('no sentence is written into a widget directly', () {
    final found = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      final path = file.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart') || _textFiles.any(path.endsWith)) continue;
      found.addAll(findLiterals(path, file.readAsStringSync()));
    }
    expect(found, isEmpty, reason: 'Put these texts into a group of texts with an English and a Slovak version:\n${found.join('\n')}');
  });

  test('no sentence is written into the native code of a prompt, a notification or a cover', () {
    final found = <String>[];
    var files = 0;
    for (final folder in ['android/app/src/main/kotlin', 'ios/Runner', 'windows/runner']) {
      for (final file in Directory(folder).listSync(recursive: true).whereType<File>()) {
        if (!RegExp(r'\.(kt|java|swift|cpp|h)$').hasMatch(file.path)) continue;
        files++;
        found.addAll(findNativeLiterals(file.path.replaceAll('\\', '/'), file.readAsStringSync()));
      }
    }
    expect(files, greaterThan(15), reason: 'the native sources were found');
    expect(found, isEmpty, reason: 'Pass these texts from Dart, in the language of the app:\n${found.join('\n')}');
  });

  test('the guard of the native code sees what it must refuse', () {
    List<String> scan(String source) => findNativeLiterals('x.kt', source);
    expect(scan('.setNegativeButtonText("Cancel")'), hasLength(1));
    expect(scan('.setTitle(title?.take(80) ?: "Approve this action")'), hasLength(1));
    expect(scan('.setTitle(reason)'), isEmpty);
    expect(scan('.setContentText("Waiting")'), hasLength(1));
    expect(scan('context.localizedReason = "Unlock"'), hasLength(1));
    expect(scan('context.localizedReason = subtitle.map { "\\(title)\\n\\(\$0)" } ?? title'), isEmpty);
    expect(scan('context.localizedFallbackTitle = ""'), isEmpty);
    expect(scan('label.text = "Hidden"'), hasLength(1));
    expect(scan('call.argument<String>("reason") ?: "Unlock"'), hasLength(1));
    expect(scan('get() = prefs.getString("text", null) ?: "Waiting" // l10n-ignore: test'), isEmpty);
    expect(scan('result.error("no_key", "No such key", null)'), isEmpty, reason: 'an error for the log: Dart shows its own words');
    expect(scan('return result(FlutterError(code: error ?? "keystore_error", message: "The key could not be created"))'), isEmpty);
    expect(scan('// .setTitle("in a comment")'), isEmpty);
    expect(scan('.setTitle(\n    "Approve this action")').single, startsWith('x.kt:1 '), reason: 'the words on the next line');
    expect(scan('context.localizedReason =\n    "Unlock"'), hasLength(1));
    expect(scan('.setTitle(\n    // why\n    title)\nval code = "No such key"'), isEmpty);
    expect(scan('result.error(\n  "no_key",\n  "No such key", null)'), isEmpty);
    expect(scan('MessageBoxW(nullptr, L"It failed", L"Biatec", MB_OK)'), hasLength(1));
  });

  test('no amount is written into a text as it was received', () {
    final found = <String>[];
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      final path = file.path.replaceAll('\\', '/');
      if (!path.endsWith('.dart') || path.endsWith('l10n/formats.dart')) continue;
      found.addAll(findRawAmounts(path, file.readAsStringSync()));
    }
    expect(found, isEmpty, reason: 'Write these amounts with `amountWithUnit` or `amountText`:\n${found.join('\n')}');
    expect(findRawAmounts('x.dart', r"Text('${t.amount} ${t.symbol}')"), hasLength(1));
    expect(findRawAmounts('x.dart', r"'$thresholdEur EUR'"), hasLength(1));
    expect(findRawAmounts('x.dart', r"t.text('payment', {'amount': d.amount})"), hasLength(1));
    expect(findRawAmounts('x.dart', r"t.text('payment', {'amount': amountWithUnit(d.amount, 'EUR')})"), isEmpty);
    for (final raw in [
      'Text(e.amount)',
      "Text(e.amount + ' USDC')",
      "Text(big ? d!.amount : '')",
      "Fact(t.text('amount'), d.amount)",
      "Fact(\n  t.text('limit'),\n  s.thresholdEur,\n  key: k)",
      'subtitle: Text(s.thresholdEur)',
      'AmountText(e.amount, style: x)',
      "label: e.amount ?? ''",
      '_Badge(icon: i, text: e.amount)',
      'Text((e.amount))',
      "Text((big ? (e.amount) : '') + x)",
      '_SectionHeader(e.amount)',
      'Semantics(value: e.amount)',
    ]) {
      expect(findRawAmounts('x.dart', raw), hasLength(1), reason: raw);
    }
    for (final fine in [
      'Text(amountWithUnit(e.amount, e.asset.symbol, locale))',
      "Text(amount == null ? t.text('valueUnknown') : amountText(amount, locale))",
      "Text(t.text('amount'), key: Key(e.amount))",
      'Text(amountText(e.amount))',
      'Text((amountText((e.amount))))',
      'Text(e.amount) // l10n-ignore: test',
    ]) {
      expect(findRawAmounts('x.dart', fine), isEmpty, reason: fine);
    }
  });

  test('the guard sees a literal it must refuse, and lets through what it must', () {
    List<String> scan(String source) => findLiterals('x.dart', source);
    expect(scan("Text('Set up this device')"), hasLength(1));
    expect(scan('Text("Set up this device")'), hasLength(1), reason: 'double quotes');
    expect(scan("title: 'Device inactive',"), hasLength(1));
    expect(scan("tooltip:\n    'Show the code'"), hasLength(1));
    expect(scan("content: Text('Copied')"), hasLength(1));
    expect(scan("subtitle: Text(busy ? 'Checking now' : 'Ready')"), hasLength(2), reason: 'both sides of a condition');
    expect(scan("Text('Open https://example.org now')"), hasLength(1), reason: 'a // inside a string is not a comment');
    expect(scan("// Text('in a comment')"), isEmpty);
    expect(scan("x();\nText('Second line')").single, startsWith('x.dart:2 '));
    expect(scan("Text('Shown') // l10n-ignore: test"), isEmpty);
    expect(scan(r"Text('$n')"), isEmpty);
    expect(scan(r"Text('${a.b} · ${c}')"), isEmpty);
    expect(scan("Text('Biatec Authenticator')"), isEmpty);
    expect(scan("Text(t.text('key'))"), isEmpty);
    expect(scan("Fact('Network', d.network)"), hasLength(1));
    expect(scan("_SectionHeader('Security')"), hasLength(1));
    expect(scan("_Badge(icon: i, text: 'This device', tone: t)"), hasLength(1));
    expect(scan("InputDecoration(prefixText: 'About')"), hasLength(1));
    expect(scan("InputDecoration(suffixText: 'per day', counterText: 'left')"), hasLength(2));
    expect(scan("Semantics(value: 'Half full', hint: 'Opens the code', child: c)"), hasLength(2));
    expect(scan("Text(name ?? 'Unnamed account')"), hasLength(1));
    expect(scan("Text(a.b(c) ? t.text('x') : d ?? 'Not known')"), hasLength(1), reason: 'the whole condition is read');
    expect(scan("Text(sentence('Not known'))"), hasLength(1), reason: 'inside another call');
    expect(scan("Text([a, 'Not known'].join(' '))"), hasLength(1));
    expect(scan("Text.rich(TextSpan(text: 'Set up this device'))"), hasLength(1));
    expect(scan("Text.rich(\n  TextSpan(children: [TextSpan(text: a), TextSpan(\n    text: 'Not known')]))").single, startsWith('x.dart:3 '));
    expect(scan("Text('\${name ?? 'Not known'}')"), hasLength(1), reason: 'inside an interpolation');
    expect(scan("title: Text(ok ? t.text('ready') : 'Not known'),"), hasLength(1), reason: 'counted once');
    expect(scan("message: [t.text('a'), if (x) 'Not known'].join()"), hasLength(1));
    // What stands in the expression and is not shown.
    expect(scan("Text(t.text(a ? 'ready' : 'waiting', {'why': b}), key: const Key('some-key'), style: s.copyWith(fontFamily: 'monospace'))"), isEmpty);
    expect(scan("Text(kind == 'payment' ? a : json['title'])"), isEmpty);
    expect(scan("Text(Texts.of(context).text('key'))"), isEmpty);
    expect(scan('Text(a) /* Text("in a comment") */'), isEmpty);
  });
}

/// The files that hold the texts.
const _textFiles = ['_strings.dart', '_texts.dart', 'l10n/texts.dart'];

/// Words that are the same in English and Slovak (brand names, technical words).
const _allowed = {'EUR', 'Biatec Authenticator', 'Biatec', 'OIDC', 'TOTP', 'HOTP', 'QR', 'PIN', 'TPM', 'ID', 'SHA1', 'SHA256', 'SHA512', 'otpauth'};

const _names =
    'label|labelText|title|tooltip|hint|hintText|helperText|errorText|prefixText|suffixText|counterText|text|value|message|actionLabel|retryLabel|semanticLabel|semanticsLabel|confirmLabel|cancelLabel|content|subtitle|reason|promptTitle|promptSubtitle';

/// Where a shown text starts: the call of a widget that shows one, or one of the named arguments.
final _start = RegExp('\\b(?:(?:Text|SelectableText|AmountText|Fact|_SectionHeader|TextSpan|Text\\.rich)\\(|(?:$_names)\\s*:)');

/// Calls whose own strings are not shown: they look a text up, name a widget, or test and cut a string.
const _notShown = {
  'text', 'count', 't', '_t', '_get', 'Key', 'ValueKey', 'RegExp', 'contains', 'startsWith', 'endsWith', 'indexOf', 'split', 'join', 'replaceAll', 'replaceAllMapped',
  'replaceFirst', 'padLeft', 'padRight', 'hasMatch', 'getProperty', 'Image.asset', 'asset', //
};

String _lastName(String callee) => callee.replaceAll(RegExp(r'<.*$'), '').split('.').last.replaceAll(RegExp('[?!]'), '');

/// The places in [source] of the expressions that are shown: every positional argument of a widget that shows a text (and `text:` of a `TextSpan`), and every
/// named argument of [_names]. The whole expression is read, so also a text behind `??`, in a condition or inside another call.
Iterable<(String, int, Scan)> _shownExpressions(String source, String words) sync* {
  for (final start in _start.allMatches(words)) {
    final what = start.group(0)!;
    if (what.endsWith(':')) {
      yield (what, start.start, scan(source, from: start.end, stopAtComma: true));
      continue;
    }
    var at = start.end;
    while (at < source.length) {
      final part = scan(source, from: at, stopAtComma: true);
      final named = RegExp(r'^\s*(\w+)\s*:').firstMatch(part.words.substring(at, part.end));
      if (named == null || named.group(1) == 'text') yield (what, start.start, part);
      if (part.end >= source.length || source[part.end] != ',') break;
      at = part.end + 1;
    }
  }
}

/// The sentences shown in [source] (named [path] in the result), as `path:line argument 'text'`.
List<String> findLiterals(String path, String source) {
  final code = source.replaceAll('\r', '');
  final lines = code.split('\n');
  final words = scan(code).words;
  final found = <int, String>{};
  for (final (what, at, part) in _shownExpressions(code, words)) {
    final line = _lineOf(code, at);
    // A text that is never shown (an exception's message for the log) is marked on its line with `l10n-ignore` and why.
    if (lines[line - 1].contains('l10n-ignore')) continue;
    for (final l in part.literals) {
      if (_isWords(l.value) && !_isPlumbing(l, part.words) && !lines[_lineOf(code, l.start) - 1].contains('l10n-ignore')) {
        found[l.start] = '$path:${_lineOf(code, l.start)} $what \'${l.value.trim()}\'';
      }
    }
  }
  return found.values.toList();
}

int _lineOf(String code, int at) => '\n'.allMatches(code.substring(0, at)).length + 1;

/// True for a string the user does not see although it stands in a shown expression: a key, an index, something compared, an argument with another purpose.
bool _isPlumbing(Literal l, String words) {
  final before = words.substring(0, l.start).trimRight();
  final after = words.substring(l.end).trimLeft();
  if (RegExp(r'[=!]=$').hasMatch(before) || RegExp('^[=!]=').hasMatch(after)) return true;
  for (final f in l.frames) {
    if (f.bracket == '(' && f.label != null && !RegExp('^(?:$_names|text|child|children)\$').hasMatch(f.label!)) return true;
  }
  if (l.frames.isEmpty) return false;
  final f = l.frames.last;
  if (f.bracket == '{') return after.startsWith(':');
  if (f.bracket == '[') return f.callee.isNotEmpty;
  return _notShown.contains(_lastName(f.callee));
}

/// Where native code hands a text to the system: a setter of a prompt or a notification, a property of `LAContext` or a label, a message box, or the
/// value used when Dart gave none (`?: "..."`, `?? "..."`).
final _nativeStart = RegExp(r'\.set(?:Title|Subtitle|Description|NegativeButtonText|ContentTitle|ContentText|Ticker)\(|'
    r'\.(?:localizedReason|localizedCancelTitle|localizedFallbackTitle|text|title|message)\s*=(?!=)|'
    r'\b(?:MessageBox[AW]?|NotificationChannel|makeText)\(|\?[:?]\s*(?=")');

/// The words of an error that goes back over the channel. Dart reads the code and shows its own text (`KeyTexts`, `_keyCreationError`);
/// only a code that Dart does not know is shown as it came, as a technical detail after the app's own sentence.
final _nativeError = RegExp(r'FlutterError\(code:|\.error\(|\bdone\.message\s*=');

/// The texts a user could see that are written into native code, as `path:line text`.
List<String> findNativeLiterals(String path, String source) {
  final found = <String>[];
  final lines = source.replaceAll('\r', '').split('\n');
  for (var i = 0; i < lines.length; i++) {
    if (lines[i].contains('l10n-ignore')) continue;
    final own = _withoutComment(lines[i]).trimRight();
    // The string may stand on a line below: `setTitle(` or `text =`, then the words.
    var code = own;
    for (var next = i + 1; next < lines.length && next <= i + 3 && RegExp(r'(?:[(=,]|\?[:?])$').hasMatch(code); next++) {
      if (lines[next].contains('l10n-ignore')) break;
      code = '$code ${_withoutComment(lines[next]).trim()}'.trimRight();
    }
    final start = _nativeStart.firstMatch(code);
    if (start == null || start.start >= own.length || _nativeError.hasMatch(code)) continue;
    for (final m in RegExp(r'"((?:[^"\\]|\\.)*)"').allMatches(code.substring(start.start))) {
      final text = m.group(1)!.replaceAll(RegExp(r'\\\([^)]*\)|\$\{[^}]*\}|\$\w+|\\.'), ' ').trim();
      if (_allowed.contains(text) || !RegExp(r'[A-Z][a-z]|[a-z] [a-z]').hasMatch(text)) continue;
      found.add('$path:${i + 1} "$text"');
      break;
    }
  }
  return found;
}

/// Amounts of money put into a string or a text as they came: `'${t.amount} USDC'`, `'$thresholdEur EUR'`, `{'amount': d.amount}`.
List<String> findRawAmounts(String path, String source) {
  final raw = RegExp(r'''\$\{[^}(]*(?:[aA]mount|Eur)\}|\$(?:amount|\w*Amount|\w+Eur)\b|'(?:amount|fiat|perTransaction|perDay)':\s*[\w.!]*(?:[aA]mount|Eur)\b(?!\()''');
  final code = source.replaceAll('\r', '');
  final lines = code.split('\n');
  final found = {
    for (var i = 0; i < lines.length; i++)
      if (raw.hasMatch(_withoutComment(lines[i]))) i
  };
  // An amount that is itself the shown text, or a part of it: `Text(e.amount)`, `Fact(label, d.amount)`, `Text(e.amount + ' USDC')`. Inside a call it is that
  // call that writes it.
  final bare = RegExp(r'(?<![\w.])(?:\w+[?!]?\.)*(?:amount|\w*Amount|\w*Eur)\b(?!\s*(?:\(|[=!]=|\.|\?\.|\?(?!\?)))');
  for (final (_, _, part) in _shownExpressions(code, scan(code).words)) {
    // Brackets that only group, `(e.amount)`, are not a call: what stands in them is shown.
    final open = <bool>[];
    final outer = StringBuffer();
    for (var i = part.start; i < part.end; i++) {
      final c = part.words[i];
      if ('([{'.contains(c)) {
        open.add(c != '(' || RegExp(r'[\w>)\]!]$').hasMatch(part.words.substring(part.start, i)));
      }
      outer.write(open.contains(true) && c != '\n' ? ' ' : c);
      if (')]}'.contains(c) && open.isNotEmpty) open.removeLast();
    }
    // A call leaves its name before the blank: `amountText(...)`. It is no amount itself.
    for (final m in bare.allMatches(outer.toString())) {
      if (part.words.substring(part.start + m.end).trimLeft().startsWith('(')) continue;
      found.add(_lineOf(code, part.start + m.start) - 1);
    }
  }
  return [
    for (final i in found.toList()..sort())
      if (!lines[i].contains('l10n-ignore')) '$path:${i + 1} ${lines[i].trim()}'
  ];
}

bool _isWords(String value) {
  final text = value.replaceAll(RegExp(r'\$\{[^}]*\}|\$[a-zA-Z_]\w*'), ' ').trim();
  if (_allowed.contains(text)) return false;
  final words = RegExp(r'[A-Za-zÀ-ž]{2,}').allMatches(text).map((m) => m.group(0)!).where((w) => !_allowed.contains(w));
  return words.isNotEmpty;
}

/// The line without a `//` comment; a `//` inside a string stays.
String _withoutComment(String line) {
  String? quote;
  for (var i = 0; i < line.length; i++) {
    final c = line[i];
    if (quote != null) {
      if (c == '\\') {
        i++;
      } else if (c == quote) {
        quote = null;
      }
    } else if (c == "'" || c == '"') {
      quote = c;
    } else if (c == '/' && i + 1 < line.length && line[i + 1] == '/') {
      return line.substring(0, i);
    }
  }
  return line;
}
