import 'dart:io';
import 'dart:math' as math;

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/depth_gauge.dart';

import '../../support/pump.dart';
import '../../support/settings.dart';

class _RecordingSink implements InputSink {
  int draws = 0;
  int cancels = 0;
  final List<Offset> pans = [];
  final List<double> zooms = [];

  @override
  void cancel() => cancels++;

  @override
  void down(InputSample sample) => draws++;

  @override
  void finish() {}

  @override
  void move(InputSample sample) {}

  @override
  void pan(double dx, double dy) => pans.add(Offset(dx, dy));

  @override
  void up(InputSample sample) {}

  @override
  void zoom(double x, double y, double factor) => zooms.add(factor);
}

Future<void> _onLinux(Future<void> Function() body) async {
  debugDefaultTargetPlatformOverride = TargetPlatform.linux;
  try {
    await body();
  } finally {
    debugDefaultTargetPlatformOverride = null;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  setUp(() {
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  test('CanvasInput lockZoom and lockPan gate gestures independently', () {
    final sink = _RecordingSink();
    final input = CanvasInput(sink, notifyFirstPen: false);
    var id = 1;
    int timeUs = 0;
    void send(
      InputKind kind, {
      int pointer = 1,
      InputDevice device = InputDevice.touch,
      double x = 100,
      double y = 100,
      bool middleButton = false,
      double scrollDy = 0,
    }) {
      input.consume(InputSample(
        id: id++,
        kind: kind,
        pointer: pointer,
        device: device,
        x: x,
        y: y,
        middleButton: middleButton,
        scrollDy: scrollDy,
        timeUs: timeUs,
      ));
      timeUs += 1000;
    }

    input.lockZoom = true;
    send(InputKind.wheel, device: InputDevice.mouse, scrollDy: -120);
    expect(sink.zooms, isEmpty);

    send(InputKind.down, pointer: 10, x: 100, y: 100);
    send(InputKind.down, pointer: 11, x: 200, y: 100);
    send(InputKind.move, pointer: 10, x: 120, y: 110);
    send(InputKind.move, pointer: 11, x: 260, y: 110);
    send(InputKind.up, pointer: 10, x: 120, y: 110);
    send(InputKind.up, pointer: 11, x: 260, y: 110);
    expect(sink.cancels, 1);
    expect(sink.zooms, isEmpty);
    expect(sink.pans, isNotEmpty);

    input.fingerToPan = true;
    sink.draws = 0;
    send(InputKind.down, pointer: 20, device: InputDevice.pen, x: 50, y: 50);
    send(InputKind.up, pointer: 20, device: InputDevice.pen, x: 60, y: 50);
    expect(sink.draws, 1);
    timeUs += 500000;

    sink.pans.clear();
    sink.zooms.clear();
    input.lockZoom = false;
    input.lockPan = true;

    send(InputKind.down, pointer: 30, device: InputDevice.mouse, middleButton: true, x: 10, y: 10);
    send(InputKind.move, pointer: 30, device: InputDevice.mouse, middleButton: true, x: 40, y: 30);
    send(InputKind.up, pointer: 30, device: InputDevice.mouse, middleButton: true, x: 40, y: 30);
    send(InputKind.down, pointer: 31, device: InputDevice.touch, x: 10, y: 10);
    send(InputKind.move, pointer: 31, device: InputDevice.touch, x: 50, y: 20);
    send(InputKind.up, pointer: 31, device: InputDevice.touch, x: 50, y: 20);
    expect(sink.pans, isEmpty);
    expect(sink.draws, 1, reason: 'finger pan blocked by lockPan must never leak a stroke');

    send(InputKind.down, pointer: 40, x: 100, y: 100);
    send(InputKind.down, pointer: 41, x: 200, y: 100);
    send(InputKind.move, pointer: 41, x: 260, y: 100);
    send(InputKind.up, pointer: 40, x: 100, y: 100);
    send(InputKind.up, pointer: 41, x: 260, y: 100);
    expect(sink.pans, isEmpty);
    expect(sink.zooms, isNotEmpty);

    sink.pans.clear();
    sink.zooms.clear();
    input.lockZoom = true;
    send(InputKind.wheel, device: InputDevice.mouse, scrollDy: -120);
    expect(sink.zooms, isEmpty);
    expect(sink.pans, isEmpty);
    send(InputKind.down, pointer: 50, device: InputDevice.pen, x: 90, y: 90);
    send(InputKind.up, pointer: 50, device: InputDevice.pen, x: 95, y: 95);
    expect(sink.draws, 2);
  });

  test('DeviceSettings and SettingsStore persist minimapVisible across reloads', () async {
    final temp = await Directory.systemTemp.createTemp('canvelis-minimap-pref-');
    addTearDown(() => temp.delete(recursive: true));

    final storeA = SettingsStore(directory: temp.path);
    final initial = await storeA.load();
    expect(initial.minimapVisible, isTrue);

    await storeA.save(initial.copyWith(minimapVisible: false));
    final reloadedOff = await SettingsStore(directory: temp.path).load();
    expect(reloadedOff.minimapVisible, isFalse);

    await SettingsStore(directory: temp.path).save(reloadedOff.copyWith(minimapVisible: true));
    final reloadedOn = await SettingsStore(directory: temp.path).load();
    expect(reloadedOn.minimapVisible, isTrue);
  });

  test('older profiles keep minimap visibility and placement defaults', () {
    final hidden = DeviceSettings.fromJson({'minimapVisible': false});
    expect(hidden.minimapVisible, isFalse);
    expect(hidden.minimapCorner, MinimapPosition.bottomRight);
    expect(hidden.zoomGaugePosition, isNull);
    expect(hidden.keepHeaderHidden, isFalse);
    expect(DeviceSettings.fromJson({'minimapCorner': 'off'}).minimapCorner, MinimapPosition.bottomRight);

    final placed = DeviceSettings.fromJson(const DeviceSettings().copyWith(
      minimapCorner: MinimapPosition.topLeft,
      zoomGaugePosition: ZoomGaugePosition.off,
      keepHeaderHidden: true,
    ).toJson());
    expect(placed.minimapVisible, isTrue);
    expect(placed.minimapCorner, MinimapPosition.topLeft);
    expect(placed.zoomGaugePosition, ZoomGaugePosition.off);
    expect(placed.keepHeaderHidden, isTrue);
    expect(ZoomGaugePosition.right.availableWith(ToolPosition.right), ZoomGaugePosition.left);
    expect(ZoomGaugePosition.left.availableWith(ToolPosition.left), ZoomGaugePosition.right);
    expect(ZoomGaugePosition.off.availableWith(ToolPosition.left), ZoomGaugePosition.off);
  });

  testWidgets('both minimap sizes paint the infinite canvas paper color', (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);

    Finder mapSurface(String key) => find.descendant(
      of: find.byKey(ValueKey(key)),
      matching: find.byType(CustomPaint),
    ).first;

    final accent = CanvelisTheme.dark().extension<BrandTokens>()!.accent;
    for (final (size, paper, outline) in [
      (const Size(375, 740), 0xFFFDF6E3, accent),
      (const Size(820, 1180), 0xFF23262E, Colors.white),
      (const Size(1440, 900), 0xFFFDF6E3, accent),
    ]) {
      tester.view.physicalSize = size;
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.dark(),
        home: const CanvasScreen(inkLayer: false),
      ));
      expect(core.setPaper(
        spec: core.PaperSpecOut(
          pattern: core.PaperPattern.blank,
          basePattern: core.PaperPattern.blank,
          paperColor: paper,
          lineColor: 0xFFB9B9B9,
          spacingMm: 8,
          marginEnabled: false,
          marginMm: 25,
          imageCoverFit: false,
        ),
        allPages: true,
      ), isNull);
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen_rounded), findsOneWidget);
      expect(mapSurface('minimap-surface'), paints
        ..rect(color: Color(paper))
        ..rect(color: outline, style: PaintingStyle.stroke));
      await tester.tap(find.byTooltip('Expand canvas map'));
      await tester.pump();
      expect(find.byIcon(Icons.fullscreen_exit_rounded), findsOneWidget);
      expect(mapSurface('minimap-expanded-surface'), paints
        ..rect(color: Color(paper))
        ..rect(color: outline, style: PaintingStyle.stroke));
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }));

  testWidgets('minimap tap/slide avoid stray ink, bounce on interact, honor reduced motion, and expand',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false)));
    await tester.pump();

    final draw = await tester.startGesture(
      const Offset(240, 300),
      kind: PointerDeviceKind.mouse,
      pointer: 1,
    );
    await tester.pump(const Duration(milliseconds: 16));
    await draw.moveTo(const Offset(540, 300));
    await tester.pump(const Duration(milliseconds: 16));
    await draw.moveTo(const Offset(540, 420));
    await tester.pump(const Duration(milliseconds: 16));
    await draw.up();
    await tester.pump(const Duration(milliseconds: 16));
    expect(core.canUndo(), isTrue);

    final surface = find.byKey(const ValueKey('minimap-surface'));
    expect(surface, findsOneWidget);
    final beforeVp = core.minimapUpdate(aspect: 1.4, knownInkRev: BigInt.zero).snapshot!;
    expect(beforeVp.hasInk, isTrue);
    expect(beforeVp.strokes, hasLength(1));
    expect(beforeVp.strokes.first.points.length, greaterThanOrEqualTo(6));

    core.zoomAt(x: 720, y: 450, factor: 1 / 1.5);
    final outVp = core.minimapUpdate(aspect: 1.4, knownInkRev: BigInt.zero).snapshot!;
    expect(outVp.vpRight - outVp.vpLeft, greaterThan(0.7));
    final xs = [for (var i = 0; i < outVp.strokes.first.points.length; i += 2) outVp.strokes.first.points[i]];
    final spanX = xs.reduce((a, b) => a > b ? a : b) - xs.reduce((a, b) => a < b ? a : b);
    expect(spanX, greaterThan(0.1));
    core.zoomAt(x: 720, y: 450, factor: 1.5);

    final rect = tester.getRect(surface);
    final slide = await tester.startGesture(
      rect.centerRight - const Offset(30, 0),
      kind: PointerDeviceKind.mouse,
      pointer: 2,
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 140));
    final scaleWidget = tester.widget<ScaleTransition>(
      find.byKey(const ValueKey('minimap-bounce-scale')),
    );
    expect(scaleWidget.scale.value, greaterThan(1.0));

    await slide.moveTo(rect.bottomRight - const Offset(16, 16));
    await tester.pump(const Duration(milliseconds: 16));
    await slide.up();
    await tester.pump(const Duration(milliseconds: 260));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(scaleWidget.scale.value, closeTo(1.0, 0.01));

    expect(core.minimapUpdate(aspect: 1.4, knownInkRev: BigInt.zero).snapshot!.canViewBack, isTrue);
    core.undo();
    expect(core.canUndo(), isFalse);
    core.redo();
    expect(core.canUndo(), isTrue);

    expect(find.text('Return'), findsNothing);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();
    expect(core.canViewBack(), isFalse);

    await tester.tap(find.byKey(const ValueKey('minimap-expand')));
    await tester.pump();
    expect(find.byKey(const ValueKey('minimap-expanded-card')), findsOneWidget);
    expect(find.text('Canvas map'), findsOneWidget);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(find.byKey(const ValueKey('minimap-expanded-card')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('minimap-expand')));
    await tester.pump();
    await tester.tapAt(const Offset(10, 10));
    await tester.pump();
    expect(find.byKey(const ValueKey('minimap-expanded-card')), findsNothing);

    await tester.pumpWidget(
      const MaterialApp(
        home: MediaQuery(
          data: MediaQueryData(size: Size(1440, 900), disableAnimations: true),
          child: CanvasScreen(inkLayer: false),
        ),
      ),
    );
    await tester.pump();
    final staticTap = await tester.startGesture(
      tester.getRect(surface).centerRight - const Offset(20, 0),
      kind: PointerDeviceKind.mouse,
      pointer: 3,
    );
    await tester.pump(const Duration(milliseconds: 140));
    final staticScale = tester.widget<ScaleTransition>(
      find.byKey(const ValueKey('minimap-bounce-scale')),
    );
    expect(staticScale.scale.value, equals(1.0));
    await staticTap.up();
    await tester.pump();
  }));

  testWidgets('the wheel over either minimap zooms the canvas about its centre, within its limits and lock',
      (tester) => _onLinux(() async {
    tester.view.devicePixelRatio = 1;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    double zoom() => core.zoomGauge().currentLog10;
    List<double> screenBox() {
      final map = core.minimapUpdate(aspect: 1.4, knownInkRev: BigInt.zero).snapshot!;
      return [map.vpLeft, map.vpTop, map.vpRight, map.vpBottom];
    }

    Future<void> wheel(Offset at, double dy) async {
      await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: Offset(0, dy)));
      await tester.pump();
    }

    Future<void> tapView(Finder control) async {
      await tester.tap(control);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
    }

    final step = 240 / 200 / math.ln10;
    for (final size in const [Size(375, 740), Size(820, 1180), Size(1440, 900)]) {
      tester.view.physicalSize = size;
      core.newConfiguredCanvas(config: CanvasSetupDefaults(
        spaceKind: core.SpaceKind.infinite, infiniteZoom: false,
      ).toNewCanvasConfig());
      await tester.pumpWidget(MaterialApp(home: CanvasScreen(key: ValueKey(size), inkLayer: false)));
      await tester.pump();
      core.pointerDown(id: BigInt.one, x: 60, y: 200, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 300, y: 500, tUs: BigInt.from(1000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
      expect(core.saveBookmark(name: 'Pin'), isNull);
      await tester.pump();

      for (final expanded in [false, true]) {
        if (expanded) await tapView(find.byKey(const ValueKey('minimap-expand')));
        final reason = '$size expanded: $expanded';
        final surface = tester.getRect(
            find.byKey(ValueKey(expanded ? 'minimap-expanded-surface' : 'minimap-surface')));
        final controls = expanded
            ? [tester.getCenter(find.text('Pin')), tester.getTopLeft(find.byKey(const ValueKey('minimap-expanded-card'))) + const Offset(100, 6)]
            : [tester.getCenter(find.byKey(const ValueKey('minimap-expand')))];
        final open = zoom();

        for (final at in [surface.bottomRight - const Offset(8, 8), ...controls]) {
          final start = zoom();
          final box = screenBox();
          await wheel(at, -240);
          expect(zoom() - start, closeTo(step, 1e-6), reason: reason);
          core.zoomAt(x: size.width / 2, y: size.height / 2, factor: math.exp(-1.2));
          final back = screenBox();
          for (var i = 0; i < 4; i++) {
            expect(back[i], closeTo(box[i], 1e-4), reason: reason);
          }
          await wheel(at, 240);
          expect(zoom() - start, closeTo(-step, 1e-6), reason: reason);
          await wheel(at, -240);
        }

        await wheel(surface.center, -240);
        final beforeTouch = zoom();
        final finger = await tester.startGesture(surface.center, pointer: 7);
        for (final part in const [Offset(0.5, 0.5), Offset(0.6, 0.4)]) {
          await finger.moveTo(surface.topLeft + Offset(surface.width * part.dx, surface.height * part.dy));
          await tester.pump();
          final box = screenBox();
          expect((box[0] + box[2]) / 2, closeTo(part.dx, 0.02), reason: reason);
          expect((box[1] + box[3]) / 2, closeTo(part.dy, 0.02), reason: reason);
        }
        await finger.up();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.pump(const Duration(milliseconds: 300));
        expect(zoom(), beforeTouch, reason: reason);

        await wheel(surface.center, -100000);
        expect(zoom(), closeTo(core.zoomGauge().maxLog10!, 1e-6), reason: reason);
        await wheel(surface.center, 100000);
        expect(zoom(), closeTo(core.zoomGauge().minLog10!, 1e-6), reason: reason);
        core.setZoomLog10(targetLog10: open, keepHistory: false);
        await tester.pump();
      }
      await tapView(find.byKey(const ValueKey('minimap-collapse')));

      await tapView(find.byTooltip('More'));
      await tapView(find.text('Lock zoom'));
      await tapView(find.byTooltip('Close'));
      final locked = zoom();
      final surface = tester.getCenter(find.byKey(const ValueKey('minimap-surface')));
      await wheel(surface, -240);
      await tapView(find.byKey(const ValueKey('minimap-expand')));
      await wheel(surface, -240);
      await wheel(tester.getCenter(find.byKey(const ValueKey('minimap-expanded-surface'))), -240);
      expect(zoom(), locked, reason: '$size');
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }));

  testWidgets('Bookmarks CRUD, resize/reopen persistence, copy independence, Options & locks work',
      (tester) => _onLinux(() async {
    final temp = Directory.systemTemp.createTempSync('canvelis-nav-ui-');
    addTearDown(() => temp.deleteSync(recursive: true));
    final settingsDir = Directory('${temp.path}/settings')..createSync();
    final store = SettingsStore(directory: settingsDir.path);
    final savedSettings = DeviceSettings(canvasFolder: temp.path, penPopupShown: true);
    await tester.runAsync(() => store.save(savedSettings));

    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    var saveDone = false;
    await tester.pumpWidget(MaterialApp(
      home: CanvasScreen(
        inkLayer: false,
        title: 'Lecture',
        settings: savedSettings,
        onUpdateSettings: (s) {
          saveDone = false;
          final f = store.save(s);
          f.whenComplete(() => saveDone = true);
          return f.then((_) => s);
        },
      ),
    ));
    await tester.pump();

    core.pointerDown(id: BigInt.one, x: 400, y: 300, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 700, y: 300, tUs: BigInt.from(1000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
    core.zoomAt(x: 720, y: 450, factor: 2.5);
    core.pan(dx: -180, dy: 90);

    await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
    await tester.pump();
    await tester.pump();
    expect(find.text('Home'), findsOneWidget);
    expect(find.byTooltip('Delete Home'), findsNothing);
    expect(core.bookmarks(), isEmpty);
    expect(find.byKey(const ValueKey('inspector-body-bookmarks')), findsOneWidget);
    expect(find.byKey(const ValueKey('inspector-section-view')), findsNothing);

    Future<void> addAndRename() async {
      await tester.tap(find.byTooltip('Bookmark this view'));
      await tester.pump();
      await tester.tap(find.byTooltip('Rename Bookmark 1'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
    }
    await addAndRename();
    await tester.enterText(find.byKey(const ValueKey('bookmark-name-field')), '');
    await tester.tap(find.byKey(const ValueKey('bookmark-save-button')));
    await tester.pump();
    expect(find.text('Enter a bookmark name'), findsOneWidget);

    await tester.enterText(find.byKey(const ValueKey('bookmark-name-field')), 'Formulas');
    await tester.tap(find.byKey(const ValueKey('bookmark-save-button')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Formulas'), findsOneWidget);
    await addAndRename();

    await tester.enterText(find.byKey(const ValueKey('bookmark-name-field')), 'formulas');
    await tester.tap(find.byKey(const ValueKey('bookmark-save-button')));
    await tester.pump();
    expect(find.text('A bookmark with that name already exists'), findsOneWidget);

    await tester.tap(find.text('Cancel'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byTooltip('Delete Bookmark 1'));
    await tester.pump();
    await tester.tap(find.byTooltip('Rename Formulas'));
    await tester.pump();
    await tester.enterText(find.byType(TextField).last, 'Key Equation');
    await tester.tap(find.text('Save').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(find.text('Key Equation'), findsOneWidget);

    final savedZoom = core.zoomReadout();
    await tester.tap(find.text('Home'));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('inspector-body-bookmarks')), findsNothing);
    expect(core.zoomReadout(), isNot(savedZoom));
    expect(core.bookmarks().single.name, 'Key Equation');

    final canvasId = LocalStore.newCanvasId();
    final canvasPath = '${temp.path}/Lecture.cnvl';
    final bytes = await tester.runAsync(() => core.saveDocument(canvasId: canvasId));
    await tester.runAsync(() => File(canvasPath).writeAsBytes(bytes!, flush: true));
    final copied = await tester.runAsync(
      () => CanvasFolder.copyEntry(temp.path, canvasPath, temp.path),
    );
    expect(copied!.finalName, 'Lecture 2.cnvl');
    final copyBytes = await tester.runAsync(() => File(copied.path).readAsBytes());
    await tester.runAsync(() => core.openDocument(bytes: copyBytes!));
    expect(core.bookmarks().map((b) => b.name), ['Key Equation']);

    await tester.runAsync(() => core.openDocument(bytes: bytes!));
    expect(core.bookmarks().map((b) => b.name), ['Key Equation']);
    expect(core.saveBookmark(name: 'ExtraOnlyOriginal'), isNull);
    final copyAfter = await tester.runAsync(() => File(copied.path).readAsBytes());
    await tester.runAsync(() => core.openDocument(bytes: copyAfter!));
    expect(core.bookmarks().map((b) => b.name), ['Key Equation']);

    await tester.runAsync(() => core.openDocument(bytes: bytes!));
    await tester.pump();

    await tester.tap(find.byKey(const ValueKey('minimap-expand')));
    await tester.pump();
    expect(find.text('Key Equation'), findsOneWidget);
    await tester.tap(find.text('Fit all'));
    await tester.pump();
    await tester.tap(find.text('Key Equation'));
    await tester.pump();
    expect(find.byKey(const ValueKey('minimap-expanded-card')), findsNothing);
    expect(core.canViewBack(), isTrue);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
    await tester.pump();

    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 250));
    expect(find.byKey(const ValueKey('inspector')), findsOneWidget);
    final view = find.byKey(const ValueKey('inspector-body-view'));
    expect(view, findsOneWidget);
    expect(find.descendant(of: view, matching: find.text('Fit everything')), findsNothing);
    expect(find.descendant(of: view, matching: find.byKey(const ValueKey('bookmark-name-field'))), findsNothing);

    await tester.tap(find.text('Lock zoom'));
    await tester.pump();
    final minimapSetting = find.byKey(const ValueKey('Minimap'));
    await tester.ensureVisible(minimapSetting);
    await tester.tap(minimapSetting);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.tap(find.text('Off').last);
    await tester.pump(const Duration(milliseconds: 250));
    await pumpUntil(tester, () => saveDone);
    final panelRight = tester.getRect(find.byKey(const ValueKey('inspector'))).right;
    final gaugeSetting = find.byKey(const ValueKey('Zoom gauge'));
    await tester.ensureVisible(gaugeSetting);
    await tester.tap(gaugeSetting);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.pump();
    await tester.tap(find.text('Left').last);
    await tester.pump(const Duration(milliseconds: 250));
    expect(tester.getRect(find.byKey(const ValueKey('inspector'))).right, panelRight,
        reason: 'the open panel stays put when the gauge moves');
    await pumpUntil(tester, () => saveDone);
    await tester.pump();
    await tester.tap(find.byTooltip('Close'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));

    expect(find.text('Zoom locked'), findsOneWidget);
    expect(find.byKey(const ValueKey('minimap-card')), findsNothing);

    final afterPref = await loadSettings(tester, store);
    expect(afterPref.minimapVisible, isFalse);

    final beforeWheel = core.zoomReadout();
    await tester.sendEventToBinding(const PointerScrollEvent(
      position: Offset(400, 400),
      scrollDelta: Offset(0, -240),
    ));
    await tester.pump();
    expect(core.zoomReadout(), beforeWheel);

    expect(tester.widgetList<IconButton>(find.descendant(
      of: find.byType(DepthGauge), matching: find.byType(IconButton),
    )).singleWhere((button) => button.tooltip == 'Zoom in').onPressed, isNull);
    await tester.tap(find.text('Unlock'));
    await tester.pump();
    expect(find.byKey(const ValueKey('view-lock-pill')), findsNothing);
  }));

  testWidgets('44px dock buttons and 48px overlay targets have semantics and no overflow across 4 sizes',
      (tester) => _onLinux(() async {
    final semantics = tester.ensureSemantics();
    try {
      const sizes = [
        Size(375, 740),
        Size(820, 1180),
        Size(1180, 820),
        Size(1440, 900),
      ];

      for (final size in sizes) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;

        for (final pos in [ToolPosition.bottom, ToolPosition.right]) {
          core.loadScene(seed: BigInt.zero, strokes: 0);
          core.pointerDown(id: BigInt.one, x: 120, y: 180, tUs: BigInt.zero);
          core.pointerMove(id: BigInt.one, x: 260, y: 240, tUs: BigInt.from(1000));
          core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
          core.fitAll();

          await tester.pumpWidget(MaterialApp(
            theme: CanvelisTheme.light(),
            home: CanvasScreen(
              key: ValueKey('$size-$pos'),
              inkLayer: false,
              title: 'Navigation Check',
              settings: DeviceSettings(defaultToolPosition: pos, penPopupShown: true),
              onBack: () {},
            ),
          ));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$size $pos initial render');

          final dockRect = tester.getRect(find.byType(CanvasDock));
          final mmRect = tester.getRect(find.byKey(const ValueKey('minimap-card')));
          expect(core.canViewBack(), isTrue);
          expect(find.text('Return'), findsNothing, reason: '$size $pos');
          expect(mmRect.overlaps(dockRect), isFalse, reason: '$size $pos minimap overlaps dock');
          final gauge = tester.getRect(find.byKey(const ValueKey('depth-gauge')));
          expect(gauge.overlaps(mmRect), isFalse, reason: '$size $pos gauge overlaps minimap');
          if (pos == ToolPosition.right) expect(gauge.right, lessThan(size.width / 2));
          expect(mmRect.right <= size.width && mmRect.bottom <= size.height, isTrue);
          expect(mmRect.left, greaterThanOrEqualTo(0));

          for (final element in find.byType(IconButton).evaluate()) {
            final rect = tester.getRect(find.byWidget(element.widget));
            if (element.findAncestorWidgetOfExactType<CanvasDock>() != null) {
              expect(rect.size, const Size.square(44), reason: '$size $pos dock button $rect');
              expect(dockRect.contains(rect.center), isTrue);
            } else {
              expect(rect.width >= 48 && rect.height >= 48, isTrue, reason: '$size IconButton $rect');
            }
            final btn = element.widget as IconButton;
            expect(btn.tooltip?.isNotEmpty, isTrue);
            expect(tester.getSemantics(find.byWidget(btn)).label, isNotEmpty);
          }

          await tester.tap(find.byKey(const ValueKey('minimap-expand')));
          await tester.pump();
          expect(tester.takeException(), isNull, reason: '$size expanded render');
          final collapseRect = tester.getRect(find.byKey(const ValueKey('minimap-collapse')));
          expect(collapseRect.width >= 48 && collapseRect.height >= 48, isTrue);
          await tester.tap(find.byKey(const ValueKey('minimap-collapse')));
          await tester.pump();

          await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(tester.takeException(), isNull, reason: '$size Bookmarks sheet');
          await tester.tap(find.byTooltip('Close'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));

          await tester.tap(find.byTooltip('More'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          expect(tester.takeException(), isNull, reason: '$size Options sheet');
          await tester.tap(find.text('Lock pan'));
          await tester.pump();
          await tester.tap(find.byTooltip('Close'));
          await tester.pump();
          await tester.pump(const Duration(milliseconds: 350));
          final lockRect = tester.getRect(find.byKey(const ValueKey('view-lock-pill')));
          expect(lockRect.height, greaterThanOrEqualTo(48), reason: '$size $pos lockRect=$lockRect');
          expect(lockRect.overlaps(dockRect), isFalse, reason: '$size $pos lockRect=$lockRect dockRect=$dockRect');
          final unlockButton = find.ancestor(
            of: find.text('Unlock').first,
            matching: find.byType(TextButton),
          );
          expect(tester.getRect(unlockButton).height >= 48, isTrue);
        }

        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      semantics.dispose();
    }
  }));
}
