import 'dart:ui' as ui;

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/brush_cursor.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  setUp(NativeCanvasCursor.debugReset);
  tearDown(NativeCanvasCursor.debugReset);

  Future<void> open(WidgetTester tester, Size size) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(
        inkLayer: false,
        settings: DeviceSettings(
          penPopupShown: true,
          seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
      ),
    ));
    await tester.pump();
  }

  BrushCursorOverlay cursor(WidgetTester tester) =>
      tester.widget<BrushCursorOverlay>(find.byKey(const ValueKey('brush-cursor-overlay')));

  MouseRegion canvasRegion(WidgetTester tester) => tester.widget<MouseRegion>(
        find.ancestor(of: find.byType(CustomPaint), matching: find.byType(MouseRegion)).first,
      );

  bool hasContrastPixels(Uint8List rgba) {
    var hasLight = false;
    var hasDark = false;
    for (var i = 0; i + 3 < rgba.length; i += 4) {
      final r = rgba[i];
      final a = rgba[i + 3];
      if (a > 120 && r > 180) hasLight = true;
      if (a > 120 && r < 80) hasDark = true;
      if (hasLight && hasDark) return true;
    }
    return false;
  }

  for (final (label, size) in [
    ('phone', const Size(375, 740)),
    ('tablet', const Size(820, 1180)),
    ('desktop', const Size(1440, 900)),
  ]) {
    testWidgets('$label: cursors track brush, selection modes, hand drag, pan, chrome, and touch',
        (tester) async {
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMessageHandler(canvasCursorChannel.name, (_) async => null);
      addTearDown(() => messenger.setMockMessageHandler(canvasCursorChannel.name, null));

      await open(tester, size);
      const settings = DeviceSettings();
      final hoverAt = Offset(size.width * 0.5, size.height * 0.45);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      await mouse.moveTo(hoverAt);
      await tester.pump();
      expect(NativeCanvasCursor.fallbackActive.value, isTrue);
      expect(canvasRegion(tester).cursor, CanvasImageCursor.brush(diameter: settings.penWidth));
      expect(cursor(tester).kind, CanvasCursorKind.brush);
      expect(cursor(tester).visible, isTrue);
      expect(cursor(tester).diameter, settings.penWidth);
      expect(cursor(tester).position.value, hoverAt);

      await mouse.down(hoverAt);
      await mouse.moveTo(hoverAt + const Offset(25, 10));
      await tester.pump();
      expect(cursor(tester).position.value, hoverAt + const Offset(25, 10));
      await mouse.up();
      await tester.pump();

      await tester.tap(find.byTooltip('Highlighter'));
      await tester.pump();
      expect(
        canvasRegion(tester).cursor,
        CanvasImageCursor.brush(diameter: settings.highlighterWidth),
      );
      expect(cursor(tester).kind, CanvasCursorKind.brush);
      expect(cursor(tester).visible, isTrue);
      expect(cursor(tester).diameter, settings.highlighterWidth);

      await tapDockTool(tester, 'Eraser');
      await tester.pump();
      expect(
        canvasRegion(tester).cursor,
        CanvasImageCursor.brush(diameter: eraserCursorDiameterPx),
      );
      expect(cursor(tester).kind, CanvasCursorKind.brush);
      expect(cursor(tester).visible, isTrue);
      expect(cursor(tester).diameter, eraserCursorDiameterPx);

      await tapDockTool(tester, 'Select');
      await tester.pump();
      expect(canvasRegion(tester).cursor, CanvasImageCursor.select(core.SelectMode.lasso));
      expect(cursor(tester).kind, CanvasCursorKind.selectLasso);
      expect(cursor(tester).visible, isTrue);

      await tester.tap(find.byTooltip('Select'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Select with Rectangle'));
      await tester.pump();
      expect(canvasRegion(tester).cursor, CanvasImageCursor.select(core.SelectMode.rectangle));
      expect(cursor(tester).kind, CanvasCursorKind.selectRectangle);
      expect(cursor(tester).visible, isTrue);

      await tapDockTool(tester, 'Hand');
      await tester.pump();
      expect(cursor(tester).visible, isFalse);
      expect(canvasRegion(tester).cursor, SystemMouseCursors.grab);

      final handDrag = await tester.startGesture(hoverAt, kind: PointerDeviceKind.mouse);
      await handDrag.moveBy(const Offset(12, 16));
      await tester.pump();
      expect(canvasRegion(tester).cursor, SystemMouseCursors.grabbing);
      await handDrag.up();
      await tester.pump();
      expect(canvasRegion(tester).cursor, SystemMouseCursors.grab);

      await tapDockTool(tester, 'Pen');
      await tester.pump();
      expect(canvasRegion(tester).cursor, CanvasImageCursor.brush(diameter: settings.penWidth));
      expect(cursor(tester).visible, isTrue);
      expect(cursor(tester).diameter, settings.penWidth);

      final pan = await tester.startGesture(
        hoverAt,
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      await pan.moveBy(const Offset(0, -40));
      await tester.pump();
      expect(cursor(tester).visible, isFalse);
      expect(canvasRegion(tester).cursor, SystemMouseCursors.grabbing);
      await pan.up();
      await tester.pump();
      expect(cursor(tester).visible, isTrue);
      expect(canvasRegion(tester).cursor, CanvasImageCursor.brush(diameter: settings.penWidth));

      await tester.tap(find.byTooltip('More'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(cursor(tester).visible, isFalse);
      expect(canvasRegion(tester).cursor, MouseCursor.defer);
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(cursor(tester).visible, isTrue);

      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
      expect(cursor(tester).visible, isFalse);
      expect(canvasRegion(tester).cursor, MouseCursor.defer);
      await tester.tap(find.byTooltip('Close presets'));
      await tester.pump();
      expect(cursor(tester).visible, isTrue);

      await mouse.moveTo(tester.getCenter(find.byTooltip('Undo')));
      await tester.pump();
      expect(cursor(tester).position.value, isNull);

      await mouse.moveTo(hoverAt);
      await tester.pump();
      expect(cursor(tester).position.value, hoverAt);

      final touch = await tester.startGesture(hoverAt, kind: PointerDeviceKind.touch);
      await tester.pump();
      expect(cursor(tester).position.value, isNull);
      await touch.up();
      await tester.pump();
    });
  }

  testWidgets('native canvelis/cursor channel handles brush, lasso, rectangle, and resetCursor',
      (tester) async {
    final calls = <(String, Object?)>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(canvasCursorChannel, (call) async {
      calls.add((call.method, call.arguments));
      return call.method == 'setImageCursor' ? true : null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(canvasCursorChannel, null));

    const size = Size(1440, 900);
    await open(tester, size);
    final hoverAt = Offset(size.width * 0.5, size.height * 0.45);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await mouse.moveTo(hoverAt);
    await tester.pump();
    await tester.pump();
    expect(NativeCanvasCursor.fallbackActive.value, isFalse);
    expect(
      find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(CustomPaint)),
      findsNothing,
    );

    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    await mouse.moveTo(hoverAt + const Offset(4, 4));
    await tester.pump();

    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('Select with Rectangle'));
    await tester.pump();
    await mouse.moveTo(hoverAt + const Offset(8, 8));
    await tester.pump();

    await tester.tap(find.byTooltip('Hand'));
    await tester.pump();
    await mouse.moveTo(hoverAt + const Offset(12, 12));
    await tester.pump();

    final setCalls = calls.where((c) => c.$1 == 'setImageCursor').toList();
    expect(setCalls.length, greaterThanOrEqualTo(3));
    for (final (_, args) in setCalls) {
      final map = args! as Map<Object?, Object?>;
      final bytes = map['bytes']! as Uint8List;
      final width = map['width']! as int;
      final height = map['height']! as int;
      final scale = map['scale']! as double;
      expect(scale, 1.0);
      expect(bytes.length, width * height * 4);
      expect(map['hotX'], width / (2.0 * scale));
      expect(map['hotY'], height / (2.0 * scale));
      expect(hasContrastPixels(bytes), isTrue);
    }
    expect(calls.where((c) => c.$1 == 'resetCursor'), isNotEmpty);
  },
      variant: TargetPlatformVariant({
        TargetPlatform.linux,
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.android,
      }));

  testWidgets('native platforms fall back to RepaintBoundary software cursor on MissingPluginException',
      (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMessageHandler(canvasCursorChannel.name, (_) async => null);
    addTearDown(() => messenger.setMockMessageHandler(canvasCursorChannel.name, null));

    const size = Size(1440, 900);
    await open(tester, size);
    final hoverAt = Offset(size.width * 0.5, size.height * 0.45);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await mouse.moveTo(hoverAt);
    await tester.pump();
    expect(NativeCanvasCursor.fallbackActive.value, isTrue);
    expect(
      find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(RepaintBoundary)),
      findsOneWidget,
    );
  },
      variant: TargetPlatformVariant({
        TargetPlatform.linux,
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.android,
      }));

  testWidgets('native platforms fall back to RepaintBoundary software cursor when channel returns false',
      (tester) async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(canvasCursorChannel, (_) async => false);
    addTearDown(() => messenger.setMockMethodCallHandler(canvasCursorChannel, null));

    const size = Size(1440, 900);
    await open(tester, size);
    final hoverAt = Offset(size.width * 0.5, size.height * 0.45);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: Offset.zero);
    addTearDown(mouse.removePointer);

    await mouse.moveTo(hoverAt);
    await tester.pump();
    expect(NativeCanvasCursor.fallbackActive.value, isTrue);
    expect(
      find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(RepaintBoundary)),
      findsOneWidget,
    );
  }, variant: TargetPlatformVariant.only(TargetPlatform.android));

  testWidgets('iOS and iPad use RepaintBoundary overlay for stylus/mouse hover with zero native calls',
      (tester) async {
    final calls = <String>[];
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(canvasCursorChannel, (call) async {
      calls.add(call.method);
      return true;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(canvasCursorChannel, null));

    const size = Size(820, 1180);
    await open(tester, size);
    final hoverAt = Offset(size.width * 0.5, size.height * 0.45);
    final stylus = await tester.createGesture(kind: PointerDeviceKind.stylus);
    await stylus.addPointer(location: Offset.zero);
    addTearDown(stylus.removePointer);

    await stylus.moveTo(hoverAt);
    await tester.pump();
    expect(calls, isEmpty);
    expect(NativeCanvasCursor.fallbackActive.value, isTrue);
    expect(cursor(tester).position.value, hoverAt);
    expect(
      find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(RepaintBoundary)),
      findsOneWidget,
    );

    final touch = await tester.startGesture(hoverAt, kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(cursor(tester).position.value, isNull);
    await touch.up();
    await tester.pump();
  }, variant: TargetPlatformVariant.only(TargetPlatform.iOS));

  testWidgets(
      'BrushCursorOverlay uses RepaintBoundary and paints brush rings and selection icons with contrast',
      (tester) async {
    NativeCanvasCursor.fallbackActive.value = true;

    Future<ByteData> render({
      required Offset? at,
      required CanvasCursorKind kind,
      required double diameter,
      required bool visible,
    }) async {
      final pos = ValueNotifier<Offset?>(at);
      addTearDown(pos.dispose);
      await tester.pumpWidget(
        Center(
          child: SizedBox.square(
            dimension: 64,
            child: BrushCursorOverlay(
              position: pos,
              kind: kind,
              diameter: diameter,
              visible: visible,
            ),
          ),
        ),
      );
      if (!visible) {
        expect(
          find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(CustomPaint)),
          findsNothing,
        );
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        canvas.drawRect(
          const ui.Rect.fromLTWH(0, 0, 64, 64),
          ui.Paint()..color = const ui.Color(0xFF808080),
        );
        final picture = recorder.endRecording();
        final data = (await tester.runAsync(() async {
          final image = await picture.toImage(64, 64);
          final bytes = (await image.toByteData())!;
          image.dispose();
          return bytes;
        }))!;
        picture.dispose();
        return data;
      }

      expect(
        find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(RepaintBoundary)),
        findsOneWidget,
      );
      final painter = tester
          .widget<CustomPaint>(
            find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(CustomPaint)),
          )
          .painter!;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawRect(
        const ui.Rect.fromLTWH(0, 0, 64, 64),
        ui.Paint()..color = const ui.Color(0xFF808080),
      );
      painter.paint(canvas, const ui.Size(64, 64));
      final picture = recorder.endRecording();
      final data = (await tester.runAsync(() async {
        final image = await picture.toImage(64, 64);
        final bytes = (await image.toByteData())!;
        image.dispose();
        return bytes;
      }))!;
      picture.dispose();
      return data;
    }

    int red(ByteData data, int x, int y) => data.getUint8((y * 64 + x) * 4);
    (int minR, int maxR) scanRow(ByteData data, int x0, int x1, int y) {
      var minR = 255;
      var maxR = 0;
      for (var x = x0; x <= x1; x++) {
        final v = red(data, x, y);
        if (v < minR) minR = v;
        if (v > maxR) maxR = v;
      }
      return (minR, maxR);
    }

    final small = await render(
      at: const Offset(32, 32),
      kind: CanvasCursorKind.brush,
      diameter: 1.5,
      visible: true,
    );
    expect(red(small, 32, 32), 0x80, reason: 'center stays untouched');
    final (smallMin, smallMax) = scanRow(small, 33, 36, 32);
    expect(smallMin, lessThan(0x65), reason: 'paints dark inner ring at min 2.5 px radius');
    expect(smallMax, greaterThan(0x95), reason: 'paints light outer ring at min 2.5 px radius');
    expect(red(small, 37, 32), 0x80, reason: 'small cursor stays inside 5 px of center');

    final wide = await render(
      at: const Offset(32, 32),
      kind: CanvasCursorKind.brush,
      diameter: 20.0,
      visible: true,
    );
    expect(red(wide, 34, 32), 0x80, reason: 'interior of wide brush stays untouched');
    final (wideMin, wideMax) = scanRow(wide, 40, 44, 32);
    expect(wideMin, lessThan(0x65), reason: 'wide inner dark ring near r=9.5');
    expect(wideMax, greaterThan(0x95), reason: 'wide outer light ring near r=10.5');

    for (final selectKind in [CanvasCursorKind.selectLasso, CanvasCursorKind.selectRectangle]) {
      final rendered = await render(
        at: const Offset(32, 32),
        kind: selectKind,
        diameter: 0,
        visible: true,
      );
      expect(
        hasContrastPixels(rendered.buffer.asUint8List()),
        isTrue,
        reason: '${selectKind.name} software fallback paints white and black contrast pixels',
      );
      final bitmap = rasterizeCanvasCursor(selectKind);
      expect(bitmap.bytes.length, bitmap.width * bitmap.height * 4);
      expect(bitmap.hotX, bitmap.width / 2.0);
      expect(bitmap.hotY, bitmap.height / 2.0);
      expect(hasContrastPixels(bitmap.bytes), isTrue);
    }

    for (final diameter in [1.5, 20.0]) {
      final bitmap = rasterizeCanvasCursor(CanvasCursorKind.brush, diameter: diameter);
      expect(bitmap.bytes.length, bitmap.width * bitmap.height * 4);
      expect(bitmap.hotX, bitmap.width / 2.0);
      expect(bitmap.hotY, bitmap.height / 2.0);
      expect(hasContrastPixels(bitmap.bytes), isTrue);
    }

    final hidden = await render(
      at: const Offset(32, 32),
      kind: CanvasCursorKind.brush,
      diameter: 16.0,
      visible: false,
    );
    expect(red(hidden, 40, 32), 0x80);
  });
}
