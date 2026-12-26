import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';

final _boundary = GlobalKey();

const _clear = Rect.fromLTRB(20, 345, 240, 520);

Future<ByteData> _screen(WidgetTester tester) async {
  final boundary = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
  final image = await boundary.toImage(pixelRatio: tester.view.devicePixelRatio);
  final bytes = (await image.toByteData())!;
  image.dispose();
  return bytes;
}

int _channelGap(int a, int b) {
  var most = 0;
  for (var shift = 8; shift < 32; shift += 8) {
    final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
    if (d > most) most = d;
  }
  return most;
}

Future<Map<String, Object?>> _compareToVectors(
  WidgetTester tester,
  TilePictures pictures,
  core.FrameOut frame,
  Size size, {
  required String step,
  double maxFarFraction = 0.05,
}) async {
  final ratio = tester.view.devicePixelRatio;
  final width = (size.width * ratio).round();
  final height = (size.height * ratio).round();
  final shown = await _screen(tester);
  final recorder = ui.PictureRecorder();
  pictures.paint(ui.Canvas(recorder)..scale(ratio), frame, selectionChrome: false);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final vector = (await image.toByteData())!;
  image.dispose();
  picture.dispose();

  final paper = vector.getUint32(0);
  var ink = 0, far = 0, stray = 0;
  for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
    for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
      final i = (y * width + x) * 4;
      final g = _channelGap(shown.getUint32(i), vector.getUint32(i));
      if (_channelGap(vector.getUint32(i), paper) > 64) {
        ink++;
        if (g > 64) far++;
      } else if (g > 64) {
        stray++;
      }
    }
  }
  expect(ink, greaterThan(500), reason: '$step at $size must show ink');
  expect(far / ink, lessThan(maxFarFraction),
      reason: '$step at $size: $far of $ink ink pixels differed from vectors');
  expect(stray, lessThan((ink * maxFarFraction).ceil() + 32),
      reason: '$step at $size: $stray stray pixels');
  return {'step': step, 'ink': ink, 'far': far, 'stray': stray};
}

Future<Map<String, Object?>> _captureMinimap(WidgetTester tester, Size size) async {
  final overlayFinder = find.byType(CanvasMinimapOverlay);
  expect(overlayFinder, findsOneWidget, reason: 'minimap overlay must be visible at $size');
  final overlay = tester.widget<CanvasMinimapOverlay>(overlayFinder);
  final aspect = CanvasMinimapOverlay.aspectForViewport(size.width, size.height, expanded: false);
  final fresh = core.minimapUpdate(aspect: aspect, knownInkRev: BigInt.zero).snapshot!;
  expect(overlay.snapshot.hasInk, fresh.hasInk, reason: 'minimap hasInk matches fresh snapshot at $size');
  expect(overlay.snapshot.strokes.length, fresh.strokes.length,
      reason: 'minimap stroke count matches fresh snapshot at $size');
  expect(overlay.snapshot.pins.length, fresh.pins.length,
      reason: 'minimap pin count matches fresh snapshot at $size');
  for (var i = 0; i < fresh.pins.length; i++) {
    expect((overlay.snapshot.pins[i].nx - fresh.pins[i].nx).abs(), lessThan(1e-3),
        reason: 'minimap pin[$i].nx matches fresh snapshot at $size');
    expect((overlay.snapshot.pins[i].ny - fresh.pins[i].ny).abs(), lessThan(1e-3),
        reason: 'minimap pin[$i].ny matches fresh snapshot at $size');
  }
  expect((overlay.snapshot.vpLeft - fresh.vpLeft).abs(), lessThan(1e-3), reason: 'minimap vpLeft matches at $size');
  expect((overlay.snapshot.vpTop - fresh.vpTop).abs(), lessThan(1e-3), reason: 'minimap vpTop matches at $size');
  expect((overlay.snapshot.vpRight - fresh.vpRight).abs(), lessThan(1e-3), reason: 'minimap vpRight matches at $size');
  expect((overlay.snapshot.vpBottom - fresh.vpBottom).abs(), lessThan(1e-3), reason: 'minimap vpBottom matches at $size');

  final boundary = tester.renderObjectList<RenderRepaintBoundary>(
    find.descendant(of: find.byKey(const ValueKey('minimap-surface')), matching: find.byType(RepaintBoundary)),
  ).first;
  final ratio = tester.view.devicePixelRatio;
  final img = await boundary.toImage(pixelRatio: ratio);
  final bytes = (await img.toByteData())!;
  final w = img.width, h = img.height;
  img.dispose();

  final paper = bytes.getUint32(0);
  var nonPaper = 0;
  for (var i = 0; i < bytes.lengthInBytes; i += 4) {
    if (_channelGap(bytes.getUint32(i), paper) > 32) nonPaper++;
  }
  expect(nonPaper, greaterThan(20), reason: 'minimap surface must paint visible ink and viewport box at $size');
  return {
    'width': w,
    'height': h,
    'strokes': overlay.snapshot.strokes.length,
    'non_paper_pixels': nonPaper,
    'bytes': bytes.buffer.asUint8List().toList(),
    'fresh': fresh,
    'paper_color': overlay.infinitePaperColor,
  };
}

Future<Map<String, Object?>> _verifyMinimapAgainstReference(
  WidgetTester tester,
  Size size,
  Map<String, Object?> live, {
  required String step,
}) async {
  final fresh = live['fresh']! as core.MinimapSnapshot;
  final liveBytes = live['bytes']! as List<int>;
  final ratio = tester.view.devicePixelRatio;
  final refKey = GlobalKey();
  await tester.pumpWidget(MaterialApp(
    home: Align(
      alignment: Alignment.topLeft,
      child: SizedBox.fromSize(
        size: size,
        child: Stack(children: [
          CanvasMinimapOverlay(
            key: refKey,
            viewportWidth: size.width,
            viewportHeight: size.height,
            corner: Alignment.bottomLeft,
            insets: EdgeInsets.zero,
            snapshot: fresh,
            infinitePaperColor: live['paper_color'] as int?,
            expanded: false,
            onBeginNavigation: () {},
            onJumpNormalized: (_, _) {},
            onEndNavigation: () {},
            onExpand: () {},
            onCollapse: () {},
            onFitAll: () {},
            onHome: () {},
            onJumpBookmark: (_) {},
          ),
        ]),
      ),
    ),
  ));
  await tester.pump();
  final boundary = tester.renderObjectList<RenderRepaintBoundary>(
    find.descendant(of: find.byKey(const ValueKey('minimap-surface')), matching: find.byType(RepaintBoundary)),
  ).first;
  final img = await boundary.toImage(pixelRatio: ratio);
  final refData = (await img.toByteData())!;
  img.dispose();
  final refBytes = refData.buffer.asUint8List();
  expect(liveBytes.length, refBytes.length, reason: '$step minimap dimensions match reference at $size');
  var diffPixels = 0;
  final totalPixels = liveBytes.length ~/ 4;
  for (var i = 0; i < liveBytes.length; i += 4) {
    final dr = (liveBytes[i] - refBytes[i]).abs();
    final dg = (liveBytes[i + 1] - refBytes[i + 1]).abs();
    final db = (liveBytes[i + 2] - refBytes[i + 2]).abs();
    if (dr > 16 || dg > 16 || db > 16) diffPixels++;
  }
  expect(diffPixels / totalPixels, lessThan(0.01),
      reason: '$step minimap pixels match fresh reference at $size ($diffPixels / $totalPixels differed)');
  return {
    'step': step,
    'total_pixels': totalPixels,
    'diff_pixels': diffPixels,
    'strokes': live['strokes'],
    'non_paper_pixels': live['non_paper_pixels'],
  };
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final outPath = Platform.environment['CANVELIS_PIXEL_OUT'];
  final exitWhenDone = Platform.environment['CANVELIS_BENCH_EXIT'] == '1';
  final results = <String, Object?>{};

  tearDownAll(() {
    if (outPath != null && outPath.isNotEmpty) {
      final f = File(outPath)..parent.createSync(recursive: true);
      f.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(results));
    }
    if (exitWhenDone) exit(0);
  });

  testWidgets(
    'real screen pixels match vectors during transformed pan, zoom, reversal, edits, clipped edges, and settle at 375/800/1200',
    (tester) async {
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.setTool(tool: core.Tool.draw);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        for (var n = 0; n < 64; n++) {
          final id = BigInt.from(n + 1);
          core.pointerDown(id: id, x: 70, y: 380 + n * 1.0, tUs: BigInt.from(n * 10000));
          core.pointerMove(id: id, x: 180, y: 380 + n * 1.0, tUs: BigInt.from(n * 10000 + 4000));
          core.pointerUp(id: id, tUs: BigInt.from(n * 10000 + 8000));
        }
        core.saveBookmark(name: 'Pin1');

        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(
            key: _boundary,
            child: SizedBox.fromSize(size: size, child: const SpikeApp()),
          ),
        ));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as TilePictures;
        final direct = pictures.vello! as DirectVelloTiles;

        Future<void> waitExact(String why) async {
          await tester.pump(const Duration(milliseconds: 8));
          for (var i = 0; i < 200 && !(direct.usedInLastPaint && (direct.texture?.exactCovering ?? false)); i++) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
            await tester.pump(const Duration(milliseconds: 20));
          }
          expect(direct.usedInLastPaint && (direct.texture?.exactCovering ?? false), isTrue,
              reason: '$why at $size');
        }

        await waitExact('initial settle');
        final texture = direct.texture!;
        final widthReport = <String, Object?>{
          'adapter': texture.adapter,
          'dpr': tester.view.devicePixelRatio,
        };
        widthReport['settled_initial'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'settled_initial', maxFarFraction: 0.02);

        core.pan(dx: 7.3, dy: -4.7);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        expect(direct.usedInLastPaint, isTrue, reason: 'transformed pan uses gpuDirect at $size');
        expect(texture.exactCovering, isFalse, reason: 'transformed pan is non-exact before settle at $size');
        widthReport['transformed_pan'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'transformed_pan', maxFarFraction: 0.08);
        final minimapWhilePanning = await _captureMinimap(tester, size);

        core.pan(dx: -7.3, dy: 4.7);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        expect(direct.usedInLastPaint, isTrue, reason: 'camera reversal uses gpuDirect at $size');
        widthReport['transformed_reversal'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'transformed_reversal', maxFarFraction: 0.08);

        core.zoomAt(x: 125, y: 410, factor: 1.2);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        expect(direct.usedInLastPaint, isTrue, reason: 'transformed zoom uses gpuDirect at $size');
        expect(texture.exactCovering, isFalse, reason: 'transformed zoom is non-exact before settle at $size');
        widthReport['transformed_zoom'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'transformed_zoom', maxFarFraction: 0.12);
        final minimapWhileZooming = await _captureMinimap(tester, size);

        await waitExact('settled after zoom');
        widthReport['settled_after_zoom'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'settled_after_zoom', maxFarFraction: 0.02);

        core.pan(dx: 5, dy: 3);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        for (var n = 0; n < 24; n++) {
          final id = BigInt.from(500 + n);
          core.pointerDown(id: id, x: 80, y: 460 + n * 1.0, tUs: BigInt.from((500 + n) * 10000));
          core.pointerMove(id: id, x: 190, y: 460 + n * 1.0, tUs: BigInt.from((500 + n) * 10000 + 4000));
          core.pointerUp(id: id, tUs: BigInt.from((500 + n) * 10000 + 8000));
        }
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        expect(texture.covering, isFalse, reason: 'mid-motion edit invalidates transform reuse at $size');
        await waitExact('settled after mid-motion edit');
        widthReport['settled_after_edit'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'settled_after_edit', maxFarFraction: 0.02);

        core.pan(dx: -120, dy: 0);
        coreChanged(tester);
        await waitExact('settled clipped edge');
        core.pan(dx: 120, dy: 0);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        expect(texture.kept?.left, closeTo(121, 1), reason: 'the revealed strip is drawn afresh at $size');
        widthReport['clipped_edge_pan'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'clipped_edge_pan', maxFarFraction: 0.02);
        core.pan(dx: -120, dy: 0);
        coreChanged(tester);
        await waitExact('settled clipped edge again');
        core.zoomAt(x: 187, y: 410, factor: 0.8);
        coreChanged(tester);
        await tester.pump(const Duration(milliseconds: 8));
        expect(texture.kept, isNotNull, reason: 'zooming out reveals the cut off ink at $size');
        widthReport['clipped_edge_zoom'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'clipped_edge_zoom', maxFarFraction: 0.12);
        await waitExact('settled after clipped edge');
        widthReport['settled_after_clipped_edge'] =
            await _compareToVectors(tester, pictures, painter().frame, size, step: 'settled_after_clipped_edge', maxFarFraction: 0.02);

        final liveMinimap = await _captureMinimap(tester, size);
        await texture.dispose();
        widthReport['minimap_while_panning'] =
            await _verifyMinimapAgainstReference(tester, size, minimapWhilePanning, step: 'while_panning');
        widthReport['minimap_while_zooming'] =
            await _verifyMinimapAgainstReference(tester, size, minimapWhileZooming, step: 'while_zooming');
        widthReport['minimap_reference_check'] =
            await _verifyMinimapAgainstReference(tester, size, liveMinimap, step: 'settled_after_edit_and_pan');

        results['${size.width.toInt()}px'] = widthReport;
        debugPrint('vello motion pixels + minimap ${size.width.toInt()}px adapter=${texture.adapter} ok');
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
      }
    },
    skip: const String.fromEnvironment('CANVELIS_VELLO_DIRECT') != 'force',
  );
}
