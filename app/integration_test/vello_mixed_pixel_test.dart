import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vello_mixed_scene.dart';
import 'vello_parity.dart';
import 'vello_pixel_compare.dart';

final _boundary = GlobalKey();
const _clear = Rect.fromLTRB(20, 345, 240, 520);

Future<ByteData> _screen(WidgetTester tester) async {
  final boundary = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
  final bytes = (await image.toByteData())!;
  image.dispose();
  return bytes;
}

Future<ByteData> _renderCpuFrame(
  FlutterPresenter refPresenter,
  core.FrameOut frame,
  Size size,
  double ratio, {
  required bool selectionChrome,
}) async {
  refPresenter.viewport = size;
  refPresenter.update(frame);
  final width = (size.width * ratio).round();
  final height = (size.height * ratio).round();
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..scale(ratio);
  refPresenter.paintExportScreen(canvas, frame, pixelRatio: ratio, selectionChrome: selectionChrome);
  if (selectionChrome) paintShownSelection(refPresenter, canvas, frame);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final bytes = (await image.toByteData())!;
  image.dispose();
  picture.dispose();
  return bytes;
}

List<Rect> _collectChromeMasks(WidgetTester tester, Size size) {
  final origin = tester.getTopLeft(find.byKey(_boundary));
  final rects = <Rect>[];
  void addFinder(Finder f) {
    for (final el in f.evaluate()) {
      final ro = el.renderObject;
      if (ro is RenderBox && ro.hasSize) {
        final topLeft = ro.localToGlobal(Offset.zero) - origin;
        final rect = (topLeft & ro.size).inflate(2.0).intersect(Offset.zero & size);
        if (!rect.isEmpty) rects.add(rect);
      }
    }
  }

  addFinder(find.byKey(const ValueKey('floating-palette')));
  addFinder(find.byType(CanvasMinimapOverlay));
  addFinder(find.byType(EmbedCornerMark));
  addFinder(find.byKey(const ValueKey('zoom-pill')));
  addFinder(find.byKey(const ValueKey('top-bar')));
  return rects;
}

void _verifyParity(
  PixelComparison cmp, {
  required String step,
  required Size size,
  int minInk = 150,
  double maxFar = 0.08,
  double maxStray = 0.08,
}) {
  expect(cmp.ink, greaterThan(minInk), reason: '$step at $size must have reference ink');
  expect(cmp.shownInk, greaterThan(minInk), reason: '$step at $size must not be blank');
  expect(cmp.farFraction, lessThan(maxFar),
      reason: '$step at $size: ${cmp.far}/${cmp.ink} far pixels');
  expect(cmp.strayFraction, lessThan(maxStray),
      reason: '$step at $size: ${cmp.stray}/${cmp.ink} stray pixels');
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final outPath = Platform.environment['CANVELIS_PIXEL_OUT'];
  final exitWhenDone = Platform.environment['CANVELIS_BENCH_EXIT'] == '1';
  final requireGpu = Platform.environment['CANVELIS_REQUIRE_GPU'] == '1';
  final report = <String, Object?>{};

  void writeReport() {
    if (outPath == null || outPath.isEmpty) return;
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(report));
  }

  tearDownAll(() {
    writeReport();
    if (exitWhenDone) exit(0);
  });

  testWidgets('mixed scene, nested 1000x move, and 100k retained release independent pixel parity', (tester) async {
    for (final width in const [375.0, 800.0, 1200.0]) {
      final size = Size(width, 640);
      final ratio = tester.view.devicePixelRatio;
      final physW = (size.width * ratio).round();
      final physH = (size.height * ratio).round();
      final entry = <String, Object?>{};
      report['${width.toInt()}px'] = entry;

      await tester.pumpWidget(MaterialApp(
        home: Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: _boundary,
            child: SizedBox.fromSize(
              size: size,
              child: const CanvasScreen(inkLayer: false),
            ),
          ),
        ),
      ));
      await tester.pump();

      CanvasPainter painter() => tester
          .widgetList<CustomPaint>(find.byType(CustomPaint))
          .map((w) => w.painter)
          .whereType<CanvasPainter>()
          .first;

      Future<void> waitForDirectReady({int? afterRender}) async {
        final v = (painter().presenter as FlutterPresenter).vello;
        final direct = v is DirectVelloTiles ? v : null;
        if (direct == null) return;
        final deadline = DateTime.now().add(const Duration(seconds: 6));
        while (DateTime.now().isBefore(deadline)) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
          final texture = direct.texture;
          if (texture == null || !texture.exactCovering || texture.failure != null) continue;
          if (afterRender == null || (direct.usedInLastPaint && texture.rendered > afterRender)) return;
        }
        if (afterRender != null) fail('The recoloured selection did not reach the displayed texture at $size');
      }

      void rebuild() {
        (tester.state(find.byType(CanvasScreen)) as dynamic).setState(() {});
      }

      final pictures = painter().presenter as FlutterPresenter;
      final direct = pictures.vello is DirectVelloTiles ? pictures.vello as DirectVelloTiles : null;
      await waitForDirectReady();
      final adapter = direct?.texture?.adapter;
      entry['adapter'] = adapter;
      entry['dpr'] = ratio;
      if (requireGpu && direct != null) {
        expect(direct.texture?.opened, isTrue);
        expect(direct.texture?.failure, isNull);
        expect(adapter, isNotNull);
      }

      final chromeMasks = _collectChromeMasks(tester, size);
      entry['chrome_masks'] = [
        for (final r in chromeMasks) [r.left.round(), r.top.round(), r.right.round(), r.bottom.round()],
      ];
      final roi = Rect.fromLTRB(20, 345, math.min(240, size.width - 20), 520);

      final mixedStats = buildSyntheticMixedScene(seed: 101, viewport: size);
      entry['mixed_scene'] = mixedStats.toJson();
      final mixedCenter = size.center(Offset.zero);
      core.pan(dx: _clear.center.dx - mixedCenter.dx, dy: _clear.center.dy - mixedCenter.dy);
      rebuild();
      await tester.pump();
      await waitForDirectReady();

      core.setTool(tool: core.Tool.draw);
      final livePen = await tester.startGesture(_clear.center.translate(-50, -10), kind: PointerDeviceKind.stylus);
      await tester.pump(const Duration(milliseconds: 16));
      for (var i = 1; i <= 8; i++) {
        await livePen.moveBy(Offset(12.0, 5.0 * math.sin(i * 0.8)), timeStamp: Duration(milliseconds: 16 * i));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await livePen.up(timeStamp: const Duration(milliseconds: 144));
      await tester.pump(const Duration(milliseconds: 16));
      await waitForDirectReady();

      final mixedLiveBytes = await _screen(tester);
      final mixedLivePath = pictures.lastInkPath.name;
      final mixedDoc = await core.saveDocument(canvasId: Uint8List(16));

      core.loadScene(seed: BigInt.zero, strokes: 0);
      rebuild();
      await tester.pump();
      core.zoomAt(x: _clear.center.dx, y: _clear.center.dy, factor: 1000);
      rebuild();
      await tester.pump();
      core.setTool(tool: core.Tool.draw);
      for (var j = 0; j < 3; j++) {
        final g = await tester.startGesture(
          _clear.center.translate(-55, -24.0 + j * 24.0),
          kind: PointerDeviceKind.stylus,
        );
        await tester.pump(const Duration(milliseconds: 16));
        for (var k = 1; k <= 8; k++) {
          await g.moveBy(Offset(14.0, 4.0 * math.sin(k + j)), timeStamp: Duration(milliseconds: 16 * k));
          await tester.pump(const Duration(milliseconds: 16));
        }
        await g.up(timeStamp: const Duration(milliseconds: 144));
        await tester.pump(const Duration(milliseconds: 16));
      }
      core.zoomAt(x: _clear.center.dx, y: _clear.center.dy, factor: 0.001);
      rebuild();
      await tester.pump();
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      final nSel = await tester.startGesture(_clear.center.translate(-60, -60), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 16));
      await nSel.moveTo(_clear.center.translate(60, 60), timeStamp: const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      await nSel.up(timeStamp: const Duration(milliseconds: 32));
      await tester.pump(const Duration(milliseconds: 16));
      expect(core.selectionCount(), 3);
      final nDrag = await tester.startGesture(_clear.center, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 16));
      await nDrag.moveBy(const Offset(50, 25), timeStamp: const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      await nDrag.up(timeStamp: const Duration(milliseconds: 32));
      await tester.pump(const Duration(milliseconds: 16));
      core.clearSelection();
      core.zoomAt(x: _clear.center.dx, y: _clear.center.dy, factor: 1000);
      rebuild();
      await tester.pump();
      await waitForDirectReady();
      final nestedOriginBytes = await _screen(tester);

      core.zoomAt(x: _clear.center.dx, y: _clear.center.dy, factor: 0.001);
      core.pan(dx: -50, dy: -25);
      core.zoomAt(x: _clear.center.dx, y: _clear.center.dy, factor: 1000);
      rebuild();
      await tester.pump();
      await waitForDirectReady();
      final nestedDestBytes = await _screen(tester);
      final nestedDestDoc = await core.saveDocument(canvasId: Uint8List(16));

      core.loadScene(seed: BigInt.from(7), strokes: 100000);
      final center = size.center(Offset.zero);
      core.zoomAt(
        x: center.dx,
        y: center.dy,
        factor: math.min(size.width / 1100, size.height / 900),
      );
      core.pan(dx: _clear.center.dx - center.dx, dy: _clear.center.dy - center.dy);
      rebuild();
      await tester.pump();
      await waitForDirectReady();

      final c = _clear.center;
      const selR = 70.0;
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      final selG = await tester.startGesture(c.translate(-selR, -selR), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 16));
      await selG.moveTo(c.translate(selR, selR), timeStamp: const Duration(milliseconds: 16));
      await tester.pump(const Duration(milliseconds: 16));
      await selG.up(timeStamp: const Duration(milliseconds: 32));
      await tester.pump(const Duration(milliseconds: 16));
      final selected100k = core.selectionCount();
      expect(selected100k, greaterThan(500));

      core.cloneSelection();
      rebuild();
      await tester.pump(const Duration(milliseconds: 16));
      final liveCloneBytes = await _screen(tester);
      final liveClonePath = pictures.lastInkPath.name;
      await waitForDirectReady();

      final drag = await tester.startGesture(c, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 16));
      for (var i = 1; i <= 5; i++) {
        await drag.moveBy(const Offset(4.0, 2.0), timeStamp: Duration(milliseconds: 16 * i));
        await tester.pump(const Duration(milliseconds: 16));
      }
      final activeSelection = painter().frame.selection;
      expect(activeSelection?.pivot, hasLength(2), reason: '100k drag at $width must be active before capture');
      expect(activeSelection?.moved, orderedEquals([20.0, 10.0]), reason: '100k drag at $width must reach its target');
      final reusedBefore = pictures.debugLiftedReused;
      final liveMidDragBytes = await _screen(tester);
      final liveMidDragPath = pictures.lastInkPath.name;

      final releasedDuringCapture = pictures.debugLastSelectionDropped;
      await drag.up(timeStamp: const Duration(milliseconds: 96));
      await tester.pump(const Duration(milliseconds: 16));
      expect(pictures.debugLastSelectionDropped, isTrue, reason: '100k drag at $width must finish on release');
      final reusedOnDrop = pictures.debugLiftedReused - reusedBefore;
      final dropChangedMeshes = painter().frame.tiles.where((t) => t.changedMesh != null).length;
      final liveDropFirstBytes = await _screen(tester);
      final liveDropFirstPath = pictures.lastInkPath.name;

      expect(reusedOnDrop, greaterThan(0), reason: '100k drop at $size must reuse lifted tiles');
      expect(dropChangedMeshes, lessThanOrEqualTo(1), reason: '100k drop at $size must skip resending unchanged tiles');

      await tester.pump(const Duration(milliseconds: 16));
      final liveDropFrame2Bytes = await _screen(tester);
      final liveDropFrame2Path = pictures.lastInkPath.name;

      await waitForDirectReady();
      final liveDropSettledBytes = await _screen(tester);
      final liveDropSettledPath = pictures.lastInkPath.name;

      final wholeCloneReusedBefore = pictures.debugClonedReused;
      core.cloneSelection();
      rebuild();
      await tester.pump(const Duration(milliseconds: 16));
      final wholeCloneReused = pictures.debugClonedReused - wholeCloneReusedBefore;
      final wholeCloneChangedMeshes = painter().frame.tiles.where((t) => t.changedMesh != null).length;
      final liveWholeCloneBytes = await _screen(tester);
      final liveWholeClonePath = pictures.lastInkPath.name;
      expect(wholeCloneReused, greaterThan(0), reason: 'whole-tile clone at $size must alias retained tiles');
      expect(wholeCloneChangedMeshes, 0, reason: 'whole-tile clone at $size must resend zero meshes');

      final beforeRestyle = direct?.texture?.rendered;
      core.restyleSelection(highlighter: false, color: 0xffc62828, merge: false);
      rebuild();
      await tester.pump(const Duration(milliseconds: 16));
      await waitForDirectReady(afterRender: beforeRestyle);
      final liveWholeCloneEditedBytes = await _screen(tester);
      final liveWholeCloneEditedPath = pictures.lastInkPath.name;

      core.undo();
      core.undo();
      core.undo();
      core.undo();
      rebuild();
      await tester.pump(const Duration(milliseconds: 16));
      await waitForDirectReady();
      final liveUndoneBytes = await _screen(tester);
      final liveUndonePath = pictures.lastInkPath.name;

      await direct?.texture?.dispose();
      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();

      core.acknowledgeRetainedTiles(acks: const []);

      final refMixed = FlutterPresenter();
      await core.openDocument(bytes: mixedDoc);
      core.invalidateTiles();
      final mixedRefBytes = await _renderCpuFrame(
        refMixed,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: false,
      );
      refMixed.dispose();
      final mixedCmp = comparePixelBuffers(
        mixedLiveBytes,
        mixedRefBytes,
        width: physW,
        height: physH,
        pixelRatio: ratio,
        roi: roi,
        maskedRects: chromeMasks,
      );
      _verifyParity(mixedCmp, step: 'mixed_live_write', size: size);
      entry['mixed_live_write'] = {...mixedCmp.toJson(), 'ink_path': mixedLivePath};

      final refNested = FlutterPresenter();
      await core.openDocument(bytes: nestedDestDoc);
      core.invalidateTiles();
      final nestedDestRef = await _renderCpuFrame(
        refNested,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: false,
      );
      refNested.dispose();
      final nestedDestCmp = comparePixelBuffers(
        nestedDestBytes,
        nestedDestRef,
        width: physW,
        height: physH,
        pixelRatio: ratio,
        roi: roi,
        maskedRects: chromeMasks,
      );
      _verifyParity(nestedDestCmp, step: 'nested_1000x_dest', size: size, minInk: 80);
      final nestedOriginCmp = comparePixelBuffers(
        nestedOriginBytes,
        nestedDestRef,
        width: physW,
        height: physH,
        pixelRatio: ratio,
        roi: roi,
        maskedRects: chromeMasks,
      );
      expect(nestedOriginCmp.shownInk, lessThan(nestedDestCmp.shownInk ~/ 4),
          reason: 'nested 1000x origin at $size must be vacated after 1x move');
      entry['nested_1000x'] = {
        'origin_shown_ink': nestedOriginCmp.shownInk,
        'dest': nestedDestCmp.toJson(),
      };

      final ref100k = FlutterPresenter();
      core.loadScene(seed: BigInt.from(7), strokes: 100000);
      core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
      core.zoomAt(
        x: center.dx,
        y: center.dy,
        factor: math.min(size.width / 1100, size.height / 900),
      );
      core.pan(dx: _clear.center.dx - center.dx, dy: _clear.center.dy - center.dy);
      core.invalidateTiles();
      ref100k.viewport = size;
      ref100k.update(core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)));

      var seq = 9000;
      var tUs = 9000000;
      void coreGesture(List<Offset> pts) {
        final id = BigInt.from(++seq);
        core.pointerDown(id: id, x: pts.first.dx, y: pts.first.dy, tUs: BigInt.from(tUs += 50000));
        for (final p in pts.skip(1)) {
          core.pointerMove(id: id, x: p.dx, y: p.dy, tUs: BigInt.from(tUs += 16000));
        }
        core.pointerUp(id: id, tUs: BigInt.from(tUs += 16000));
        ref100k.update(core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)));
      }

      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      coreGesture([c.translate(-selR, -selR), c.translate(selR, selR)]);
      core.cloneSelection();
      final refCloneBytes = await _renderCpuFrame(
        ref100k,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: true,
      );

      final dragId = BigInt.from(++seq);
      core.pointerDown(id: dragId, x: c.dx, y: c.dy, tUs: BigInt.from(tUs += 50000));
      ref100k.update(core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)));
      for (var i = 1; i <= 5; i++) {
        core.pointerMove(id: dragId, x: c.dx + 4.0 * i, y: c.dy + 2.0 * i, tUs: BigInt.from(tUs += 16000));
        ref100k.update(core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)));
      }
      final refMidDragBytes = await _renderCpuFrame(
        ref100k,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: true,
      );

      core.pointerUp(id: dragId, tUs: BigInt.from(tUs += 16000));
      final refDropBytes = await _renderCpuFrame(
        ref100k,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: true,
      );

      core.cloneSelection();
      final refWholeCloneBytes = await _renderCpuFrame(
        ref100k,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: true,
      );

      core.restyleSelection(highlighter: false, color: 0xffc62828, merge: false);
      final refWholeCloneEditedBytes = await _renderCpuFrame(
        ref100k,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: true,
      );

      core.undo();
      core.undo();
      core.undo();
      core.undo();
      final refUndoneBytes = await _renderCpuFrame(
        ref100k,
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333)),
        size,
        ratio,
        selectionChrome: false,
      );
      ref100k.dispose();

      final cloneCmp = comparePixelBuffers(liveCloneBytes, refCloneBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final midDragCmp = comparePixelBuffers(liveMidDragBytes, refMidDragBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final dropFirstCmp = comparePixelBuffers(liveDropFirstBytes, refDropBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final dropFrame2Cmp = comparePixelBuffers(liveDropFrame2Bytes, refDropBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final dropSettledCmp = comparePixelBuffers(liveDropSettledBytes, refDropBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final wholeCloneCmp = comparePixelBuffers(liveWholeCloneBytes, refWholeCloneBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final wholeCloneEditedCmp = comparePixelBuffers(liveWholeCloneEditedBytes, refWholeCloneEditedBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);
      final undoneCmp = comparePixelBuffers(liveUndoneBytes, refUndoneBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi, maskedRects: chromeMasks);

      final dropUnmaskedCmp = comparePixelBuffers(liveDropSettledBytes, refDropBytes,
          width: physW, height: physH, pixelRatio: ratio, roi: roi);

      _verifyParity(cloneCmp, step: 'clone_100k', size: size, maxFar: 0.12, maxStray: 0.12);
      _verifyParity(midDragCmp, step: 'mid_drag_100k', size: size, maxFar: 0.12, maxStray: 0.12);
      _verifyParity(dropFirstCmp, step: 'drop_100k_first', size: size, maxFar: 0.12, maxStray: 0.12);
      _verifyParity(dropFrame2Cmp, step: 'drop_100k_frame2', size: size, maxFar: 0.10, maxStray: 0.10);
      _verifyParity(dropSettledCmp, step: 'drop_100k_settled', size: size, maxFar: 0.08, maxStray: 0.08);
      _verifyParity(wholeCloneCmp, step: 'whole_clone_100k_first', size: size, maxFar: 0.12, maxStray: 0.12);
      _verifyParity(wholeCloneEditedCmp, step: 'whole_clone_100k_edited', size: size, maxFar: 0.12, maxStray: 0.12);
      _verifyParity(undoneCmp, step: 'undone_100k', size: size, maxFar: 0.08, maxStray: 0.08);

      entry['drop_100k_handoff'] = {
        'selected_strokes': selected100k,
        'released_during_capture': releasedDuringCapture,
        'lifted_reused': reusedOnDrop,
        'changed_mesh_tiles': dropChangedMeshes,
        'whole_clone_reused': wholeCloneReused,
        'whole_clone_changed_meshes': wholeCloneChangedMeshes,
      };
      entry['clone_100k'] = {...cloneCmp.toJson(), 'ink_path': liveClonePath};
      entry['mid_drag_100k'] = {...midDragCmp.toJson(), 'ink_path': liveMidDragPath};
      entry['drop_100k_first'] = {...dropFirstCmp.toJson(), 'ink_path': liveDropFirstPath};
      entry['drop_100k_frame2'] = {...dropFrame2Cmp.toJson(), 'ink_path': liveDropFrame2Path};
      entry['drop_100k_settled'] = {...dropSettledCmp.toJson(), 'ink_path': liveDropSettledPath};
      entry['drop_100k_settled_unmasked'] = dropUnmaskedCmp.toJson();
      entry['whole_clone_100k_first'] = {...wholeCloneCmp.toJson(), 'ink_path': liveWholeClonePath};
      entry['whole_clone_100k_edited'] = {...wholeCloneEditedCmp.toJson(), 'ink_path': liveWholeCloneEditedPath};
      entry['undone_100k'] = {...undoneCmp.toJson(), 'ink_path': liveUndonePath};
    }
  });
}
