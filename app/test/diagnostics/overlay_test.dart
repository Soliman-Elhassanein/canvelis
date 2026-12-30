import 'package:canvelis/performance.dart';
import 'package:canvelis/screens/performance_overlay.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('overlay only shows chosen values and lets all input through at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 720);
      addTearDown(tester.view.reset);
      final display = ValueNotifier<InkSummary?>(null);
      addTearDown(display.dispose);
      final received = <PointerDeviceKind>[];
      await tester.pumpWidget(MaterialApp(home: Scaffold(body: Stack(fit: StackFit.expand, children: [
        Listener(behavior: HitTestBehavior.opaque, onPointerDown: (event) => received.add(event.kind)),
        InkOverlay(display: display, metrics: const {PerformanceMetric.fps}),
      ]))));
      final label = find.text('Ink FPS  —');
      expect(label, findsOneWidget);
      const kinds = [PointerDeviceKind.mouse, PointerDeviceKind.stylus, PointerDeviceKind.touch];
      for (final kind in kinds) {
        final gesture = await tester.startGesture(tester.getCenter(label), kind: kind);
        await gesture.up();
      }
      expect(received, kinds);
      expect(tester.takeException(), isNull);
    });
  }
}
