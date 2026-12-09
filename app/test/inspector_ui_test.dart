import 'package:canvelis/main.dart';
import 'package:canvelis/screens/inspector.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  Future<void> open(WidgetTester tester, Size size, {bool pages = false}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    if (pages) {
      core.newConfiguredCanvas(config: core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: false,
        defaultPaper: PaperPalette.defaultPaperSpec,
        cover: const core.CoverSpecOut(hasCover: false, showTitle: false),
        assets: const [],
      ));
    }
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(penPopupShown: true, seenHints: {'inkRing', 'pinchExit'}),
      ),
    ));
    await tester.pump();
  }

  Future<void> openInspector(WidgetTester tester) async {
    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
  }

  testWidgets('wide: a 360–420 px side panel with no overlay; the canvas still pans', (tester) async {
    await open(tester, const Size(1440, 900));
    await openInspector(tester);
    final panel = tester.getRect(find.byKey(const ValueKey('inspector')));
    expect(panel.width, inInclusiveRange(360, 420));
    expect(panel.right, 1440);
    expect(find.byType(ModalBarrier), findsNWidgets(1), reason: 'only the route’s own barrier, no dimming overlay');
    final before = core.navigationRevision();
    final drag = await tester.startGesture(const Offset(400, 450), kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
    await drag.moveBy(const Offset(60, 0));
    await tester.pump();
    await drag.up();
    await tester.pump();
    expect(core.navigationRevision(), isNot(before), reason: 'the canvas keeps panning with the inspector open');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const ValueKey('inspector')), findsNothing);
  });

  testWidgets('narrow: a bottom sheet that starts at no more than 60% and closes when dragged down', (tester) async {
    await open(tester, const Size(375, 740));
    await openInspector(tester);
    await tester.pump(const Duration(milliseconds: 250));
    final panel = tester.getRect(find.byKey(const ValueKey('inspector')));
    expect(panel.height, lessThanOrEqualTo(740 * 0.6 + 1));
    expect(panel.bottom, 740);
    await tester.drag(find.byKey(const ValueKey('inspector-handle')), const Offset(0, 300));
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('inspector')), findsNothing);
  });

  testWidgets('Pages canvases get Paper, Pages, View and Cover; paper changes apply at once', (tester) async {
    await open(tester, const Size(1440, 900), pages: true);
    await openInspector(tester);
    for (final s in InspectorSection.values) {
      expect(find.byKey(ValueKey('inspector-section-${s.name}')), findsOneWidget);
    }
    await tester.tap(find.byKey(const ValueKey('inspector-section-paper')));
    await tester.pump();
    expect(find.byKey(const ValueKey('locked-structure-card')), findsOneWidget);
    await tester.tap(find.text('Dotted').first);
    await tester.pump();
    expect(core.canvasSpaceInfo().defaultPaper.pattern == core.PaperPattern.dotted ||
        core.listPages().first.paper.pattern == core.PaperPattern.dotted, isTrue);
    await tester.tap(find.byKey(const ValueKey('inspector-section-cover')));
    await tester.pump();
    expect(find.byKey(const ValueKey('locked-structure-card')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('inspector-section-pages')));
    await tester.pump();
    expect(find.byKey(const ValueKey('inspector-body-pages')), findsOneWidget);
  });

  testWidgets('Infinite canvases have no Pages or Cover sections', (tester) async {
    await open(tester, const Size(1440, 900));
    await openInspector(tester);
    expect(find.byKey(const ValueKey('inspector-section-pages')), findsNothing);
    expect(find.byKey(const ValueKey('inspector-section-cover')), findsNothing);
    expect(find.byKey(const ValueKey('inspector-section-view')), findsOneWidget);
  });
}
