import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:integration_test/integration_test.dart';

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
    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false)));
    await tester.pump();
    final canvas = tester.getRect(find.byWidgetPredicate((widget) =>
      widget is CustomPaint && widget.painter is CanvasPainter));
    final y = canvas.center.dy;
    IconButton button(String tooltip) => tester.widget<IconButton>(
      find.widgetWithIcon(IconButton, switch (tooltip) {
        'Pen' => Icons.edit, 'Erase part' => Icons.auto_fix_normal,
        'Erase stroke' => Icons.delete_sweep, 'Undo' => Icons.undo, _ => Icons.redo,
      }));

    expect(button('Pen').isSelected, isTrue);
    expect(button('Undo').onPressed, isNull);
    await tester.tap(find.byTooltip('More'));
    await tester.pump(const Duration(milliseconds: 200));
    expect(tester.widget<Slider>(find.byType(Slider)).value, 0.5);
    await tester.tap(find.byTooltip('Close'));
    await tester.pump(const Duration(milliseconds: 250));

    await stroke(tester, Offset(canvas.center.dx - 100, y), Offset(canvas.center.dx + 100, y));
    expect(strokes(), 1);
    expect(button('Undo').onPressed, isNotNull);
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(strokes(), 0);
    await tester.tap(find.byTooltip('Redo'));
    await tester.pump();
    expect(strokes(), 1);

    await tester.tap(find.byTooltip('Erase stroke'));
    await tester.pump();
    expect(button('Erase stroke').isSelected, isTrue);
    expect(button('Pen').isSelected, isFalse);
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

  for (final size in [const Size(375, 812), const Size(1024, 768), const Size(1440, 900)]) {
    testWidgets('toolbar fits at ${size.width.toInt()} px wide', (tester) async {
      tester.view.physicalSize = size * tester.view.devicePixelRatio;
      addTearDown(tester.view.resetPhysicalSize);
      core.loadScene(seed: BigInt.zero, strokes: 0);
      await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false)));
      await tester.pump();
      final canvas = tester.getRect(find.byType(CanvasScreen));
      await stroke(tester, canvas.center - const Offset(80, -60), canvas.center + const Offset(80, 100));
      await tester.pump();
      final toolbar = tester.getRect(find.byType(CanvasToolDock));
      expect(toolbar.left, greaterThanOrEqualTo(0));
      expect(toolbar.right, lessThanOrEqualTo(size.width));
      for (final tip in ['Pen', 'Erase part', 'Erase stroke', 'Undo', 'Redo']) {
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
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }
}
