import 'dart:ui' show SemanticsAction;

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/tool_controls.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/screens/desktop_window.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/endless_sheet.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/highlighter_icon.dart';
import '../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    final font = FontLoader('InstrumentSans');
    for (final weight in ['Regular', 'Medium', 'SemiBold', 'Bold']) {
      font.addFont(rootBundle.load('assets/fonts/InstrumentSans-$weight.ttf'));
    }
    await font.load();
  });

  late DeviceSettings saved;

  Future<void> open(WidgetTester tester, Size size, DeviceSettings settings, {
    String title = 'Canvas',
    VoidCallback? onBack,
    TextDirection direction = TextDirection.ltr,
    EdgeInsets padding = EdgeInsets.zero,
    double textScale = 1,
    bool boldText = false,
    bool pages = false,
    double uiScale = 1,
    double pixelRatio = 1,
  }) async {
    tester.view.devicePixelRatio = pixelRatio;
    tester.view.physicalSize = size * pixelRatio;
    addTearDown(tester.view.reset);
    saved = settings;
    await tester.pumpWidget(const SizedBox.shrink());
    if (pages) {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    } else {
      core.loadScene(seed: BigInt.zero, strokes: 0);
    }
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      builder: (context, child) => MediaQuery(
        data: MediaQuery.of(context).copyWith(
            padding: padding, viewPadding: padding, textScaler: TextScaler.linear(textScale), boldText: boldText),
        child: AppScaleWrapper(
          scale: uiScale,
          child: Directionality(textDirection: direction, child: child!),
        ),
      ),
      home: CanvasScreen(
        inkLayer: false,
        title: title,
        onBack: onBack,
        settings: settings,
        onUpdateSettings: (next) async => saved = next,
      ),
    ));
    await tester.pump();
  }

  const quietHints = {'penMenuHint', 'highlighterMenuHint', 'pinchExit'};
  double dockOpacity(WidgetTester tester) => tester
      .widgetList<AnimatedOpacity>(find.ancestor(of: find.byType(CanvasDock), matching: find.byType(AnimatedOpacity)))
      .first
      .opacity;
  const desktop = Size(1440, 900);
  const phone = Size(375, 740);

  const compact = DeviceSettings(compact: true, penPopupShown: true, seenHints: quietHints);

  for (final size in [phone, const Size(820, 1024), desktop]) {
    testWidgets('assistant keeps its draft and size while the canvas stays writable at ${size.width}', (tester) async {
      await open(tester, size, const DeviceSettings(penPopupShown: true, seenHints: quietHints), onBack: () {});
      final toggle = find.byTooltip('Assistant');
      final draft = find.byKey(const ValueKey('assistant-draft'));
      final handle = find.byKey(const ValueKey('assistant-resize'));
      expect(draft, findsNothing);
      await tester.tap(toggle);
      await tester.pump();
      await tester.enterText(draft, 'Compare these notes');
      await tester.pump();
      final initial = tester.getBottomRight(handle);
      await tester.drag(handle, const Offset(-64, -52));
      await tester.pump();
      final resized = tester.getBottomRight(handle);
      expect(resized.dx, lessThan(initial.dx));
      expect(resized.dy, lessThan(initial.dy));
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
      final pen = await tester.startGesture(const Offset(160, 200), kind: PointerDeviceKind.stylus);
      await tester.pump();
      await pen.moveBy(const Offset(36, 48));
      await tester.pump();
      await pen.up();
      await tester.pump();
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      expect(draft, findsOneWidget);
      await tester.tap(toggle);
      await tester.pump();
      expect(draft, findsNothing);
      await tester.tap(toggle);
      await tester.pump();
      expect(find.text('Compare these notes'), findsOneWidget);
      expect(tester.getBottomRight(handle), resized);
      if (size == desktop) {
        await tester.tap(find.byTooltip('Screenshot'));
        await tester.pumpAndSettle();
        expect(draft, findsNothing);
        await tester.tap(find.text('Cancel'));
        await tester.pumpAndSettle();
        expect(find.text('Compare these notes'), findsOneWidget);
        await tester.tap(find.byKey(const ValueKey('embed-pill-assistant')));
        await tester.pumpAndSettle();
        expect(tester.getBottomRight(handle), resized);
      }
      if (find.byTooltip('Minimize assistant').evaluate().isEmpty) {
        await tester.tap(find.byKey(const ValueKey('embed-pill-assistant')));
        await tester.pumpAndSettle();
      }
      await tester.tap(find.byTooltip('Minimize assistant'));
      await tester.pump();
      expect(draft, findsNothing);
    });
  }

  for (final width in [360.0, 375.0]) {
    testWidgets('desktop header keeps Back and assistant reachable at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 812);
      addTearDown(tester.view.reset);
      core.newCanvas();
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: DesktopWindow.wrap(
        CanvasScreen(inkLayer: false, onBack: () {}, settings: const DeviceSettings(penPopupShown: true, seenHints: quietHints)),
      )));
      await tester.pump();
      for (final label in ['Back', 'Assistant', 'More', 'Help', 'Close window']) {
        expect(find.byTooltip(label).hitTestable(), findsOneWidget);
      }
    }, variant: TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.windows}));
  }

  const tablet = Size(820, 1024);
  const quiet = DeviceSettings(penPopupShown: true, seenHints: quietHints);
  final assistantField = find.byKey(const ValueKey('assistant-draft'));

  for (final size in [phone, tablet, desktop]) {
    testWidgets('model and context stay above the draft in every placement at ${size.width}', (tester) async {
      await open(tester, size, quiet);
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pumpAndSettle();
      final model = find.byKey(const ValueKey('assistant-model'));
      final usage = find.byKey(const ValueKey('assistant-usage'));
      void check() {
        expect(model.hitTestable(), findsOneWidget);
        expect(usage.hitTestable(), findsOneWidget);
        expect(tester.getBottomLeft(model).dy, lessThanOrEqualTo(tester.getTopLeft(assistantField).dy + .01));
        expect(find.textContaining('Claude · '), findsOneWidget);
        expect(tester.takeException(), isNull);
      }
      check();
      await tester.drag(find.text('Assistant'), size == phone ? const Offset(0, -100) : const Offset(-120, 60));
      await tester.pumpAndSettle();
      await tester.drag(find.byKey(const ValueKey('assistant-resize')), const Offset(-240, -48));
      await tester.pumpAndSettle();
      check();
      await tester.tap(find.byTooltip('Pin to canvas'));
      await tester.pumpAndSettle();
      check();
      await tester.tap(usage);
      await tester.pump();
      expect(find.textContaining('estimated tokens'), findsOneWidget);
    });

    testWidgets('assistant floats, resizes, restores and docks at ${size.width}', (tester) async {
      await open(tester, size, quiet);
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pump();
      await tester.enterText(assistantField, 'Same draft');
      final handle = find.byKey(const ValueKey('assistant-resize'));
      final dock = find.byTooltip('Dock assistant');
      final title = find.text('Assistant');
      final origin = tester.getBottomRight(handle);
      final shift = size == phone ? const Offset(0, -100) : const Offset(-120, 60);
      await tester.drag(title, shift);
      await tester.pump();
      expect(dock.hitTestable(), findsOneWidget);
      expect(tester.getBottomRight(handle), origin + shift);
      await tester.drag(handle, const Offset(-30, -40));
      await tester.pump();
      final resized = tester.getBottomRight(handle);
      expect(resized, origin + shift - const Offset(30, 40));
      final zoom = core.zoomReadout();
      core.pan(dx: 48, dy: 80);
      core.zoomAt(x: 100, y: 120, factor: 2);
      await tester.pump();
      expect(core.zoomReadout(), isNot(zoom));
      expect(tester.getBottomRight(handle), resized);
      for (final target in [title, handle]) {
        final gesture = await tester.startGesture(tester.getCenter(target));
        await gesture.moveBy(const Offset(20, 24));
        await tester.pump();
        expect(tester.getBottomRight(handle), isNot(resized));
        await gesture.cancel();
        await tester.pump();
        expect(tester.getBottomRight(handle), resized);
      }
      await tester.tap(find.byTooltip('Minimize assistant'));
      await tester.pump();
      expect(assistantField, findsNothing);
      expect(find.byKey(const ValueKey('assistant-frame')), findsNothing);
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pump();
      expect(tester.getBottomRight(handle), resized);
      await tester.tap(find.byTooltip('More'));
      await tester.pumpAndSettle();
      expect(assistantField, findsNothing);
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pumpAndSettle();
      expect(tester.getBottomRight(handle), resized);
      await tester.tap(dock);
      await tester.pump();
      expect(dock, findsNothing);
      expect(tester.getBottomRight(handle), origin);
      expect(find.text('Same draft'), findsOneWidget);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
    });
  }

  for (final size in [phone, tablet, desktop]) {
    testWidgets('assistant pin follows the camera, history and restore at ${size.width}', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
      await open(tester, size, quiet, pages: size == tablet);
      Future<void> tap(String label) async {
        await tester.tap(find.byTooltip(label));
        await tester.pumpAndSettle();
      }
      Future<void> refresh() async {
        tester.element(find.byType(CanvasScreen)).markNeedsBuild();
        await tester.pumpAndSettle();
      }
      final panel = find.byKey(const ValueKey('assistant-frame'));
      final handle = find.byKey(const ValueKey('assistant-resize'));
      await tap('Assistant');
      await tester.enterText(assistantField, 'Pinned draft');
      await tester.drag(find.text('Assistant'), size == phone ? const Offset(0, -100) : const Offset(-120, 60));
      await tester.pumpAndSettle();
      final start = tester.getRect(panel);
      await tap('Pin to canvas');
      expect(find.byTooltip('Float on screen'), findsOneWidget);
      expect((tester.getTopLeft(panel) - start.topLeft).distance, lessThan(.01));
      await tester.drag(find.text('Assistant'), const Offset(22, 35));
      await tester.pumpAndSettle();
      final moved = tester.getRect(panel);
      expect((moved.topLeft - start.topLeft - const Offset(22, 35)).distance, lessThan(.01));
      await tester.drag(handle, const Offset(-18, -26));
      await tester.pumpAndSettle();
      expect(tester.getSize(panel).width, closeTo(moved.width - 18, .01));
      core.undo();
      await refresh();
      expect(tester.getSize(panel).width, closeTo(moved.width, .01));
      core.redo();
      await refresh();
      final resized = tester.getRect(panel);
      expect(resized.width, closeTo(moved.width - 18, .01));
      final drag = await tester.startGesture(tester.getCenter(find.text('Assistant')));
      await drag.moveBy(const Offset(40, 60));
      await tester.pump();
      core.pan(dx: 10, dy: 20);
      await refresh();
      final afterPan = tester.getRect(panel);
      final shift = size == tablet ? Offset.zero : const Offset(10, 20);
      expect((afterPan.topLeft - resized.topLeft - shift).distance, lessThan(.01));
      await drag.up();
      await tester.pumpAndSettle();
      expect(tester.getRect(panel), afterPan);
      core.zoomAt(x: resized.left, y: resized.top, factor: 1.2);
      await refresh();
      expect(tester.getSize(panel).width, closeTo(resized.width * 1.2, .01));
      if (size == desktop) {
        final zoomed = tester.getRect(panel);
        await tester.drag(handle, const Offset(-24, -36));
        await tester.pumpAndSettle();
        expect(tester.getSize(panel).width, closeTo(zoomed.width - 24, .01));
      }
      await tap('Minimize assistant');
      if (size == tablet) {
        expect(core.duplicatePage(index: 0), isTrue);
        expect(core.deletePage(index: 0), isNull);
        await refresh();
        core.undo();
        expect(core.jumpToPage(index: 1, fitMode: 0), isTrue);
      } else {
        core.pan(dx: 5000, dy: 5000);
      }
      await refresh();
      await tap('Assistant');
      expect(find.text('Pinned draft'), findsOneWidget);
      await tap('Float on screen');
      expect(find.byTooltip('Pin to canvas'), findsOneWidget);
      await tap('Pin to canvas');
      if (size == desktop) {
        final pinned = tester.getRect(panel);
        final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
        expect(String.fromCharCodes(bytes), isNot(contains('Pinned draft')));
        await open(tester, size, quiet);
        await tester.runAsync(() => core.openDocument(bytes: bytes));
        await refresh();
        await tap('Assistant');
        expect(find.text('Pinned draft'), findsNothing);
        expect(find.byTooltip('Float on screen'), findsOneWidget);
        expect(tester.getRect(panel), pinned);
        await tester.enterText(assistantField, 'Fresh draft');
      }
      await tap('Dock assistant');
      expect(find.byTooltip('Float on screen'), findsNothing);
      expect(find.byTooltip('Dock assistant'), findsNothing);
      expect(find.text(size == desktop ? 'Fresh draft' : 'Pinned draft'), findsOneWidget);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
    });
  }

  testWidgets('assistant cancels detachment on Escape and ignores a late release', (tester) async {
    await open(tester, desktop, quiet);
    await tester.tap(find.byTooltip('Assistant'));
    await tester.pump();
    final title = find.text('Assistant');
    final start = tester.getTopLeft(title);
    final drag = await tester.startGesture(tester.getCenter(title));
    await drag.moveBy(const Offset(-100, 100));
    await tester.pump();
    expect(tester.getTopLeft(title), isNot(start));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    await drag.up();
    await tester.pump();
    expect(tester.getTopLeft(title), start);
    expect(find.byTooltip('Dock assistant'), findsNothing);
  });

  testWidgets('assistant yields to settings tabs and returns with the draft', (tester) async {
    await open(tester, tablet, quiet);
    await tester.tap(find.byTooltip('Assistant'));
    await tester.pump();
    await tester.enterText(assistantField, 'Notes');
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    final paper = find.byKey(const ValueKey('inspector-section-paper'));
    expect(paper.hitTestable(), findsOneWidget);
    await tester.tap(paper);
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inspector-body-paper')), findsOneWidget);
    await tester.tap(find.byTooltip('Close'));
    await tester.pumpAndSettle();
    expect(find.text('Notes'), findsOneWidget);
    await tester.tap(find.byTooltip('More'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Assistant'));
    await tester.pumpAndSettle();
    expect(find.text('Notes'), findsOneWidget);
    expect(paper, findsNothing);
  });

  for (final key in [LogicalKeyboardKey.keyZ, LogicalKeyboardKey.keyV]) {
    testWidgets('assistant handles Ctrl+${key.keyLabel} without changing ink then returns shortcuts', (tester) async {
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData' ? {'text': 'pasted'} : null);
      addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
      Future<void> control(LogicalKeyboardKey key) async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(key);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await tester.pump();
      }

      await open(tester, tablet, quiet);
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pump();
      await tester.dragFrom(const Offset(160, 200), const Offset(36, 48), kind: PointerDeviceKind.stylus);
      await tester.pump();
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      await tester.enterText(assistantField, 'Draft');
      await tester.pump(const Duration(seconds: 1));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      final draft = tester.widget<TextField>(assistantField).controller!;
      expect(draft.selection.extentOffset, 4);
      await tester.enterText(assistantField, 'Draft edit');
      await tester.pump(const Duration(seconds: 1));
      await control(key);
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      expect(draft.text, key == LogicalKeyboardKey.keyZ ? 'Draft' : 'Draft editpasted');
      if (key == LogicalKeyboardKey.keyV) {
        final input = find.descendant(of: assistantField, matching: find.byType(EditableText));
        Actions.invoke(tester.element(input), const PasteTextIntent(SelectionChangedCause.keyboard));
        await tester.pump();
        expect(draft.text, 'Draft editpastedpasted');
        final pen = await tester.startGesture(const Offset(230, 200), kind: PointerDeviceKind.stylus);
        await tester.pump();
        await pen.moveBy(const Offset(36, 48));
        await tester.pump();
        await pen.up();
      } else {
        await tester.tap(find.byKey(const ValueKey('embed-pill-assistant')));
        await tester.pumpAndSettle();
        await tester.tap(find.byTooltip('Minimize assistant'));
      }
      await tester.pumpAndSettle();
      final strokes = key == LogicalKeyboardKey.keyV ? BigInt.two : BigInt.one;
      expect(core.debugSessionStats().strokeCount, strokes);
      await control(LogicalKeyboardKey.keyZ);
      expect(core.debugSessionStats().strokeCount, strokes - BigInt.one);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('the canvas header uses the app logo and keeps Back on the mark', (tester) async {
    var backs = 0;
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints), onBack: () => backs++);
    final logo = find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(EndlessSheet));
    expect(logo, findsOneWidget);
    await tester.tap(logo);
    await tester.pump();
    expect(backs, 1);
  });

  testWidgets('Desktop window actions share the header and return the native bar on exit', (tester) async {
    const channel = MethodChannel('canvelis/window');
    final calls = <MethodCall>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = desktop;
    addTearDown(tester.view.reset);
    core.newCanvas();
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: DesktopWindow.wrap(
      const CanvasScreen(inkLayer: false, settings: DeviceSettings(
        defaultToolPosition: ToolPosition.top, penPopupShown: true, seenHints: quietHints)),
    )));
    await tester.pump();
    expect(calls.where((call) => call.method == 'integrate').single.arguments, isTrue);
    final buttons = find.byType(DesktopWindowButtons);
    expect(tester.getRect(buttons).overlaps(tester.getRect(find.byType(CanvasDock))), isFalse);
    await tester.tap(find.byTooltip('Minimize'));
    await tester.tap(find.byTooltip('Maximize'));
    await messenger.handlePlatformMessage(channel.name,
        const StandardMethodCodec().encodeMethodCall(const MethodCall('maximized', true)), (_) {});
    await tester.pump();
    await tester.tap(find.byTooltip('Restore'));
    await tester.dragFrom(const Offset(340, 30), const Offset(60, 0));
    await tester.pump(const Duration(milliseconds: 350));
    await tester.tap(find.byTooltip('Close window'));
    expect(calls.map((call) => call.method), containsAllInOrder(['minimize', 'maximize', 'maximize', 'move', 'close']));
    tester.view.physicalSize = const Size(375, 812);
    await tester.pump();
    expect(find.byTooltip('Close window').hitTestable(), findsOneWidget);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: DesktopWindow.wrap(
      Scaffold(appBar: AppBar(actions: const [DesktopWindowButtons()])),
    )));
    await tester.pump();
    expect(calls.where((call) => call.method == 'integrate'), hasLength(1));
    expect(find.byTooltip('Restore'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(calls.last.method, 'integrate');
    expect(calls.last.arguments, isFalse);
  }, variant: TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.windows}));

  testWidgets('compact targets stay reachable along every edge at both scale limits', (tester) async {
    for (final side in ToolPosition.values) {
      for (final (width, scale) in [
        for (final width in [375.0, 820.0, 1280.0]) (width, minUiScale),
        for (final scale in [.75, 1.0, maxUiScale]) (375.0, scale),
      ]) {
        await open(tester, Size(width, 812), compact.copyWith(defaultToolPosition: side),
            direction: TextDirection.rtl, uiScale: scale);
        for (final label in ['Tools, Pen', 'Eraser', 'Undo', 'Redo', 'Expand toolbar']) {
          final target = find.byTooltip(label);
          final box = tester.renderObject<RenderBox>(target);
          final rect = Rect.fromPoints(box.localToGlobal(Offset.zero), box.localToGlobal(box.size.bottomRight(Offset.zero)));
          expect(rect.shortestSide, greaterThanOrEqualTo(43.999));
          expect(rect.intersect(Rect.fromLTWH(0, 0, width, 812)), rect);
        }
        await tester.tap(find.byTooltip('Expand toolbar'));
        await tester.pump();
        expect(find.byType(CanvasDock), findsOneWidget);
      }
    }
  });

  testWidgets('compact tools, eraser return, panels and Escape focus', (tester) async {
    await open(tester, const Size(375, 812), compact, onBack: () {});
    Future<void> tap(Finder finder) async {
      await tester.tap(finder);
      await tester.pump();
    }
    final tools = find.byTooltip(RegExp('^Tools, '));
    for (final tool in ['Highlighter', 'Laser', 'Shapes', 'Eraser', 'Select', 'Text', 'Hand', 'Pen']) {
      await tap(tools);
      if (tool == 'Highlighter') expectHighlighterIcon(find.byTooltip(tool).last);
      await tap(find.byTooltip(tool).last);
      expect(find.byTooltip('Tools, $tool'), findsOneWidget);
      if (tool == 'Laser' || tool == 'Hand') {
        await tap(find.byTooltip('Eraser'));
        expect(find.byTooltip('Tools, Eraser'), findsOneWidget);
        await tap(find.byTooltip('Eraser'));
        expect(find.byTooltip('Tools, $tool'), findsOneWidget);
      }
      if (tool == 'Highlighter') expectHighlighterIcon(tools);
    }
    await tap(find.byTooltip('Eraser'));
    expect(find.byTooltip('Tools, Eraser'), findsOneWidget);
    await tap(find.byTooltip('Eraser'));
    expect(find.byTooltip('Tools, Pen'), findsOneWidget);
    await tap(find.byTooltip(RegExp('^Color and width')));
    expect(find.byType(DrawingStylePopover), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'Compact tools');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pump();
    for (final label in ['Back', 'Canvas', 'Settings', 'Map', 'Zoom gauge', 'Bookmarks', 'More options']) {
      expect(find.text(label), findsOneWidget);
    }
    await tap(find.text('More options'));
    expect(find.byType(DockMoreOptionsPopover), findsOneWidget);
  });

  testWidgets('compact navigation opens even when map and gauge were disabled', (tester) async {
    await open(tester, const Size(375, 812), compact.copyWith(minimapVisible: false,
        zoomGaugePosition: ZoomGaugePosition.off), pages: true);
    for (final (name, target) in [
      ('Map', find.byKey(const ValueKey('minimap-expand'))),
      ('Zoom gauge', find.byKey(const ValueKey('gauge-menu'))),
      ('Pages', find.text('Pages')),
      ('Bookmarks', find.text('Bookmarks')),
      ('Settings', find.text('Layout')),
    ]) {
      await tester.tap(find.byTooltip('Tools, Pen'));
      await tester.pump();
      await tester.tap(find.text(name));
      await tester.pump();
      expect(target, findsWidgets, reason: name);
      if (name == 'Map') {
        await tester.tap(target);
        await tester.pump();
        expect(find.byKey(const ValueKey('minimap-expanded-card')), findsOneWidget);
      }
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(target, findsNothing);
    }
  });

  testWidgets('compact style and tool choices fit beside a side dock', (tester) async {
    for (final scale in [maxUiScale, .75, minUiScale]) {
      await open(tester, const Size(375, 812), compact.copyWith(defaultToolPosition: ToolPosition.right), uiScale: scale);
      await tester.tap(find.byTooltip(RegExp('^Color and width')));
      await tester.pump();
      expect(find.byType(DrawingStylePopover), findsOneWidget);
      await tester.tap(find.byTooltip('Close presets'));
      await tester.pump();
      await tester.tap(find.byTooltip('Tools, Pen'));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(find.byTooltip('Tools, Highlighter'), findsOneWidget);
    }
  });

  for (final panel in ['Settings', 'Tools', 'Style']) {
    testWidgets('compact pen tap dismisses $panel without ink', (tester) async {
      for (final width in [375.0, 820.0, 1280.0]) {
        await open(tester, Size(width, 812), compact);
        await tester.tap(panel == 'Style' ? find.byTooltip(RegExp('^Color and width')) : find.byTooltip('Tools, Pen'));
        await tester.pump();
        if (panel == 'Settings') {
          await tester.tap(find.text('Settings'));
          await tester.pumpAndSettle();
        }
        final shown = switch (panel) {
          'Settings' => find.byKey(const ValueKey('inspector')),
          'Style' => find.byType(DrawingStylePopover),
          _ => find.text('Settings'),
        };
        expect(shown, findsOneWidget);
        final at = Offset(width / 2, 120);
        final kind = width == 820 ? PointerDeviceKind.invertedStylus : PointerDeviceKind.stylus;
        final pen = await tester.startGesture(at, kind: kind);
        await tester.pump();
        await pen.moveBy(const Offset(1, 1));
        await pen.up();
        await tester.pumpAndSettle();
        expect(shown, findsNothing);
        expect(core.canUndo(), isFalse);
        await tester.tapAt(at, kind: kind);
        await tester.pump();
        expect(core.canUndo(), isTrue);
      }
    });
  }

  for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus]) {
    testWidgets('compact Shapes discards $kind on Escape or cancel and accepts a fresh drag', (tester) async {
      for (final width in [375.0, 820.0, 1280.0]) {
        await open(tester, Size(width, 812), compact);
        await tester.tap(find.byTooltip('Tools, Pen'));
        await tester.pump();
        await tester.tap(find.byTooltip('Shapes'));
        await tester.pump();
        Future<TestGesture> dismiss(int pointer) async {
          await tester.tap(find.byTooltip('Tools, Shapes'));
          await tester.pump();
          expect(find.text('Tools'), findsOneWidget);
          final pen = await tester.startGesture(Offset(width / 2, 120), kind: kind, pointer: pointer);
          await tester.pump();
          expect(find.text('Tools'), findsNothing);
          await pen.moveBy(const Offset(2, 1));
          return pen;
        }

        final escaped = await dismiss(71);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pump();
        await escaped.moveBy(const Offset(80, 60));
        await escaped.up();
        await tester.pump();
        expect(core.canUndo(), isFalse);
        expect(core.gestureActive(), isFalse);

        final cancelled = await dismiss(72);
        await cancelled.updateWithCustomEvent(const PointerCancelEvent(pointer: 72));
        await tester.pump();
        expect(core.canUndo(), isFalse);
        final retry = await dismiss(73);
        await retry.moveBy(const Offset(80, 60));
        await tester.pump();
        await retry.up();
        await tester.pump();
        expect(core.canUndo(), isTrue);
        expect(core.gestureActive(), isFalse);
      }
    });
  }

  testWidgets('compact draws on first press through the dock without activating controls', (tester) async {
    for (final side in ToolPosition.values) {
      await open(tester, const Size(375, 812), compact.copyWith(defaultToolPosition: side));
      await tester.tap(find.byTooltip('Tools, Pen'));
      await tester.pump();
      final vertical = side == ToolPosition.left || side == ToolPosition.right;
      final first = tester.getCenter(find.byTooltip('Tools, Pen'));
      final last = tester.getCenter(find.byTooltip('Expand toolbar'));
      final axis = vertical ? const Offset(0, 40) : const Offset(40, 0);
      final gesture = await tester.startGesture(first - axis, kind: PointerDeviceKind.stylus);
      await tester.pump();
      expect(find.text('Tools'), findsNothing);
      for (final at in [first, tester.getCenter(find.byTooltip('Eraser').first), last, last + axis]) {
        await gesture.moveTo(at);
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pump();
      await tester.pump();
      expect(core.debugSessionStats().strokeCount, BigInt.one, reason: side.name);
      expect(find.byTooltip('Tools, Pen'), findsOneWidget);
      await tester.tap(find.byTooltip('Undo'));
      await tester.pump();
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
      await tester.tap(find.byTooltip('Redo'));
      await tester.pump();
      expect(core.debugSessionStats().strokeCount, BigInt.one);
    }
  });

  testWidgets('compact selection slides to the last action and back', (tester) async {
    var deleted = false;
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: SizedBox(
      width: 216, height: 56, child: SelectionActionBar(
        compact: true, count: 1, onFloat: () {}, onRename: () {}, onClone: () {},
        onCut: () {}, onCopy: () {}, onDelete: () => deleted = true, onLayer: (_) {},
      ),
    ))));
    expect(find.byTooltip('Delete (Del)').hitTestable(), findsNothing);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Next actions'));
      await tester.pumpAndSettle();
    }
    await tester.tap(find.byTooltip('Delete (Del)'));
    expect(deleted, isTrue);
    for (var i = 0; i < 2; i++) {
      await tester.tap(find.byTooltip('Previous actions'));
      await tester.pumpAndSettle();
    }
    expect(find.byTooltip('Float on screen').hitTestable(), findsOneWidget);
  });

  testWidgets('View restores both corners and Compact keeps the picker and pens', (tester) async {
    await open(tester, const Size(375, 812), compact.copyWith(compact: false, keepHeaderHidden: true), onBack: () {});
    Future<void> press(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await tester.pump();
    }
    await press(find.byTooltip('More'));
    await press(find.byKey(const ValueKey('Layout')));
    await press(find.text('Compact'));
    expect(saved.layout, CanvasLayout.compact);
    await press(find.byTooltip('Eraser'));
    await press(find.byTooltip(RegExp('^Color and width')));
    expect(find.byTooltip('Tools, Eraser'), findsOneWidget);
    for (final kind in PenKind.values) {
      expect(find.text(kind.label), findsOneWidget);
    }
    await press(find.byKey(const ValueKey('add-color')));
    expect(find.byTooltip('Pick from canvas'), findsOneWidget);
    await press(find.byTooltip('Expand toolbar'));
    expect(saved.layout, CanvasLayout.hideHeader);
    expect(find.byTooltip('Back'), findsOneWidget);
    expect(find.byTooltip('More'), findsOneWidget);
  });

  testWidgets('compact map, gauge and tool menu share the active panel slot', (tester) async {
    await open(tester, const Size(375, 812), compact.copyWith(defaultToolPosition: ToolPosition.left, embedsOverTools: true),
        uiScale: maxUiScale, direction: TextDirection.rtl);
    Future<void> tap(Finder target) async {
      await tester.ensureVisible(target);
      await tester.pump();
      await tester.tap(target);
      await tester.pump();
    }
    final tools = find.byTooltip('Tools, Pen');
    await tap(tools);
    for (final name in ['Pen', 'Highlighter', 'Laser', 'Shapes', 'Eraser', 'Select', 'Text', 'Hand']) {
      expect(find.text(name).hitTestable(), findsOneWidget);
    }
    await tap(find.text('Zoom gauge'));
    await tap(find.byKey(const ValueKey('gauge-minimap-handle')));
    await tap(find.byKey(const ValueKey('minimap-expand')));
    await tap(tools);
    await tap(find.text('Settings'));
    await tap(find.byTooltip('Expand toolbar'));
    expect(find.byType(CanvasDock), findsOneWidget);
    expect(find.byKey(const ValueKey('minimap-expanded-card')), findsNothing);
  });

  testWidgets('the bottom dock puts Hand after Text at phone, tablet and desktop sizes', (tester) async {
    for (final size in const [Size(320, 640), phone, Size(430, 932), Size(820, 1180), Size(1280, 800), desktop]) {
      await open(tester, size, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
      final dock = tester.getRect(find.byType(CanvasDock));
      expect(dock.bottom, greaterThan(size.height - 80));
      expectHighlighterIcon(find.byTooltip('Highlighter'), size: 21);
      const order = ['Pen', 'Highlighter', 'Laser', 'Shapes', 'Eraser', 'Select', 'Text', 'Hand'];
      final fixed = [find.byTooltip('Undo'), find.byTooltip('Redo'), find.byKey(const ValueKey('dock-more-options'))];
      final bounds = fixed.map(tester.getRect).toList();
      for (final rect in bounds) {
        expect(rect.intersect(dock), rect);
        expect(rect.size, const Size.square(44));
      }
      final first = tester.getCenter(find.byTooltip('Pen')).dx;
      for (final (i, name) in order.indexed) {
        expect(tester.getCenter(find.byTooltip(name)).dx, first + 44 * i);
      }
      for (final name in order) {
        final tip = find.byTooltip(name);
        await tester.ensureVisible(tip);
        await tester.pumpAndSettle();
        final r = tester.getRect(tip);
        expect(r.size, const Size.square(44), reason: '$name at $size');
        expect(r.intersect(dock), r);
        expect(r.right, lessThanOrEqualTo(bounds.first.left - 10));
        expect(tip.hitTestable(), findsOneWidget);
        expect(fixed.map(tester.getRect), bounds);
      }
      expect(find.descendant(of: find.byType(CanvasDock), matching: find.byWidgetPredicate(
          (w) => w is DecoratedBox && w.decoration is BoxDecoration && (w.decoration as BoxDecoration).gradient != null)),
          size.width >= CanvasDock.length + 16 ? findsNothing : findsOneWidget);
    }
  });

  testWidgets('Hand stays reachable with saved left, right and top positions on a phone', (tester) async {
    for (final (position, test) in <(ToolPosition, bool Function(Rect))>[
      (ToolPosition.left, (r) => r.center.dx < 200),
      (ToolPosition.right, (r) => r.center.dx > phone.width - 200),
      (ToolPosition.top, (r) => r.center.dy < 200),
    ]) {
      await open(tester, phone,
        DeviceSettings(penPopupShown: true, defaultToolPosition: position, seenHints: quietHints));
      expect(test(tester.getRect(find.byType(CanvasDock))), isTrue, reason: '$position');
      await tapDockTool(tester, 'Hand');
      await tester.pump();
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);
    }
  });

  testWidgets('top dock keeps its gap to the canvas controls and follows the chosen position', (tester) async {
    for (final size in [phone, const Size(820, 1180), desktop]) {
      await open(tester, size, const DeviceSettings(
        penPopupShown: true,
        defaultToolPosition: ToolPosition.top,
        seenHints: quietHints,
      ));

      final header = tester.getRect(find.byKey(const ValueKey('inspector-button')));
      final dock = tester.getRect(find.byType(CanvasDock));
      expect(dock.top, size == desktop ? header.top : header.bottom + 8, reason: '$size');
      expect(find.byTooltip('Pen').hitTestable(), findsOneWidget, reason: '$size');

      await tester.tap(find.byTooltip('More'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      final position = find.byKey(const ValueKey('canvas-tool-position'));
      expect(find.descendant(of: position, matching: find.text('Default')), findsOneWidget);
      await tester.ensureVisible(position);

      Future<void> choosePosition(String label) async {
        await tester.tap(position);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
        await tester.tap(find.text(label).hitTestable().last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 350));
      }

      await choosePosition('Bottom');
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.bottom);
      await choosePosition('Default');
      expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).position, ToolPosition.top);
    }
  });

  const placeSizes = [Size(375, 812), Size(820, 1180), Size(1280, 800), Size(900, 500)];
  DeviceSettings docked(ToolPosition position, {ZoomGaugePosition? gauge, MinimapPosition? minimap}) => DeviceSettings(
    penPopupShown: true, defaultToolPosition: position, zoomGaugePosition: gauge,
    minimapCorner: minimap ?? MinimapPosition.bottomRight, seenHints: quietHints);
  Rect dockRect(WidgetTester tester) => tester.getRect(find.byType(CanvasDock));

  testWidgets('reduced motion reveals a clipped active Pen immediately and exposes its semantic action', (tester) async {
    tester.binding.platformDispatcher.accessibilityFeaturesTestValue = const FakeAccessibilityFeatures(disableAnimations: true);
    addTearDown(tester.binding.platformDispatcher.clearAccessibilityFeaturesTestValue);
    await open(tester, phone, docked(ToolPosition.bottom));
    final pen = find.byTooltip('Pen');
    final original = tester.getRect(pen);
    await tester.sendEventToBinding(PointerScrollEvent(
      position: tester.getCenter(find.byTooltip('Undo')),
      scrollDelta: const Offset(0, 20),
    ));
    await tester.pump();
    expect(tester.getRect(pen).left, original.left - 20);
    await tester.tap(pen);
    await tester.pump();
    await tester.pump();
    expect(tester.getRect(pen), original);
    expect(tester.getSemantics(find.byKey(const ValueKey('dock-tip-draw'))).getSemanticsData().hasAction(SemanticsAction.tap), isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('Tab reaches every tool and Enter activates the focused tool', (tester) async {
    await open(tester, phone, docked(ToolPosition.bottom));
    final pen = find.byTooltip('Pen');
    Focus.of(tester.element(pen)).requestFocus();
    await tester.pumpAndSettle();
    for (final name in ['Pen', 'Highlighter', 'Laser', 'Shapes', 'Eraser', 'Select', 'Text', 'Hand']) {
      if (name != 'Pen') {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      final tip = find.byTooltip(name);
      expect(Focus.of(tester.element(tip)).hasPrimaryFocus, isTrue, reason: name);
      expect(tip.hitTestable(), findsOneWidget, reason: name);
      expect(tester.getRect(tip).right, lessThanOrEqualTo(tester.getTopLeft(find.byTooltip('Undo')).dx - 10));
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpAndSettle();
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).handSelected, isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('dragging tools slides without picking or drawing, and a plain wheel returns to Pen', (tester) async {
    for (final position in ToolPosition.values) {
      final vertical = position == ToolPosition.left || position == ToolPosition.right;
      for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
        await open(tester, vertical ? const Size(740, 375) : phone, docked(position));
        final revision = core.navigationRevision();
        final undo = tester.getRect(find.byTooltip('Undo'));
        await tester.drag(find.byTooltip('Highlighter'), vertical ? const Offset(0, -300) : const Offset(-300, 0),
            kind: kind);
        await tester.pumpAndSettle();
        expect(find.byTooltip('Hand').hitTestable(), findsOneWidget, reason: '$kind $position');
        expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool, core.Tool.draw);
        expect(tester.getRect(find.byTooltip('Undo')), undo);
        await tester.sendEventToBinding(PointerScrollEvent(
          position: tester.getCenter(find.byTooltip('Hand')),
          scrollDelta: const Offset(0, -400),
        ));
        await tester.pumpAndSettle();
        expect(find.byTooltip('Pen').hitTestable(), findsOneWidget);
        expect(core.navigationRevision(), revision);
        expect(core.canUndo(), isFalse);
      }
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('shortcuts and tapping a clipped tip reveal the full tool', (tester) async {
    await open(tester, const Size(379, 740), docked(ToolPosition.bottom));
    final right = tester.getTopLeft(find.byTooltip('Undo')).dx - 10;
    final eraser = find.byTooltip('Eraser');
    expect(tester.getRect(eraser).right, greaterThan(right));
    await tester.tap(eraser);
    await tester.pumpAndSettle();
    expect(tester.getRect(eraser).right, right);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byTooltip('Text')).right, right);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
    await tester.pumpAndSettle();
    expect(tester.getRect(find.byTooltip('Pen')).left, dockRect(tester).left + 6);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  ({Rect title, Rect options}) header(WidgetTester tester) {
    final chips = find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material));
    return (
      title: tester.getRect(chips.first),
      options: tester.getRect(find.ancestor(
          of: find.byKey(const ValueKey('inspector-button')), matching: find.byType(Material)).first),
    );
  }

  const mobile = {TargetPlatform.android, TargetPlatform.iOS};
  const platforms = TargetPlatformVariant({...mobile, TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.macOS});

  testWidgets('the canvas header reserves the top inset once across display densities and UI scales', (tester) async {
    const tablet = Size(1280, 800);
    final handheld = mobile.contains(defaultTargetPlatform);
    for (final (size, ratio, scale, padding) in const [
      (phone, 3.0, 1.0, EdgeInsets.only(top: 47, bottom: 34)),
      (tablet, 1.5, 0.75, EdgeInsets.only(top: 24, bottom: 48)),
      (tablet, 2.0, 1.25, EdgeInsets.only(left: 32, top: 40, bottom: 24)),
      (tablet, 2.0, 1.0, EdgeInsets.zero),
      (desktop, 1.0, 1.0, EdgeInsets.zero),
    ]) {
      final why = '$size at DPR $ratio and scale $scale with $padding';
      await open(tester, size, docked(ToolPosition.bottom), onBack: () {},
          pixelRatio: ratio, uiScale: scale, padding: padding);
      final bar = tester.getRect(find.byType(CanvasTopBar));
      final row = header(tester);
      expect(bar.top, 0, reason: why);
      expect(bar.bottom, closeTo(padding.top + (handheld ? 48 : 60) * scale, 0.001), reason: why);
      expect(row.title.top, closeTo(padding.top + (handheld ? 0 : 8) * scale, 0.001), reason: why);
      expect(row.title.height, closeTo(48 * scale, 0.001), reason: why);
      expect(tester.getSize(find.byKey(const ValueKey('inspector-button'))), const Size.square(48), reason: why);
      expect(row.options.center.dy, closeTo(row.title.center.dy, 0.001), reason: why);
      expect(row.title.left, greaterThanOrEqualTo(padding.left), reason: why);
    }
  }, variant: platforms);

  testWidgets('hidden and compact mobile headers keep their top clearance', (tester) async {
    const padding = EdgeInsets.only(top: 24);
    await open(tester, phone, docked(ToolPosition.top).copyWith(keepHeaderHidden: true), padding: padding);
    expect(tester.getRect(find.byType(CanvasTopBar)).bottom, 84);
    await open(tester, phone, compact.copyWith(defaultToolPosition: ToolPosition.top), padding: padding);
    expect(find.byType(CanvasTopBar), findsNothing);
    expect(tester.getTopLeft(find.byTooltip('Tools, Pen')).dy, 32);
  }, variant: const TargetPlatformVariant(mobile));

  testWidgets('a side toolbar is centred in the safe height and stays under the title row', (tester) async {
    for (final size in placeSizes) {
      for (final position in [ToolPosition.left, ToolPosition.right]) {
        for (final padding in [EdgeInsets.zero, const EdgeInsets.only(top: 40, bottom: 20)]) {
          final why = '$size $position $padding';
          await open(tester, size, docked(position), title: 'Lecture notes', onBack: () {}, padding: padding);
          final dock = dockRect(tester);
          final row = header(tester);
          expect(dock.top, greaterThanOrEqualTo(row.options.bottom + 14), reason: why);
          expect(dock.bottom, lessThanOrEqualTo(size.height - padding.bottom - 8), reason: why);
          final middle = (padding.top + size.height - padding.bottom) / 2;
          if (middle - CanvasDock.length / 2 >= row.options.bottom + 14) {
            expect(dock.height, CanvasDock.length, reason: why);
            expect(dock.center.dy, middle, reason: why);
          } else {
            expect(dock.top, row.options.bottom + 14, reason: why);
          }
        }
      }
    }
  }, variant: const TargetPlatformVariant(mobile));

  testWidgets('a top toolbar shares the title row when title, toolbar and options fit side by side', (tester) async {
    for (final (size, title, fits) in const [
      (Size(1280, 800), 'Untitled canvas 3', true),
      (Size(1280, 800), 'A much longer canvas title that needs far more room than most', false),
      (Size(1012, 500), 'Untitled canvas 3', false),
      (Size(952, 1180), 'Notes', false),
      (Size(820, 1180), 'Untitled canvas 3', false),
      (Size(375, 812), 'Notes', false),
    ]) {
      for (final direction in TextDirection.values) {
        for (final padding in [EdgeInsets.zero, const EdgeInsets.only(top: 40, bottom: 20)]) {
          final why = '$size $title $direction $padding';
          await open(tester, size, docked(ToolPosition.top), title: title, onBack: () {},
              direction: direction, padding: padding);
          final dock = dockRect(tester);
          final row = header(tester);
          expect(dock.center.dx, size.width / 2, reason: why);
          if (fits) {
            expect(dock.width, CanvasDock.length, reason: why);
            expect(dock.top, row.title.top, reason: why);
            expect(dock.top, padding.top + (mobile.contains(defaultTargetPlatform) ? 0 : 8), reason: why);
          } else {
            expect(dock.top, row.title.bottom + 8, reason: why);
          }
          expect(dock.inflate(7.9).overlaps(row.title), isFalse, reason: why);
          expect(dock.inflate(7.9).overlaps(row.options), isFalse, reason: why);
        }
      }
    }
  }, variant: platforms);

  testWidgets('the toolbar keeps its place at a larger UI scale', (tester) async {
    const size = Size(1280, 900);
    for (final position in [ToolPosition.left, ToolPosition.right, ToolPosition.top]) {
      await open(tester, size, docked(position), title: 'Notes', onBack: () {}, uiScale: 1.25);
      final dock = dockRect(tester);
      expect(dock.longestSide, CanvasDock.length * 1.25, reason: '$position');
      if (position == ToolPosition.top) {
        expect(dock.topCenter, Offset(size.width / 2, header(tester).title.bottom + 8 * 1.25));
      } else {
        expect(dock.center.dy, size.height / 2, reason: '$position');
      }
    }
  });

  testWidgets('the top toolbar leaves the title row exactly when the drawn title comes too close', (tester) async {
    await open(tester, const Size(1144, 700), docked(ToolPosition.top), title: 'n', onBack: () {});
    expect(dockRect(tester).top, greaterThan(header(tester).options.bottom));
    const width = 1240.0;
    for (final (textScale, boldText, back) in [(1.0, false, true), (1.5, false, true), (1.0, true, false)]) {
      final seen = <bool>{};
      for (var length = 1; length <= 48; length++) {
        final why = '$length letters, text $textScale, bold $boldText, back $back';
        await open(tester, const Size(width, 700), docked(ToolPosition.top), title: 'n' * length,
            onBack: back ? () {} : null, textScale: textScale, boldText: boldText);
        final dock = dockRect(tester);
        final title = header(tester).title;
        final free = (width - CanvasDock.length) / 2 - title.right;
        expect(dock.top == title.top, free >= 12, reason: '$why leaves $free');
        seen.add(dock.top == title.top);
      }
      expect(seen, {true, false});
    }
  });

  for (final width in [820.0, 1280.0]) {
    testWidgets('docked assistant clears map and excludes overlapping gauge labels at $width', (tester) async {
      await open(tester, Size(width, 812), docked(ToolPosition.bottom, gauge: ZoomGaugePosition.right));
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pumpAndSettle();
      final panel = find.byKey(const ValueKey('assistant-frame'));
      final map = find.byKey(const ValueKey('minimap-card'));
      expect(tester.getRect(panel).overlaps(tester.getRect(map)), isFalse);
      final gauge = tester.widget<DepthGauge>(find.byType(DepthGauge));
      expect(gauge.avoid!.overlaps(tester.renderObject<RenderBox>(panel)), isTrue);
      await tester.tap(find.byTooltip('Assistant'));
      await tester.pumpAndSettle();
      expect(panel, findsNothing);
    });
  }

  testWidgets('toggling the minimap keeps the zoom gauge in place', (tester) async {
    final gauge = find.byKey(const ValueKey('depth-gauge'));
    final toggle = find.byKey(const ValueKey('gauge-minimap-handle'));
    final map = find.byKey(const ValueKey('minimap-card'));
    for (final size in placeSizes) {
      for (final left in [true, false]) {
        final side = left ? ZoomGaugePosition.left : ZoomGaugePosition.right;
        for (final corner in left ? [MinimapPosition.topLeft, MinimapPosition.bottomLeft]
            : [MinimapPosition.topRight, MinimapPosition.bottomRight]) {
          final settings = docked(ToolPosition.bottom, gauge: side, minimap: corner);
          await open(tester, size, settings.copyWith(floatingPaletteVisible: false));
          final initial = tester.getRect(gauge);
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(map, findsNothing);
          expect(tester.getRect(gauge), initial, reason: '$size $corner');
          await tester.tap(toggle);
          await tester.pumpAndSettle();
          expect(tester.getRect(gauge), initial);
          expect(tester.getRect(map).overlaps(initial), isFalse, reason: '$size $corner');
          expect(tester.getRect(map).overlaps(dockRect(tester)), isFalse);
        }
      }
    }
  });

  testWidgets('the chrome keeps clear of the toolbar on every side and uses the room a shared title row frees',
      (tester) async {
    for (final size in placeSizes) {
      for (final position in ToolPosition.values) {
        for (final corner in [MinimapPosition.topLeft, MinimapPosition.bottomRight]) {
          final why = '$size $position $corner';
          await open(tester, size, docked(position, minimap: corner), title: 'Notes', onBack: () {});
          final dock = dockRect(tester);
          final row = header(tester);
          final map = tester.getRect(find.byKey(const ValueKey('minimap-card')));
          expect(map.overlaps(dock), isFalse, reason: why);
          if (position == ToolPosition.bottom && corner == MinimapPosition.bottomRight) {
            expect(dock.height, 48, reason: why);
            if (size == const Size(900, 500)) {
              final rail = tester.getRect(find.byKey(const ValueKey('depth-gauge')));
              expect(map.right, lessThan(rail.left), reason: why);
              expect(map.bottom, lessThan(dock.top), reason: why);
            } else {
              expect(size.height - map.bottom, size.width >= 900 ? size.width - map.right : greaterThan(48), reason: why);
            }
          }
          expect(map.overlaps(row.title) || map.overlaps(row.options), isFalse, reason: why);
          final gauge = find.byKey(const ValueKey('depth-gauge'));
          if (gauge.evaluate().isNotEmpty) {
            expect(tester.getRect(gauge).overlaps(dock), isFalse, reason: why);
          }
          if (position == ToolPosition.top && corner == MinimapPosition.topLeft) {
            expect(map.top, dock.bottom + 10, reason: why);
          }
        }
      }
    }
  });

  testWidgets('the popover of a side toolbar opens beside it and inside the window', (tester) async {
    for (final size in placeSizes) {
      for (final position in [ToolPosition.left, ToolPosition.right]) {
        for (final tool in ['Pen', 'Highlighter']) {
          final why = '$size $position $tool';
          await open(tester, size, docked(position), title: 'Notes', onBack: () {});
          if (tool != 'Pen') {
            await tester.tap(find.byTooltip(tool));
            await tester.pump();
          }
          await tester.tap(find.byTooltip(tool));
          await tester.pump();
          final dock = dockRect(tester);
          final popover = tester.getRect(find.byType(ToolControlsPopover));
          expect(popover.top, dock.top, reason: why);
          expect(popover.bottom, lessThanOrEqualTo(size.height - 8), reason: why);
          expect(position == ToolPosition.left ? popover.left - dock.right : dock.left - popover.right,
              inInclusiveRange(0, 8), reason: why);
          expect(popover.left >= 8 && popover.right <= size.width - 8, isTrue, reason: why);
        }
      }
    }
  });

  Color? toolFill(WidgetTester tester, String key) {
    final box = tester
        .widget<AnimatedContainer>(find.descendant(of: find.byKey(ValueKey(key)), matching: find.byType(AnimatedContainer)))
        .decoration! as BoxDecoration;
    expect(box.borderRadius, BorderRadius.circular(11));
    return box.color!.a == 0 ? null : box.color;
  }

  testWidgets('Laser has its own selected button beside Highlighter on every dock edge', (tester) async {
    for (final size in placeSizes) {
      for (final position in ToolPosition.values) {
        await open(tester, size, docked(position));
        final laser = find.byKey(const ValueKey('dock-tip-laser'));
        final vertical = position == ToolPosition.left || position == ToolPosition.right;
        expect(tester.getCenter(laser) - tester.getCenter(find.byTooltip('Highlighter')),
            vertical ? const Offset(0, 44) : const Offset(44, 0));
        expect(tester.getSize(laser), const Size.square(44));
        await tapDockTool(tester, 'Highlighter');
        await tester.pumpAndSettle();
        await tapDockTool(tester, 'Laser');
        await tester.pumpAndSettle();
        expect(tester.getSemantics(laser), isSemantics(
          label: 'Laser', isButton: true, isSelected: true, hasTapAction: true,
        ));
        expect(toolFill(tester, 'dock-tip-laser'), BrandTokens.light.selected);
        expect(toolFill(tester, 'dock-tip-highlight'), isNull);
        await tapDockTool(tester, 'Hand');
        await tester.pumpAndSettle();
        expect(toolFill(tester, 'dock-tip-laser'), isNull);
        expect(toolFill(tester, 'dock-tip-hand'), BrandTokens.light.selected);
      }
    }
  });

  testWidgets('switching tools finishes queued ink and releases the active Hand drag', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final pen = await tester.startGesture(const Offset(600, 430), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(70, 0));
    await tester.tap(find.byTooltip('Hand'));
    await tester.pump();
    expect(core.canUndo(), isTrue);
    expect(toolFill(tester, 'dock-tip-draw'), isNull);
    expect(toolFill(tester, 'dock-tip-hand'), isNotNull);
    await pen.up();
    await tester.pump();

    core.undo();
    final hand = await tester.startGesture(const Offset(600, 430), kind: PointerDeviceKind.stylus);
    await hand.moveBy(const Offset(70, 0));
    await tester.pump(const Duration(milliseconds: 550));
    expect(find.byType(DrawingStylePopover), findsNothing);
    expect(dockOpacity(tester), 1);
    expect(core.canUndo(), isFalse);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    final camera = core.navigationRevision();
    await hand.moveBy(const Offset(70, 0));
    await hand.up();
    await tester.pump();
    expect(core.navigationRevision(), camera);
    expect(core.canUndo(), isFalse);
    expect(toolFill(tester, 'dock-tip-hand'), isNull);
  });

  testWidgets('only the active tool gets a rounded highlight and changing ink preserves it', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    expect(toolFill(tester, 'dock-tip-draw'), BrandTokens.light.selected);
    for (final other in ['dock-tip-highlight', 'dock-tip-erase', 'dock-tip-select', 'dock-tip-hand']) {
      expect(toolFill(tester, other), isNull, reason: '$other is not in use');
    }
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('Blue'));
    await tester.pump();
    expect(toolFill(tester, 'dock-tip-draw'), BrandTokens.light.selected);
    expect(tester.widget<CanvasDock>(find.byType(CanvasDock)).pen.$1, 0xFF1E64E8);

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(toolFill(tester, 'dock-tip-draw'), isNull, reason: 'the pen highlight goes when the pen is not in use');
    expect(toolFill(tester, 'dock-tip-highlight'), BrandTokens.light.selected);
  });

  testWidgets('one Eraser holds both modes; tapping it again picks one and it is remembered', (tester) async {
    final semantics = tester.ensureSemantics();
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    expect(find.byTooltip('Erase part'), findsNothing);
    expect(find.byTooltip('Erase stroke'), findsNothing);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(find.byType(EraserModePopover), findsNothing, reason: 'the first tap only picks the eraser');
    expect(find.bySemanticsLabel(RegExp(r'^Eraser, erase part')), findsOneWidget);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(find.byType(EraserModePopover), findsOneWidget);
    expect(find.text('Erase whole stroke'), findsNothing);
    expect(find.bySemanticsLabel('Erase part'), findsOneWidget);
    final whole = find.bySemanticsLabel('Erase stroke');
    expect(tester.getSize(whole), const Size(103, 32));
    expect(whole.hitTestable(), findsOneWidget);
    await tester.tap(whole);
    await tester.pump();
    expect(find.byType(EraserModePopover), findsNothing);
    expect(find.bySemanticsLabel(RegExp(r'^Eraser, erase stroke')), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.eraserMode, EraserMode.stroke);

    await tester.pumpWidget(const SizedBox.shrink());
    await open(tester, desktop, saved);
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(find.bySemanticsLabel(RegExp(r'^Eraser, erase stroke')), findsOneWidget,
      reason: 'the chosen mode survives a restart');
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('holding Pen or Highlighter dock button opens the full style menu; stylus hold does not open an ink ring',
    (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final holdPen = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('dock-tip-draw'))));
    await tester.pump(const Duration(milliseconds: 390));
    expect(find.byType(DrawingStylePopover), findsNothing);
    await tester.pump(const Duration(milliseconds: 20));
    expect(find.byType(DrawingStylePopover), findsOneWidget);
    expect(find.text('Pen color'), findsOneWidget);
    await holdPen.up();
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsOneWidget, reason: 'lifting keeps the menu open');

    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsNothing, reason: 'tapping active Pen still toggles menu closed');

    final holdHighlighter = await tester.startGesture(tester.getCenter(find.byKey(const ValueKey('dock-tip-highlight'))));
    await tester.pump(const Duration(milliseconds: 450));
    await holdHighlighter.up();
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsOneWidget);
    expect(find.text('Highlighter color'), findsOneWidget);

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(find.byType(DrawingStylePopover), findsNothing);

    final still = await tester.startGesture(const Offset(700, 450), kind: PointerDeviceKind.stylus);
    await tester.pump(const Duration(milliseconds: 600));
    expect(find.byType(DrawingStylePopover), findsNothing);
    await still.up();
    await tester.pump();
  });

  testWidgets('quiet mode fades the dock 150 ms into a stroke and brings it back when the pen lifts', (tester) async {
    await open(tester, desktop, const DeviceSettings(penPopupShown: true, seenHints: quietHints));
    final pen = await tester.startGesture(const Offset(700, 400), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 16));
    await pen.moveBy(const Offset(20, 0));
    await tester.pump(const Duration(milliseconds: 120));
    expect(dockOpacity(tester), 1, reason: 'still shown before 150 ms');
    await pen.moveBy(const Offset(20, 0));
    await tester.pump(const Duration(milliseconds: 40));
    await tester.pump();
    expect(dockOpacity(tester), 0, reason: 'quiet after 150 ms');
    await pen.up();
    await tester.pump();
    await tester.pump();
    expect(dockOpacity(tester), 1, reason: 'back as soon as the pen lifts');
  });

  testWidgets('per-tool menu hints stay until dismissed by X and track pen and highlighter separately', (tester) async {
    const penHint = 'Press or press and hold to open the pen menu';
    const highlighterHint = 'Press or press and hold to open the highlighter menu';
    for (final size in [phone, const Size(820, 1180), desktop]) {
      await open(tester, size, const DeviceSettings(penPopupShown: true, seenHints: {'pinchExit'}));
      expect(find.text(penHint), findsOneWidget, reason: 'pen hint shown at $size');
      expect(find.text(highlighterHint), findsNothing);

      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
      expect(find.byType(DrawingStylePopover), findsOneWidget);
      expect(find.text(penHint), findsNothing);
      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
      expect(find.text(penHint), findsOneWidget, reason: 'closing popover brings pen hint back at $size');
      expect(saved.seenHints, isNot(contains('penMenuHint')));

      final draw = await tester.startGesture(Offset(size.width / 2, size.height / 2), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 16));
      await draw.moveBy(const Offset(30, 0));
      await tester.pump(const Duration(milliseconds: 16));
      await draw.up();
      await tester.pump();
      expect(find.text(penHint), findsOneWidget);

      await tapDockTool(tester, 'Hand');
      await tester.pump();
      expect(find.text(penHint), findsNothing);
      expect(find.text(highlighterHint), findsNothing);

      await tapDockTool(tester, 'Highlighter');
      await tester.pump();
      expect(find.text(highlighterHint), findsOneWidget, reason: 'highlighter hint at $size');
      expect(find.text(penHint), findsNothing);

      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      expect(find.text(highlighterHint), findsNothing);
      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      expect(find.text(highlighterHint), findsOneWidget);

      await tapDockTool(tester, 'Pen');
      await tester.pump();
      expect(find.text(penHint), findsOneWidget);
      await open(tester, size, saved);
      expect(find.text(penHint), findsOneWidget);
      expect(saved.seenHints, isNot(contains('penMenuHint')));
      expect(saved.seenHints, isNot(contains('highlighterMenuHint')));

      await tester.tap(find.byTooltip('Dismiss hint'));
      await tester.pump();
      expect(find.text(penHint), findsNothing);
      expect(saved.seenHints, contains('penMenuHint'));
      expect(saved.seenHints, isNot(contains('highlighterMenuHint')));

      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      expect(find.text(highlighterHint), findsOneWidget, reason: 'highlighter hint still shows at $size');
      await tester.tap(find.byTooltip('Dismiss hint'));
      await tester.pump();
      expect(find.text(highlighterHint), findsNothing);
      expect(saved.seenHints, containsAll(['penMenuHint', 'highlighterMenuHint']));

      await open(tester, size, saved);
      expect(find.text(penHint), findsNothing);
      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      expect(find.text(highlighterHint), findsNothing);
    }
  });
}
