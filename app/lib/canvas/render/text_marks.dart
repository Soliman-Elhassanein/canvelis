enum TextLineKind { plain, raw, heading, item, quote, rule, fence, code, image }

typedef TextLine = ({TextLineKind kind, int level, int start, int words, int end, String mark});

typedef TextPart = ({int start, int end, int marks});

const boldText = 1, slantedText = 2, struckText = 4, highlightedText = 8, codeText = 16, greyMark = 32;

const underlineText = 64, dashedText = 128;
const _inkShift = 8, _fillShift = 33;
const _colorBits = 0x1ffffff;
const inkMask = _colorBits << _inkShift, fillMask = _colorBits << _fillShift;
const groundMarks = highlightedText | struckText | codeText | underlineText | dashedText | fillMask;

int colorMark(int color, {required bool fill}) => (0x1000000 | (color & 0xffffff)) << (fill ? _fillShift : _inkShift);

int? _color(int marks, int shift) {
  final bits = (marks >> shift) & _colorBits;
  return bits == 0 ? null : 0xff000000 | bits;
}

int? markInk(int marks) => _color(marks, _inkShift);
int? markBackground(int marks) => _color(marks, _fillShift);

const textFamily = 'InstrumentSans';
const arabicFamily = 'IBMPlexSansArabic';
const codeFamily = 'IBMPlexMono';

const headingScale = [1.0, 1.8, 1.4, 1.15];
const headingHeight = [1.35, 1.2, 1.25, 1.35];
const codeScale = 0.88;

final listMark = RegExp(r'^([ \t]*)([-*]|(\d{1,9})\.) (?:\[([ xX])\] )?');
final imageLine = RegExp(r'^!\[([^\]]*)\]\(([^)\n]+)\)\s*$');
final assetImageRef = RegExp(r'^asset:(\d+)$');
final _referenceDefinition = RegExp(r'^ {0,3}(?:>[ \t]{0,4})*\[((?:[^\[\]\\]|\\.)+)\]:', unicode: true);
final _heading = RegExp(r'^(#{1,3}) +(?=\S)');
final _quote = RegExp('^> ?');
final _fence = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
final _rule = RegExp(r'^---+\s*$');
final _inline = RegExp(r'(`[^`\n]+`)'
    r'|(\$\$[^$\n]+\$\$|\$[^$\n]+\$)'
    r'|(\*\*\*(?=\S)[^*\n]+(?<!\s)\*\*\*)'
    r'|(\*\*(?=\S)(?:[^*\n]|\*(?!\*))+(?<!\s)\*\*)'
    r'|(\*(?=\S)[^*\n]+(?<!\s)\*)'
    r'|(==(?=\S)[^=\n]+(?<!\s)==)'
    r'|(~~(?=\S)[^~\n]+(?<!\s)~~)'
    r'|(<u(?: style="text-decoration: underline dashed")?>).+?</u>'
    r'|(<span style="color: #([a-fA-F0-9]{6})">).+?</span>'
    r'|(<mark style="background-color: #([a-fA-F0-9]{6})">).+?</mark>'
    r'|(<strong>).+?</strong>|(<em>).+?</em>|(<s>).+?</s>'
    r'|(!?\[[^\]\n]*\]\()|\\[\x21-\x2f\x3a-\x40\x5b-\x60\x7b-\x7e]'
    r'|(!?\[)((?:[^\[\]\\]|\\.)+)\](\[(?:[^\[\]\\]|\\.)*\])?'
    r'''|<(?:[^<>"']|"[^"]*"|'[^']*')*>''', unicode: true);

int _destinationEnd(String line, int start) {
  var depth = 1;
  for (var i = start; i < line.length; i++) {
    final char = line[i];
    if (line.codeUnitAt(i) == 0x5c) {
      i++;
    } else if (char == '(') {
      depth++;
    } else if (char == ')' && --depth == 0) {
      return i + 1;
    }
  }
  return line.length;
}

({String alt, String target, int? assetId})? parseImageLine(String line) {
  final match = imageLine.firstMatch(line);
  if (match == null) return null;
  final target = match[2]!.trim();
  final asset = assetImageRef.firstMatch(target);
  final id = asset == null ? null : int.tryParse(asset[1]!);
  return (alt: match[1]!, target: target, assetId: id != null && id > 0 ? id : null);
}

List<int> referencedAssetIds(String text, {Iterable<int>? owned}) {
  final existing = owned?.toSet();
  if (existing != null && existing.isEmpty) return [];
  final lines = existing == null
      ? textLines(text).where((line) => line.kind == TextLineKind.image).map((line) => text.substring(line.start, line.end))
      : text.split('\n');
  final ids = <int>{};
  for (final line in lines) {
    final id = parseImageLine(line)?.assetId;
    if (id == null || existing != null && !existing.contains(id)) continue;
    ids.add(id);
    if (ids.length == 200) break;
  }
  return ids.toList();
}

List<TextLine> textLines(String text) {
  final source = text.split('\n');
  String? fence;
  bool formula(String line) => line.trim() == r'$$';
  final lastFormula = source.lastIndexWhere(formula);
  final lines = <TextLine>[];
  var inFormula = false;
  var destination = false;
  var at = 0;
  for (final (index, line) in source.indexed) {
    final start = at;
    at += line.length + 1;
    TextLine as(TextLineKind kind, {int level = 0, int words = 0, String mark = ''}) =>
        (kind: kind, level: level, start: start, words: start + words, end: start + line.length, mark: mark);
    final marker = _fence.firstMatch(line);
    if (destination) {
      destination = false;
      if (line.trim().isNotEmpty && marker == null && !formula(line) && !imageLine.hasMatch(line)) {
        lines.add(as(TextLineKind.raw));
        continue;
      }
    }
    if (fence case final opening?) {
      final closing = marker != null && marker[1]!.startsWith(opening) && marker[2]!.trim().isEmpty;
      if (closing) fence = null;
      lines.add(as(closing ? TextLineKind.fence : TextLineKind.code));
    } else if (inFormula) {
      if (formula(line)) inFormula = false;
      lines.add(as(TextLineKind.raw));
    } else if (marker != null && (marker[1]![0] == '~' || !marker[2]!.contains('`'))) {
      fence = marker[1];
      lines.add(as(TextLineKind.fence));
    } else if (formula(line) && index < lastFormula) {
      inFormula = true;
      lines.add(as(TextLineKind.raw));
    } else if (_referenceDefinition.firstMatch(line) case final definition?) {
      destination = line.substring(definition.end).trim().isEmpty;
      lines.add(as(TextLineKind.raw, mark: definition[1]!));
    } else if (_heading.firstMatch(line) case final match?) {
      lines.add(as(TextLineKind.heading, level: match[1]!.length, words: match.end));
    } else if (_rule.hasMatch(line)) {
      lines.add(as(TextLineKind.rule));
    } else if (imageLine.hasMatch(line)) {
      lines.add(as(TextLineKind.image));
    } else if (listMark.firstMatch(line) case final match?) {
      final mark = match[4] == null ? match[2]! : match[4] == ' ' ? '[ ]' : '[x]';
      lines.add(as(TextLineKind.item, level: match[1]!.replaceAll('\t', '  ').length ~/ 2, words: match.end, mark: mark));
    } else if (_quote.firstMatch(line) case final match?) {
      lines.add(as(TextLineKind.quote, words: match.end));
    } else {
      lines.add(as(TextLineKind.plain));
    }
  }
  return lines;
}

TextLine asWritten(TextLine line) =>
    (kind: TextLineKind.raw, level: 0, start: line.start, words: line.start, end: line.end, mark: '');

List<TextPart> textParts(String text, TextLine line, {
  void Function(int, int)? onGroup,
  void Function(int, int, int)? onImplicitReference,
  void Function(int, int, int, int)? onPair,
  bool editing = false,
}) {
  final parts = <TextPart>[];
  void add(int start, int end, int marks) {
    if (end > start) parts.add((start: start, end: end, marks: marks));
  }

  void read(int from, int to, int marks, [int depth = 0]) {
    var at = from;
    final source = text.substring(from, to);
    var matches = _inline.allMatches(source).iterator;
    while (matches.moveNext()) {
      final match = matches.current;
      final start = from + match.start;
      var end = from + match.end;
      if (match[16] != null) {
        end = from + _destinationEnd(source, match.end);
        matches = _inline.allMatches(source, end - from).iterator;
      }
      if (depth == 0) onGroup?.call(start, end);
      if (match[17] case final opening?) {
        final label = start + opening.length;
        final suffix = label + match[18]!.length;
        if (match[19] == null || match[19] == '[]') onImplicitReference?.call(label, suffix, end);
        final literal = editing ? codeText : marks;
        add(at, start, marks);
        add(start, label, literal);
        read(label, suffix, marks, depth + 1);
        add(suffix, end, literal);
        at = end;
        continue;
      }
      final (sides, inner) = switch (match) {
        _ when match[1] != null => (1, codeText),
        _ when match[2] != null => (0, 0),
        _ when match[3] != null => (3, boldText | slantedText),
        _ when match[4] != null => (2, boldText),
        _ when match[5] != null => (1, slantedText),
        _ when match[6] != null => (2, highlightedText),
        _ when match[7] != null => (2, struckText),
        _ when match[8] != null => (match[8]!.length, match[8] == '<u>' ? underlineText : dashedText),
        _ when match[9] != null => (match[9]!.length, colorMark(int.parse(match[10]!, radix: 16), fill: false)),
        _ when match[11] != null => (match[11]!.length, colorMark(int.parse(match[12]!, radix: 16), fill: true)),
        _ when match[13] != null => (8, boldText),
        _ when match[14] != null => (4, slantedText),
        _ when match[15] != null => (3, struckText),
        _ => (0, 0),
      };
      final closing = match[8] != null ? 4 : match[9] != null || match[11] != null ? 7 :
          match[13] != null || match[14] != null || match[15] != null ? sides + 1 : sides;
      if (sides > 0) onPair?.call(start, start + sides, end - closing, end);
      add(at, start, marks);
      if (editing && (inner == codeText || inner == 0)) {
        add(start, end, marks | codeText);
        at = end;
        continue;
      }
      add(start, start + sides, greyMark);
      if (inner == 0 || inner == codeText) {
        add(start + sides, end - closing, marks | inner);
      } else {
        read(start + sides, end - closing, marks | inner, depth + 1);
      }
      add(end - closing, end, greyMark);
      at = end;
    }
    add(at, to, marks);
  }

  switch (line.kind) {
    case TextLineKind.rule || TextLineKind.fence || TextLineKind.image:
      add(line.start, line.end, greyMark);
    case TextLineKind.code:
      add(line.start, line.end, codeText);
    case TextLineKind.raw:
      add(line.start, line.end, 0);
    case TextLineKind.heading:
      add(line.start, line.words, greyMark);
      read(line.words, line.end, editing ? 0 : boldText);
    case TextLineKind.plain || TextLineKind.item || TextLineKind.quote:
      add(line.start, line.words, greyMark);
      read(line.words, line.end, 0);
  }
  return parts;
}

final _letter = RegExp(r'\p{L}', unicode: true);

bool startsFromRight(String text) {
  final letter = _letter.firstMatch(text)?[0]?.runes.first ?? 0;
  return letter >= 0x590 && letter < 0x900 || letter >= 0xFB1D && letter < 0xFE00 || letter >= 0xFE70 && letter < 0xFF00 ||
      letter >= 0x10800 && letter < 0x11000 || letter >= 0x1E800 && letter < 0x1F000;
}
