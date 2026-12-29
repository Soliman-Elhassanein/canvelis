import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'pump.dart';

Future<void> path(WidgetTester tester, List<Offset> points) async {
  final gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.mouse);
  await tester.pump();
  for (final p in points.skip(1)) {
    await gesture.moveTo(p);
    await tester.pump();
  }
  await gesture.up();
  await tester.pump();
}

Future<void> drawAndSelect(WidgetTester tester, Offset from, Offset to) async {
  await path(tester, [from, Offset.lerp(from, to, 0.5)!, to]);
  await tapDockTool(tester, 'Select');
  await tester.pump();
  final r = Rect.fromPoints(from, to).inflate(20);
  await path(tester, [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft, r.topLeft.translate(0, 1)]);
}
