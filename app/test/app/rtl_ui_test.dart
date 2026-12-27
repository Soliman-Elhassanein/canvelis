import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('right-to-left puts the gauge and the inspector on the left', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      builder: (context, child) => Directionality(textDirection: TextDirection.rtl, child: child!),
      home: const CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
      ),
    ));
    await tester.pump();
    expect(tester.getRect(find.byKey(const ValueKey('depth-gauge'))).left, lessThan(100));
    expect(tester.getCenter(find.byType(CanvasDock)).dx, closeTo(720, 40), reason: 'the bottom dock stays centered');
    await tester.tap(find.byKey(const ValueKey('inspector-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(tester.getRect(find.byKey(const ValueKey('inspector'))).left, 12);
    expect(tester.takeException(), isNull);
  });
}
