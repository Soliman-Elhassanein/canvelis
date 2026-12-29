import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'direct_darken_probe.dart';
import 'vello_ink_diagnostics.dart' show pixelDetail;
import 'vello_parity.dart';

const _skip = String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force';

void _lines(int count, {required double left, required double right, required double top, int first = 1}) {
  for (var n = 0; n < count; n++) {
    final id = BigInt.from(first + n);
    final t = (first + n - 1) * 10000;
    core.pointerDown(id: id, x: left, y: top + n * 0.5, tUs: BigInt.from(t));
    core.pointerMove(id: id, x: right, y: top + n * 0.5, tUs: BigInt.from(t + 4000));
    core.pointerUp(id: id, tUs: BigInt.from(t + 8000));
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  testWidgets(
    'desktop transport rejects a mismatched adapter before registering slots',
    (tester) async {
      const renderer = RustDirectCore();
      final transport = ChannelInkTransport.shared;
      final target = await renderer.open();
      final id = target.id.toInt();
      var registered = false;
      try {
        final mismatch = core.VelloDirectTarget(
          id: target.id,
          slots: target.slots,
          adapter: target.adapter,
          deviceUuid: Uint8List(16)..fillRange(0, 16, 0xff),
          driverUuid: target.driverUuid,
          entry: target.entry,
          maxSide: target.maxSide,
          budgetBytes: target.budgetBytes,
        );
        try {
          await transport.open(mismatch);
          registered = true;
          fail('a different device registered the renderer slots');
        } on DirectUnavailable catch (error) {
          expect(error.reason, contains(Platform.isMacOS ? 'GPU matching' : 'another GPU'));
        }
        final slots = await transport.open(target);
        registered = true;
        expect(slots, hasLength(target.slots));
      } finally {
        try {
          if (registered) await transport.close(id);
        } finally {
          await renderer.close(id);
        }
      }
    },
    skip: _skip || !(Platform.isLinux || Platform.isWindows || Platform.isMacOS),
  );

  testWidgets(
    'Vello ink reaches the screen through a shared GPU texture',
    (tester) async {
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        _lines(128, left: 125, right: 225, top: 300);
        await tester.pumpWidget(appAt(size));
        await tester.pump();
        final painter = canvasPainter(tester);
        final direct = (painter.presenter as FlutterPresenter).vello! as DirectVelloTiles;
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
        await tester.pumpWidget(appAt(Size(size.width - 50, size.height - 30)));
        await covers('the texture follows a resize');
        var importedNow = imported;
        for (var i = 0; i < 100 && importedNow == imported; i++) {
          await tester.pump(const Duration(milliseconds: 10));
          importedNow = (await texture.platformStats())['imported']! as int;
        }
        expect(importedNow, greaterThan(imported), reason: 'resized frames use new images');
        await tester.pumpWidget(appAt(size));
        await covers('the texture follows the size back');
        core.pan(dx: -42, dy: 18);
        coreChanged(tester);
        await covers('the texture covers the captured frame');
        final shown = await screenPixels(tester.view.devicePixelRatio);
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
        final drawn = await screenPixels(tester.view.devicePixelRatio);
        core.loadScene(seed: BigInt.zero, strokes: 0);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        final empty = await screenPixels(tester.view.devicePixelRatio);
        var ink = 0, far = 0, stray = 0, worst = 0;
        for (var i = 0; i < drawn.lengthInBytes; i += 4) {
          final a = shown.getUint32(i), b = drawn.getUint32(i);
          final g = channelGap(a, b);
          if (channelGap(b, empty.getUint32(i)) > 64) {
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
    skip: _skip,
  );

  Future<void> Function(WidgetTester) predictedStroke({required bool ballpoint}) => (tester) async {
      for (final size in [
        const Size(375, 700),
        const Size(800, 700),
        const Size(820, 700),
        const Size(1200, 700),
        const Size(1280, 700),
      ]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        if (ballpoint) {
          core.setTool(tool: core.Tool.draw);
          core.setPenKind(ballpoint: true, dashed: false);
          core.setPenStyle(color: 0xff1565c0, widthPx: 4);
        }
        _lines(128, left: 40, right: 200, top: 380);
        await tester.pumpWidget(appAt(size));
        await tester.pump();
        CanvasPainter painter() => canvasPainter(tester);
        final pictures = painter().presenter as FlutterPresenter;
        final direct = pictures.vello! as DirectVelloTiles;
        for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final texture = direct.texture!;
        expect(direct.usedInLastPaint, isTrue, reason: 'committed ink is on the texture at $size');
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        int at(ByteData image, double x, double y) => image.getUint32((((y * ratio).round()) * width + (x * ratio).round()) * 4);

        Future<ByteData> matchesVectors(String step) async {
          final match = await matchInk(tester, size);
          expectInkMatch(match, '$step at $size');
          return match.shown;
        }

        const live = 0xff2e7d32;
        const liveRgba = live << 8 & 0xffffff00 | 0xff;
        core.setPrediction(on_: true);
        core.setTool(tool: core.Tool.draw);
        if (ballpoint) core.setPenKind(ballpoint: true, dashed: false);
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
          if (ballpoint && step == 1) {
            final first = await screenPixels(ratio);
            expect(at(first, 121, 364), liveRgba, reason: 'first live stroke over the direct texture at $size');
          }
          if (step % 4 == 0) {
            final shown = await matchesVectors('moving pen, step $step');
            expect(channelGap(at(shown, 127, 390), liveRgba), lessThan(64),
                reason: 'live ink is visible over committed ink at $size');
            final scaled = ui.PictureRecorder();
            ui.Canvas(scaled)
              ..scale(ratio)
              ..drawPicture(painter().recording!);
            final painted = await picturePixels(scaled.endRecording(), size, ratio);
            expect(channelGap(at(shown, 60, 400), at(painted, 60, 400)), greaterThan(64),
                reason: 'committed ink on screen at $size comes from the sampled texture, not the painter');
          }
        }
        expect(texture.shownFrames, greaterThan(shownBefore), reason: 'texture frames were shown while drawing');
        final fallback = direct.fallback;
        final heldDraws = fallback?.debugDraws ?? 0;
        for (var i = 0; i < 100 && fallback != null && fallback.debugDraws == heldDraws; i++) {
          coreChanged(tester);
          await tester.pump(const Duration(milliseconds: 10));
        }
        if (fallback != null) {
          expect(fallback.debugDraws, greaterThan(heldDraws), reason: 'the held stroke is a Vello raster at $size');
        }
        expect(direct.usedInLastPaint, isTrue, reason: 'and committed ink stays on the texture under it');
        final heldPen = await matchesVectors('held pen');
        if (ballpoint) expect(at(heldPen, 121, 364), liveRgba, reason: 'settled live stroke at $size');
        final rendered = texture.rendered;
        core.pointerUp(id: pen, tUs: BigInt.from(t + 4000));
        coreChanged(tester);
        var settledAfter = -1;
        for (var frame = 0; frame < 30; frame++) {
          await tester.pump(const Duration(milliseconds: 8));
          expect(painter().frame.activeTransform, isNull);
          final shown = await screenPixels(tester.view.devicePixelRatio);
          if (ballpoint) expect(at(shown, 121, 364), liveRgba, reason: 'released stroke on frame $frame at $size');
          expect(channelGap(at(shown, 127, 390), liveRgba), lessThan(64),
              reason: 'the released stroke shows on frame $frame at $size');
          if (texture.exactCovering && texture.rendered > rendered) {
            settledAfter = frame;
            break;
          }
        }
        expect(texture.exactCovering && texture.rendered > rendered, isTrue,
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
    };

  testWidgets(
    'committed ink stays on the texture under a moving, predicted live stroke and through release',
    predictedStroke(ballpoint: false),
    skip: _skip,
  );

  Future<void> rotationCrossing(WidgetTester tester, {required bool multiply}) async {
    const size = Size(800, 700);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
    core.setTool(tool: core.Tool.draw);
    core.setPenKind(ballpoint: true, dashed: false);
    core.setPenStyle(color: multiply ? 0xffff9494 : 0xff00ff00, widthPx: 18);
    _lines(1, left: 310, right: 490, top: 350);
    if (multiply) {
      core.setTool(tool: core.Tool.highlight);
      core.setHighlighterStyle(color: 0xffff0000, widthPx: 18);
    } else {
      core.setPenStyle(color: 0xffff0000, widthPx: 18);
    }
    _lines(1, left: 310, right: 490, top: 400, first: 2);
    await tester.pumpWidget(appAt(size));
    await tester.pump();
    final pictures = canvasPainter(tester).presenter as FlutterPresenter;
    final texture = (pictures.vello! as DirectVelloTiles).texture!;
    if (multiply) pictures.overlap = HighlighterOverlap.darken;
    Future<void> waitFor(bool Function() ready) async {
      for (var i = 0; i < 200 && !ready(); i++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(ready(), isTrue);
    }

    final ratio = tester.view.devicePixelRatio;
    Future<void> crossing(int color) async {
      final pixels = await screenPixels(ratio);
      final offset = (400 * ratio).round() * (size.width * ratio).round() + (400 * ratio).round();
      expect(channelGap(pixels.getUint32(offset * 4), color), lessThan(16));
    }

    await waitFor(() => texture.exactCovering);
    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);
    core.pointerDown(id: BigInt.from(3), x: 290, y: 325, tUs: BigInt.from(30000));
    core.pointerMove(id: BigInt.from(3), x: 510, y: 375, tUs: BigInt.from(34000));
    core.pointerUp(id: BigInt.from(3), tUs: BigInt.from(38000));
    coreChanged(tester);
    await tester.pump();
    expect(core.selectionCount(), 1);
    final top = canvasPainter(tester).frame.selection!.bounds[1];
    final id = BigInt.from(4);
    core.pointerDown(id: id, x: 400, y: top - selectionRotateHandle, tUs: BigInt.from(40000));
    core.pointerMove(id: id, x: 460, y: 350, tUs: BigInt.from(44000));
    coreChanged(tester);
    await tester.pump();
    await waitFor(() => texture.floatingExact && texture.exactMain);
    await crossing(multiply ? 0xff9494ff : 0x00ff00ff);
    core.pointerUp(id: id, tUs: BigInt.from(48000));
    coreChanged(tester);
    await tester.pump();
    final committed = multiply ? 0xff5656ff : 0xff0000ff;
    await crossing(committed);
    await waitFor(() => texture.exactCovering);
    await crossing(committed);
    await texture.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  }

  testWidgets('a rotation crossing returns below later ink on the first dropped frame',
      (tester) => rotationCrossing(tester, multiply: false), skip: _skip);
  testWidgets('a rotated pen drops below a multiply highlighter with identical effective color',
      (tester) => rotationCrossing(tester, multiply: true), skip: _skip);

  testWidgets(
    'a cloned selection moves, turns, resizes and drops on the texture without a stale or doubled frame',
    (tester) async {
      for (final size in [
        const Size(375, 700),
        const Size(800, 700),
        const Size(820, 700),
        const Size(1200, 700),
        const Size(1280, 700),
      ]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        core.setTool(tool: core.Tool.draw);
        core.setPenStyle(color: 0xff2e7d32, widthPx: 6);
        _lines(96, left: 40, right: 120, top: 360);
        await tester.pumpWidget(appAt(size));
        await tester.pump();
        CanvasPainter painter() => canvasPainter(tester);
        final pictures = painter().presenter as FlutterPresenter;
        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;
        Future<void> covered(String why, {bool fresh = true}) async {
          final start = texture.rendered;
          bool done() => direct.usedInLastPaint && texture.exactCovering && (!fresh || texture.rendered > start);
          await tester.pump(const Duration(milliseconds: 10));
          for (var i = 0; i < 200 && !done(); i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(done(), isTrue, reason: '$why at $size');
        }

        await covered('committed ink is on the texture', fresh: false);
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        Future<ByteData> matchesVectors(String step) async {
          final match = await matchInk(tester, size, selection: true);
          expectInkMatch(match, '$step at $size', oneIn: 50);
          return match.shown;
        }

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
          return picturePixels(recorder.endRecording(), size, ratio);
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
          const oldEdge = Offset(132, 390);
          const newEdge = Offset(104, 438);
          const background = 0xffffffff;
          if (what == 'a move') {
            final before = await screenPixels(ratio);
            expect(at(before, newEdge), background, reason: 'leading edge before move at $size');
            expect(at(before, oldEdge), 0x2e7d32ff, reason: 'original clone edge before move at $size');
            expect(channelGap(at(before, newEdge), 0x2e7d32ff), greaterThan(64));
          }
          void checkMoveEdges(ByteData pixels, String phase) {
            expect(at(pixels, oldEdge), background, reason: 'vacated edge $phase at $size');
            expect(at(pixels, newEdge), 0x2e7d32ff, reason: 'leading edge $phase at $size');
          }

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
            final first = await matchesVectors('$what, step $step');
            if (what == 'a move' && step == 8) checkMoveEdges(first, 'first');
            expect(at(first, posed(inkPoint)), 0x2e7d32ff, reason: 'first frame of $what step $step at $size');
            if (texture.coversFloating) {
              floating++;
              expect(find.byType(Texture), findsNWidgets(2), reason: '$what step $step shows the floating texture');
              final p = posed(inkPoint);
              final screen = await screenPixels(tester.view.devicePixelRatio);
              final own = await painted();
              expect(channelGap(at(screen, p), paper), greaterThan(64), reason: '$what step $step shows floating ink at $p');
              expect(channelGap(at(own, p), paper), lessThan(64),
                  reason: '$what step $step: the painter left the moving selection to Vello at $size');
              gpuFloating++;
            }
            if (step % 4 == 0) {
              for (var i = 0; i < 200 && !texture.floatingExact; i++) {
                await tester.pump(const Duration(milliseconds: 10));
              }
              expect(texture.floatingExact, isTrue, reason: '$what held still shows an image of that pose at $size');
              held++;
              final settled = await matchesVectors('$what held, step $step');
              if (what == 'a move' && step == 8) checkMoveEdges(settled, 'settled');
              expect(at(settled, posed(inkPoint)), 0x2e7d32ff, reason: 'settled $what step $step at $size');
            }
          }
          expect(gpuFloating, greaterThanOrEqualTo(6),
              reason: 'Vello drew the moving selection on most of the 8 poses of $what at $size');
          counts.add('$what: moving selection on Vello in $gpuFloating of 8 poses, committed ink in $still');
          final dropPoint = posed(inkPoint);
          final rendered = texture.rendered;
          core.pointerUp(id: pointer, tUs: BigInt.from(t += 8333));
          coreChanged(tester);
          for (var frame = 0; frame < 30; frame++) {
            await tester.pump(const Duration(milliseconds: 8));
            expect(painter().frame.selection?.pivot ?? const [], isEmpty);
            expect(direct.usedInLastPaint, isTrue, reason: '$what drops on the texture at $size');
            final dropped = await matchesVectors('$what dropped, frame $frame');
            if (what == 'a move') checkMoveEdges(dropped, 'release $frame');
            expect(at(dropped, dropPoint), 0x2e7d32ff, reason: '$what dropped on frame $frame at $size');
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
    skip: _skip,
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

          core.loadScene(seed: BigInt.zero, strokes: 0);
          core.setTool(tool: core.Tool.draw);
          core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
          _lines(48, left: 40, right: 190, top: 360, first: 1);
          await tester.pumpWidget(appAt(size));
          await tester.pump();
          CanvasPainter painter() => canvasPainter(tester);
          final pictures = painter().presenter as FlutterPresenter;
          final direct = pictures.vello! as DirectVelloTiles;
          for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          final texture = direct.texture!;
          expect(direct.usedInLastPaint, isTrue, reason: 'committed ink is on the texture at $size');
          final lost = texture.targetId!;
          final failures = reported.length;

          await core.velloDirectClose(target: lost);
          _lines(48, left: 40, right: 190, top: 440, first: 100);
          coreChanged(tester);
          for (var i = 0; i < 300 && !(texture.targetId != null && texture.targetId != lost && texture.opened &&
              direct.usedInLastPaint); i++) {
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(reported.length, greaterThan(failures), reason: 'force reports the loss at $size');
          expect((texture.recoveries, texture.failure, texture.opened), (1, null, true), reason: 'recovered at $size');
          expect(texture.targetId, isNot(lost));
          expect(direct.usedInLastPaint, isTrue, reason: 'the new target covers the ink at $size');

          final match = await matchInk(tester, size, lowerFrom: 440);
          expect(match.lowerInk, greaterThan(1000), reason: 'ink drawn while the target was gone is kept at $size');
          expectInkMatch(match, 'the new target at $size');
          final stats = await texture.platformStats();
          expect(stats['failure'], '');
          debugPrint('vello recovery ${size.width.toInt()}x${size.height.toInt()} at ${tester.view.devicePixelRatio}x: lost target $lost, '
              'new ${texture.targetId}, reports ${reported.length - failures}, platform $stats, '
              'ink ${match.ink} of which drawn while lost ${match.lowerInk}, differing ${match.far}, stray ${match.stray}');
          await texture.dispose();
          await tester.pumpWidget(const SizedBox.shrink());
        }
      } finally {
        FlutterError.onError = previous;
      }
    },
    skip: _skip,
  );

  testWidgets(
    'memory pressure releases targets, collects GL imports without another Vello paint, keeps unsaved edits and recovers',
    (tester) async {
      const size = Size(800, 700);

      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.setTool(tool: core.Tool.draw);
      core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
      _lines(48, left: 40, right: 190, top: 360, first: 1);
      await tester.pumpWidget(appAt(size));
      await tester.pump();
      CanvasPainter painter() => canvasPainter(tester);
      final pictures = painter().presenter as FlutterPresenter;
      final direct = pictures.vello! as DirectVelloTiles;
      for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      final texture = direct.texture!;
      expect(direct.usedInLastPaint, isTrue);
      final beforeId = texture.targetId!;

      tester.binding.handleMemoryPressure();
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

      _lines(48, left: 40, right: 190, top: 440, first: 200);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 20));
      expect(direct.usedInLastPaint, isFalse);

      for (var i = 0; i < 320 && !(texture.opened && direct.usedInLastPaint); i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(texture.opened, isTrue);
      expect(texture.targetId, isNot(beforeId));
      expect(direct.usedInLastPaint, isTrue);

      final match = await matchInk(tester, size, lowerFrom: 440);
      expect(match.lowerInk, greaterThan(1000));
      expectInkMatch(match, 'after memory pressure');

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
          'ink ${match.ink} (during pressure ${match.lowerInk}, diff ${match.far}, stray ${match.stray}), after final close $finalStats');
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: _skip,
  );

  testWidgets(
    'a large selection stays on the texture through moves, turns, resizes, drops and cancels',
    (tester) async {
      const columns = 45, rows = 30, resting = 20;
      var id = 0, t = 0;
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await tester.pumpWidget(appAt(size));
        await tester.pump();
        core.setPenKind(ballpoint: true, dashed: false);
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
        coreChanged(tester);
        await tester.pump();
        CanvasPainter painter() => canvasPainter(tester);
        final pictures = painter().presenter as FlutterPresenter;
        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;
        t += 1000000;
        Future<void> until(bool Function() done, String why) async {
          for (var i = 0; i < 200 && !done(); i++) {
            await tester.pump(const Duration(milliseconds: 10));
          }
          expect(done(), isTrue, reason: '$why at $size');
        }

        Future<void> matches(String step) async =>
            expectInkMatch(await matchInk(tester, size, selection: true), '$step at $size', oneIn: 50);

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
    skip: _skip,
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
        await tester.pumpWidget(appAt(size));
        await tester.pump();
        for (var i = 0; i < 30; i++) {
          await tester.pump(const Duration(milliseconds: 20));
        }
        final painter = canvasPainter(tester);
        final pictures = painter.presenter as FlutterPresenter;
        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;
        expect(texture.opened, isFalse, reason: 'Vulkan is disabled so direct stays off');
        expect(texture.failure, isNotNull);
        expect(reported, isEmpty, reason: 'direct=on falls back quietly without FlutterError');

        _lines(48, left: 40, right: 190, top: 360);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 20));
        expect(direct.usedInLastPaint, isFalse);
        expect(find.byType(Texture), findsNothing);

        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        final shown = await screenPixels(tester.view.devicePixelRatio);
        final paper = shown.getUint32(0);
        var ink = 0;
        for (var y = (clearOfControls.top * ratio).round(); y < (clearOfControls.bottom * ratio).round(); y++) {
          for (var x = (clearOfControls.left * ratio).round(); x < (clearOfControls.right * ratio).round(); x++) {
            if (channelGap(shown.getUint32((y * width + x) * 4), paper) > 64) ink++;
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

  testWidgets('highlighters darken the composited pen edge at 375', checkDirectDarken, skip: _skip);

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

      await tester.pumpWidget(appAt(size));
      await tester.pump();
      CanvasPainter painter() => canvasPainter(tester);
      final pictures = painter().presenter as FlutterPresenter;
      final direct = pictures.vello! as DirectVelloTiles;
      Future<void> matches(String step) async {
        final ratio = tester.view.devicePixelRatio;
        final width = (size.width * ratio).round();
        final shown = await screenPixels(tester.view.devicePixelRatio);
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder)..scale(ratio);
        pictures.paint(canvas, painter().frame);
        paintShownSelection(pictures, canvas, painter().frame);
        final marks = cornerMarks(tester);
        final blank = ui.PictureRecorder();
        ui.Canvas(blank);
        CanvasPainter(painter().frame, pictures, recording: blank.endRecording()).paint(canvas, size);
        final drawn = await picturePixels(recorder.endRecording(), size, ratio);
        var all = 0, near = 0, far = 0, worst = 0;
        int? firstNear, firstFar, worstIndex;
        for (var y = (clearOfControls.top * ratio).round(); y < (clearOfControls.bottom * ratio).round(); y++) {
          for (var x = (clearOfControls.left * ratio).round(); x < (clearOfControls.right * ratio).round(); x++) {
            if (marks.any((mark) => mark.contains(Offset(x / ratio, y / ratio)))) continue;
            final i = (y * width + x) * 4;
            final gap = channelGap(shown.getUint32(i), drawn.getUint32(i));
            all++;
            if (gap > 2) {
              firstNear ??= i;
              near++;
            }
            if (gap > 40) {
              firstFar ??= i;
              far++;
            }
            if (gap > worst) {
              worstIndex = i;
              worst = gap;
            }
          }
        }
        String detail(int? i) => i == null ? 'none' :
            pixelDetail(Uint8List.sublistView(drawn), Uint8List.sublistView(shown), width, i);
        final evidence = 'highlighters $step ratio=$ratio, stroke order: four pens, yellow highlight, '
            'green highlight, red pen, pink highlight, over 2 $near of $all '
            '(${(near / all * 100).toStringAsFixed(4)}%), over 40 $far of $all, '
            'first >2 ${detail(firstNear)}, first >40 ${detail(firstFar)}, worst $worst ${detail(worstIndex)}';
        debugPrint(evidence);
        expect(near / all, lessThan(0.025), reason: '$evidence: only soft edges may differ');
        expect(far / all, lessThan(0.002), reason: evidence);
      }

      for (final color in [0xfffdfbf5, 0xff1c1c1e]) {
        for (final pattern in [core.PaperPattern.blank, core.PaperPattern.dotted, core.PaperPattern.lined]) {
          for (final overlap in HighlighterOverlap.values) {
            final step = '${pattern.name} ${overlap.name} on ${color.toRadixString(16)} at ${size.width}x${size.height}';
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
            final step = '$what lined ${overlap.name} on ${color.toRadixString(16)} at ${size.width}x${size.height}';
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
  }, skip: _skip);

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
      final clear = Rect.fromLTRB(corner.dx - 80, corner.dy - 67, corner.dx + 30, corner.dy + 88);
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

      await tester.pumpWidget(appAt(size));
      await tester.pump();
      CanvasPainter painter() => canvasPainter(tester);
      final pictures = painter().presenter as FlutterPresenter;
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
        final seen = (await screenPixels(tester.view.devicePixelRatio)).buffer.asUint8List();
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
  }, skip: _skip);

  testWidgets(
    'predicted ballpoint ink keeps its first and settled colors through release',
    predictedStroke(ballpoint: true),
    skip: _skip,
  );
}
