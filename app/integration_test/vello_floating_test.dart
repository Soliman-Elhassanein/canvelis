import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/paper_painter.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/embeds/floating_layer.dart' show floatingRectOf;
import 'package:canvelis/export/export_runner.dart' show screenPng;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pictures.dart';
import '../test/support/pump.dart';
import 'vello_ink_diagnostics.dart';
import 'vello_parity.dart';

final _policy = RendererPolicy.fromEnvironment();
final _forceCpu = !_policy.composePreferGpu;
const _requireGpu = bool.fromEnvironment('REQUIRE_GPU');
final _direct = _policy.directMode;

double _gaussianCoverage(RRect cast, Offset center, double sigma) {
  var covered = 0.0, total = 0.0;
  for (var y = -80; y < 80; y++) {
    for (var x = -80; x < 80; x++) {
      final delta = Offset(x + 0.5, y + 0.5) / 16;
      final weight = math.exp(-delta.distanceSquared / 2);
      total += weight;
      if (cast.contains(center + delta * sigma)) covered += weight;
    }
  }
  return 255 * covered / total;
}

Future<void> _inspectShadow(FlutterPresenter pictures, RRect card, int x, int y) async {
  final size = pictures.viewport;
  final ratio = pictures.pixelRatio;
  final width = (size.width * ratio).round();
  final center = Offset(x + 0.5, y + 0.5) / ratio;
  final composer = pictures.composer!;
  final index = (y * width + x) * 4;
  for (final shadow in pictures.embeds.theme.pillShadows) {
    final cast = card.inflate(shadow.spreadRadius).shift(shadow.offset);
    final edgeX = math.min(width - 1, ((cast.right + shadow.blurSigma) * ratio).floor());
    final edgeY = (cast.center.dy * ratio).floor();
    final edge = Offset(edgeX + 0.5, edgeY + 0.5) / ratio;
    final edgeIndex = (edgeY * width + edgeX) * 4;
    for (final opaque in [true, false]) {
      final layer = opaque ? shadow.copyWith(color: const Color(0xFFFFFFFF)) : shadow;
      final recorder = ui.PictureRecorder();
      Canvas(recorder)
        ..scale(ratio)
        ..clipPath(ui.Path()
          ..fillType = ui.PathFillType.evenOdd
          ..addRect(Offset.zero & size)
          ..addRRect(card))
        ..drawRRect(cast, layer.toPaint());
      final flutter = (await picturePixels(recorder.endRecording(), size, ratio)).buffer.asUint8List();
      final recording = VelloCanvas(size, ratio, composer.idOf)..drawCardShadow(card, layer);
      final raster = await composer.compositor.compose(recording.finish()!);
      if (raster == null) {
        debugPrint('Shadow probe unavailable at ($x,$y)');
        return;
      }
      final actual = (await raster.image.toByteData().whenComplete(raster.image.dispose))!.buffer.asUint8List();
      final mask = opaque ? 'Gaussian alpha at corner=${_gaussianCoverage(cast, center, layer.blurSigma)} '
          'at straight edge=${_gaussianCoverage(cast, edge, layer.blurSigma)}' : 'premultiplied layer';
      debugPrint('Shadow gpu=${raster.gpu} sigma=${layer.blurSigma} color=${layer.color} $mask '
          '${pixelDetail(flutter, actual, width, index)} edge ${pixelDetail(flutter, actual, width, edgeIndex)}');
    }
  }
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'Vello draws floating pictures in the running app, through pinning, moves, sizes and windows',
    (tester) async {
      final quarters = await quartersPng(0x80FDD835);
      final band = await bandPng();
      final failures = <String>[];
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.infinite,
            infiniteZoom: true).toNewCanvasConfig());
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        final ids = await addImages([quarters, band], (size.width / 2, 380));
        core.setTool(tool: core.Tool.draw);
        core.setPenStyle(color: 0xff1565c0, widthPx: 3);
        for (var n = 0; n < 12; n++) {
          inkLine(size.width / 2 - 120, 330 + n * 8, size.width / 2 + 120, 340 + n * 8);
        }
        await tester.pumpWidget(appAt(size));
        await tester.pump();
        CanvasPainter painter() => canvasPainter(tester);
        final pictures = painter().presenter as FlutterPresenter;
        final VelloComposer composer = pictures.composer!;
        final ratio = pictures.pixelRatio;
        final where = 'at ${size.width.toInt()}';

        Future<void> settled(String step, {int windows = 0}) async {
          for (var i = 0; i < 300; i++) {
            final (canvas, window) = (composer.composedFrames, composer.windowFrames);
            coreChanged(tester);
            await tester.pump(const Duration(milliseconds: 20));
            if (composer.composedFrames > canvas && composer.windowFrames >= window + windows && !composer.pending) {
              break;
            }
          }
          final (canvas, window) = (composer.composedFrames, composer.windowFrames);
          coreChanged(tester);
          await tester.pump();
          expect(composer.composedFrames, greaterThan(canvas), reason: '$step, $where: Vello drew the canvas');
          expect(composer.windowFrames - window, windows, reason: '$step, $where: floating pictures Vello drew');
          expect(composer.refusal, isNull, reason: '$step, $where');
        }

        Future<void> canvasMatches(String step) async {
          if (_direct != DirectMode.off) {
            final direct = pictures.vello! as DirectVelloTiles;
            for (var i = 0; i < 200 && !direct.usedInLastPaint; i++) {
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(direct.usedInLastPaint, isTrue, reason: '$step, $where: the texture shows the ink');
            return;
          }
          final result = await inspectInk(pictures, painter().frame, '$step, $where');
          expect(result.inside, 0, reason: '$step, $where: canvas pixels away from edges that differ from vectors');
          expect(result.edges, lessThan(0.15), reason: '$step, $where');
        }

        int open() => painter().frame.floatingEmbeds.where((e) => e.state == core.FloatingState.open).length;

        Future<ByteData> floatingReference(int id, Rect rect) async {
          final embed = painter().frame.floatingEmbeds.firstWhere((e) => e.id == id);
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder)
            ..scale(ratio)
            ..translate(rect.left, rect.top)
            ..drawRect(Offset.zero & rect.size, Paint()..color = const Color(0xFFFFFFFF));
          pictures.embeds.paint(canvas, Offset.zero & rect.size, embed.assetId, damaged: false, pixelRatio: ratio);
          return picturePixels(recorder.endRecording(), size, ratio);
        }

        Future<void> inspectPinnedBase(String step, core.FrameOut frame, int id, Uint8List reference, Uint8List screen) async {
          final embed = frame.pinned.firstWhere((e) => e.id == id);
          final card = embed.card;
          final rect = card.outerRect;
          final width = (size.width * ratio).round();
          void draw(Canvas canvas) {
            if (frame.infinitePaper case final paper?) paintInfinitePaper(canvas, size, paper, frame.infinitePattern);
            paintCardShadow(canvas, card, size, pictures.embeds.theme);
            canvas.save();
            canvas.clipRRect(card);
            pictures.embeds.paint(canvas, rect, embed.assetId, damaged: embed.damaged, pixelRatio: ratio);
            canvas.restore();
          }

          final recorder = ui.PictureRecorder();
          draw(Canvas(recorder)..scale(ratio));
          final recording = VelloCanvas(size, ratio, composer.idOf);
          draw(recording);
          final scene = recording.finish();
          final base = (await picturePixels(recorder.endRecording(), size, ratio)).buffer.asUint8List();
          final raster = scene == null ? null : await composer.compositor.compose(scene);
          if (raster == null) {
            debugPrint('$step, $where: pinned base unavailable ${recording.refused}');
            return;
          }
          final actual = (await raster.image.toByteData().whenComplete(raster.image.dispose))!.buffer.asUint8List();
          final inner = rect.deflate(8);
          var baseFar = 0, screenFar = 0, matchingBase = 0;
          String? first, outside;
          (int, int)? shadowPixel;
          for (var y = (rect.top * ratio).floor(); y < (rect.bottom * ratio).ceil(); y++) {
            for (var x = (rect.left * ratio).floor(); x < (rect.right * ratio).ceil(); x++) {
              final i = (y * width + x) * 4;
              int gap(Uint8List a, Uint8List b) => math.max((a[i] - b[i]).abs(),
                  math.max((a[i + 1] - b[i + 1]).abs(), (a[i + 2] - b[i + 2]).abs()));
              final baseGap = gap(base, actual);
              if (baseGap > 3 && !card.contains(Offset((x + 0.5) / ratio, (y + 0.5) / ratio))) {
                if (gap(reference, base) == 0 && gap(screen, actual) == 0) {
                  outside ??= pixelDetail(base, actual, width, i);
                }
                final spread = [
                  for (var dy = -1; dy <= 1; dy++)
                    for (var dx = -1; dx <= 1; dx++)
                      if (x + dx >= 0 && x + dx < width && y + dy >= 0 && y + dy < base.length ~/ 4 ~/ width)
                        for (var c = 0; c < 4; c++) (base[i + c] - base[i + (dy * width + dx) * 4 + c]).abs(),
                ].reduce(math.max);
                if (spread <= 8 && shadowPixel == null) {
                  shadowPixel = (x, y);
                  debugPrint('$step, $where: isolated exterior shadow ${pixelDetail(base, actual, width, i)} spread=$spread');
                }
              }
              if (x < (inner.left * ratio).ceil() || x >= (inner.right * ratio).floor() ||
                  y < (inner.top * ratio).ceil() || y >= (inner.bottom * ratio).floor()) {
                continue;
              }
              if (baseGap > 24) baseFar++;
              if (gap(reference, screen) <= 24) continue;
              screenFar++;
              if (baseGap <= 3) matchingBase++;
              first ??= 'screen ${pixelDetail(reference, screen, width, i)} base ${pixelDetail(base, actual, width, i)}';
            }
          }
          debugPrint('$step, $where: isolated pinned base gpu=${raster.gpu} inkFrom=${embed.inkFrom} '
              'baseFar=$baseFar screenFar=$screenFar screenFarWithMatchingBase=$matchingBase first=$first '
              'reproduced outside rounded clip gap >3: $outside base parity=${comparePixels(base, actual, width)}');
          if (shadowPixel case (final x, final y)) await _inspectShadow(pictures, card, x, y);
        }

        Future<void> windowMatches(String step, int id, {bool recheck = true, Rect? expected, bool pinned = false}) async {
          final frame = painter().frame;
          final rect = pinned ? frame.pinned.firstWhere((e) => e.id == id).pictureRect
              : tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
          if (expected != null) expect(rect, expected, reason: '$step, $where: picture placement');
          final screen = (await screenPixels(ratio)).buffer.asUint8List();
          final width = (size.width * ratio).round();
          final reference = pinned ? await shot(pictures, frame, ratio, vello: false)
              : (await floatingReference(id, rect)).buffer.asUint8List();
          final inner = rect.deflate(8);
          final controls = [
            for (final mark in [
              ...find.byKey(const ValueKey('floating-resize')).evaluate(),
              ...find.byKey(const ValueKey('floating-scale')).evaluate(),
            ])
              if (mark.renderObject case final RenderBox box)
                (box.localToGlobal(Offset.zero) & box.size).inflate(2),
          ];
          var count = 0, far = 0, worst = 0;
          String? first;
          for (var y = (inner.top * ratio).ceil(); y < (inner.bottom * ratio).floor(); y++) {
            for (var x = (inner.left * ratio).ceil(); x < (inner.right * ratio).floor(); x++) {
              if (controls.any((r) => r.contains(Offset(x / ratio, y / ratio)))) continue;
              final i = (y * width + x) * 4;
              var most = 0;
              for (var c = 0; c < 3; c++) {
                most = math.max(most, (screen[i + c] - reference[i + c]).abs());
              }
              count++;
              if (most > 24) {
                first ??= '${pixelDetail(reference, screen, width, i)} gap=$most '
                    'local=(${x / ratio - rect.left},${y / ratio - rect.top})';
                worst = math.max(worst, most);
                far++;
              }
            }
          }
          expect(count, greaterThan(1000), reason: '$step, $where');
          final evidence = '$step, $where: $far of $count picture pixels differ from Flutter '
              'ratio=$ratio rect=(${rect.left},${rect.top},${rect.width},${rect.height}) '
              'first RGB gap >24: $first max=$worst pending=${composer.pending}';
          debugPrint(evidence);
          if (pinned && recheck) await inspectPinnedBase(step, frame, id, reference, screen);
          if (far / count >= 0.005) {
            failures.add('Expected <0.005, observed ${far / count}: $evidence');
            if (recheck) {
              await settled('$step recheck', windows: open());
              await windowMatches('$step after settling again', id, recheck: false, expected: expected, pinned: pinned);
            }
          }
        }

        await settled('first view');
        await canvasMatches('first view');

        expect(core.floatEmbed(id: ids[0]), isTrue);
        await settled('floated', windows: 1);
        await canvasMatches('floated: the canvas without the picture');
        await windowMatches('floated', ids[0]);
        if (_requireGpu) expect(composer.windowGpuFrames, greaterThan(0), reason: '$where: the GPU drew it');
        if (_forceCpu) expect(composer.windowGpuFrames, 0, reason: '$where: the CPU drew it');

        final floating = painter().frame.floatingEmbeds.single;
        final beforeMove = tester.getRect(find.byKey(ValueKey('floating-picture-${floating.id}')));
        var rect = floatingRectOf(floating);
        final jobs = composer.jobs;
        final drawn = composer.windowFrames;
        expect(core.moveFloatingEmbed(id: floating.id, rect: [rect.left + 14, rect.top + 9, rect.width, rect.height],
            commit: true), isTrue);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        expect(composer.windowFrames, greaterThan(drawn), reason: '$where: the moved picture shows its Vello view');
        expect(composer.jobs, jobs, reason: '$where: a move renders neither the canvas nor the picture again');
        final moved = beforeMove.shift(const Offset(14, 9));
        await windowMatches('moved', ids[0], expected: moved);

        expect(core.moveFloatingEmbed(id: floating.id,
            rect: [rect.left + 14, rect.top + 9, rect.width * 2, rect.height * 2], commit: true), isTrue);
        final resized = (rect.topLeft + const Offset(14, 9)) & (rect.size * 2);
        coreChanged(tester);
        await tester.pump();
        await windowMatches('resized first frame', ids[0], expected: resized, recheck: false);
        await settled('resized', windows: 1);
        expect(composer.jobs, greaterThan(jobs), reason: '$where: a new size renders a new view');
        await windowMatches('resized', ids[0], expected: resized);

        expect(core.setFloatingEmbedState(id: floating.id, state: core.FloatingState.minimized), isTrue);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        expect(composer.windows, 0, reason: '$where: a minimized picture lets go of its view');
        expect(core.setFloatingEmbedState(id: floating.id, state: core.FloatingState.open), isTrue);
        await settled('restored', windows: 1);
        await windowMatches('restored', ids[0], expected: resized);

        expect(core.floatEmbed(id: ids[1]), isTrue);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        rect = floatingRectOf(painter().frame.floatingEmbeds.firstWhere((e) => e.id == ids[0]));
        final second = floatingRectOf(painter().frame.floatingEmbeds.firstWhere((e) => e.id == ids[1]));
        expect(core.moveFloatingEmbed(id: ids[1],
            rect: [rect.center.dx - second.width / 2, rect.center.dy, second.width, second.height], commit: true), isTrue);
        coreChanged(tester);
        await tester.pump();
        final both = open();
        expect(both, size.width < 600 ? 1 : 2, reason: '$where: phones keep one picture open');
        await settled('overlapping', windows: both);
        await windowMatches('the upper of two overlapping pictures', ids[1]);
        expect(composer.windows, both);

        expect(core.setFloatingEmbedState(id: ids[1], state: core.FloatingState.closed), isTrue);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        expect(composer.windows, both - 1, reason: '$where: a closed picture lets go of its view');
        if (both == 1) {
          expect(core.setFloatingEmbedState(id: ids[0], state: core.FloatingState.open), isTrue);
          await settled('the minimized picture restored', windows: 1);
        }
        await windowMatches('the lower picture again, once the upper closed', ids[0], expected: resized);
        expect(composer.windows, 1);

        final (canvas, window) = (composer.composedFrames, composer.windowFrames);
        final exported = await screenPng(pictures, painter().frame, size);
        expect((composer.composedFrames, composer.windowFrames), (canvas, window),
            reason: '$where: an export paints vectors and leaves floating pictures out');
        expect(exported, isNotEmpty);

        final shown = tester.getRect(find.byKey(ValueKey('floating-picture-${ids[0]}')));
        expect(core.pinEmbed(id: ids[0], shown: [shown.left, shown.top, shown.width, shown.height]), isTrue);
        coreChanged(tester);
        await tester.pump();
        await windowMatches('pinned first frame', ids[0], pinned: true, expected: resized, recheck: false);
        await settled('pinned again');
        expect(composer.windows, 0, reason: '$where: a pinned picture has no floating view');
        await windowMatches('pinned settled', ids[0], pinned: true, expected: resized);
        await canvasMatches('pinned again: the canvas with the picture');

        final fractional = Rect.fromLTWH(resized.left + 0.25, resized.top + 0.5, 112.5, 112.5);
        expect(core.resizePinnedEmbed(id: ids[0], rect: [fractional.left, fractional.top,
            fractional.width, fractional.height], commit: true), isTrue);
        for (final pinned in [true, false]) {
          if (!pinned) expect(core.floatEmbed(id: ids[0]), isTrue);
          final step = 'fractional ${pinned ? 'pinned' : 'floating'}';
          coreChanged(tester);
          await tester.pump();
          await windowMatches('$step first frame', ids[0], expected: fractional, pinned: pinned, recheck: false);
          await settled(step, windows: pinned ? 0 : 1);
          await windowMatches('$step settled', ids[0], expected: fractional, pinned: pinned);
        }

        debugPrint('Vello floating $where: canvas ${composer.composedFrames}, windows ${composer.windowFrames}, '
            'window gpu ${composer.windowGpuFrames}, jobs ${composer.jobs}, stale ${composer.stale}, '
            'images ${composer.heldImages}');
        await tester.pumpWidget(const SizedBox.shrink());
      }
      expect(failures, isEmpty);
    },
  );
}
