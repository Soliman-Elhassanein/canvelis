import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/memory_store.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  Future<void> openLaser(WidgetTester tester, {NotedAutosave? autosave}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      home: CanvasScreen(inkLayer: false, autosave: autosave,
          settings: const DeviceSettings(penPopupShown: true)),
    ));
    await tester.pump();
    await tester.tap(find.byTooltip('Laser'));
    await tester.pump();
  }

  testWidgets('panning past the last page with Laser does not append a page', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    core.jumpToPage(index: 0, fitMode: 1);
    await openLaser(tester);
    final before = core.navigationRevision();
    final drag = await tester.startGesture(const Offset(600, 600), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await drag.moveBy(const Offset(0, -500));
    await tester.pump();
    await drag.up();
    await tester.pump();
    expect(core.navigationRevision(), isNot(before));
    expect(core.listPages(), hasLength(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a Laser contact stays out of autosave across a switch back to Pen', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final calls = <String>[];
    await openLaser(tester, autosave: NotedAutosave(calls.add));
    final pen = await tester.startGesture(const Offset(600, 450), kind: PointerDeviceKind.stylus);
    await tester.pump();
    await pen.moveBy(const Offset(60, 20));
    await tester.pump(const Duration(milliseconds: 600));
    tester.widget<CanvasDock>(find.byType(CanvasDock)).onSelectTool(core.Tool.draw);
    await tester.pump();
    await pen.moveBy(const Offset(50, 10));
    await pen.up();
    await tester.pump();
    expect(calls, isNot(contains('autosave.edited')));
    expect(core.canUndo(), isFalse);
    await tester.tapAt(const Offset(600, 450), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(calls, contains('autosave.edited'));
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
