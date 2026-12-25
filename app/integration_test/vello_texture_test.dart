import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

final _boundary = GlobalKey();

const _clear = Rect.fromLTRB(20, 345, 210, 500);

Future<ByteData> _screen(WidgetTester tester, Size size) async {
  final boundary = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
  final bytes = (await image.toByteData())!;
  image.dispose();
  return bytes;
}

int _gap(int a, int b) {
  var most = 0;
  for (var shift = 8; shift < 32; shift += 8) {
    most = math.max(most, (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs());
  }
  return most;
}

Future<void> _matchesVectors(
    WidgetTester tester, TilePictures pictures, core.FrameOut frame, Size size, String step) async {
  final ratio = tester.view.devicePixelRatio;
  final shownSize = _boundary.currentContext!.size!;
  final width = (shownSize.width * ratio).round();
  final shown = await _screen(tester, size);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..scale(ratio);
  pictures.paint(canvas, frame);
  paintShownSelection(pictures, canvas, frame);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, (shownSize.height * ratio).round());
  final vector = (await image.toByteData())!;
  image.dispose();
  picture.dispose();
  final paper = vector.getUint32(0);
  final marks = cornerMarks(tester);
  var ink = 0, far = 0, stray = 0;
  for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
    for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
      if (marks.any((mark) => mark.contains(Offset(x / ratio, y / ratio)))) continue;
      final i = (y * width + x) * 4;
      final g = _gap(shown.getUint32(i), vector.getUint32(i));
      if (_gap(vector.getUint32(i), paper) > 64) {
        ink++;
        if (g > 64) far++;
      } else if (g > 64) {
        stray++;
      }
    }
  }
  expect(ink, greaterThan(1000), reason: '$step at $size');
  expect(far / ink, lessThan(0.02), reason: '$step at $size: $far of $ink ink pixels differ from vectors');
  expect(stray, lessThan(ink ~/ 50), reason: '$step at $size: $stray stray pixels');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  testWidgets(
    'Vello ink reaches the screen through a shared GPU texture',
    (tester) async {
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        for (var n = 0; n < 128; n++) {
          final id = BigInt.from(n + 1);
          core.pointerDown(id: id, x: 125, y: 300 + n * 0.5, tUs: BigInt.from(n * 10000));
          core.pointerMove(id: id, x: 225, y: 300 + n * 0.5, tUs: BigInt.from(n * 10000 + 4000));
          core.pointerUp(id: id, tUs: BigInt.from(n * 10000 + 8000));
        }
        Widget app(Size size) => Align(
              alignment: Alignment.topLeft,
              child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
            );
        await tester.pumpWidget(app(size));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        final painter = tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final direct = (painter.presenter as TilePictures).vello! as DirectVelloTiles;
        for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final texture = direct.texture;
        expect(texture, isNotNull, reason: 'the direct target opened');
        expect(texture!.failure, isNull);
        expect(direct.usedInLastPaint, isTrue, reason: 'the texture covered the ink');
        expect(find.byType(Texture), findsOneWidget);
        Future<void> covers(String why) async {
          final start = texture.rendered;
          for (var i = 0; i < 100 && !(direct.usedInLastPaint && texture.rendered > start); i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(direct.usedInLastPaint && texture.rendered > start, isTrue, reason: '$why at $size');
        }
        for (var step = 0; step < 6; step++) {
          core.pan(dx: 7, dy: -3);
          coreChanged(tester);
          await covers('the texture follows a pan');
        }
        final imported = (await texture.platformStats())['imported']! as int;
        await tester.pumpWidget(app(Size(size.width - 50, size.height - 30)));
        await covers('the texture follows a resize');
        var importedNow = imported;
        for (var i = 0; i < 100 && importedNow == imported; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          importedNow = (await texture.platformStats())['imported']! as int;
        }
        expect(importedNow, greaterThan(imported), reason: 'resized frames use new images');
        await tester.pumpWidget(app(size));
        await covers('the texture follows the size back');
        core.pan(dx: -42, dy: 18);
        coreChanged(tester);
        await covers('the texture covers the captured frame');
        final shown = await _screen(tester, size);
        final stats = await texture.platformStats();
        expect(stats['failure'], '');
        expect(stats['released'], greaterThan(0), reason: 'replaced images went back to Vulkan');
        expect(stats['acquired'], greaterThan(0), reason: 'OpenGL waited on a Vulkan frame');
        expect(stats['imported'], greaterThan(0), reason: 'OpenGL imported Vulkan memory');
        expect(direct.skippedTiles, greaterThan(0), reason: 'the painter left the ink out');

        direct.texture = null;
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        expect(find.byType(Texture), findsNothing);
        final drawn = await _screen(tester, size);
        core.loadScene(seed: BigInt.zero, strokes: 0);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        final empty = await _screen(tester, size);
        int gap(int a, int b) {
          var most = 0;
          for (var shift = 8; shift < 32; shift += 8) {
            final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
            if (d > most) most = d;
          }
          return most;
        }
        var ink = 0, far = 0, stray = 0, worst = 0;
        for (var i = 0; i < drawn.lengthInBytes; i += 4) {
          final a = shown.getUint32(i), b = drawn.getUint32(i);
          final g = gap(a, b);
          if (gap(b, empty.getUint32(i)) > 64) {
            ink++;
            if (g > 64) far++;
            if (g > worst) worst = g;
          } else if (g > 64) {
            stray++;
          }
        }
        expect(ink, greaterThan(1000), reason: 'ink is visible at $size');
        expect(far / ink, lessThan(0.01), reason: 'the texture matches the vector ink: $far of $ink differ');
        expect(stray, lessThan(ink ~/ 100), reason: 'the texture adds nothing beside the ink: $stray pixels');
        debugPrint('vello texture ${size.width.toInt()}x${size.height.toInt()} at ${tester.view.devicePixelRatio}x: '
            'platform $stats, rendered ${texture.rendered}, late ${texture.lateFrames}, '
            'skipped tiles ${direct.skippedTiles}, ink pixels $ink, differing $far, stray $stray, '
            'largest channel gap $worst');
        await texture.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );

  testWidgets(
    'committed ink stays on the texture under a moving, predicted live stroke and through release',
    (tester) async {
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        for (var n = 0; n < 128; n++) {
          final id = BigInt.from(n + 1);
          core.pointerDown(id: id, x: 40, y: 380 + n * 0.5, tUs: BigInt.from(n * 10000));
          core.pointerMove(id: id, x: 200, y: 380 + n * 0.5, tUs: BigInt.from(n * 10000 + 4000));
          core.pointerUp(id: id, tUs: BigInt.from(n * 10000 + 8000));
        }
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
        ));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as TilePictures;
        final direct = pictures.vello! as DirectVelloTiles;
        for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final texture = direct.texture!;
        expect(direct.usedInLastPaint, isTrue, reason: 'committed ink is on the texture at $size');
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        int at(ByteData image, double x, double y) => image.getUint32((((y * ratio).round()) * width + (x * ratio).round()) * 4);
        int gap(int a, int b) {
          var most = 0;
          for (var shift = 8; shift < 32; shift += 8) {
            final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
            if (d > most) most = d;
          }
          return most;
        }

        Future<ByteData> matchesVectors(String step) async {
          final shown = await _screen(tester, size);
          final recorder = ui.PictureRecorder();
          pictures.paint(ui.Canvas(recorder)..scale(ratio), painter().frame, selectionChrome: false);
          final picture = recorder.endRecording();
          final image = await picture.toImage(width, (size.height * ratio).round());
          final vector = (await image.toByteData())!;
          image.dispose();
          picture.dispose();
          final paper = vector.getUint32(0);
          var ink = 0, far = 0, stray = 0;
          for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
            for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
              final i = (y * width + x) * 4;
              final g = gap(shown.getUint32(i), vector.getUint32(i));
              if (gap(vector.getUint32(i), paper) > 64) {
                ink++;
                if (g > 64) far++;
              } else if (g > 64) {
                stray++;
              }
            }
          }
          expect(ink, greaterThan(1000), reason: '$step at $size');
          expect(far / ink, lessThan(0.01), reason: '$step at $size: $far of $ink ink pixels differ from vectors');
          expect(stray, lessThan(ink ~/ 100), reason: '$step at $size: $stray stray pixels');
          return shown;
        }

        const live = 0xff2e7d32;
        const liveRgba = live << 8 & 0xffffff00 | 0xff;
        core.setPrediction(on_: true);
        core.setTool(tool: core.Tool.draw);
        core.setPenStyle(color: live, widthPx: 6);
        final pen = BigInt.from(1000);
        var t = 2000000;
        core.pointerDown(id: pen, x: 120, y: 360, tUs: BigInt.from(t));
        final shownBefore = texture.shownFrames;
        for (var step = 1; step <= 12; step++) {
          t += 8333;
          core.pointerMove(id: pen, x: 120 + step * 2, y: 360 + step * 9, tUs: BigInt.from(t));
          coreChanged(tester);
          await tester.pump(const Duration(milliseconds: 8));
          expect(painter().frame.activeTransform, isNotNull, reason: 'the pen is down at $size');
          expect(direct.usedInLastPaint, isTrue, reason: 'committed ink stays on the texture under live ink at $size');
          expect(find.byType(Texture), findsOneWidget);
          expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RecordingPainter), findsOneWidget,
              reason: 'live ink is in the layer above the texture at $size');
          if (step % 4 == 0) {
            final shown = await matchesVectors('moving pen, step $step');
            expect(gap(at(shown, 127, 390), liveRgba), lessThan(64),
                reason: 'live ink is visible over committed ink at $size');
            final scaled = ui.PictureRecorder();
            ui.Canvas(scaled)
              ..scale(ratio)
              ..drawPicture(painter().recording!);
            final picture = scaled.endRecording();
            final image = await picture.toImage(width, (size.height * ratio).round());
            picture.dispose();
            final painted = (await image.toByteData())!;
            image.dispose();
            expect(gap(at(shown, 60, 400), at(painted, 60, 400)), greaterThan(64),
                reason: 'committed ink on screen at $size comes from the sampled texture, not the painter');
          }
        }
        expect(texture.shownFrames, greaterThan(shownBefore), reason: 'texture frames were shown while drawing');
        final fallback = direct.fallback;
        final heldDraws = fallback?.debugDraws ?? 0;
        for (var i = 0; i < 100 && fallback != null && fallback.debugDraws == heldDraws; i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        if (fallback != null) {
          expect(fallback.debugDraws, greaterThan(heldDraws), reason: 'the held stroke is a Vello raster at $size');
        }
        expect(direct.usedInLastPaint, isTrue, reason: 'and committed ink stays on the texture under it');
        await matchesVectors('held pen');
        final rendered = texture.rendered;
        core.pointerUp(id: pen, tUs: BigInt.from(t + 4000));
        coreChanged(tester);
        var settledAfter = -1;
        for (var frame = 0; frame < 30; frame++) {
          await tester.pump(const Duration(milliseconds: 8));
          expect(painter().frame.activeTransform, isNull);
          final shown = await _screen(tester, size);
          expect(gap(at(shown, 127, 390), liveRgba), lessThan(64),
              reason: 'the released stroke shows on frame $frame at $size');
          if (direct.usedInLastPaint && texture.rendered > rendered) {
            settledAfter = frame;
            break;
          }
        }
        expect(direct.usedInLastPaint && texture.rendered > rendered, isTrue,
            reason: 'the committed stroke reaches the texture at $size');
        expect(find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RecordingPainter), findsNothing);
        await matchesVectors('after release');
        debugPrint('vello live ${size.width.toInt()}x${size.height.toInt()}: texture frames shown while drawing '
            '${texture.shownFrames - shownBefore}, held raster draws ${fallback == null ? 'none, no readback' : fallback.debugDraws - heldDraws}, '
            'released stroke on the texture after ${settledAfter + 1} frames');
        core.setPrediction(on_: false);
        await texture.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );

  testWidgets(
    'a cloned selection moves, turns, resizes and drops on the texture without a stale or doubled frame',
    (tester) async {
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        core.setTool(tool: core.Tool.draw);
        for (var n = 0; n < 96; n++) {
          final id = BigInt.from(n + 1);
          core.pointerDown(id: id, x: 40, y: 360 + n * 0.5, tUs: BigInt.from(n * 10000));
          core.pointerMove(id: id, x: 120, y: 360 + n * 0.5, tUs: BigInt.from(n * 10000 + 4000));
          core.pointerUp(id: id, tUs: BigInt.from(n * 10000 + 8000));
        }
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
        ));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as TilePictures;
        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;
        Future<void> covered(String why, {bool floating = false, bool fresh = true}) async {
          final start = texture.rendered;
          bool done() => direct.usedInLastPaint && texture.coversFloating == floating && (!fresh || texture.rendered > start);
          await tester.pump(const Duration(milliseconds: 10));
          for (var i = 0; i < 200 && !done(); i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(done(), isTrue, reason: '$why at $size');
        }

        await covered('committed ink is on the texture', fresh: false);
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        Future<void> matchesVectors(String step) =>
            _matchesVectors(tester, pictures, painter().frame, size, step);

        core.setTool(tool: core.Tool.select);
        final lasso = [(30.0, 350.0), (140.0, 350.0), (140.0, 415.0), (30.0, 415.0), (30.0, 351.0)];
        var t = 3000000;
        core.pointerDown(id: BigInt.from(2000), x: lasso[0].$1, y: lasso[0].$2, tUs: BigInt.from(t));
        for (final (x, y) in lasso.skip(1)) {
          t += 8333;
          core.pointerMove(id: BigInt.from(2000), x: x, y: y, tUs: BigInt.from(t));
        }
        core.pointerUp(id: BigInt.from(2000), tUs: BigInt.from(t += 8333));
        expect(core.selectionCount(), 96);
        core.cloneSelection();
        coreChanged(tester);
        await covered('the clone and its box are on the texture and above it');
        await matchesVectors('cloned');

        var committed = 0, held = 0, frames = 0;
        final counts = <String>[];

        Future<ByteData> painted() async {
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder)..scale(ratio);
          canvas.drawPicture(painter().recording!);
          for (final above in tester.widgetList<CustomPaint>(
              find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RecordingPainter))) {
            canvas.drawPicture((above.painter! as RecordingPainter).picture);
          }
          final picture = recorder.endRecording();
          final image = await picture.toImage(width, (size.height * ratio).round());
          picture.dispose();
          final bytes = (await image.toByteData())!;
          image.dispose();
          return bytes;
        }

        int at(ByteData image, Offset p) =>
            image.getUint32((((p.dy * ratio).round()) * width + (p.dx * ratio).round()) * 4);

        Offset posed(Offset p) {
          final s = painter().frame.selection!;
          final (x, y) = ((p.dx - s.pivot[0]) * s.scale, (p.dy - s.pivot[1]) * s.scale);
          return Offset(s.pivot[0] + s.moved[0] + math.cos(s.angle) * x - math.sin(s.angle) * y,
              s.pivot[1] + s.moved[1] + math.sin(s.angle) * x + math.cos(s.angle) * y);
        }

        Future<void> drag(String what, (double, double) from, (double, double) Function(int) to, {bool pull = false}) async {
          final pointer = BigInt.from(3000 + frames);
          final b = painter().frame.selection!.bounds;
          final inkPoint = Offset(b[0] + (b[2] - b[0]) * 0.15, b[1] + (b[3] - b[1]) * 0.5);
          final paper = at(await painted(), Offset.zero);
          var floating = 0, gpuFloating = 0, still = 0;
          (double, double, double, double)? lastPose;
          pull
              ? core.startPull(id: pointer, x: from.$1, y: from.$2, corner: core.Corner.size)
              : core.pointerDown(id: pointer, x: from.$1, y: from.$2, tUs: BigInt.from(t += 8333));
          coreChanged(tester);
          for (var i = 0; i < 200 && texture.floatingLayer == null; i++) {
            await tester.pump(const Duration(milliseconds: 8));
            expect(direct.usedInLastPaint, isTrue, reason: '$what is grabbed on the texture at $size');
            await matchesVectors('$what grabbed, frame $i');
          }
          for (var step = 1; step <= 8; step++) {
            final (x, y) = to(step);
            core.pointerMove(id: pointer, x: x, y: y, tUs: BigInt.from(t += 8333));
            coreChanged(tester);
            await tester.pump(const Duration(milliseconds: 8));
            frames++;
            final selection = painter().frame.selection;
            expect(selection?.pivot, hasLength(2), reason: '$what is a drag at $size');
            final pose = (selection!.moved[0], selection.moved[1], selection.angle, selection.scale);
            expect(pose, isNot(lastPose), reason: '$what step $step is a new pose at $size');
            lastPose = pose;
            if (direct.usedInLastPaint) committed++;
            if (direct.usedInLastPaint) still++;
            await matchesVectors('$what, step $step');
            if (texture.coversFloating) {
              floating++;
              expect(find.byType(Texture), findsNWidgets(2), reason: '$what step $step shows the floating texture');
              final p = posed(inkPoint);
              final screen = await _screen(tester, size);
              final own = await painted();
              expect(_gap(at(screen, p), paper), greaterThan(64), reason: '$what step $step shows floating ink at $p');
              expect(_gap(at(own, p), paper), lessThan(64),
                  reason: '$what step $step: the painter left the moving selection to Vello at $size');
              gpuFloating++;
            }
            if (step % 4 == 0) {
              for (var i = 0; i < 200 && !texture.floatingExact; i++) {
                await tester.pump(const Duration(milliseconds: 10));
              }
              expect(texture.floatingExact, isTrue, reason: '$what held still shows an image of that pose at $size');
              held++;
              await matchesVectors('$what held, step $step');
            }
          }
          expect(gpuFloating, greaterThanOrEqualTo(6),
              reason: 'Vello drew the moving selection on most of the 8 poses of $what at $size');
          counts.add('$what: moving selection on Vello in $gpuFloating of 8 poses, committed ink in $still');
          final rendered = texture.rendered;
          core.pointerUp(id: pointer, tUs: BigInt.from(t += 8333));
          coreChanged(tester);
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 8));
            expect(painter().frame.selection?.pivot ?? const [], isEmpty);
            expect(direct.usedInLastPaint, isTrue, reason: '$what drops on the texture at $size');
            await matchesVectors('$what dropped, frame $frame');
            if (texture.exactCovering && texture.rendered > rendered) break;
          }
          expect(texture.exactCovering && texture.rendered > rendered, isTrue,
              reason: 'the dropped ink reaches the texture after $what at $size');
          expect(floating, gpuFloating);
        }

        List<double> box() => painter().frame.selection!.bounds.toList();
        var b = box();
        await drag('a move', ((b[0] + b[2]) / 2, (b[1] + b[3]) / 2),
            (step) => ((b[0] + b[2]) / 2 + step, (b[1] + b[3]) / 2 + step * 1.5));
        b = box();
        await drag('a turn', ((b[0] + b[2]) / 2, b[1] - selectionRotateHandle),
            (step) => ((b[0] + b[2]) / 2 + step * 3, b[1] - selectionRotateHandle + step * 0.5));
        b = box();
        await drag('a resize', (b[0], b[3]), (step) => (b[0] + 3 + step, b[3] - step * 0.5), pull: true);
        expect(committed, greaterThan(frames ~/ 2), reason: 'most moving drag frames keep committed ink on the texture at $size');

        core.undo();
        coreChanged(tester);
        await covered('undo puts the moved clone back on the texture');
        await matchesVectors('undone');
        debugPrint('vello selection ${size.width.toInt()}x${size.height.toInt()} at ${ratio}x: '
            'committed ink on the texture in $committed of $frames moving drag frames, ${counts.join('; ')}, '
            'exact floating images in $held holds, floating images rendered ${texture.floatingRendered}, '
            'floating frames ${texture.floatingFrames} at ${texture.floatingPoses} poses, '
            'committed rendered ${texture.rendered}, late ${texture.lateFrames}, '
            'floating platform ${await texture.floatingStats()}');
        expect(texture.floatingFailure, isNull);
        await texture.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );

  testWidgets(
    'a lost GPU target is replaced and shows the ink drawn while it was gone',
    (tester) async {
      final reported = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = (details) =>
          details.exception is DirectUnavailable ? reported.add(details) : previous?.call(details);
      try {
        for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
          void strokes(double y, int first) {
            for (var n = 0; n < 48; n++) {
              final id = BigInt.from(first + n);
              final t = (first + n) * 10000;
              core.pointerDown(id: id, x: 40, y: y + n * 0.5, tUs: BigInt.from(t));
              core.pointerMove(id: id, x: 190, y: y + n * 0.5, tUs: BigInt.from(t + 4000));
              core.pointerUp(id: id, tUs: BigInt.from(t + 8000));
            }
          }

          core.loadScene(seed: BigInt.zero, strokes: 0);
          core.setTool(tool: core.Tool.draw);
          core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
          strokes(360, 1);
          await tester.pumpWidget(Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
          ));
          final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
          await tester.pump();
          CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
          final pictures = painter().presenter as TilePictures;
          final direct = pictures.vello! as DirectVelloTiles;
          for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          final texture = direct.texture!;
          expect(direct.usedInLastPaint, isTrue, reason: 'committed ink is on the texture at $size');
          final lost = texture.targetId!;
          final failures = reported.length;

          await core.velloDirectClose(target: lost);
          strokes(440, 100);
          coreChanged(tester);
          for (var i = 0; i < 300 && !(texture.targetId != null && texture.targetId != lost && texture.opened &&
              direct.usedInLastPaint); i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(reported.length, greaterThan(failures), reason: 'force reports the loss at $size');
          expect((texture.recoveries, texture.failure, texture.opened), (1, null, true), reason: 'recovered at $size');
          expect(texture.targetId, isNot(lost));
          expect(direct.usedInLastPaint, isTrue, reason: 'the new target covers the ink at $size');

          final ratio = tester.view.devicePixelRatio;
          final width = (size.width * ratio).round();
          final shown = await _screen(tester, size);
          final recorder = ui.PictureRecorder();
          pictures.paint(ui.Canvas(recorder)..scale(ratio), painter().frame, selectionChrome: false);
          final picture = recorder.endRecording();
          final image = await picture.toImage(width, (size.height * ratio).round());
          final vector = (await image.toByteData())!;
          image.dispose();
          picture.dispose();
          int gap(int a, int b) {
            var most = 0;
            for (var shift = 8; shift < 32; shift += 8) {
              final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
              if (d > most) most = d;
            }
            return most;
          }

          final paper = vector.getUint32(0);
          var ink = 0, inkAfter = 0, far = 0, stray = 0;
          for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
            for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
              final i = (y * width + x) * 4;
              final g = gap(shown.getUint32(i), vector.getUint32(i));
              if (gap(vector.getUint32(i), paper) > 64) {
                ink++;
                if (y >= 440 * ratio) inkAfter++;
                if (g > 64) far++;
              } else if (g > 64) {
                stray++;
              }
            }
          }
          expect(inkAfter, greaterThan(1000), reason: 'ink drawn while the target was gone is kept at $size');
          expect(far / ink, lessThan(0.01), reason: 'the new target matches vectors at $size: $far of $ink differ');
          expect(stray, lessThan(ink ~/ 100), reason: '$stray stray pixels at $size');
          final stats = await texture.platformStats();
          expect(stats['failure'], '');
          debugPrint('vello recovery ${size.width.toInt()}x${size.height.toInt()} at ${ratio}x: lost target $lost, '
              'new ${texture.targetId}, reports ${reported.length - failures}, platform $stats, '
              'ink $ink of which drawn while lost $inkAfter, differing $far, stray $stray');
          await texture.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
        }
      } finally {
        FlutterError.onError = previous;
      }
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );

  testWidgets(
    'memory pressure releases targets, collects GL imports without another Vello paint, keeps unsaved edits and recovers',
    (tester) async {
      const size = Size(800, 700);
      void strokes(double y, int first) {
        for (var n = 0; n < 48; n++) {
          final id = BigInt.from(first + n);
          final t = (first + n) * 10000;
          core.pointerDown(id: id, x: 40, y: y + n * 0.5, tUs: BigInt.from(t));
          core.pointerMove(id: id, x: 190, y: y + n * 0.5, tUs: BigInt.from(t + 4000));
          core.pointerUp(id: id, tUs: BigInt.from(t + 8000));
        }
      }

      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.setTool(tool: core.Tool.draw);
      core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
      strokes(360, 1);
      await tester.pumpWidget(Align(
        alignment: Alignment.topLeft,
        child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
      ));
      final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
      await tester.pump();
      CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
      final pictures = painter().presenter as TilePictures;
      final direct = pictures.vello! as DirectVelloTiles;
      for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final texture = direct.texture!;
      expect(direct.usedInLastPaint, isTrue);
      final beforeId = texture.targetId!;

      tester.binding.handleMemoryPressure();
      await tester.pump();
      Map<String, Object?> pressureStats = const {};
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        pressureStats = await texture.globalStats();
        if (pressureStats['activeTargets'] == 0 &&
            (pressureStats['retiredImports'] as int? ?? 0) > 0 &&
            pressureStats['pendingImports'] == 0) {
          break;
        }
      }
      expect(texture.opened, isFalse);
      expect(texture.failure, isNull);
      expect(pressureStats['activeTargets'], 0);
      expect(pressureStats['retiredImports'], greaterThan(0));
      expect(pressureStats['collectedImports'], pressureStats['retiredImports']);
      expect(pressureStats['pendingImports'], 0);

      strokes(440, 200);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 20));
      expect(direct.usedInLastPaint, isFalse);

      for (var i = 0; i < 320 && !(texture.opened && direct.usedInLastPaint); i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(texture.opened, isTrue);
      expect(texture.targetId, isNot(beforeId));
      expect(direct.usedInLastPaint, isTrue);

      final ratio = tester.view.devicePixelRatio;
      final width = (size.width * ratio).round();
      final shown = await _screen(tester, size);
      final recorder = ui.PictureRecorder();
      pictures.paint(ui.Canvas(recorder)..scale(ratio), painter().frame, selectionChrome: false);
      final picture = recorder.endRecording();
      final image = await picture.toImage(width, (size.height * ratio).round());
      final vector = (await image.toByteData())!;
      image.dispose();
      picture.dispose();
      int gap(int a, int b) {
        var most = 0;
        for (var shift = 8; shift < 32; shift += 8) {
          final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
          if (d > most) most = d;
        }
        return most;
      }

      final paper = vector.getUint32(0);
      var ink = 0, inkDuringPressure = 0, far = 0, stray = 0;
      for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
        for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
          final i = (y * width + x) * 4;
          final g = gap(shown.getUint32(i), vector.getUint32(i));
          if (gap(vector.getUint32(i), paper) > 64) {
            ink++;
            if (y >= 440 * ratio) inkDuringPressure++;
            if (g > 64) far++;
          } else if (g > 64) {
            stray++;
          }
        }
      }
      expect(inkDuringPressure, greaterThan(1000));
      expect(far / ink, lessThan(0.01));
      expect(stray, lessThan(ink ~/ 100));

      final retiredBeforeFinal = pressureStats['retiredImports']! as int;
      await texture.dispose();
      Map<String, Object?> finalStats = const {};
      for (var i = 0; i < 40; i++) {
        await tester.pump(const Duration(milliseconds: 20));
        finalStats = await texture.globalStats();
        if (finalStats['activeTargets'] == 0 &&
            (finalStats['retiredImports'] as int? ?? 0) > retiredBeforeFinal &&
            finalStats['pendingImports'] == 0) {
          break;
        }
      }
      expect(finalStats['activeTargets'], 0);
      expect(finalStats['retiredImports'], greaterThan(retiredBeforeFinal));
      expect(finalStats['collectedImports'], finalStats['retiredImports']);
      expect(finalStats['pendingImports'], 0);
      debugPrint('vello pressure & cleanup: after pressure $pressureStats, recovered target ${texture.targetId}, '
          'ink $ink (during pressure $inkDuringPressure, diff $far, stray $stray), after final close $finalStats');
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );

  testWidgets(
    'a large selection stays on the texture through moves, turns, resizes, drops and cancels',
    (tester) async {
      const columns = 45, rows = 30, resting = 20;
      var id = 0, t = 0;
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
        ));
        await tester.pump();
        core.setTool(tool: core.Tool.draw);
        void stroke(double x, double y) {
          final pointer = BigInt.from(++id);
          core.pointerDown(id: pointer, x: x, y: y, tUs: BigInt.from(t += 10000));
          core.pointerMove(id: pointer, x: x + 5, y: y + 3, tUs: BigInt.from(t += 4000));
          core.pointerUp(id: pointer, tUs: BigInt.from(t += 4000));
        }

        for (var n = 0; n < resting; n++) {
          stroke(40 + n * 6, 352);
        }
        const between = 200;
        for (var n = 0; n < columns * rows; n++) {
          if (n % 500 == 0) core.setPenStyle(color: [0xff1565c0, 0xffc62828, 0xff2e7d32][n ~/ 500], widthPx: 3);
          stroke(40 + n % columns * 3, 375 + n ~/ columns * 3);
        }
        core.setPenStyle(color: 0xff000000, widthPx: 3);
        for (var n = 0; n < between; n++) {
          stroke(200 + n % 20 * 3, 375 + n ~/ 20 * 6);
        }
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        coreChanged(tester);
        await tester.pump();
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as TilePictures;
        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;
        t += 1000000;
        Future<void> until(bool Function() done, String why) async {
          for (var i = 0; i < 200 && !done(); i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(done(), isTrue, reason: '$why at $size');
        }

        Future<void> matches(String step) => _matchesVectors(tester, pictures, painter().frame, size, step);

        Future<void> drag(String what, (double, double) Function(List<double>) grab, (double, double) by,
            {bool cancel = false, bool underOthers = false, bool pull = false}) async {
          final pointer = BigInt.from(++id);
          final (x, y) = grab(painter().frame.selection!.bounds);
          pull
              ? core.startPull(id: pointer, x: x, y: y, corner: core.Corner.size)
              : core.pointerDown(id: pointer, x: x, y: y, tUs: BigInt.from(t += 8333));
          coreChanged(tester);
          await tester.pump(const Duration(milliseconds: 8));
          expect(direct.usedInLastPaint, isTrue, reason: '$what is grabbed on the texture at $size');
          await matches('$what grabbed');
          await until(() => texture.floatingLayer != null, '$what has its own image');
          for (var step = 1; step <= 10; step++) {
            core.pointerMove(id: pointer, x: x + by.$1 * step, y: y + by.$2 * step, tUs: BigInt.from(t += 8333));
            coreChanged(tester);
            await tester.pump(const Duration(milliseconds: 8));
            expect(painter().frame.selection?.pivot, hasLength(2), reason: '$what is a drag at $size');
            if (step <= 2 && !underOthers) await matches('$what, step $step');
            if (step == 2) await until(() => texture.floatingExact, '$what reaches the texture');
            if (step > 2) {
              expect(texture.coversFloating && direct.usedInLastPaint, isTrue,
                  reason: '$what step $step stays on the texture at $size');
            }
          }
          await until(() => texture.floatingExact, '$what held still');
          if (!underOthers) await matches('$what held');
          if (cancel) {
            core.cancelStroke();
          } else {
            core.pointerUp(id: pointer, tUs: BigInt.from(t += 8333));
          }
          coreChanged(tester);
          for (var frame = 0; frame < 4; frame++) {
            await tester.pump(const Duration(milliseconds: 8));
            expect(direct.usedInLastPaint, isTrue, reason: '$what ends on the texture at $size');
            if (!underOthers) await matches('$what ended, frame $frame');
          }
          await until(() => direct.usedInLastPaint && texture.exactCovering, 'the dropped ink reaches the texture');
          await matches('$what settled');
        }

        core.setTool(tool: core.Tool.select);
        core.setSelectMode(mode: core.SelectMode.rectangle);
        for (final (what, top, right, count) in [
          ('a part', 365.0, 190.0, columns * rows),
          ('everything', 340.0, 300.0, columns * rows + resting + between),
        ]) {
          Future<void> select() async {
            core.clearSelection();
            final pointer = BigInt.from(++id);
            core.pointerDown(id: pointer, x: 20, y: top, tUs: BigInt.from(t += 8333));
            core.pointerMove(id: pointer, x: right, y: 600, tUs: BigInt.from(t += 8333));
            core.pointerUp(id: pointer, tUs: BigInt.from(t += 8333));
            expect(core.selectionCount(), count, reason: '${core.debugSessionStats().strokeCount} strokes at $size');
            coreChanged(tester);
            await tester.pump();
            await until(() => direct.usedInLastPaint && texture.exactCovering, 'the selected ink is on the texture');
          }

          (double, double) middle(List<double> b) => ((b[0] + b[2]) / 2, (b[1] + b[3]) / 2);
          await select();
          await drag('moving $what', middle, (1, 1));
          await drag('cancelling $what', middle, (1, 0), cancel: true);
          await drag('turning $what', (b) => ((b[0] + b[2]) / 2, b[1] - selectionRotateHandle), (2, 0));
          core.undo();
          await select();
          await drag('resizing $what', (b) => (b[0], b[3]), (2, -1), pull: true);
          core.undo();
          if (what == 'a part') {
            await select();
            await drag('moving $what under later ink', middle, (6, 0), underOthers: true);
            core.undo();
          }
          core.undo();
          coreChanged(tester);
          await until(() => direct.usedInLastPaint && texture.covering, 'undo reaches the texture');
        }
        expect(texture.floatingFailure, isNull);
        await texture.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );

  testWidgets(
    'direct on falls back automatically when Vulkan is unavailable and ordinary drawing survives',
    (tester) async {
      final reported = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = (details) => reported.add(details);
      try {
        const size = Size(800, 700);
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.setTool(tool: core.Tool.draw);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
        ));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final painter = tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter.presenter as TilePictures;
        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;
        expect(texture.opened, isFalse, reason: 'Vulkan is disabled so direct stays off');
        expect(texture.failure, isNotNull);
        expect(reported, isEmpty, reason: 'direct=on falls back quietly without FlutterError');

        for (var n = 0; n < 48; n++) {
          final id = BigInt.from(1 + n);
          final t = (1 + n) * 10000;
          core.pointerDown(id: id, x: 40, y: 360 + n * 0.5, tUs: BigInt.from(t));
          core.pointerMove(id: id, x: 190, y: 360 + n * 0.5, tUs: BigInt.from(t + 4000));
          core.pointerUp(id: id, tUs: BigInt.from(t + 8000));
        }
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 20));
        expect(direct.usedInLastPaint, isFalse);
        expect(find.byType(Texture), findsNothing);

        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        final shown = await _screen(tester, size);
        final paper = shown.getUint32(0);
        var ink = 0;
        for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
          for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
            final px = shown.getUint32((y * width + x) * 4);
            var diff = 0;
            for (var shift = 8; shift < 32; shift += 8) {
              final d = (((px >> shift) & 0xff) - ((paper >> shift) & 0xff)).abs();
              if (d > diff) diff = d;
            }
            if (diff > 64) ink++;
          }
        }
        expect(ink, greaterThan(1000), reason: 'ordinary drawing renders visibly via automatic fallback');
        debugPrint('vello direct=on fallback (no Vulkan): failure="${texture.failure}", ink pixels=$ink, '
            'errors=${reported.length}');
        await texture.dispose();
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        FlutterError.onError = previous;
      }
    },
    skip: RendererPolicy.fromEnvironment().directMode != DirectMode.on,
  );

  testWidgets('highlighters over and under pen ink match the painter on every paper', (tester) async {
    core.PaperSpecOut paper(core.PaperPattern pattern, int color) => core.PaperSpecOut(pattern: pattern, paperColor: color,
        basePattern: pattern, spacingMm: 5, marginEnabled: false, marginMm: 25, lineColor: 0xff8090a0, imageCoverFit: true);
    var next = 0;
    void line(core.Tool tool, int color, double width, List<Offset> points) {
      core.setTool(tool: tool);
      tool == core.Tool.draw
          ? core.setPenStyle(color: color, widthPx: width)
          : core.setHighlighterStyle(color: color, widthPx: width);
      final id = BigInt.from(++next);
      final from = next * 1000000;
      core.pointerDown(id: id, x: points.first.dx, y: points.first.dy, tUs: BigInt.from(from));
      for (final (i, p) in points.skip(1).indexed) {
        core.pointerMove(id: id, x: p.dx, y: p.dy, tUs: BigInt.from(from + (i + 1) * 8000));
      }
      core.pointerUp(id: id, tUs: BigInt.from(from + points.length * 8000));
    }

    for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
      final ticket = core.beginAddImages();
      final taken = await core.intakeFile(path: 'test/fixtures/embeds/clean/baseline.jpg',
          budgetLeft: core.AddBudget(embedsLeft: 10, bytesLeft: 1 << 26, hashes: const []));
      core.addImages(ticket: ticket, items: [taken.item!]);
      core.clearSelection();
      for (var i = 0; i < 4; i++) {
        final y = 360.0 + i * 36;
        line(core.Tool.draw, [0xff1565c0, 0xffc62828, 0xff202020, 0xffe0c020][i], 9, [Offset(25, y), Offset(205, y + 8)]);
      }
      line(core.Tool.highlight, 0xfff5c518, 26, const [Offset(50, 350), Offset(90, 490), Offset(130, 350)]);
      line(core.Tool.highlight, 0xff40c060, 26, const [Offset(30, 470), Offset(200, 380)]);
      line(core.Tool.draw, 0xffc62828, 7, const [Offset(30, 352), Offset(200, 492)]);
      line(core.Tool.highlight, 0xffff60a0, 26, const [Offset(170, 350), Offset(170, 495)]);

      await tester.pumpWidget(Align(
        alignment: Alignment.topLeft,
        child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
      ));
      await tester.pump();
      final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
      CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
      final pictures = painter().presenter as TilePictures;
      final direct = pictures.vello! as DirectVelloTiles;
      Future<void> matches(String step) async {
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        final shown = await _screen(tester, size);
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder)..scale(ratio);
        pictures.paint(canvas, painter().frame);
        paintShownSelection(pictures, canvas, painter().frame);
        final marks = cornerMarks(tester);
        final blank = ui.PictureRecorder();
        ui.Canvas(blank);
        CanvasPainter(painter().frame, pictures, recording: blank.endRecording()).paint(canvas, size);
        final image = await recorder.endRecording().toImage(width, (size.height * ratio).round());
        final drawn = (await image.toByteData())!;
        image.dispose();
        var all = 0, near = 0, far = 0, worst = 0;
        for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
          for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
            if (marks.any((mark) => mark.contains(Offset(x / ratio, y / ratio)))) continue;
            final gap = _gap(shown.getUint32((y * width + x) * 4), drawn.getUint32((y * width + x) * 4));
            all++;
            if (gap > 2) near++;
            if (gap > 40) far++;
            worst = math.max(worst, gap);
          }
        }
        debugPrint('highlighters $step: over 2 ${(near / all * 100).toStringAsFixed(2)}%, over 40 $far of $all, worst $worst');
        expect(near / all, lessThan(0.025), reason: '$step: only soft edges may differ');
        expect(far / all, lessThan(0.002), reason: step);
      }

      for (final color in [0xfffdfbf5, 0xff1c1c1e]) {
        for (final pattern in [core.PaperPattern.blank, core.PaperPattern.dotted, core.PaperPattern.lined]) {
          for (final overlap in HighlighterOverlap.values) {
            final step = '${pattern.name} ${overlap.name} on ${color.toRadixString(16)} at $size';
            expect(core.setPaper(spec: paper(pattern, color), allPages: true), isNull);
            pictures.overlap = overlap;
            core.pan(dx: next.isEven ? 1 : -1, dy: 0);
            next++;
            coreChanged(tester);
            await tester.pump();
            for (var i = 0; i < 100 && !(direct.usedInLastPaint && direct.texture!.exactCovering); i++) {
              await tester.pump(const Duration(milliseconds: 10));
            }
            expect(direct.usedInLastPaint, isTrue, reason: step);
            expect(pictures.lastInkPath, InkPresentationPath.gpuDirect, reason: step);
            await matches(step);
          }
        }
      }

      final texture = direct.texture!;
      Future<void> until(bool Function() done, String why) async {
        for (var i = 0; i < 200 && !done(); i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(done(), isTrue, reason: why);
      }

      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      var t = (next + 10) * 1000000;
      for (final color in [0xfffdfbf5, 0xff1c1c1e]) {
        for (final overlap in HighlighterOverlap.values) {
          for (final (what, top, right) in [('a part', 340.0, 150.0), ('everything', 330.0, 300.0)]) {
            final step = '$what ${overlap.name} on ${color.toRadixString(16)} at $size';
            expect(core.setPaper(spec: paper(core.PaperPattern.lined, color), allPages: true), isNull);
            pictures.overlap = overlap;
            core.clearSelection();
            final select = BigInt.from(++next);
            core.pointerDown(id: select, x: right, y: 600, tUs: BigInt.from(t += 8333));
            core.pointerMove(id: select, x: 10, y: top, tUs: BigInt.from(t += 8333));
            core.pointerUp(id: select, tUs: BigInt.from(t += 8333));
            coreChanged(tester);
            await tester.pump();
            await until(() => direct.usedInLastPaint && texture.exactCovering, '$step is on the texture');
            expect(core.selectionCount(), greaterThan(1), reason: step);
            final bounds = painter().frame.selection!.bounds;
            final (x, y) = ((bounds[0] + bounds[2]) / 2, (bounds[1] + bounds[3]) / 2);
            final pointer = BigInt.from(++next);
            core.pointerDown(id: pointer, x: x, y: y, tUs: BigInt.from(t += 8333));
            coreChanged(tester);
            await tester.pump(const Duration(milliseconds: 8));
            if (what == 'everything') await matches('$step, grabbed');
            await until(() => texture.floatingLayer != null, '$step has its own image');
            for (var n = 1; n <= 6; n++) {
              core.pointerMove(id: pointer, x: x + n * 2, y: y + n, tUs: BigInt.from(t += 8333));
              coreChanged(tester);
              await tester.pump(const Duration(milliseconds: 8));
              expect(direct.usedInLastPaint && texture.coversFloating, isTrue, reason: '$step, frame $n');
              if (n == 3) await matches('$step, dragged');
            }
            await until(() => texture.floatingExact, '$step held still');
            await matches('$step, held');
            core.pointerUp(id: pointer, tUs: BigInt.from(t += 8333));
            coreChanged(tester);
            await tester.pump(const Duration(milliseconds: 8));
            expect(direct.usedInLastPaint, isTrue, reason: '$step ends on the texture');
            if (what == 'everything') await matches('$step, dropped');
            await until(() => direct.usedInLastPaint && texture.exactCovering, '$step settles');
            await matches('$step, settled');
            core.undo();
          }
        }
      }
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force');

  testWidgets('ink, highlighters and cards past page edges look as the painter draws them', (tester) async {
    core.PaperSpecOut paper(int color) => core.PaperSpecOut(pattern: core.PaperPattern.blank, paperColor: color,
        basePattern: core.PaperPattern.blank, spacingMm: 5, marginEnabled: false, marginMm: 25, lineColor: 0xff8090a0, imageCoverFit: true);
    var next = 0;
    void begin(core.Tool tool, int color, double width, List<Offset> points) {
      core.setTool(tool: tool);
      tool == core.Tool.draw
          ? core.setPenStyle(color: color, widthPx: width)
          : core.setHighlighterStyle(color: color, widthPx: width);
      final id = BigInt.from(++next);
      core.pointerDown(id: id, x: points.first.dx, y: points.first.dy, tUs: BigInt.from(next * 1000000));
      for (final (i, p) in points.skip(1).indexed) {
        core.pointerMove(id: id, x: p.dx, y: p.dy, tUs: BigInt.from(next * 1000000 + (i + 1) * 8000));
      }
    }

    void end() => core.pointerUp(id: BigInt.from(next), tUs: BigInt.from(next * 1000000 + 100000));
    final faults = <String>[];

    for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.newConfiguredCanvas(config: core.NewCanvasConfig(spaceKind: core.SpaceKind.pages, pageWidthMm: 60, pageHeightMm: 40,
          infiniteZoom: true, defaultPaper: paper(0xffffffff), cover: const core.CoverSpecOut(hasCover: false, showTitle: false), assets: const []));
      for (var i = 0; i < 4; i++) {
        core.addPage(afterActive: false);
      }
      core.FrameOut frame() => core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
      Rect sheet(int n) {
        final [left, top, right, bottom] = frame().pages.firstWhere((page) => page.pageNumber == n).rectScreen;
        return Rect.fromLTRB(left, top, right, bottom);
      }

      frame();
      core.home();
      core.zoomAt(x: size.width / 2, y: 0, factor: 180 / sheet(1).width);
      frame();
      core.pan(dx: 0, dy: 300);
      final first = sheet(1), second = sheet(2), corner = first.bottomRight;
      final clear = Rect.fromLTRB(corner.dx - 80, corner.dy - 75, corner.dx + 30, corner.dy + 80);
      Offset near(double x, double y) => corner + Offset(x, y);
      begin(core.Tool.draw, 0xffffffff, 1, [second.center, second.center + const Offset(1, 0)]);
      end();
      expect(core.setPaper(spec: paper(0xff14161a), allPages: false), isNull);
      expect([for (final page in frame().pages) page.paper.paperColor], [0xffffffff, 0xff14161a, 0xffffffff, 0xffffffff]);

      final item = (await core.intakeFile(path: 'test/fixtures/embeds/clean/baseline.jpg',
          budgetLeft: core.AddBudget(embedsLeft: 10, bytesLeft: 1 << 26, hashes: const []))).item!;
      final card = core.addImages(ticket: core.beginAddImages(at: (corner.dx - 25, corner.dy - 35)), items: [item]).added.single;
      expect(core.floatEmbed(id: card), isTrue);
      final shown = [corner.dx - 40, corner.dy - 55, 60.0, 40.0];
      expect(core.moveFloatingEmbed(id: card, rect: shown, commit: true), isTrue);
      expect(core.pinEmbed(id: card, shown: shown), isTrue);
      core.clearSelection();
      begin(core.Tool.draw, 0xff1565c0, 7, [near(-75, -60), near(30, -48)]);
      end();
      begin(core.Tool.draw, 0xffc62828, 7, [near(-86, -20), near(-76, 25)]);
      end();
      begin(core.Tool.highlight, 0xfff5c518, 16, [near(-65, -12), near(31, -12)]);
      end();
      begin(core.Tool.draw, 0xff40c060, 7, [Offset(corner.dx - 25, second.top + 12), near(10, -40)]);
      end();
      begin(core.Tool.highlight, 0xff40c060, 16, [Offset(corner.dx - 85, second.top + 25), Offset(corner.dx + 31, second.top + 25)]);
      end();

      await tester.pumpWidget(OverflowBox(
        alignment: Alignment.topLeft,
        minWidth: 0,
        maxWidth: size.width,
        minHeight: 0,
        maxHeight: size.height,
        child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
      ));
      await tester.pump();
      final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
      CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
      final pictures = painter().presenter as TilePictures;
      final direct = pictures.vello! as DirectVelloTiles;
      Future<void> settle(String why) async {
        await tester.pump();
        for (var i = 0; i < 200 && !(direct.usedInLastPaint && direct.texture!.exactCovering); i++) {
          await tester.pump(const Duration(milliseconds: 10));
        }
        expect(direct.usedInLastPaint && direct.texture!.exactCovering, isTrue, reason: '$why at $size');
      }

      Future<void> matches(String step, {double soft = 0.03}) async {
        expect(direct.usedInLastPaint, isTrue, reason: '$step at $size is on the texture');
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        final seen = (await _screen(tester, size)).buffer.asUint8List();
        final drawn = await shot(pictures, painter().frame, ratio, vello: false);
        final left = (clear.left * ratio).round(), wide = (clear.width * ratio).round();
        Uint8List part(Uint8List whole) => Uint8List.fromList([
          for (var y = (clear.top * ratio).round(); y < (clear.bottom * ratio).round(); y++)
            ...Uint8List.sublistView(whole, (y * width + left) * 4, (y * width + left + wide) * 4),
        ]);
        final result = comparePixels(part(drawn), part(seen), wide);
        debugPrint('page edges, $step at $size: inside ${result.inside}, edges ${(result.edges * 100).toStringAsFixed(2)}%');
        if (Platform.environment['CANVELIS_SHOTS'] case final folder?) {
          for (final (name, bytes) in [('shown', seen), ('drawn', drawn)]) {
            final done = Completer<ui.Image>();
            ui.decodeImageFromPixels(bytes, width, (size.height * ratio).round(), ui.PixelFormat.rgba8888, done.complete);
            final png = await (await done.future).toByteData(format: ui.ImageByteFormat.png);
            File('$folder/${size.width.toInt()}-$step-$name.png').writeAsBytesSync(png!.buffer.asUint8List());
          }
        }
        if (result.inside > 0 || result.edges > soft) faults.add('$step at $size: $result');
      }

      await settle('the first picture');
      await matches('still');
      begin(core.Tool.draw, 0xff6a1b9a, 7, [near(-65, -35), near(31, -25)]);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 8));
      await matches('writing');
      end();
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 8));
      await matches('written');
      await settle('the stroke');
      await matches('written still');
      core.pan(dx: 0, dy: -8);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 8));
      expect(sheet(1).top, closeTo(first.top - 8, 0.01));
      await matches('moved');
      await settle('the move');
      await matches('moved still');
      await direct.texture!.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
    }
    expect(faults, isEmpty);
  }, skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force');
}
