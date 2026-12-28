import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:integration_test/integration_test.dart';
import 'package:canvelis/screens/canvas_dock.dart';

import '../test/support/pump.dart';

const screenshots = String.fromEnvironment('SCREENSHOTS');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  Future<void> stroke(WidgetTester tester, Offset from, Offset to) async {
    final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
    for (var i = 1; i <= 10; i++) {
      await gesture.moveTo(Offset.lerp(from, to, i / 10)!);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
    await tester.pump();
  }

  int strokes() => core.visibleTiles().fold(0, (sum, tile) => sum + 1);

  Future<void> capture(WidgetTester tester, String name) async {
    if (screenshots.isEmpty) return;
    final layer = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
    final image = await layer.toImage(Offset.zero & tester.view.physicalSize);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('$screenshots/$name.png').writeAsBytes(png!.buffer.asUint8List());
  }

  testWidgets('toolbar draws, erases, undoes and redoes through the canvas', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false,
      settings: DeviceSettings(eraserMode: EraserMode.stroke))));
    await tester.pump();
    final canvas = tester.getRect(find.byWidgetPredicate((widget) =>
      widget is CustomPaint && widget.painter is CanvasPainter));
    final y = canvas.center.dy;
    IconButton button(String tooltip) =>
        tester.widget<IconButton>(find.widgetWithIcon(IconButton, tooltip == 'Undo' ? Icons.undo : Icons.redo));
    core.Tool dockTool() => tester.widget<CanvasDock>(find.byType(CanvasDock)).selectedTool;

    expect(dockTool(), core.Tool.draw);
    expect(button('Undo').onPressed, isNull);

    await stroke(tester, Offset(canvas.center.dx - 100, y), Offset(canvas.center.dx + 100, y));
    expect(strokes(), 1);
    expect(button('Undo').onPressed, isNotNull);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(strokes(), 0);
    await tester.tap(find.byTooltip('Redo'));
    await tester.pump();
    expect(strokes(), 1);

    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(dockTool(), core.Tool.eraseStroke);
    await stroke(tester, Offset(canvas.center.dx, y - 30), Offset(canvas.center.dx, y + 30));
    expect(strokes(), 0, reason: 'mouse uses the selected eraser');
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(strokes(), 1);
    expect(button('Redo').onPressed, isNotNull);

    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await stroke(tester, Offset(canvas.center.dx - 50, y + 80), Offset(canvas.center.dx + 50, y + 80));
    expect(button('Redo').onPressed, isNull, reason: 'a new stroke clears redo');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a self-crossing highlight that gets darker stays even, keeps ink dark, and survives erase, '
    'zoom and reopening', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1000, 800);
    tester.view.padding = FakeViewPadding.zero;
    addTearDown(tester.view.reset);
    addTearDown(() {
      core.setPenStyle(color: 0xFF202020, widthPx: 3);
      core.setHighlighterStyle(color: 0xFFF5C518, widthPx: 20);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false,
      settings: DeviceSettings(penPopupShown: true, eraserMode: EraserMode.part, highlighterOverlap: HighlighterOverlap.darken))));
    await tester.pump();
    final origin = tester.getTopLeft(find.byWidgetPredicate((widget) =>
      widget is CustomPaint && widget.painter is CanvasPainter));

    Future<void> path(List<Offset> points) async {
      final gesture = await tester.startGesture(origin + points.first, kind: PointerDeviceKind.mouse);
      for (var i = 1; i < points.length; i++) {
        for (var step = 1; step <= 10; step++) {
          await gesture.moveTo(origin + Offset.lerp(points[i - 1], points[i], step / 10)!);
          await tester.pump();
        }
      }
      await gesture.up();
      await tester.pump();
      await tester.pump();
    }

    Future<int Function(double, double)> screen() async {
      await tester.pump();
      final layer = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
      final image = await layer.toImage(Offset.zero & tester.view.physicalSize);
      final data = (await image.toByteData())!;
      final width = image.width;
      image.dispose();
      return (x, y) {
        final i = (((origin.dy + y).round()) * width + (origin.dx + x).round()) * 4;
        return data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
      };
    }

    bool dark(int rgb) => [rgb >> 16, rgb >> 8 & 0xff, rgb & 0xff].every((c) => c <= 0x30);
    final tint = highlighterInk(0xFFF5C518).toARGB32() & 0xffffff;

    core.setSmoothing(strength: 0);
    core.setPenStyle(color: 0xFF202020, widthPx: 8);
    await path([const Offset(250, 450), const Offset(550, 450)]);
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    await path(const [Offset(300, 300), Offset(500, 500), Offset(500, 300), Offset(300, 500)]);

    var pixel = await screen();
    expect(pixel(400, 400), tint, reason: 'where the stroke crosses itself');
    expect(pixel(340, 340), tint, reason: 'a single pass of the same stroke');
    expect(pixel(360, 360), tint);
    expect(dark(pixel(330, 450)), isTrue, reason: 'pen ink under the highlight: ${pixel(330, 450).toRadixString(16)}');
    expect(pixel(200, 200), 0xFFFFFF);

    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(pixel(460, 460), tint);
    await path([const Offset(440, 480), const Offset(480, 440)]);
    pixel = await screen();
    expect(pixel(460, 460), 0xFFFFFF, reason: 'erased part of the highlight');
    expect(pixel(430, 430), tint, reason: 'beyond the eraser');
    expect(pixel(400, 400), tint, reason: 'the rest keeps its style');
    await tester.tap(find.byTooltip('Undo'));
    pixel = await screen();
    expect(pixel(460, 460), tint, reason: 'undo restores the highlight');
    await tester.tap(find.byTooltip('Redo'));
    pixel = await screen();
    expect(pixel(460, 460), 0xFFFFFF);

    core.zoomAt(x: 400, y: 400, factor: 4000);
    coreChanged(tester);
    pixel = await screen();
    for (final point in const [Offset(400, 400), Offset(100, 100), Offset(700, 650)]) {
      expect(pixel(point.dx, point.dy), tint, reason: 'deep zoom inside the crossing at $point');
    }

    core.home();
    final bytes = await core.saveDocument(canvasId: List.filled(16, 5));
    core.loadScene(seed: BigInt.zero, strokes: 0);
    coreChanged(tester);
    pixel = await screen();
    expect(pixel(400, 400), 0xFFFFFF);
    await core.openDocument(bytes: bytes);
    coreChanged(tester);
    pixel = await screen();
    expect(pixel(400, 400), tint, reason: 'reopened highlight');
    expect(pixel(460, 460), 0xFFFFFF, reason: 'reopened erase');
    expect(dark(pixel(330, 450)), isTrue, reason: 'reopened pen ink under the highlight');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final size in [const Size(375, 812), const Size(1024, 768), const Size(1440, 900)]) {
    testWidgets('toolbar fits at ${size.width.toInt()} px wide', (tester) async {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      addTearDown(tester.view.resetPhysicalSize);
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false)));
      await tester.pump();
      final canvas = tester.getRect(find.byType(CanvasScreen));
      final palette = find.byKey(const ValueKey('floating-palette'));
      final grip = find.byKey(const ValueKey('floating-palette-grip'));
      final initial = tester.getRect(palette);
      final navigation = core.navigationRevision();
      await tester.drag(grip, const Offset(0, -100), kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 800));
      final moved = tester.getRect(palette);
      expect(moved.top, lessThan(initial.top));
      expect(canvas.contains(moved.center), isTrue);
      expect(core.canUndo(), isFalse);
      expect(core.navigationRevision(), navigation);
      await tapDockTool(tester, 'Hand');
      await tester.pump();
      expect(palette, findsNothing);
      await tapDockTool(tester, 'Pen');
      await tester.pump();
      expect(palette, findsOneWidget);
      await stroke(tester, canvas.center - const Offset(80, -60), canvas.center + const Offset(80, 100));
      await tester.pump();
      final toolbar = tester.getRect(find.byType(CanvasDock));
      expect(toolbar.left, greaterThanOrEqualTo(0));
      expect(toolbar.right, lessThanOrEqualTo(size.width));
      for (final tip in ['Pen', 'Laser', 'Eraser', 'Hand', 'Undo', 'Redo']) {
        await tester.ensureVisible(find.byTooltip(tip));
        await tester.pump();
        final rect = tester.getRect(find.byTooltip(tip));
        expect(rect.width, greaterThanOrEqualTo(40), reason: '$tip tap target');
        expect(toolbar.contains(rect.center), isTrue, reason: '$tip inside the toolbar');
      }
      expect(tester.takeException(), isNull);
      final undo = find.widgetWithIcon(IconButton, Icons.undo);
      expect(tester.widget<IconButton>(undo).onPressed, isNotNull);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.pump(const Duration(milliseconds: 50));
      await capture(tester, 'toolbar-${size.width.toInt()}');
      await tapDockTool(tester, 'Laser');
      await tester.pumpAndSettle();
      final id = List.filled(16, 5);
      final saved = await core.saveDocument(canvasId: id);
      final pointer = await tester.startGesture(canvas.center - const Offset(80, 0), kind: PointerDeviceKind.stylus);
      for (var i = 1; i <= 12; i++) {
        await pointer.moveTo(canvas.center + Offset(14.0 * i - 80, (i - 6) * (i - 6) - 20.0));
        await tester.pump();
      }
      await capture(tester, 'laser-${size.width.toInt()}');
      final pointing = await core.saveDocument(canvasId: id);
      expect(pointing, saved);
      await pointer.up();
      await tester.pumpAndSettle();
      await core.openDocument(bytes: pointing);
      expect(await core.saveDocument(canvasId: id), saved);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
