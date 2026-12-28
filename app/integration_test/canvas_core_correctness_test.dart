import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('session launch and relaunch start blank and accept new ink', (tester) async {
    final canvas = find.byWidgetPredicate((widget) =>
      widget is CustomPaint && widget.painter is CanvasPainter);
    core.FrameOut frame() =>
      (tester.widget<CustomPaint>(canvas).painter! as CanvasPainter).frame;

    Future<void> launch() async {
      startCanvasSession();
      await tester.pump();
      await tester.pump();
      expect(frame().tiles, isEmpty);
    }

    Future<void> draw() async {
      final center = tester.getCenter(canvas);
      final gesture = await tester.startGesture(center,
        kind: PointerDeviceKind.stylus);
      await gesture.moveBy(const Offset(40, 20));
      await tester.pump();
      expect(frame().activeMesh.outlinePoints, isNotEmpty);
      await gesture.up();
      await tester.pump();
      expect(frame().activeMesh.outlinePoints, isEmpty);
      expect(frame().activeMesh.indices, isEmpty);
      expect(frame().tiles, isNotEmpty);
    }

    await launch();
    final center = tester.getCenter(canvas);
    final pan = await tester.startGesture(center,
      kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await pan.moveBy(const Offset(20, 30));
    await pan.up();
    binding.handlePointerEventForSource(PointerScrollEvent(
      position: center, scrollDelta: const Offset(0, -100),
      viewId: tester.view.viewId), source: TestBindingEventSource.test);
    await tester.pump();
    expect(frame().tiles, isEmpty);
    final finger = await tester.startGesture(center);
    await finger.moveBy(const Offset(10, 15));
    await tester.pump();
    expect(frame().activeMesh.outlinePoints, isNotEmpty);
    final secondFinger = await tester.startGesture(center + const Offset(75, 0));
    await tester.pump();
    expect(frame().activeMesh.outlinePoints, isEmpty);
    expect(frame().activeMesh.indices, isEmpty);
    expect(frame().tiles, isEmpty);
    await secondFinger.up();
    await finger.up();
    await tester.pump();
    expect(frame().tiles, isEmpty);
    await draw();

    core.pan(dx: 100000, dy: 0);
    await tester.pump();
    expect(frame().tiles, isEmpty);
    core.pan(dx: -100000, dy: 0);
    await tester.pump();
    expect(frame().tiles, isNotEmpty);

    final live = await tester.startGesture(center + const Offset(20, 0),
      kind: PointerDeviceKind.stylus);
    await live.moveBy(const Offset(-10, 25));
    await tester.pump();
    binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump();
    expect(frame().activeMesh.outlinePoints, isEmpty);
    expect(frame().activeMesh.indices, isEmpty);
    await live.up();

    await tester.pumpWidget(const SizedBox.shrink());
    await launch();
    await draw();
  });
}
