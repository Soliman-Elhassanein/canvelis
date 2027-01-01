import 'package:val_latex/val_latex.dart';

const int richSourceLimit = 100000;

sealed class RichSpan {
  const RichSpan(this.start, this.end);

  final int start;
  final int end;
}

final class RichText extends RichSpan {
  const RichText(super.start, super.end, this.text);

  final String text;
}

final class RichMath extends RichSpan {
  const RichMath(super.start, super.end, this.tex, {required this.display});

  final String tex;
  final bool display;
}

final class RichDiagram extends RichSpan {
  const RichDiagram(super.start, super.end, this.source);

  final String source;
}

final RegExp _openingFence = RegExp(r'^ {0,3}(`{3,}|~{3,})(.*)$');
final RegExp _closingFence = RegExp(r'^ {0,3}(`+|~+)[ \t]*$');

bool _closes(String line, String fenceChar, int fenceLength) {
  final match = _closingFence.firstMatch(line);
  if (match == null) return false;
  final marks = match.group(1)!.trim();
  return marks.startsWith(fenceChar) && marks.length >= fenceLength;
}

bool _mermaidInfo(String info) {
  final first = info.trim().split(RegExp(r'\s+')).firstOrNull ?? '';
  return first.toLowerCase() == 'mermaid';
}

List<RichSpan> scanRichSpans(String text, {int limit = richSourceLimit}) {
  if (text.length > limit) {
    return [RichText(0, text.length, text)];
  }
  final spans = <RichSpan>[];
  const scanner = MathScanner();
  void scanProse(int start, int end) {
    if (end <= start) return;
    final chunk = text.substring(start, end);
    for (final segment in scanner.scan(chunk)) {
      final span = segment.span;
      final from = start + span.start;
      final to = start + span.end;
      switch (segment) {
        case TextSegment():
          spans.add(RichText(from, to, segment.text));
        case MathSegment():
          spans.add(RichMath(from, to, segment.tex, display: segment.display));
      }
    }
  }

  var proseStart = 0;
  var lineStart = 0;
  var inFence = false;
  var fenceStart = 0;
  var bodyStart = 0;
  var fenceChar = '';
  var fenceLength = 0;
  var mermaid = false;

  void closeFence(int contentEnd, int spanEnd) {
    final body = text.substring(bodyStart, contentEnd);
    if (mermaid && body.trim().isNotEmpty) {
      spans.add(RichDiagram(fenceStart, spanEnd, body));
    } else {
      spans.add(RichText(fenceStart, spanEnd, text.substring(fenceStart, spanEnd)));
    }
    inFence = false;
    proseStart = spanEnd;
  }

  while (lineStart < text.length) {
    var lineEnd = text.indexOf('\n', lineStart);
    if (lineEnd < 0) lineEnd = text.length;
    final cr = lineEnd > lineStart && text.codeUnitAt(lineEnd - 1) == 13;
    final line = text.substring(lineStart, cr ? lineEnd - 1 : lineEnd);
    if (inFence) {
      if (_closes(line, fenceChar, fenceLength)) {
        closeFence(lineStart, lineEnd < text.length ? lineEnd + 1 : text.length);
      }
    } else {
      final match = _openingFence.firstMatch(line);
      if (match != null && !(match.group(1)!.startsWith('`') && match.group(2)!.contains('`'))) {
        scanProse(proseStart, lineStart);
        final marks = match.group(1)!;
        fenceChar = marks[0];
        fenceLength = marks.length;
        mermaid = _mermaidInfo(match.group(2)!);
        inFence = true;
        fenceStart = lineStart;
        bodyStart = lineEnd < text.length ? lineEnd + 1 : text.length;
      }
    }
    lineStart = lineEnd + 1;
  }
  if (inFence) {
    closeFence(text.length, text.length);
  } else {
    scanProse(proseStart, text.length);
  }
  return spans;
}
