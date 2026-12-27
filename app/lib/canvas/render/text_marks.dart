enum TextLineKind { plain, raw, heading, item, quote, rule, fence, code, image }

typedef TextLine = ({TextLineKind kind, int level, int start, int words, int end, String mark});

typedef TextPart = ({int start, int end, int marks});

const boldText = 1, slantedText = 2, struckText = 4, highlightedText = 8, codeText = 16, greyMark = 32;

const textFamily = 'InstrumentSans';
const arabicFamily = 'IBMPlexSansArabic';
const codeFamily = 'IBMPlexMono';

const headingScale = [1.0, 1.8, 1.4, 1.15];
const headingHeight = [1.35, 1.2, 1.25, 1.35];
const codeScale = 0.88;

final listMark = RegExp(r'^([ \t]*)([-*]|(\d{1,9})\.) (?:\[([ xX])\] )?');
final imageLine = RegExp(r'^!\[([^\]]*)\]\(([^)\n]+)\)\s*$');
final assetImageRef = RegExp(r'^asset:(\d+)$');
final _heading = RegExp(r'^(#{1,3}) +(?=\S)');
final _quote = RegExp('^> ?');
final _fence = RegExp(r'^```[\w+#-]*\s*$');
final _fenceEnd = RegExp(r'^```\s*$');
final _rule = RegExp(r'^---+\s*$');
final _inline = RegExp(r'(`[^`\n]+`)'
    r'|(\$\$[^$\n]+\$\$|\$[^$\n]+\$)'
    r'|(\*\*\*(?=\S)[^*\n]+(?<!\s)\*\*\*)'
    r'|(\*\*(?=\S)(?:[^*\n]|\*(?!\*))+(?<!\s)\*\*)'
    r'|(\*(?=\S)[^*\n]+(?<!\s)\*)'
    r'|(==(?=\S)[^=\n]+(?<!\s)==)'
    r'|(~~(?=\S)[^~\n]+(?<!\s)~~)');

({String alt, String target, int? assetId})? parseImageLine(String line) {
  final match = imageLine.firstMatch(line);
  if (match == null) return null;
  final target = match[2]!.trim();
  final asset = assetImageRef.firstMatch(target);
  final id = asset == null ? null : int.tryParse(asset[1]!);
  return (alt: match[1]!, target: target, assetId: id != null && id > 0 ? id : null);
}

List<int> referencedAssetIds(String text) {
  final ids = <int>[];
  for (final line in textLines(text)) {
    if (line.kind != TextLineKind.image) continue;
    final id = parseImageLine(text.substring(line.start, line.end))?.assetId;
    if (id != null && !ids.contains(id) && ids.length < 200) ids.add(id);
  }
  return ids;
}

List<TextLine> textLines(String text) {
  final source = text.split('\n');
  bool fences(String line) => _fenceEnd.hasMatch(line);
  bool formula(String line) => line.trim() == r'$$';
  final lastFence = source.lastIndexWhere(fences);
  final lastFormula = source.lastIndexWhere(formula);
  final lines = <TextLine>[];
  bool Function(String)? closes;
  var at = 0;
  for (final (index, line) in source.indexed) {
    final start = at;
    at += line.length + 1;
    TextLine as(TextLineKind kind, {int level = 0, int words = 0, String mark = ''}) =>
        (kind: kind, level: level, start: start, words: start + words, end: start + line.length, mark: mark);
    if (closes case final closing?) {
      final code = closing == fences;
      final last = closing(line);
      if (last) closes = null;
      lines.add(as(!code ? TextLineKind.raw : last ? TextLineKind.fence : TextLineKind.code));
    } else if (index < lastFence && _fence.hasMatch(line)) {
      closes = fences;
      lines.add(as(TextLineKind.fence));
    } else if (formula(line) && index < lastFormula) {
      closes = formula;
      lines.add(as(TextLineKind.raw));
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

List<TextPart> textParts(String text, TextLine line) {
  final parts = <TextPart>[];
  void add(int start, int end, int marks) {
    if (end > start) parts.add((start: start, end: end, marks: marks));
  }

  void read(int from, int to, int marks) {
    var at = from;
    for (final match in _inline.allMatches(text.substring(from, to))) {
      final (start, end) = (from + match.start, from + match.end);
      final (sides, inner) = switch (match) {
        _ when match[1] != null => (1, codeText),
        _ when match[2] != null => (0, 0),
        _ when match[3] != null => (3, boldText | slantedText),
        _ when match[4] != null => (2, boldText),
        _ when match[5] != null => (1, slantedText),
        _ when match[6] != null => (2, highlightedText),
        _ => (2, struckText),
      };
      add(at, start, marks);
      add(start, start + sides, greyMark);
      if (inner == 0 || inner == codeText) {
        add(start + sides, end - sides, marks | inner);
      } else {
        read(start + sides, end - sides, marks | inner);
      }
      add(end - sides, end, greyMark);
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
      read(line.words, line.end, boldText);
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
