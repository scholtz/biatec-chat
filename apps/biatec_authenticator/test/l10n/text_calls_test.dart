import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

import 'source_scan.dart';

/// T-251: a call that asks a group of texts for a text names a key the group has, and gives the text exactly the values its places need. A misspelled key throws
/// only on the screen that asks for it, and a misspelled value leaves `{amount}` on the screen.
///
/// Read from the source, so it also covers screens no test opens. A key or a map that is computed is not checked; there are few, and their group has a test.
void main() {
  final groups = <String, Map<String, String>>{};
  final sources = <String, String>{};
  setUpAll(() {
    for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
      if (!file.path.endsWith('.dart')) continue;
      final source = file.readAsStringSync().replaceAll('\r', '');
      sources[file.path.replaceAll('\\', '/')] = source;
      groups.addAll(textGroups(source));
    }
  });

  test('every call names a text that exists and fills its places', () {
    expect(groups.length, greaterThan(15), reason: 'the groups of texts were found');
    expect(groups['ApprovalTexts'], containsPair('summaryCannotShow', isNotEmpty));
    final found = <String>[];
    var checked = 0;
    sources.forEach((path, source) {
      final (problems, calls) = checkCalls(path, source, groups);
      found.addAll(problems);
      checked += calls;
    });
    expect(found, isEmpty, reason: found.join('\n'));
    expect(checked, greaterThan(700), reason: 'the calls were found');
  });

  test('the check sees what it must refuse', () {
    final texts = {
      'AreaTexts': {'plain': 'Plain', 'pay': 'Pay {amount} to {who}', 'daysOne': '{n} day', 'daysFew': '{n} days', 'daysMany': '{n} days'},
      'OtherTexts': {'other': 'Other'},
    };
    List<String> check(String source) => checkCalls('x.dart', source, texts).$1;
    const own = 'final t = AreaTexts.of(context);\n';
    expect(check("${own}Text(t.text('plain'))"), isEmpty);
    expect(check("${own}Text(t.text('plane'))"), hasLength(1));
    expect(check("${own}Text(t.text('other'))"), hasLength(1), reason: 'the key of another group');
    expect(check("Text(AreaTexts.of(Localizations.maybeLocaleOf(context)).text('other'))"), hasLength(1));
    expect(check("${own}t.text(a ? 'plain' : 'plane')"), hasLength(1));
    expect(check("${own}t.text(kind == 'x' ? 'plain' : 'plain')"), isEmpty);
    expect(check("${own}t.text('pay', {'amount': a, 'who': b})"), isEmpty);
    expect(check("${own}t.text('pay', {'ammount': a, 'who': b})"), hasLength(2), reason: 'one place stays, one value has none');
    expect(check("${own}t.text('pay', {'amount': a})"), hasLength(1));
    expect(check("${own}t.text('pay')"), hasLength(1), reason: 'the places stay on the screen');
    expect(check("${own}t.text('plain', {'who': b})"), hasLength(1));
    expect(check("${own}t.text('pay', {'amount': f({'x': 1}), 'who': b ? 'x' : 'y'})"), isEmpty);
    expect(check("${own}t.count('days', n)"), isEmpty);
    expect(check("${own}t.count('day', n)"), isNotEmpty);
    expect(check("${own}t.text('some.\$name')"), isEmpty, reason: 'a computed key');
    expect(check("Widget a(OtherTexts t) => Text(t.text('other'));\nWidget b(AreaTexts t) => Text(t.text('plain'));"), isEmpty);
  });
}

final _place = RegExp(r'\{([A-Za-z0-9_]+)\}');

/// The English texts of the groups declared in [source]: the class and its keys. The group's own test compares the Slovak ones with them.
Map<String, Map<String, String>> textGroups(String source) {
  final groups = <String, Map<String, String>>{};
  if (!source.contains('static const')) return groups;
  for (final m in RegExp(r'static const (?:Map<String, String> )?_?en = (?:const )?(\w+)\._\(').allMatches(source)) {
    final body = scan(source, from: m.end);
    final texts = <String, String>{};
    String? key;
    for (final l in body.literals) {
      if (body.words.substring(l.end, body.end).trimLeft().startsWith(':')) {
        texts[key = l.value] = '';
      } else if (key != null) {
        texts[key] = texts[key]! + l.value;
      }
    }
    groups[m.group(1)!] = texts;
  }
  return groups;
}

/// The problems of the calls in [source], as `path:line what`, and how many calls were checked.
(List<String>, int) checkCalls(String path, String source, Map<String, Map<String, String>> groups) {
  final problems = <String>[];
  var checked = 0;
  final words = scan(source).words;
  for (final m in RegExp(r'(?<![\w$])(text|count|t|_t|_get)\(').allMatches(words)) {
    // A declaration: `String text(String key`.
    if (RegExp(r'^\s*(?:String|Object)\s+\w').hasMatch(words.substring(m.end))) continue;
    final group = _groupOf(words, m.start, groups);
    if (group.isEmpty) continue;
    final call = scan(source, from: m.end);
    final firstEnd = call.commas.isEmpty ? call.end : call.commas.first;
    final keys = [
      for (final l in call.literals)
        if (l.start < firstEnd && l.frames.isEmpty && !l.interpolated && !_compared(l, call.words)) l.value
    ];
    if (keys.isEmpty) continue;
    checked++;
    final at = '$path:${'\n'.allMatches(source.substring(0, m.start)).length + 1}';
    final count = m.group(1) == 'count';
    for (final key in keys) {
      for (final full in count ? ['${key}One', '${key}Few', '${key}Many'] : [key]) {
        final text = group.map((g) => groups[g]![full]).whereType<String>().firstOrNull;
        if (text == null) {
          problems.add("$at no text '$full' in ${group.join(', ')}");
          continue;
        }
        final given = _argumentNames(call, count ? 1 : 0);
        if (given == null) continue;
        // `_get('activated').replaceAll('{name}', name)`.
        final filled = RegExp(r"^\)\.replaceAll\('\{(\w+)\}'").firstMatch(source.substring(call.end))?.group(1);
        if (filled != null) given.add(filled);
        final needed = _place.allMatches(text).map((p) => p.group(1)!).toSet();
        if (count) needed.remove('n');
        // Two keys in one call share the values, so one of them may not use each.
        final missing = needed.difference(given), extra = keys.length == 1 ? given.difference(needed) : <String>{};
        if (missing.isNotEmpty) problems.add("$at '$full' stays with {${missing.join('}, {')}}");
        if (extra.isNotEmpty) problems.add("$at '$full' has no place for ${extra.join(', ')}");
      }
    }
  }
  return (problems, checked);
}

bool _compared(Literal l, String words) =>
    RegExp(r'[=!]=\s*$').hasMatch(words.substring(0, l.start)) || RegExp(r'^\s*[=!]=').hasMatch(words.substring(l.end));

/// The names in the map of values after argument [skip], none when there is no map, null when it is not written out.
Set<String>? _argumentNames(Scan call, int skip) {
  final starts = [for (final c in call.commas) c + 1];
  if (starts.length <= skip) return {};
  final rest = call.words.substring(starts[skip], call.end).trimLeft();
  if (rest.isEmpty) return {}; // a comma at the end
  if (!rest.startsWith('{') && !RegExp(r'^(?:const\s*)?(?:<String, \w+\??>)?\{').hasMatch(rest)) return null;
  if (rest.contains('...')) return null;
  return {
    for (final l in call.literals)
      if (l.start >= starts[skip] &&
          l.frames.length == 1 &&
          l.frames.single.bracket == '{' &&
          call.words.substring(l.end).trimLeft().startsWith(':') &&
          !RegExp(r'\?\s*$').hasMatch(call.words.substring(0, l.start)))
        l.value
  };
}

/// The group a call at [at] asks: the class named before it (`AreaTexts.of(context).text(`), else the class its variable was last declared with, else every
/// group the file names.
List<String> _groupOf(String words, int at, Map<String, Map<String, String>> groups) {
  final statement = words.substring(at > 400 ? at - 400 : 0, at);
  final direct = RegExp(r'(\w+)\s*\.\s*(?:en|sk|(?:of|ofContext|from)\s*(\((?:[^()]|\((?:[^()]|\([^()]*\))*\))*\)))\s*\.\s*$').firstMatch(statement);
  if (direct != null) return groups.containsKey(direct.group(1)) ? [direct.group(1)!] : [];
  final variable = RegExp(r'(\w+)\s*\.\s*$').firstMatch(statement)?.group(1);
  if (variable == null) {
    if (RegExp(r'\.\s*$').hasMatch(statement)) return [];
  } else {
    final declared = RegExp('(?:\\b(\\w+)\\??\\s+(?:get\\s+)?$variable\\b|\\b$variable\\s*=\\s*(?:const\\s+)?(\\w+)\\s*\\.)')
        .allMatches(words.substring(0, at))
        .map((m) => m.group(1) != null && groups.containsKey(m.group(1)) ? m.group(1) : m.group(2))
        .where(groups.containsKey);
    if (declared.isNotEmpty) return [declared.last!];
  }
  return [
    for (final g in groups.keys)
      if (RegExp('\\b$g\\b').hasMatch(words)) g
  ];
}
