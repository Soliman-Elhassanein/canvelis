import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/file_store.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart' show VelloTiles;
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_benchmark_metrics.dart' show isSoftwareAdapter;
import 'vello_parity.dart';

const _clear = Rect.fromLTRB(20, 345, 220, 510);

String _fnv1aHex(Uint8List bytes) {
  var hash = 0xcbf29ce484222325;
  for (final b in bytes) {
    hash ^= b;
    hash = (hash * 0x100000001b3) & 0xffffffffffffffff;
  }
  return hash.toRadixString(16).padLeft(16, '0');
}

void _drawSyntheticStrokes({int count = 32, int startId = 1, double yBase = 365}) {
  for (var n = 0; n < count; n++) {
    final id = BigInt.from(startId + n);
    final y = yBase + n * 3.5;
    final t = BigInt.from((startId + n) * 10000);
    core.pointerDown(id: id, x: 45, y: y, tUs: t);
    core.pointerMove(id: id, x: 120, y: y + (n.isEven ? 3 : -3), tUs: t + BigInt.from(3000));
    core.pointerMove(id: id, x: 195, y: y, tUs: t + BigInt.from(6000));
    core.pointerUp(id: id, tUs: t + BigInt.from(9000));
  }
}

Future<({int inkPixels, int insideFarPixels, int farPixels, int strayPixels, int maxGap})> _compareRegion(
  WidgetTester tester,
  FlutterPresenter pictures,
  core.FrameOut frame,
  Size size, {
  GlobalKey? editBoundary,
}) async {
  final ratio = tester.view.devicePixelRatio;
  final width = (size.width * ratio).ceil();
  final height = (size.height * ratio).ceil();
  final ByteData shown;
  if (editBoundary == null) {
    shown = await screenPixels(ratio);
  } else {
    final boundary = editBoundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final capture = await boundary.toImage(pixelRatio: ratio);
    try {
      shown = (await capture.toByteData())!;
    } finally {
      capture.dispose();
    }
  }
  final recorder = ui.PictureRecorder();
  final reference = pictures.createExportPresenter(decoded: pictures.embeds)..viewport = size;
  try {
    reference.paintExportScreen(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio);
  } finally {
    reference.dispose();
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final vector = (await image.toByteData())!;
  image.dispose();
  picture.dispose();

  final paper = vector.getUint32(0);
  var ink = 0;
  var visible = 0;
  var edited = 0;
  var insideFar = 0;
  var far = 0;
  var stray = 0;
  var maxGap = 0;

  int gap(int a, int b) {
    var worst = 0;
    for (var shift = 8; shift < 32; shift += 8) {
      final d = (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs();
      if (d > worst) worst = d;
    }
    return worst;
  }

  final left = (_clear.left * ratio).round().clamp(0, width);
  final right = (_clear.right * ratio).round().clamp(0, width);
  final top = (_clear.top * ratio).round().clamp(0, height);
  final bottom = (_clear.bottom * ratio).round().clamp(0, height);

  bool isEdge(int x, int y, int center) {
    for (var dy = -1; dy <= 1; dy++) {
      for (var dx = -1; dx <= 1; dx++) {
        final nx = x + dx;
        final ny = y + dy;
        if (nx < 0 || ny < 0 || nx >= width || ny >= height) continue;
        if (gap(vector.getUint32((ny * width + nx) * 4), center) > 16) return true;
      }
    }
    return false;
  }

  for (var y = top; y < bottom; y++) {
    for (var x = left; x < right; x++) {
      final offset = (y * width + x) * 4;
      final s = shown.getUint32(offset);
      final v = vector.getUint32(offset);
      final vInk = gap(v, paper) > 64;
      final sInk = gap(s, paper) > 64;
      if (vInk) ink++;
      if (sInk && vInk) visible++;
      if (sInk && vInk && y >= 425 * ratio) edited++;
      if (!vInk && sInk && !isEdge(x, y, v)) stray++;
      final diff = gap(s, v);
      if (diff > maxGap) maxGap = diff;
      if (diff > 24) {
        far++;
        if (!isEdge(x, y, v)) insideFar++;
      }
    }
  }
  expect(visible, greaterThan(500), reason: 'displayed ink overlaps the reference at $size');
  if (editBoundary != null) expect(edited, greaterThan(0), reason: 'the five new strokes are visible');
  expect(insideFar, 0, reason: 'interior pixels match at $size');
  expect(stray, 0, reason: 'no stray interior ink at $size');
  return (inkPixels: ink, insideFarPixels: insideFar, farPixels: far, strayPixels: stray, maxGap: maxGap);
}

Future<void> _disposeTexture(WidgetTester tester, VelloTexture texture) async {
  await texture.dispose();
  expect(texture.targetId, isNull);
  for (var i = 0; i < 40; i++) {
    await tester.pump(const Duration(milliseconds: 20));
    final stats = await texture.globalStats();
    if (stats['activeTargets'] == 0 && stats['pendingImports'] == 0) {
      expect(stats['collectedImports'], stats['retiredImports']);
      return;
    }
  }
  fail('Texture resources still live after disposal: ${await texture.globalStats()}');
}

List<List<num>> _savedInk() => [
  for (final stroke in core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes)
    [stroke.color, stroke.widthNorm, ...stroke.points],
];

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final policy = RendererPolicy.fromEnvironment();
  final expectFallback = Platform.environment['CANVELIS_EXPECT_FALLBACK'] == '1' ||
      const String.fromEnvironment('CANVELIS_EXPECT_FALLBACK') == '1';
  final outPath = Platform.environment['CANVELIS_ROLLOUT_OUT'];
  final exitWhenDone = Platform.environment['CANVELIS_ROLLOUT_EXIT'] == '1';

  final report = <String, Object?>{
    'platform': Platform.operatingSystem,
    'policy': {
      'direct_mode': policy.directMode.name,
      'readback_prefer_gpu': policy.readbackPreferGpu,
      'compose_enabled': policy.composeEnabled,
      'compose_prefer_gpu': policy.composePreferGpu,
      'mode_name': policy.modeName,
    },
    'expect_fallback': expectFallback,
    'env': {
      'VK_DRIVER_FILES': Platform.environment['VK_DRIVER_FILES'],
      '__EGL_VENDOR_LIBRARY_FILENAMES': Platform.environment['__EGL_VENDOR_LIBRARY_FILENAMES'],
      'LIBGL_ALWAYS_SOFTWARE': Platform.environment['LIBGL_ALWAYS_SOFTWARE'],
    },
  };

  void writeReport() {
    if (outPath == null || outPath.isEmpty) return;
    final file = File(outPath);
    file.parent.createSync(recursive: true);
    file.writeAsStringSync(const JsonEncoder.withIndent('  ').convert(report));
  }

  tearDownAll(() {
    writeReport();
    binding.reportData = report;
    if (exitWhenDone) exit(0);
  });

  testWidgets('rollout activation, 375/800/1200 pixels, recovery, pressure, cnvl roundtrip and export parity',
      (tester) async {
    final reportedErrors = <FlutterErrorDetails>[];
    final previousError = FlutterError.onError;
    FlutterError.onError = reportedErrors.add;

    try {
      if (expectFallback) expect(policy.directMode, DirectMode.on);
      Future<void> loseTarget(int id, Future<void> Function() repaint) async {
        final start = reportedErrors.length;
        await core.velloDirectClose(target: id);
        await repaint();
        if (policy.directMode == DirectMode.force) {
          final loss = reportedErrors.skip(start).single;
          expect(loss.library, 'vello texture');
          expect(loss.exception, isA<DirectUnavailable>());
          reportedErrors.removeAt(start);
        }
        expect(reportedErrors, isEmpty);
      }

      final viewports = <String, Object?>{};
      report['viewports'] = viewports;

      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        _drawSyntheticStrokes(count: 32, startId: 1);

        await tester.pumpWidget(appAt(size));
        final first = canvasPainter(tester);
        await _compareRegion(tester, first.presenter as FlutterPresenter, first.frame, size);
        await tester.pump();

        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        expect(target, findsOneWidget);
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as FlutterPresenter;

        if (policy.directMode == DirectMode.off) {
          final vello = pictures.vello!;
          expect(vello, isNot(isA<DirectVelloTiles>()));
          for (var i = 0; i < 120 && (vello.ready == 0 || vello.moving || vello.debugPending > 0); i++) {
            await tester.pump(const Duration(milliseconds: 25));
          }
          await tester.pump();
          expect(vello.ready, greaterThan(0), reason: 'Vello readback renders tiles at $size');
          if (!policy.readbackPreferGpu) {
            expect(vello.gpuTiles, 0, reason: 'explicit CPU mode stays on Vello CPU at $size');
            expect(vello.activePath, VelloPresentationPath.cpuReadback);
          } else {
            expect(vello.activePath, anyOf(VelloPresentationPath.gpuReadback, VelloPresentationPath.cpuReadback));
          }
          final px = await _compareRegion(tester, pictures, painter().frame, size);
          expect(px.inkPixels, greaterThan(500), reason: 'Vello readback renders visible ink at $size');
          expect(px.insideFarPixels, 0,
              reason: 'Vello readback interior pixels match Vello CPU at $size: inside=${px.insideFarPixels} far=${px.farPixels}');
          expect(px.strayPixels, 0, reason: 'Vello readback has no stray interior ink at $size');
          viewports['${size.width.toInt()}x${size.height.toInt()}'] = {
            'path': vello.activePath.name,
            'ink_path': pictures.lastInkPath.name,
            'ready': vello.ready,
            'gpu_tiles': vello.gpuTiles,
            'ink_pixels': px.inkPixels,
            'inside_far_pixels': px.insideFarPixels,
            'far_pixels': px.farPixels,
            'stray_pixels': px.strayPixels,
          };
          await tester.pumpWidget(const SizedBox.shrink());
          continue;
        }

        final direct = pictures.vello! as DirectVelloTiles;
        final texture = direct.texture!;

        if (expectFallback) {
          for (var i = 0; i < 60 && texture.failure == null && !direct.usedInLastPaint; i++) {
            await tester.pump(const Duration(milliseconds: 25));
          }
          for (var i = 0; i < 80 && direct.ready == 0; i++) {
            await tester.pump(const Duration(milliseconds: 25));
          }
          await tester.pump(const Duration(milliseconds: 100));
          expect(texture.opened, isFalse, reason: 'fallback env must not open direct');
          expect(texture.failure, isNotNull);
          if (Platform.isLinux && Platform.environment['VK_DRIVER_FILES'] == '/dev/null') {
            expect(texture.failure, contains('no Vulkan adapter'));
          }
          expect(direct.gpuTiles, 0);
          expect(direct.usedInLastPaint, isFalse);
          expect(texture.recoveries, 0, reason: 'permanent fallback must not enter recovery retry loop');
          expect(direct.ready, greaterThan(0), reason: 'software Vello CPU fallback renders tiles at $size');
          expect(direct.activePath, isNot(VelloPresentationPath.gpuDirect));
          final px = await _compareRegion(tester, pictures, painter().frame, size);
          expect(px.inkPixels, greaterThan(500), reason: 'fallback keeps visible ink at $size');
          expect(px.insideFarPixels, 0,
              reason: 'fallback interior pixels match Vello CPU at $size: inside=${px.insideFarPixels} far=${px.farPixels}');
          expect(px.strayPixels, 0, reason: 'fallback has no stray interior ink at $size');
          viewports['${size.width.toInt()}x${size.height.toInt()}'] = {
            'path': direct.activePath.name,
            'ink_path': pictures.lastInkPath.name,
            'failure': texture.failure,
            'recoveries': texture.recoveries,
            'ready': direct.ready,
            'ink_pixels': px.inkPixels,
            'inside_far_pixels': px.insideFarPixels,
            'far_pixels': px.farPixels,
            'stray_pixels': px.strayPixels,
          };
          await _disposeTexture(tester, texture);
          await tester.pumpWidget(const SizedBox.shrink());
          continue;
        }

        for (var i = 0; i < 120 && !direct.usedInLastPaint && texture.failure == null; i++) {
          await tester.pump(const Duration(milliseconds: 25));
        }
        expect(texture.failure, isNull, reason: 'direct presentation should open on ${Platform.operatingSystem}');
        expect(texture.opened, isTrue);
        expect(texture.adapter, isNotNull);
        expect(texture.adapter!.toLowerCase(), isNot(contains('llvmpipe')));
        expect(texture.adapter!.trim(), isNotEmpty);
        expect(isSoftwareAdapter(texture.adapter), isFalse);
        expect(direct.usedInLastPaint, isTrue);
        expect(direct.activePath, anyOf(VelloPresentationPath.gpuDirect, VelloPresentationPath.mixed));
        final stats = await texture.platformStats();
        expect(stats['failure'], anyOf(null, ''));
        expect(stats['presented'], greaterThan(0));

        final px = await _compareRegion(tester, pictures, painter().frame, size);
        expect(px.inkPixels, greaterThan(500), reason: 'direct renders visible ink at $size');
        expect(px.insideFarPixels, 0,
            reason: 'direct interior pixels match Vello CPU at $size: inside=${px.insideFarPixels} far=${px.farPixels}');
        expect(px.strayPixels, 0, reason: 'direct has no stray interior ink at $size');

        viewports['${size.width.toInt()}x${size.height.toInt()}'] = {
          'adapter': texture.adapter,
          'path': direct.activePath.name,
          'presented': stats['presented'],
          'rendered': texture.rendered,
          'ink_pixels': px.inkPixels,
          'inside_far_pixels': px.insideFarPixels,
          'far_pixels': px.farPixels,
          'stray_pixels': px.strayPixels,
          'max_gap': px.maxGap,
        };

        if (size.width == 800) {
          final beforeId = texture.targetId!;
          await loseTarget(beforeId, () async {
            core.pan(dx: 8, dy: 4);
            coreChanged(tester);
            await tester.pump(const Duration(milliseconds: 50));
            await _compareRegion(tester, pictures, painter().frame, size);
            for (var i = 0; i < 160 && (texture.recoveries == 0 || !texture.opened || !direct.usedInLastPaint); i++) {
              await tester.pump(const Duration(milliseconds: 25));
            }
          });
          expect(texture.recoveries, greaterThanOrEqualTo(1));
          expect(texture.opened, isTrue);
          expect(texture.targetId, isNot(beforeId));
          expect(direct.usedInLastPaint, isTrue);
          final afterRecovery = await _compareRegion(tester, pictures, painter().frame, size);
          expect(afterRecovery.inkPixels, greaterThan(500));

          report['device_loss_recovery'] = {
            'before_target_id': beforeId,
            'after_target_id': texture.targetId,
            'recoveries': texture.recoveries,
            'ink_pixels': afterRecovery.inkPixels,
          };

          direct.relieve();
          await tester.pump(const Duration(milliseconds: 50));
          expect(texture.opened, isFalse);
          expect(direct.usedInLastPaint, isFalse);
          final underPressure = await _compareRegion(tester, pictures, painter().frame, size);
          expect(underPressure.inkPixels, greaterThan(500));
          report['pressure_and_dispose'] = {
            'opened_after_relieve': texture.opened,
            'fallback_path': direct.activePath.name,
            'ink_pixels_under_pressure': underPressure.inkPixels,
          };
        }

        await _disposeTexture(tester, texture);
        await tester.pumpWidget(const SizedBox.shrink());
      }

      final tempDir = Directory.systemTemp.createTempSync('canvelis_rollout_');
      try {
        final cnvlPath = '${tempDir.path}/synthetic_seed.cnvl';
        final journalDir = '${tempDir.path}/journal';

        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(width: 800, height: 700, frameIntervalUs: BigInt.from(8333));
        _drawSyntheticStrokes(count: 10, startId: 100);
        final initialBytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
        File(cnvlPath).writeAsBytesSync(initialBytes);

        final session = FileStore(journalDirectory: journalDir);
        expect(await session.openPath(cnvlPath), CanvasOpenResult.opened);
        expect(core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length, 10);

        const size = Size(800, 700);
        final editBoundary = GlobalKey();
        await tester.pumpWidget(OverflowBox(
          alignment: Alignment.topLeft,
          minWidth: 800,
          maxWidth: 800,
          minHeight: 700,
          maxHeight: 700,
          child: RepaintBoundary(
            key: editBoundary,
            child: SpikeApp(autosave: session.autosave, canvasPath: cnvlPath),
          ),
        ));
        await tester.pump(const Duration(milliseconds: 50));

        final tiles = (canvasPainter(tester).presenter as FlutterPresenter).vello!;
        final direct = tiles is DirectVelloTiles ? tiles : null;
        final texture = direct?.texture;
        final hardware = policy.directMode != DirectMode.off && !expectFallback;

        Future<void> checkEdits() async {
          final painter = canvasPainter(tester);
          await _compareRegion(tester, painter.presenter as FlutterPresenter, painter.frame, size,
              editBoundary: editBoundary);
        }

        Future<void> waitForInk(VelloTiles current) async {
          final layer = current is DirectVelloTiles ? current : null;
          final active = layer?.texture;
          await pumpUntil(
            tester,
            () => hardware
                ? active!.opened && layer!.usedInLastPaint && active.exactCovering
                : current.ready > 0 && !current.moving && current.debugPending == 0,
            waitingFor: 'committed ink on ${policy.modeName}',
          );
          if (hardware) {
            final stats = await active!.platformStats();
            expect(active.adapter!.trim(), isNotEmpty);
            expect(isSoftwareAdapter(active.adapter), isFalse);
            expect(stats['failure'], anyOf(null, ''));
            expect(stats['presented'], greaterThan(0));
            expect(stats['activeTargets'], 1);
          } else if (expectFallback) {
            expect(active!.failure, isNotNull);
            expect(active.recoveries, 0);
            expect(active.targetId, isNull);
            expect(current.gpuTiles, 0);
          }
        }

        await waitForInk(tiles);
        final original = texture?.targetId;
        _drawSyntheticStrokes(count: 5, startId: 200, yBase: 430);
        session.autosave!.edited();
        expect(session.hasUnsavedChanges, isTrue);
        final edited = _savedInk();
        expect(edited, hasLength(15));
        if (hardware) {
          await loseTarget(original!, () async {
            coreChanged(tester);
            await tester.pump();
            await checkEdits();
            await pumpUntil(
              tester,
              () => texture!.targetId != original && texture.opened,
              waitingFor: 'a replacement target after editing',
            );
            await waitForInk(tiles);
            await checkEdits();
          });
          expect(texture!.recoveries, greaterThan(0));
          expect(_savedInk(), edited);
        }

        final beforePause = texture?.targetId;
        binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        try {
          binding.handleMemoryPressure();
          if (texture != null) {
            await texture.flushCloses();
            expect(texture.targetId, isNull);
            expect((await texture.globalStats())['activeTargets'], 0);
          }
        } finally {
          binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        }
        coreChanged(tester);
        await tester.pump();
        await checkEdits();
        await session.flush();
        expect(session.hasUnsavedChanges, isFalse);
        await tester.pump(const Duration(milliseconds: 50));
        await waitForInk(tiles);
        await checkEdits();
        if (hardware) expect(texture!.targetId, isNot(beforePause));
        expect(_savedInk(), edited);
        report['pending_edit_recovery'] = {
          'initial_target': original,
          'before_pause': beforePause,
          'after_resume': texture?.targetId,
          'path': tiles.activePath.name,
          'strokes': edited.length,
        };

        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        final painter = tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final screenPngBytes = await screenPng(painter.presenter as FlutterPresenter, painter.frame, const Size(800, 700));
        expect(screenPngBytes, isNotEmpty);

        final snapshot = core.exportSnapshot(viewportW: 800, viewportH: 700);
        final exporter = CanvasExport(
          snapshot: snapshot,
          pages: false,
          overlap: HighlighterOverlap.blend,
          screenPng: null,
        );
        final pdfBytes = await exporter.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.wholeCanvas));
        final svgBytes = await exporter.bytes(const ExportChoice(ExportFormat.svg, ExportRange.wholeCanvas));
        final pngBytes = await exporter.bytes(const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas));
        expect(String.fromCharCodes(pdfBytes.take(8)), startsWith('%PDF-1.4'));
        expect(String.fromCharCodes(svgBytes.take(64)), contains('<svg'));
        expect(pngBytes, isNotEmpty);

        if (texture != null) await _disposeTexture(tester, texture);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();

        core.loadScene(seed: BigInt.zero, strokes: 0);
        final reopened = FileStore(journalDirectory: journalDir);
        expect(await reopened.openPath(cnvlPath), CanvasOpenResult.opened);
        core.frame(width: 800, height: 700, frameIntervalUs: BigInt.from(8333));
        expect(core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length, 15);
        expect(_savedInk(), edited);
        await tester.pumpWidget(appAt(size));
        final pictures = canvasPainter(tester).presenter as FlutterPresenter;
        await _compareRegion(tester, pictures, canvasPainter(tester).frame, size);
        final restored = pictures.vello!;
        await waitForInk(restored);
        await tester.pump();
        await _compareRegion(tester, pictures, canvasPainter(tester).frame, size);
        if (restored is DirectVelloTiles) {
          await _disposeTexture(tester, restored.texture!);
        }
        await tester.pumpWidget(const SizedBox.shrink());

        report['cnvl_roundtrip_and_export'] = {
          'initial_strokes': 10,
          'reopened_strokes': core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes.length,
          'screen_png_bytes': screenPngBytes.length,
          'screen_png_fnv1a': _fnv1aHex(screenPngBytes),
          'export_png_bytes': pngBytes.length,
          'export_png_fnv1a': _fnv1aHex(pngBytes),
          'export_svg_bytes': svgBytes.length,
          'export_svg_fnv1a': _fnv1aHex(svgBytes),
          'export_pdf_bytes': pdfBytes.length,
        };
      } finally {
        tempDir.deleteSync(recursive: true);
      }

      expect(reportedErrors, isEmpty, reason: 'no unexpected FlutterErrors: $reportedErrors');
      report['passed'] = true;
    } finally {
      FlutterError.onError = previousError;
    }
  });
}
