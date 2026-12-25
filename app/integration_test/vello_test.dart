import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

final _policy = RendererPolicy.fromEnvironment();
final forceCpu = !_policy.readbackPreferGpu;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  testWidgets(
    'dense real ink reaches the Vello presenter',
    (tester) async {
      for (final size in [
        const Size(375, 700),
        const Size(800, 700),
        const Size(1200, 700),
      ]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        core.frame(
          width: size.width,
          height: size.height,
          frameIntervalUs: BigInt.from(8333),
        );
        for (var n = 0; n < 128; n++) {
          final id = BigInt.from(n + 1);
          core.pointerDown(
            id: id,
            x: 125,
            y: 300 + n * 0.375,
            tUs: BigInt.from(n * 10000),
          );
          core.pointerMove(
            id: id,
            x: 225,
            y: 300 + n * 0.375,
            tUs: BigInt.from(n * 10000 + 4000),
          );
          core.pointerUp(id: id, tUs: BigInt.from(n * 10000 + 8000));
        }
        await tester.pumpWidget(
          Align(
            alignment: Alignment.topLeft,
            child: SizedBox.fromSize(size: size, child: const SpikeApp()),
          ),
        );
        final target = find.byWidgetPredicate(
          (w) => w is CustomPaint && w.painter is CanvasPainter,
        );
        await tester.pump();
        final painter =
            tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter.presenter as TilePictures;
        expect(tester.getSize(target), size);
        final cache = pictures.vello!;
        Future<void> settled(String step) async {
          for (var i = 0; i < 150 && (cache.ready == 0 || cache.moving || cache.debugPending > 0); i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          final draws = cache.debugDraws;
          coreChanged(tester);
          await tester.pump();
          expect(cache.ready, greaterThan(0), reason: '$step at $size');
          expect(cache.debugDraws, greaterThan(draws), reason: '$step at $size draws rasters');
          if (forceCpu) {
            expect((cache.preferGpu, cache.gpuTiles), (false, 0), reason: '$step at $size stays on the CPU');
          }
        }
        await settled('first ink');
        if (const bool.fromEnvironment('REQUIRE_GPU')) {
          expect(cache.gpuTiles, greaterThan(0));
        }
        final jobs = cache.debugJobs;
        for (var i = 0; i < 10; i++) {
          core.pan(dx: 4, dy: 2.5);
          coreChanged(tester);
          await tester.pump();
        }
        await settled('pan');
        expect(cache.debugJobs, jobs, reason: 'panning at $size reuses rasters');
        core.zoomAt(x: 215, y: 355, factor: 1.5);
        coreChanged(tester);
        await tester.pump();
        expect(cache.moving, isTrue);
        await settled('zoom');
        expect(cache.debugJobs, greaterThan(jobs), reason: 'a settled zoom at $size refines');
        core.zoomAt(x: 215, y: 355, factor: 8);
        coreChanged(tester);
        await tester.pump();
        await settled('deep zoom in cells');
        await tester.pumpWidget(const SizedBox.shrink());
        expect(cache.ready, 0);
      }
    },
    skip: _policy.directMode != DirectMode.off,
  );

  testWidgets(
    'pen colors, highlighters, live ink and erasure match vectors from Vello',
    (tester) async {
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: SizedBox.fromSize(size: size, child: const SpikeApp()),
        ));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as TilePictures;
        final cache = pictures.vello!;
        var t = 0;
        void stroke(double x0, double y0, double x1, double y1, {bool lift = true}) {
          final id = BigInt.from(++t);
          core.pointerDown(id: id, x: x0, y: y0, tUs: BigInt.from(t * 20000));
          for (var i = 1; i <= 4; i++) {
            core.pointerMove(id: id, x: x0 + (x1 - x0) * i / 4, y: y0 + (y1 - y0) * i / 4,
                tUs: BigInt.from(t * 20000 + i * 3000));
          }
          if (lift) core.pointerUp(id: id, tUs: BigInt.from(t * 20000 + 15000));
        }

        core.setTool(tool: core.Tool.draw);
        for (var n = 0; n < 192; n++) {
          core.setPenStyle(color: n.isEven ? 0xff1565c0 : 0xffc62828, widthPx: 2);
          stroke(110, 300 + n * 0.375, 230, 300 + n * 0.375);
        }
        core.setTool(tool: core.Tool.highlight);
        core.setHighlighterStyle(color: 0xfff5c518, widthPx: 20);
        stroke(115, 320, 225, 340);
        core.setHighlighterStyle(color: 0xffec407a, widthPx: 20);
        stroke(130, 310, 200, 360);
        core.setTool(tool: core.Tool.draw);
        core.setPenStyle(color: 0xff202020, widthPx: 3);
        stroke(115, 330, 225, 345);
        coreChanged(tester);
        Future<void> settled(String step) async {
          for (var i = 0; i < 150 && (cache.ready == 0 || cache.moving || cache.debugPending > 0); i++) {
            await tester.pump(const Duration(milliseconds: 50));
          }
          await tester.pump();
          expect(cache.ready, greaterThan(0), reason: '$step at $size');
          if (forceCpu) expect(cache.gpuTiles, 0, reason: '$step at $size stays on the CPU');
          if (const bool.fromEnvironment('REQUIRE_GPU')) expect(cache.gpuTiles, greaterThan(0));
        }

        Future<({int inside, double edges, int draws})> compare(String step) async {
          final result = await comparePaint(pictures, painter().frame, pictures.pixelRatio);
          expect(result.draws, greaterThan(0), reason: '$step at $size draws Vello rasters');
          expect(result.inside, 0, reason: '$step at $size differs from vectors away from edges');
          expect(result.edges, lessThan(0.15),
              reason: '$step at $size: the camera sits off the device grid, so snapped cells move edges');
          return result;
        }

        await settled('mixed ink');
        final layered = await compare('pens and highlighters');
        expect(layered.draws, greaterThanOrEqualTo(4), reason: 'pen and highlighter layers at $size');

        core.setPrediction(on_: true);
        core.setPenStyle(color: 0xff2e7d32, widthPx: 4);
        stroke(110, 380, 160, 360, lift: false);
        coreChanged(tester);
        await tester.pump();
        await compare('a moving live stroke');
        await tester.pump();
        await settled('a held live stroke');
        final held = await compare('a held live stroke');
        expect(held.draws, greaterThan(layered.draws), reason: 'the held live stroke comes from Vello at $size');
        core.pointerUp(id: BigInt.from(t), tUs: BigInt.from(t * 20000 + 15000));
        coreChanged(tester);
        await tester.pump();
        core.setPrediction(on_: false);

        final jobs = cache.debugJobs;
        core.setTool(tool: core.Tool.erasePart);
        stroke(160, 290, 175, 400);
        coreChanged(tester);
        await tester.pump();
        await settled('erased ink');
        expect(cache.debugJobs, greaterThan(jobs), reason: 'erasing at $size rasterizes the changed tile');
        await compare('erased ink');

        core.setTool(tool: core.Tool.draw);
        core.zoomAt(x: 170, y: 330, factor: 12);
        coreChanged(tester);
        await tester.pump();
        await settled('deep zoom');
        await compare('deep zoom');
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
    skip: _policy.directMode != DirectMode.off,
  );
}
