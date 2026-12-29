import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void expectHighlighterIcon(Finder button, {double size = 24}) {
  final icon = find.descendant(
    of: button,
    matching: find.byWidgetPredicate((widget) => widget is CustomPaint && widget.size == Size.square(size)),
  );
  expect(icon, findsOneWidget);
  expect(icon, paints
    ..path(style: PaintingStyle.stroke, includes: const [Offset(14, 9)])
    ..path(style: PaintingStyle.fill, includes: const [Offset(5, 17)], excludes: const [Offset(2, 15)])
    ..rect(rect: const Rect.fromLTWH(2, 20, 20, 3)));
}
