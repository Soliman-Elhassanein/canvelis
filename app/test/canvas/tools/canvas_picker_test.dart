import 'package:canvelis/screens/canvas_picker.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late List<int?> picks;
  late bool failed;
  Future<void> start(WidgetTester tester, {bool missingBoundary = false}) async {
    picks = [];
    failed = false;
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final key = GlobalKey();
    await tester.pumpWidget(MaterialApp(home: Stack(fit: StackFit.expand, children: [
      RepaintBoundary(key: key, child: const ColoredBox(color: Color(0xFF113355), child: Stack(children: [
        Positioned(left: 50.5, top: 30, width: 0.5, height: 100, child: ColoredBox(color: Color(0xFFABCDEF))),
      ]))),
      CanvasPicker(boundary: missingBoundary ? GlobalKey() : key, prepared: true,
          canvasChanged: false, navigate: (_) {}, fitAll: () {}, finish: picks.add, failed: () {
        failed = true;
        picks.add(null);
      }),
    ])));
    for (var i = 0; i < 50 && picks.isEmpty && find.byType(RawImage).evaluate().isEmpty; i++) {
      await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 5)));
      await tester.pump();
    }
  }

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
    testWidgets('$kind picks only the physical pixel at release', (tester) async {
      await start(tester);
      final first = await tester.startGesture(const Offset(50.49, 75), kind: kind);
      await tester.pump();
      expect(find.text('#113355'), findsOneWidget);
      final other = await tester.startGesture(const Offset(100, 80),
          kind: kind == PointerDeviceKind.touch ? PointerDeviceKind.mouse : PointerDeviceKind.touch);
      await other.up();
      expect(picks, isEmpty);
      await first.moveTo(const Offset(50.99, 75));
      await tester.pump();
      expect(find.text('#ABCDEF'), findsOneWidget);
      await first.up();
      expect(picks, [0xFFABCDEF]);
    });
  }

  testWidgets('two stationary fingers cannot pick on either release', (tester) async {
    await start(tester);
    final first = await tester.startGesture(const Offset(50.49, 75));
    final second = await tester.startGesture(const Offset(100, 80));
    await first.up();
    await second.up();
    expect(picks, isEmpty);
    await tester.tapAt(const Offset(50.99, 75));
    expect(picks, [0xFFABCDEF]);
  });

  testWidgets('hover previews and releasing over the bar cancels', (tester) async {
    await start(tester);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: const Offset(50.6, 75));
    await mouse.moveTo(const Offset(50.7, 75));
    await tester.pump();
    expect(find.text('#ABCDEF'), findsOneWidget);
    await mouse.down(const Offset(50.7, 75));
    await mouse.moveTo(tester.getCenter(find.text('Pick from canvas')));
    await mouse.up();
    expect(picks, [null]);
    await mouse.removePointer();
  });

  for (final action in ['Escape', 'Cancel', 'system', 'outside', 'failure']) {
    testWidgets('$action discards the pick', (tester) async {
      await start(tester, missingBoundary: action == 'failure');
      if (action == 'failure') {
        await tester.pump(const Duration(milliseconds: 1500));
      } else {
        final gesture = await tester.startGesture(const Offset(150, 80));
        switch (action) {
          case 'Escape':
            await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          case 'Cancel':
            await tester.tap(find.text('Cancel'));
          case 'system':
            await gesture.cancel();
          case 'outside':
            await gesture.moveTo(const Offset(-1, 100));
        }
        if (action != 'system') await gesture.up();
      }
      expect(picks, [null]);
      expect(failed, action == 'failure');
    });
  }
}
