import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../../src/rust/api.dart' show EmbedFrame, TextEmbed, TypedPageOut;
import '../../theme/brand.dart' show darkTextColor, lightTextColor, highlightColor, quoteColor;
import 'text_marks.dart';

const textBoxPadding = EdgeInsets.symmetric(horizontal: 6, vertical: 4);
const textBoxSize = 20.0;
const leastTextBoxWidth = 24.0;
const typedPagePadding = EdgeInsets.symmetric(horizontal: 26, vertical: 20);
const typedPageSize = textBoxSize;
const typedPageDefaultWidth = 540.0;
const typedPageMinHeight = 200.0;

TextStyle textBoxStyle(Color color, double size, {int marks = 0, int heading = 0}) {
  if (markInk(marks) case final ink?) color = Color(ink);
  final code = marks & codeText != 0;
  final grey = marks & greyMark != 0;
  final highlighted = marks & highlightedText != 0;
  return TextStyle(
    color: grey ? color.withValues(alpha: 0.6) : highlighted && color.computeLuminance() > 0.35 ? darkTextColor : color,
    fontFamily: code ? codeFamily : textFamily,
    fontFamilyFallback: code ? const [textFamily, arabicFamily] : const [arabicFamily],
    fontSize: size * headingScale[heading] * (code ? codeScale : 1),
    height: headingHeight[heading] / (code ? codeScale : 1),
    fontWeight: marks & boldText != 0 && !code ? FontWeight.w700 : FontWeight.w400,
    fontStyle: marks & slantedText != 0 ? FontStyle.italic : FontStyle.normal,
  );
}

typedef TextShape = ({RRect? box, List<Offset> line, Color color, double stroke});

void addInlineShapes(List<TextShape> shapes, int marks, Color ink, Rect area, double size) {
  void fill(Rect rect, Color color) =>
      shapes.add((box: RRect.fromRectAndRadius(rect, Radius.zero), line: const [], color: color, stroke: 0));
  if (marks & (highlightedText | fillMask) != 0) {
    fill(area, markBackground(marks) == null ? highlightColor : Color(markBackground(marks)!));
  }
  if (marks & (underlineText | dashedText) == 0) return;
  final top = area.bottom - size * .15;
  final step = marks & dashedText == 0 ? area.width : size * .45;
  final dash = marks & dashedText == 0 ? step : size * .28;
  for (var x = area.left; x < area.right; x += step) {
    fill(Rect.fromLTRB(x, top, math.min(x + dash, area.right), top + size * .065), ink);
  }
}

class TextBlock {
  TextBlock(this.text, this.parts, this.style, {required this.fromRight, this.left = 0, this.right = 0, this.sources = const [0]});

  final String text;
  final List<TextPart> parts;
  final TextStyle Function(int marks) style;
  final bool fromRight;
  final double left;
  final double right;
  final List<int> sources;
  Offset at = Offset.zero;

  double get size => style(0).fontSize!;

  late final painter = TextPainter(
    text: TextSpan(style: style(0), children: [
      for (final (:start, :end, :marks) in parts) TextSpan(text: text.substring(start, end), style: style(marks)),
    ]),
    textDirection: fromRight ? TextDirection.rtl : TextDirection.ltr,
  );

  Rect get area => at & painter.size;

  int sourceAt(Offset point) {
    final shown = painter.getPositionForOffset(point - at).offset;
    final part = parts.lastIndexWhere((part) => part.start <= shown);
    return part < 0 ? sources.first : sources[part] + shown - parts[part].start;
  }
}

Color readableTextColor(Color color, Color? background) {
  if (background == null) return color;
  final ground = background.computeLuminance() + .05;
  double contrast(Color ink) {
    final value = ink.computeLuminance() + .05;
    return math.max(value, ground) / math.min(value, ground);
  }
  if (contrast(color) >= 4.5) return color;
  if (contrast(darkTextColor) >= 4.5) return darkTextColor;
  if (contrast(lightTextColor) >= 4.5) return lightTextColor;
  return ground >= .225 ? Colors.black : Colors.white;
}

class TextBoxLayout {
  TextBoxLayout.fromEmbed(TextEmbed text, double width, {Color? paper, bool showMarkdown = false}) : this(text.text, showMarkdown: showMarkdown, color: Color(text.color), size: text.size,
      width: width, background: text.background == null ? paper : Color(text.background!));

  TextBoxLayout.fromPage(TypedPageOut page, double width, {required Color ink, required Color paper})
      : this(page.text, color: ink, size: typedPageSize, width: width, background: paper,
          padding: typedPagePadding, minHeight: typedPageMinHeight);

  TextBoxLayout(String text, {required Color color, required this.size, required double width, bool hug = false, bool showMarkdown = false, this.background,
      this.padding = textBoxPadding, this.minHeight = 0})
      : color = readableTextColor(color, background) {
    var sections = [for (final line in textLines(text)) ?_section(text, showMarkdown ? asWritten(line) : line)];
    if (sections.isEmpty && minHeight <= 0) sections = [for (final line in textLines(text)) ?_section(text, asWritten(line))];
    final inner = math.max(1.0, width - padding.horizontal);
    void across(double room) {
      for (final (:block, line: _) in sections) {
        final own = math.max(1.0, room - block.left - block.right);
        block.painter.layout(minWidth: own, maxWidth: own);
      }
    }

    across(inner);
    var room = inner;
    if (hug) {
      final widest = sections.fold(0.0, (most, section) => math.max(most,
          section.block.painter.maxIntrinsicWidth + section.block.left + section.block.right));
      room = math.min(inner, math.max(leastTextBoxWidth - padding.horizontal, (widest + 0.01).ceilToDouble()));
      if (room < inner) across(room);
    }
    _stack(sections, room);
    if (background case final fill?) {
      shapes.insert(0, (box: RRect.fromRectAndRadius(Offset.zero & box, Radius.zero), line: const [], color: fill, stroke: 0));
    }
  }

  final Color color;
  final Color? background;
  final double size;
  final EdgeInsets padding;
  final double minHeight;
  final shapes = <TextShape>[];
  final blocks = <TextBlock>[];
  late final Size box;

  int? sourceAt(Offset point) =>
      (blocks.where((block) => point.dy < block.area.bottom).firstOrNull ?? blocks.lastOrNull)?.sourceAt(point);

  String get plain => blocks.map((block) => block.text).join('\n');

  ({TextBlock block, TextLine line})? _section(String text, TextLine line) {
    if (line.kind == TextLineKind.fence) return null;
    final blank = text.substring(line.start, line.end).trim().isEmpty;
    if (blank && line.kind != TextLineKind.code) return null;
    final code = line.kind == TextLineKind.code;
    final shown = StringBuffer();
    final parts = <TextPart>[];
    final sources = <int>[];
    if (line.kind != TextLineKind.rule) {
      for (final (:start, :end, :marks) in textParts(text, line)) {
        if (marks & greyMark != 0) continue;
        final from = shown.length;
        shown.write(text.substring(start, end));
        parts.add((start: from, end: shown.length, marks: marks));
        sources.add(start);
      }
    }
    final words = shown.toString();
    final fromRight = !code && startsFromRight(words);
    final base = line.kind == TextLineKind.quote ? color.withValues(alpha: color.a * 0.72) : color;
    final heading = line.kind == TextLineKind.heading ? line.level : 0;
    final lead = size * switch (line.kind) {
      TextLineKind.item => 1.3 * (line.level + 1),
      TextLineKind.quote => 0.75,
      TextLineKind.code => 0.7 * codeScale,
      _ => 0,
    };
    final block = TextBlock(words, parts, (marks) => textBoxStyle(base, size, heading: heading, marks: code ? codeText : marks),
        fromRight: fromRight, left: fromRight ? 0 : lead, right: fromRight || code ? lead : 0, sources: sources.isEmpty ? [line.start] : sources);
    return (block: block, line: line);
  }

  void _stack(List<({TextBlock block, TextLine line})> sections, double room) {
    var y = padding.top;
    final left = padding.left;
    for (final (index, (:block, :line)) in sections.indexed) {
      final next = index + 1 < sections.length ? sections[index + 1].line.kind : null;
      final previous = index > 0 ? sections[index - 1].line.kind : null;
      if (line.kind == TextLineKind.rule) {
        final thick = size * 0.075;
        _fill(Rect.fromLTWH(left, y + size * 0.5, room, thick), color.withValues(alpha: color.a * 0.25));
        y += size + thick + (next == null ? 0 : size * 0.3);
        block.painter.dispose();
        continue;
      }
      final code = line.kind == TextLineKind.code;
      final padded = size * codeScale * 0.5;
      if (code && previous != TextLineKind.code) y += padded;
      block.at = Offset(left + block.left, y);
      final height = block.painter.height;
      if (code) {
        final top = previous == TextLineKind.code ? y : y - padded;
        final bottom = y + height + (next == TextLineKind.code ? 0 : padded);
        final round = Radius.circular(size * 0.2);
        shapes.add((
          box: RRect.fromLTRBAndCorners(left, top, left + room, bottom,
              topLeft: previous == TextLineKind.code ? Radius.zero : round,
              topRight: previous == TextLineKind.code ? Radius.zero : round,
              bottomLeft: next == TextLineKind.code ? Radius.zero : round,
              bottomRight: next == TextLineKind.code ? Radius.zero : round),
          line: const [], color: color.withValues(alpha: color.a * 0.08), stroke: 0,
        ));
      }
      if (line.kind == TextLineKind.quote) {
        final thick = size * 0.15;
        _fill(Rect.fromLTWH(block.fromRight ? left + room - thick : left, y, thick, height), quoteColor);
      }
      blocks.add(block);
      if (line.kind == TextLineKind.item) _mark(block, line, room);
      _ground(block);
      y += height;
      if (code && next != TextLineKind.code) y += padded;
      final together = next == null || line.kind == TextLineKind.item && next == TextLineKind.item ||
          code && next == TextLineKind.code;
      if (!together) y += size * 0.3;
    }
    box = Size(room + padding.horizontal, math.max(minHeight, y + padding.bottom));
  }

  void _fill(Rect rect, Color color, [double radius = 0]) =>
      shapes.add((box: RRect.fromRectAndRadius(rect, Radius.circular(radius)), line: const [], color: color, stroke: 0));

  void _mark(TextBlock block, TextLine line, double room) {
    final baseline = block.at.dy + block.painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    final gap = size * 0.4;
    double start(double width) => block.fromRight
        ? padding.left + room - block.right + gap
        : block.at.dx - gap - width;
    final todo = line.mark.startsWith('[');
    if (!todo && line.mark.length == 1) {
      final side = size * 0.28;
      _fill(Rect.fromLTWH(start(side), baseline - size * 0.36 - side / 2, side, side), color, side / 2);
      return;
    }
    if (!todo) {
      final number = TextBlock(line.mark, [(start: 0, end: line.mark.length, marks: 0)], (_) => textBoxStyle(color, size),
          fromRight: block.fromRight)
        ..painter.layout();
      number.at = Offset(start(number.painter.width),
          baseline - number.painter.computeDistanceToActualBaseline(TextBaseline.alphabetic));
      blocks.insert(blocks.length - 1, number);
      return;
    }
    final side = size * 0.68;
    final box = Rect.fromLTWH(start(side), baseline - size * 0.71, side, side);
    shapes.add((
      box: RRect.fromRectAndRadius(box, Radius.circular(size * 0.12)),
      line: const [], color: color, stroke: size * 0.075,
    ));
    if (line.mark != '[x]') return;
    shapes.add((
      box: null,
      line: [box.topLeft + Offset(side * 0.22, side * 0.52), box.topLeft + Offset(side * 0.43, side * 0.72),
        box.topLeft + Offset(side * 0.79, side * 0.3)],
      color: color, stroke: size * 0.09,
    ));
  }

  void _ground(TextBlock block) {
    if (block.parts.every((part) => part.marks & groundMarks == 0)) return;
    if (block.parts.length == 1 && block.parts.single.marks == codeText && block.right > 0) return;
    final lines = TextLines(block.painter);
    for (final (:start, :end, :marks) in block.parts) {
      if (marks & groundMarks == 0) continue;
      for (final box in block.painter.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end))) {
        final baseline = lines.baselineAt((box.top + box.bottom) / 2);
        Rect band(double above, double below, double beside) => Rect.fromLTRB(box.left - beside * block.size,
            baseline - above * block.size, box.right + beside * block.size, baseline + below * block.size).shift(block.at);
        final ink = block.style(marks).color!;
        addInlineShapes(shapes, marks, ink, band(0.95, 0.27, 0), block.size);
        if (marks & codeText != 0) _fill(band(0.9, 0.3, 0.14), color.withValues(alpha: color.a * 0.08), size * 0.2);
        if (marks & struckText != 0) _fill(band(0.33, -0.26, 0), ink);
      }
    }
  }

  void paint(Canvas canvas, {Rect? seen}) {
    for (final (:box, :line, :color, :stroke) in shapes) {
      if (seen != null && box != null && !box.outerRect.overlaps(seen)) continue;
      final paint = Paint()..color = color;
      if (stroke > 0) {
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round;
      }
      if (box != null) {
        canvas.drawRRect(box, paint);
      } else {
        canvas.drawPath(Path()..addPolygon(line, false), paint);
      }
    }
    for (final block in blocks) {
      if (seen == null || block.area.overlaps(seen)) block.painter.paint(canvas, block.at);
    }
  }

  void dispose() {
    for (final block in blocks) {
      block.painter.dispose();
    }
  }
}

class TextLines {
  TextLines(TextPainter painter) : metrics = painter.computeLineMetrics();

  final List<LineMetrics> metrics;

  int indexAt(double y) {
    var (low, high) = (0, metrics.length - 1);
    while (low < high) {
      final middle = (low + high) ~/ 2;
      final line = metrics[middle];
      if (y < line.baseline + line.descent) {
        high = middle;
      } else {
        low = middle + 1;
      }
    }
    return low;
  }

  double baselineAt(double y) => metrics[indexAt(y)].baseline;
}

extension TextFrame on EmbedFrame {
  double get textScale => rect[2] / pageWidth;
}

void paintTextBox(Canvas canvas, TextBoxLayout layout, Rect at, double scale, {Size? viewport}) {
  canvas
    ..save()
    ..translate(at.left, at.top)
    ..scale(scale);
  layout.paint(canvas, seen: viewport == null
      ? null
      : Rect.fromLTWH(-at.left / scale, -at.top / scale, viewport.width / scale, viewport.height / scale));
  canvas.restore();
}

void paintTextEmbed(Canvas canvas, TextEmbed text, Rect at, double width) {
  final layout = TextBoxLayout.fromEmbed(text, width);
  paintTextBox(canvas, layout, at, at.width / width);
  layout.dispose();
}
