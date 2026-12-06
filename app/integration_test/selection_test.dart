import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const screenshots = String.fromEnvironment('SCREENSHOTS');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  Future<void> path(WidgetTester tester, List<Offset> points) async {
    final gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (var i = 1; i < points.length; i++) {
      for (var step = 1; step <= 4; step++) {
        await gesture.moveTo(Offset.lerp(points[i - 1], points[i], step / 4)!);
        await tester.pump();
      }
    }
    await gesture.up();
    await tester.pump();
    await tester.pump();
  }

  Future<void> lasso(WidgetTester tester, Rect r) =>
    path(tester, [r.topLeft, r.topRight, r.bottomRight, r.bottomLeft, r.topLeft.translate(0, 1)]);

  Future<void> capture(WidgetTester tester, String name) async {
    if (screenshots.isEmpty) return;
    await tester.pump();
    final layer = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
    final image = await layer.toImage(Offset.zero & tester.view.physicalSize);
    final png = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    await File('$screenshots/$name.png').writeAsBytes(png!.buffer.asUint8List());
  }

  Future<Uint8List> save() => core.saveDocument(canvasId: Uint8List(16));

  /// Saved strokes and their point count, from the same bytes the Canvases thumbnail reads.
  Future<List<int>> thumbnail(Uint8List bytes) async =>
    [for (final stroke in (await core.previewStrokes(bytes: bytes, maxPoints: 100000)).strokes) stroke.points.length];

  testWidgets('select, move, resize, rotate, clone, cut, paste and recolor in the real app', (tester) async {
    final semantics = tester.ensureSemantics();
    tester.view.physicalSize = const Size(1440, 900) * tester.view.devicePixelRatio;
    addTearDown(tester.view.resetPhysicalSize);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    var settings = const DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false, settings: settings,
      onUpdateSettings: (next) async => settings = next)));
    await tester.pump();

    for (final y in [300.0, 450.0, 600.0]) {
      await path(tester, [Offset(600, y), Offset(700, y - 30), Offset(800, y)]);
    }
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    await path(tester, const [Offset(600, 470), Offset(800, 470)]);
    final drawn = await save();
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();

    // US1: lasso the middle word and its highlight, move it, undo, redo.
    await lasso(tester, const Rect.fromLTRB(580, 400, 820, 500));
    expect(core.selectionCount(), 2);
    expect(find.byType(SelectionActionBar), findsOneWidget);
    await capture(tester, 'selection-desktop');
    await path(tester, const [Offset(700, 450), Offset(700, 650)]);
    expect(core.selectionCount(), 2, reason: 'the selection stays after a move');
    final moved = await save();
    expect(moved, isNot(drawn));
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(await save(), drawn);
    await tester.tap(find.byTooltip('Redo'));
    await tester.pump();
    expect(await save(), moved);

    // US1: rectangle mode, delete, undo.
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    await tester.tap(find.text('Rectangle'));
    await tester.pump();
    expect(settings.selectMode, core.SelectMode.rectangle);
    await path(tester, const [Offset(580, 250), Offset(820, 320)]);
    expect(core.selectionCount(), 1);
    await tester.tap(find.byTooltip('Delete (Del)'));
    await tester.pump();
    expect(await thumbnail(await save()), hasLength(3));
    await tester.tap(find.byTooltip('Undo'));
    await tester.pump();
    expect(await save(), moved);

    // US2: resize from a corner, rotate, clone.
    await path(tester, const [Offset(580, 250), Offset(820, 320)]);
    final box = tester.getRect(find.bySemanticsLabel('Move selection, 1 stroke selected'));
    final corner = tester.getCenter(find.bySemanticsLabel('Resize from bottom right corner'));
    await path(tester, [corner, corner + const Offset(60, 30)]);
    expect(await save(), isNot(moved));
    await capture(tester, 'resized');
    final rotate = tester.getCenter(find.bySemanticsLabel('Rotate selection'));
    await path(tester, [rotate, rotate + const Offset(80, 60)]);
    await capture(tester, 'rotated');
    await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
    await tester.pump();
    expect(await thumbnail(await save()), hasLength(5));
    expect(box.width, greaterThan(0));

    // US2: cut, long press, paste.
    await tester.tap(find.byTooltip('Cut (Ctrl+X)'));
    await tester.pump();
    expect(await thumbnail(await save()), hasLength(4));
    final press = await tester.startGesture(const Offset(1100, 200), kind: PointerDeviceKind.mouse);
    await tester.pump(const Duration(milliseconds: 600));
    await tester.pump(const Duration(milliseconds: 300));
    await press.up();
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.text('Paste'));
    await tester.pump(const Duration(milliseconds: 300));
    expect(await thumbnail(await save()), hasLength(5));
    expect(core.selectionCount(), 1);

    // US3: recolor the selected pen stroke from the dock; the pen keeps its color.
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.text('Selected pen strokes'), findsOneWidget);
    await capture(tester, 'recolor');
    await tester.tap(find.byTooltip('Red'));
    await tester.pump();
    final bytes = await save();
    expect((await core.previewStrokes(bytes: bytes, maxPoints: 100000)).strokes.where((s) => s.color == 0xFFD93025),
      hasLength(1));
    await tester.pump(const Duration(milliseconds: 500));
    expect(settings.penColor, 0xFF202020);

    // Reopen: every edit is still there.
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await core.openDocument(bytes: bytes);
    expect(await save(), bytes);
    expect(tester.takeException(), isNull);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  for (final size in const [Size(375, 740), Size(820, 1180), Size(1180, 820), Size(1440, 900)]) {
    for (final position in ToolPosition.values) {
      testWidgets('selection controls fit at $size with the dock ${position.name}', (tester) async {
        final semantics = tester.ensureSemantics();
            tester.view.physicalSize = size * tester.view.devicePixelRatio;
        addTearDown(tester.view.resetPhysicalSize);
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false,
          settings: DeviceSettings(penPopupShown: true, defaultToolPosition: position))));
        await tester.pump();
        final c = size.center(Offset.zero);
        // A dot: the smallest selection, so the handles are padded out (FR-017).
        await path(tester, [c, c + const Offset(1, 0)]);
        await tester.tap(find.byTooltip('Select'));
        await tester.pump();
        await lasso(tester, Rect.fromCenter(center: c, width: 40, height: 40));
        expect(core.selectionCount(), 1);
        final handles = [
          for (final label in ['Resize from top left corner', 'Resize from top right corner',
            'Resize from bottom right corner', 'Resize from bottom left corner', 'Move selection, 1 stroke selected',
            'Rotate selection'])
            tester.getRect(find.bySemanticsLabel(label)),
        ];
        for (var i = 0; i < handles.length; i++) {
          for (var j = i + 1; j < handles.length; j++) {
            expect(handles[i].deflate(0.5).overlaps(handles[j].deflate(0.5)), isFalse,
              reason: 'handles $i and $j overlap');
          }
        }
        final bar = tester.getRect(find.byType(SelectionActionBar));
        expect((Offset.zero & size).contains(bar.topLeft) && (Offset.zero & size).contains(bar.bottomRight - const Offset(1, 1)),
          isTrue);
        expect(bar.overlaps(tester.getRect(find.byType(CanvasTopBar))), isFalse);
        expect(bar.overlaps(tester.getRect(find.byType(CanvasToolDock))), isFalse);
        expect(tester.takeException(), isNull);
        await capture(tester, 'fit-${size.width.toInt()}x${size.height.toInt()}-${position.name}');
        semantics.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
