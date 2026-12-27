import 'package:flutter/painting.dart';
import 'package:flutter/material.dart' show Colors;

import '../../theme/brand.dart';
import 'text_box.dart';
import 'text_marks.dart';

TextBoxLayout recorderRest((String, BigInt) sound) {
  final layout = TextBoxLayout('', color: darkTextColor, size: 14, width: 290, minHeight: 60);
  void box(double x, double y, double w, double h, double radius, Color color) {
    final rect = RRect.fromRectAndRadius(Rect.fromLTWH(x, y, w, h), Radius.circular(radius));
    layout.shapes.add((box: rect, line: const [], color: color, stroke: 0));
  }
  void label(String text, Offset at, double width, int marks) {
    TextStyle style(int flags) => textBoxStyle(darkTextColor, marks == codeText ? 15 : 14, marks: flags);
    final block = TextBlock(text, [(start: 0, end: text.length, marks: marks)], style, fromRight: startsFromRight(text));
    block.painter.layout();
    final scale = block.painter.width > width ? width / block.painter.width : 1.0;
    if (scale < 1) {
      block.painter.dispose();
      final small = TextBlock(text, block.parts, (flags) => style(flags).apply(fontSizeFactor: scale), fromRight: block.fromRight);
      small.painter.layout();
      layout.blocks.add(small..at = at);
    } else {
      layout.blocks.add(block..at = at);
    }
  }
  box(0, 0, 290, 60, 12, lightTextColor);
  box(8, 8, 44, 44, 22, darkTextColor);
  layout.shapes.add((box: null, line: const [Offset(25, 21), Offset(39, 30), Offset(25, 39)], color: Colors.white, stroke: 0));
  box(62, 39, 113, 4, 2, recorderTrackColor);
  box(62, 34, 14, 14, 7, recorderSeekColor);
  box(248, 22, 16, 16, 8, recorderRecordColor);
  final seconds = sound.$2 ~/ BigInt.from(48000);
  label(sound.$1.replaceAll(RegExp(r'[\r\n]'), ' '), const Offset(62, 10), 113, boldText);
  label('${seconds ~/ BigInt.from(60)}:${(seconds % BigInt.from(60)).toString().padLeft(2, '0')}', const Offset(184, 21), 49, codeText);
  return layout;
}

void paintRecorderRest(Canvas canvas, (String, BigInt) sound, Rect at) {
  final layout = recorderRest(sound);
  canvas
    ..save()
    ..translate(at.left, at.top)
    ..scale(at.width / 290, at.height / 60);
  layout.paint(canvas);
  canvas.restore();
  layout.dispose();
}
