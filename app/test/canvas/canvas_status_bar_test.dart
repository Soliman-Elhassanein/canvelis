import 'package:canvelis/canvas_screen/canvas_status_bar.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const channel = MethodChannel('canvelis/status_bar');
  final calls = <MethodCall>[];

  void expectCalls(List<bool> values) {
    expect(calls.map((call) => call.method), everyElement('setFocusMode'));
    expect(calls.map((call) => call.arguments), values);
  }

  setUp(() {
    calls.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
  });

  testWidgets('focus belongs to one canvas and restores once on toggle or exit', (tester) async {
    final bar = CanvasStatusBar();
    expect(bar.supported, isTrue);
    expect(bar.enabled, isFalse);
    bar.setEnabled(true);
    expect(bar.enabled, isTrue);
    bar.setEnabled(true);
    bar.resume();
    bar.setEnabled(false);
    bar.resume();
    bar.dispose();
    expectCalls([true, true, false]);

    CanvasStatusBar()
      ..setEnabled(true)
      ..dispose();
    expectCalls([true, true, false, true, false]);
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS}));

  testWidgets('Android reapplies after rotation and keyboard dismissal without leaking into the library', (tester) async {
    final bar = CanvasStatusBar();
    bar.follow(landscape: false, keyboard: false);
    bar.setEnabled(true);
    bar.follow(landscape: true, keyboard: false);
    bar.follow(landscape: true, keyboard: false);
    bar.follow(landscape: true, keyboard: true);
    bar.follow(landscape: true, keyboard: false);
    await tester.pump(const Duration(milliseconds: 900));
    expectCalls([true, true]);
    await tester.pump(const Duration(milliseconds: 300));
    expectCalls([true, true, true]);
    bar.follow(landscape: true, keyboard: true);
    bar.follow(landscape: true, keyboard: false);
    bar.dispose();
    await tester.pump(const Duration(seconds: 2));
    expectCalls([true, true, true, false]);
  }, variant: const TargetPlatformVariant({TargetPlatform.android}));

  testWidgets('View toggles only the status bar in every canvas layout', (tester) async {
    addTearDown(tester.view.reset);
    tester.view.devicePixelRatio = 1;
    final bar = CanvasStatusBar();
    for (final layout in CanvasLayout.values) {
      for (final size in [const Size(375, 740), const Size(820, 1180), const Size(1440, 900)]) {
        tester.view.physicalSize = size;
        await tester.pumpWidget(MaterialApp(
          theme: CanvelisTheme.dark(),
          home: Scaffold(body: SingleChildScrollView(child: StatefulBuilder(builder: (context, update) =>
            canvasViewSection(
              toolPosition: ToolPosition.bottom,
              toolPositionOverride: null,
              minimapPosition: MinimapPosition.bottomRight,
              zoomGaugePosition: ZoomGaugePosition.right,
              layout: layout,
              statusBar: bar.supported ? (hidden: bar.enabled, toggle: (bool value) => update(() => bar.setEnabled(value))) : null,
              lockZoom: false,
              lockPan: false,
              embedsOverTools: false,
              onEmbedsOverToolsChanged: (_) {},
              onSelectToolPosition: (_) {},
              onMinimapPositionChanged: (_) {},
              onZoomGaugePositionChanged: (_) {},
              onLayoutChanged: (_) => fail('Focus changed the layout'),
              onLockZoomChanged: (_) {},
              onLockPanChanged: (_) {},
              onExport: () {},
            ),
          ))),
        ));
        final toggle = find.text('Hide status bar');
        if (!bar.supported) {
          expect(toggle, findsNothing);
          continue;
        }
        await tester.tap(toggle);
        await tester.pump();
        expect(bar.enabled, isTrue);
        await tester.tap(toggle);
        await tester.pump();
        expect(bar.enabled, isFalse);
        expectCalls([true, false]);
        calls.clear();
      }
    }
    bar.dispose();
  }, variant: const TargetPlatformVariant({TargetPlatform.android, TargetPlatform.iOS, TargetPlatform.linux}));

  testWidgets('desktop never requests a system bar change', (tester) async {
    final bar = CanvasStatusBar();
    expect(bar.supported, isFalse);
    bar.setEnabled(true);
    bar.resume();
    bar.dispose();
    expect(bar.enabled, isFalse);
    expect(calls, isEmpty);
  }, variant: const TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.macOS, TargetPlatform.windows}));
}
