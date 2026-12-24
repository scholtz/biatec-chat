import 'nfc_table.dart';

/// Whether [text] is in Unicode normalization form C, the first of the text rules (specification chapter 15). Dart has no normaliser of its own.
///
/// It decomposes [text], orders the combining marks, composes it again and compares, which is what the `text === text.normalize("NFC")` of the protocol kit does, so both
/// accept and refuse the same texts: a letter and a mark are refused where a precomposed letter exists for them ("e" and an acute accent), and accepted where none does (the "ọ́" of
/// Yoruba). The data is that of Unicode 16; a character that is newer counts as one without a decomposition. [text] must be well-formed.
bool isNfc(String text) {
  // Nothing below U+0300 changes under NFC.
  if (text.codeUnits.every((u) => u < 0x300)) return true;
  final given = text.runes.toList();
  final composed = _compose(_decompose(given));
  if (composed.length != given.length) return false;
  for (var i = 0; i < given.length; i++) {
    if (composed[i] != given[i]) return false;
  }
  return true;
}

// Hangul syllables are computed (Unicode standard, section 3.12): S = first + (l * 21 + v) * 28 + t.
const _s = 0xAC00, _l = 0x1100, _v = 0x1161, _t = 0x11A7;
const _lCount = 19, _vCount = 21, _tCount = 28;
const _sCount = _lCount * _vCount * _tCount;

final Map<int, int> _classes = () {
  final out = <int, int>{};
  for (final item in nfcClasses.split(';')) {
    if (item.isEmpty) continue;
    final [range, value] = item.split(':');
    final ends = [for (final h in range.split('-')) int.parse(h, radix: 16)];
    for (var cp = ends.first; cp <= ends.last; cp++) {
      out[cp] = int.parse(value);
    }
  }
  return out;
}();

final Map<int, List<int>> _parts = {};

/// The composed letter of two code points, by [_pair].
final Map<int, int> _composed = () {
  final out = <int, int>{};
  for (final item in nfcDecompositions.split(';')) {
    if (item.isEmpty) continue;
    final at = item.indexOf(RegExp('[=!]'));
    final letter = int.parse(item.substring(0, at), radix: 16);
    final parts = [
      for (final h in item.substring(at + 1).split(' ')) int.parse(h, radix: 16)
    ];
    _parts[letter] = parts;
    if (item[at] == '=') out[_pair(parts[0], parts[1])] = letter;
  }
  return out;
}();

int _pair(int a, int b) => a * 0x110000 + b;

int _classOf(int cp) => _classes[cp] ?? 0;

void _addParts(int cp, List<int> out) {
  final s = cp - _s;
  if (s >= 0 && s < _sCount) {
    out
      ..add(_l + s ~/ (_vCount * _tCount))
      ..add(_v + s % (_vCount * _tCount) ~/ _tCount);
    if (s % _tCount != 0) out.add(_t + s % _tCount);
    return;
  }
  final parts = _parts[cp];
  if (parts == null) {
    out.add(cp);
  } else {
    for (final p in parts) {
      _addParts(p, out);
    }
  }
}

/// The full canonical decomposition, with every run of combining marks in the order of their classes.
List<int> _decompose(List<int> text) {
  _composed; // fills _parts
  final out = <int>[];
  for (final cp in text) {
    _addParts(cp, out);
  }
  for (var i = 1; i < out.length; i++) {
    final cp = out[i];
    final c = _classOf(cp);
    if (c == 0) continue;
    var at = i;
    while (at > 0 && _classOf(out[at - 1]) > c) {
      out[at] = out[at - 1];
      at--;
    }
    out[at] = cp;
  }
  return out;
}

List<int> _compose(List<int> text) {
  final out = <int>[];
  int? starter; // the place in [out] of the last letter a mark can join
  var last = 0; // the class of what stands before, when that is not the starter itself
  for (final cp in text) {
    final c = _classOf(cp);
    if (starter != null && (starter == out.length - 1 || (last != 0 && last < c))) {
      final joined = _join(out[starter], cp);
      if (joined != null) {
        out[starter] = joined;
        continue;
      }
    }
    if (c == 0) starter = out.length;
    last = c;
    out.add(cp);
  }
  return out;
}

int? _join(int a, int b) {
  final l = a - _l, v = b - _v;
  if (l >= 0 && l < _lCount && v >= 0 && v < _vCount) {
    return _s + (l * _vCount + v) * _tCount;
  }
  final s = a - _s, t = b - _t;
  if (s >= 0 && s < _sCount && s % _tCount == 0 && t > 0 && t < _tCount) {
    return a + t;
  }
  return _composed[_pair(a, b)];
}
