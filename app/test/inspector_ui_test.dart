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
        settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
      ),
    ));
    await tester.pump();
  }

  Future<void> openInspector(WidgetTester tester) async {
    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
  }

  for (final (device, size, point, kind) in [
    ('desktop', const Size(1440, 900), const Offset(400, 450), PointerDeviceKind.mouse),
    ('tablet', const Size(768, 1024), const Offset(200, 250), PointerDeviceKind.touch),
    ('phone', const Size(375, 740), const Offset(160, 180), PointerDeviceKind.touch),
  ]) {
    testWidgets('$device: pressing the canvas dismisses Settings without drawing', (tester) async {
      await open(tester, size);
      await openInspector(tester);
      final inspector = find.byKey(const ValueKey('inspector'));
      expect(inspector, findsOneWidget);
      expect(tester.getRect(inspector).contains(point), isFalse);
      expect(core.canUndo(), isFalse);
      final navigation = core.navigationRevision();

      final dismiss = await tester.startGesture(point, kind: kind);
      await tester.pump();
      await dismiss.up();
      await tester.pump();

      expect(inspector, findsNothing);
      expect(core.canUndo(), isFalse);
      expect(core.navigationRevision(), navigation);

      final stroke = await tester.startGesture(point, kind: kind);
      await stroke.moveBy(const Offset(50, 0));
      await stroke.up();
      await tester.pump();
      expect(core.canUndo(), isTrue);
      await tester.tap(find.byTooltip('Undo'));
      await tester.pump();
      expect(core.canUndo(), isFalse);
    });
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
    for (final s in [InspectorSection.paper, InspectorSection.pages, InspectorSection.view, InspectorSection.cover]) {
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
    await tester.tap(find.byTooltip('Close'));
    await tester.pump();
    expect(find.byKey(const ValueKey('inspector')), findsNothing);
  });

  testWidgets('typing a bookmark name edits the text, not the canvas', (tester) async {
    await open(tester, const Size(1440, 900));
    await tester.tap(find.byKey(const ValueKey('gauge-add-flag')));
    await tester.pump(const Duration(milliseconds: 250));
    final field = find.byKey(const ValueKey('bookmark-name-field'));
    await tester.pump();
    await tester.enterText(field, 'Intro');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    expect(tester.widget<TextField>(field).controller!.text, 'Int');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('inspector')), findsNothing, reason: 'Escape still closes the panel');
  });

  testWidgets('the Pages list follows an Undo made from the dock while it is open', (tester) async {
    await open(tester, const Size(1440, 900), pages: true);
    await openInspector(tester);
    await tester.tap(find.byKey(const ValueKey('inspector-section-pages')));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('pages-add-end-button')));
    await tester.pump();
    expect(find.byKey(const ValueKey('page-item-1')), findsOneWidget);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    await tester.pump();
    expect(core.listPages(), hasLength(1));
    expect(find.byKey(const ValueKey('page-item-1')), findsNothing);
  });

  testWidgets("the gauge's Add bookmark opens Bookmarks with the cursor in the name field", (tester) async {
    await open(tester, const Size(1440, 900));
    await tester.tap(find.byKey(const ValueKey('gauge-add-flag')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final field = find.byKey(const ValueKey('bookmark-name-field'));
    expect(field, findsOneWidget);
    final editable = tester.widget<EditableText>(find.descendant(of: field, matching: find.byType(EditableText)));
    expect(editable.focusNode.hasFocus, isTrue);
  });
}
