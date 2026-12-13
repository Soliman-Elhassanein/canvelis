import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/brush_cursor.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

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

  for (final (label, size) in [
    ('phone', const Size(375, 740)),
    ('tablet', const Size(820, 1180)),
    ('desktop', const Size(1440, 900)),
  ]) {
    testWidgets('$label: brush cursor matches tool width and hides on chrome, pan, and touch', (tester) async {
      await open(tester, size);
      const settings = DeviceSettings();
      final hoverAt = Offset(size.width * 0.5, size.height * 0.45);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: Offset.zero);
      addTearDown(mouse.removePointer);

      await mouse.moveTo(hoverAt);
      await tester.pump();
      expect(canvasRegion(tester).cursor, SystemMouseCursors.none);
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
      expect(cursor(tester).visible, isTrue);
      expect(cursor(tester).diameter, settings.highlighterWidth);

      await tester.tap(find.byTooltip('Eraser'));
      await tester.pump();
      expect(cursor(tester).visible, isTrue);
      expect(cursor(tester).diameter, eraserCursorDiameterPx);

      await tester.tap(find.byTooltip('Select'));
      await tester.pump();
      expect(cursor(tester).visible, isFalse);
      expect(canvasRegion(tester).cursor, MouseCursor.defer);

      await tester.tap(find.byTooltip('Hand'));
      await tester.pump();
      expect(cursor(tester).visible, isFalse);
      expect(canvasRegion(tester).cursor, MouseCursor.defer);

      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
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
      expect(canvasRegion(tester).cursor, MouseCursor.defer);
      await pan.up();
      await tester.pump();
      expect(cursor(tester).visible, isTrue);

      await tester.tap(find.byTooltip('More'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(cursor(tester).visible, isFalse);
      await tester.tap(find.byTooltip('Close'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));
      expect(cursor(tester).visible, isTrue);

      await tester.tap(find.byTooltip('Pen'));
      await tester.pump();
      expect(cursor(tester).visible, isFalse);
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

  testWidgets('BrushCursorOverlay paints inner dark and outer light rings with 2.5 px minimum radius', (tester) async {
    Future<ByteData> render({required Offset? at, required double diameter, required bool visible}) async {
      final pos = ValueNotifier<Offset?>(at);
      addTearDown(pos.dispose);
      await tester.pumpWidget(
        Center(
          child: SizedBox.square(
            dimension: 64,
            child: BrushCursorOverlay(position: pos, diameter: diameter, visible: visible),
          ),
        ),
      );
      final painter = tester
          .widget<CustomPaint>(
            find.descendant(of: find.byType(BrushCursorOverlay), matching: find.byType(CustomPaint)),
          )
          .painter!;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 64, 64), ui.Paint()..color = const ui.Color(0xFF808080));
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

    final small = await render(at: const Offset(32, 32), diameter: 1.5, visible: true);
    expect(red(small, 32, 32), 0x80, reason: 'center stays untouched');
    final (smallMin, smallMax) = scanRow(small, 33, 36, 32);
    expect(smallMin, lessThan(0x65), reason: 'paints dark inner ring at min 2.5 px radius');
    expect(smallMax, greaterThan(0x95), reason: 'paints light outer ring at min 2.5 px radius');
    expect(red(small, 37, 32), 0x80, reason: 'small cursor stays inside 5 px of center');

    final wide = await render(at: const Offset(32, 32), diameter: 20.0, visible: true);
    expect(red(wide, 34, 32), 0x80, reason: 'interior of wide brush stays untouched');
    final (wideMin, wideMax) = scanRow(wide, 40, 44, 32);
    expect(wideMin, lessThan(0x65), reason: 'wide inner dark ring near r=9.5');
    expect(wideMax, greaterThan(0x95), reason: 'wide outer light ring near r=10.5');

    final hidden = await render(at: const Offset(32, 32), diameter: 16.0, visible: false);
    expect(red(hidden, 40, 32), 0x80);
  });
}
