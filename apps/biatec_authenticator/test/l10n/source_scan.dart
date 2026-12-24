/// A small reader of Dart source for the guards of T-251: where the strings of an expression are and which call or bracket holds each. It knows strings
/// (also raw, adjacent and with interpolation), comments and brackets, and no more of the language than that.
library;

import 'dart:typed_data';

/// One bracket that is open at some place: the bracket, and the name written straight before it (`Text`, `t.text`, or empty).
class Frame {
  Frame(this.bracket, this.callee, this.at);
  final String bracket;
  final String callee;

  /// Where the bracket is.
  final int at;

  /// The commas of this bracket passed so far.
  int argument = 0;

  /// The name of the named argument (or the plain key) being read, if any.
  String? label;
}

/// A string literal: [value] is its text with every interpolation replaced by a space.
class Literal {
  Literal(this.start, this.end, this.value, this.interpolated, this.frames);
  final int start;
  final int end;
  final String value;
  final bool interpolated;

  /// The brackets around it, the outermost first, inside the piece of source that was read.
  final List<Frame> frames;
}

class Scan {
  Scan(this.start, this.literals, this.words, this.end, this.commas);
  final int start;
  final List<Literal> literals;

  /// The code with strings and comments blanked out (an interpolated expression stays), the same length as the source, so a place in one is the place in the other.
  final String words;

  /// The end of the piece read: the closing bracket it stopped at, or the end of the source.
  final int end;

  /// The commas at the outermost level.
  final List<int> commas;
}

final _name = RegExp(r'[A-Za-z_$][\w$]*(?:\s*[?!]?\s*\.\s*[A-Za-z_$][\w$]*)*(?:<[\w<>?, ]*>)?\s*$');
final _label = RegExp(r'([A-Za-z_]\w*)\s*$');

/// Reads [source] from [from] until the bracket that closes it (or a comma when [stopAtComma], or a `;`), or to its end.
Scan scan(String source, {int from = 0, bool stopAtComma = false}) {
  final literals = <Literal>[];
  final commas = <int>[];
  final frames = <Frame>[];
  // The code units of the words, blank until written; a place here is the place in the source.
  final words = Uint16List(source.length)..fillRange(0, source.length, 0x20);
  String piece(int from, int to) => String.fromCharCodes(words, from, to);

  var i = from;
  // The text since the last bracket, comma or operator, to find names and labels in.
  var pieceStart = from;
  while (i < source.length) {
    final c = source[i];
    if (source.startsWith('//', i)) {
      final e = source.indexOf('\n', i);
      final to = e < 0 ? source.length : e;
      i = to;
      continue;
    }
    if (source.startsWith('/*', i)) {
      final e = source.indexOf('*/', i + 2);
      final to = e < 0 ? source.length : e + 2;
      i = to;
      continue;
    }
    if (c == "'" || c == '"') {
      final raw = i > 0 && source[i - 1] == 'r' && (i < 2 || !RegExp(r'\w').hasMatch(source[i - 2]));
      final quote = source.startsWith(c * 3, i) ? c * 3 : c;
      final start = i;
      final value = StringBuffer();
      final inner = <Literal>[];
      var interpolated = false;
      i += quote.length;
      while (i < source.length && !source.startsWith(quote, i)) {
        if (!raw && source[i] == r'\') {
          value.write(i + 1 < source.length && source[i + 1] == 'n' ? ' ' : source.substring(i + 1, i + 2));
          i += 2;
        } else if (!raw && source.startsWith(r'${', i)) {
          interpolated = true;
          final part = scan(source, from: i + 2);
          inner.addAll(part.literals);
          // The expression is code, so it stays readable among the words.
          for (var k = i + 2; k < part.end; k++) {
            words[k] = part.words.codeUnitAt(k);
          }
          value.write(' ');
          i = part.end + 1;
        } else if (!raw && source[i] == r'$' && i + 1 < source.length && RegExp(r'[A-Za-z_]').hasMatch(source[i + 1])) {
          interpolated = true;
          i = RegExp(r'\$\w+').matchAsPrefix(source, i)!.end;
          value.write(' ');
        } else {
          value.write(source[i++]);
        }
      }
      i += quote.length;
      if (i > source.length) i = source.length;
      literals.add(Literal(start, i, value.toString(), interpolated, [for (final f in frames) _copy(f)]));
      // What stands in an interpolation is an expression of its own, drawn as part of this string.
      for (final l in inner) {
        literals.add(Literal(l.start, l.end, l.value, l.interpolated, [for (final f in frames) _copy(f), ...l.frames]));
      }
      continue;
    }
    if ('([{'.contains(c)) {
      frames.add(Frame(c, _name.firstMatch(piece(pieceStart, i))?.group(0)?.replaceAll(RegExp(r'\s'), '') ?? '', i));
      pieceStart = i + 1;
    } else if (')]}'.contains(c)) {
      if (frames.isEmpty) break;
      frames.removeLast();
    } else if (c == ',') {
      if (frames.isEmpty) {
        if (stopAtComma) break;
        commas.add(i);
      } else {
        frames.last
          ..argument += 1
          ..label = null;
      }
      pieceStart = i + 1;
    } else if (c == ';') {
      if (frames.isEmpty) {
        if (stopAtComma) break;
      }
      pieceStart = i + 1;
    } else if (c == ':' && frames.isNotEmpty && frames.last.label == null) {
      final before = piece(pieceStart, i);
      final m = _label.firstMatch(before);
      if (m != null && m.group(0)!.trim() == before.trim()) frames.last.label = m.group(1);
    }
    words[i] = source.codeUnitAt(i);
    i++;
  }
  return Scan(from, literals, String.fromCharCodes(words), i, commas);
}

Frame _copy(Frame f) => Frame(f.bracket, f.callee, f.at)
  ..argument = f.argument
  ..label = f.label;
