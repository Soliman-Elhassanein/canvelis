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
  setUpAll(() async {
    await RustLib.init();
    final font = FontLoader('InstrumentSans');
    for (final weight in ['Regular', 'Medium', 'SemiBold']) {
      font.addFont(rootBundle.load('assets/fonts/InstrumentSans-$weight.ttf'));
    }
    await font.load();
  });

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

  testWidgets('header actions, view and more open their own panels', (tester) async {
    for (final width in [375.0, 800.0, 1440.0]) {
      await open(tester, Size(width, 900), pages: true);
      for (final name in ['bookmarks', 'pages', 'help']) {
        await tester.tap(find.byKey(ValueKey('header-$name')));
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey('inspector-body-$name')), findsOneWidget);
        if (name == 'bookmarks') {
          final size = tester.getSize(find.byKey(const ValueKey('inspector')));
          expect(size.height, lessThanOrEqualTo(width == 375 ? 190 : 160));
          if (width > 375) expect(size.width, lessThanOrEqualTo(300));
        }
        await tester.tap(find.byTooltip('Close'));
        await tester.pumpAndSettle();
      }
      await openInspector(tester);
      expect(find.bySemanticsLabel('Lock zoom'), findsOneWidget);
      final fields = [
        for (final key in ['canvas-tool-position', 'Zoom gauge', 'Minimap', 'Layout'])
          tester.getRect(find.byKey(ValueKey(key))),
      ];
      final panY = tester.getCenter(find.text('Lock pan')).dy;
      final spacing = panY - tester.getCenter(find.text('Lock zoom')).dy;
      expect(fields.first.center.dy - panY, closeTo(spacing, 1));
      expect(spacing, 32);
      expect(fields.first.size, const Size(112, 28));
      for (final (index, field) in fields.skip(1).indexed) {
        expect(field.center.dy - fields[index].center.dy, closeTo(spacing, 1));
        expect(field.size, fields.first.size);
        expect(field.left, fields.first.left);
      }
      await tester.tap(find.byKey(const ValueKey('Minimap')));
      await tester.pumpAndSettle();
      final options = find.bySubtype<PopupMenuItem<int>>();
      expect(options, findsNWidgets(5));
      for (final option in tester.elementList(options)) {
        expect(option.size!.width, fields.first.width);
        expect(option.size!.height, lessThanOrEqualTo(spacing));
      }
      await tester.tap(find.text('Top left'));
      await tester.pumpAndSettle();
      await tester.ensureVisible(find.text('Embeds'));
      await tester.tap(find.text('Embeds'));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('inspector-body-embeds')), findsOneWidget);
      await tester.tap(find.byTooltip('Close embeds'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('dock-more-options')));
      await tester.pumpAndSettle();
      expect(find.text('More'), findsOneWidget);
      await tester.tap(find.byTooltip('Close more options'));
      await tester.pumpAndSettle();
      expect(find.text('More'), findsNothing);
    }
  });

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
    expect(panel.right, 1440 - 12);
    expect(panel.top, greaterThan(tester.getRect(find.byKey(const ValueKey('inspector-button'))).bottom));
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

  testWidgets('header tools open Screenshot, Search and Embeds on both canvas types', (tester) async {
    for (final pages in [false, true]) {
      for (final width in [820.0, 1440.0]) {
        await open(tester, Size(width, 900), pages: pages);
        expect(find.byKey(const ValueKey('header-pages')), pages ? findsOneWidget : findsNothing);
        expect(find.descendant(of: find.byKey(const ValueKey('header-copy-area')), matching: find.byIcon(Icons.crop)), findsOneWidget);
        await tester.tap(find.byTooltip('Screenshot'));
        await tester.pumpAndSettle();
        expect(find.text('Drag to screenshot'), findsOneWidget);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Search this canvas'));
        await tester.pumpAndSettle();
        expect(find.text('Search this canvas'), findsOneWidget);
        await tester.tapAt(const Offset(20, 800));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Embeds'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('inspector-body-embeds')), findsOneWidget);
      }
    }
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
    await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
    await tester.pump(const Duration(milliseconds: 250));
    await tester.tap(find.byTooltip('Bookmark this view'));
    await tester.pump();
    await tester.tap(find.byTooltip('Rename Bookmark 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final field = find.byKey(const ValueKey('bookmark-name-field'));
    await tester.pump();
    await tester.enterText(field, 'Intro');
    await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await tester.pump();
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, 'Int');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('inspector')), findsOneWidget, reason: 'Escape closes only the rename dialog');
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

  testWidgets("the header opens Bookmarks and renaming focuses the name field", (tester) async {
    await open(tester, const Size(1440, 900));
    await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Bookmark this view'));
    await tester.pump();
    await tester.tap(find.byTooltip('Rename Bookmark 1'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    final field = find.byKey(const ValueKey('bookmark-name-field'));
    expect(field, findsOneWidget);
    final editable = tester.widget<EditableText>(find.descendant(of: field, matching: find.byType(EditableText)));
    expect(editable.focusNode.hasFocus, isTrue);
  });
}
