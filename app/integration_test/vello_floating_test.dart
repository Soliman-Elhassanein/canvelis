import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/embeds/floating_layer.dart' show floatingRectOf;
import 'package:canvelis/export/export_runner.dart' show screenPng;
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

final _policy = RendererPolicy.fromEnvironment();
final _forceCpu = !_policy.composePreferGpu;
const _requireGpu = bool.fromEnvironment('REQUIRE_GPU');
final _direct = _policy.directMode;
final _boundary = GlobalKey();

Future<Uint8List> _png(int width, int height, void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return png;
}

Future<Uint8List> _pixels(ui.Picture picture, int width, int height) async {
  final image = await picture.toImage(width, height);
  final bytes = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return bytes;
}

Future<List<int>> _addImages(List<Uint8List> images, (double, double) at) async {
  final ticket = core.beginAddImages(at: at);
  final items = <core.IntakeItem>[];
  for (final bytes in images) {
    final result = await core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket), icc: null);
    items.add(result.item!);
  }
  final outcome = core.addImages(ticket: ticket, items: items);
  expect(outcome.status, core.AddStatus.added);
  core.selectEmbeds(ids: []);
  return outcome.added;
}

var _t = 0;
void _stroke(double x0, double y0, double x1, double y1) {
  final id = BigInt.from(++_t);
  core.pointerDown(id: id, x: x0, y: y0, tUs: BigInt.from(_t * 20000));
  for (var i = 1; i <= 4; i++) {
    core.pointerMove(id: id, x: x0 + (x1 - x0) * i / 4, y: y0 + (y1 - y0) * i / 4, tUs: BigInt.from(_t * 20000 + i * 3000));
  }
  core.pointerUp(id: id, tUs: BigInt.from(_t * 20000 + 15000));
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'Vello draws floating pictures in the running app, through pinning, moves, sizes and windows',
    (tester) async {
      final quarters = await _png(64, 64, (c) {
        for (final (i, color) in [0xFFE53935, 0xFF1E88E5, 0xFF43A047, 0x80FDD835].indexed) {
          c.drawRect(Rect.fromLTWH(i % 2 * 32, i ~/ 2 * 32, 32, 32), Paint()..color = Color(color));
        }
      });
      final band = await _png(96, 32, (c) {
        c.drawRect(const Rect.fromLTWH(0, 0, 48, 32), Paint()..color = const Color(0xFF6D4C41));
        c.drawRect(const Rect.fromLTWH(48, 0, 48, 32), Paint()..color = const Color(0xFF00ACC1));
      });
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.infinite,
            infiniteZoom: true).toNewCanvasConfig());
        core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
        final ids = await _addImages([quarters, band], (size.width / 2, 380));
        core.setTool(tool: core.Tool.draw);
        core.setPenStyle(color: 0xff1565c0, widthPx: 3);
        for (var n = 0; n < 12; n++) {
          _stroke(size.width / 2 - 120, 330 + n * 8, size.width / 2 + 120, 340 + n * 8);
        }
        await tester.pumpWidget(Align(
          alignment: Alignment.topLeft,
          child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
        ));
        final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        await tester.pump();
        CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
        final pictures = painter().presenter as TilePictures;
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
          final result = await comparePaint(pictures, painter().frame, ratio);
          expect(result.inside, 0, reason: '$step, $where: canvas pixels away from edges that differ from vectors');
          expect(result.edges, lessThan(0.15), reason: '$step, $where');
        }

        Future<void> windowMatches(String step, int id) async {
          final rect = tester.getRect(find.byKey(ValueKey('floating-picture-$id')));
          final embed = painter().frame.floatingEmbeds.firstWhere((e) => e.id == id);
          final boundary = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
          final shot = await boundary.toImage(pixelRatio: ratio);
          final screen = (await shot.toByteData())!.buffer.asUint8List();
          shot.dispose();
          final recorder = ui.PictureRecorder();
          final canvas = ui.Canvas(recorder)
            ..scale(ratio)
            ..translate(rect.left, rect.top)
            ..drawRect(Offset.zero & rect.size, Paint()..color = const Color(0xFFFFFFFF));
          pictures.embeds.paint(canvas, Offset.zero & rect.size, embed.assetId, damaged: false, pixelRatio: ratio);
          final width = (size.width * ratio).round();
          final reference = await _pixels(recorder.endRecording(), width, (size.height * ratio).round());
          final inner = rect.deflate(8);
          final controls = [
            for (final mark in [
              ...find.byKey(const ValueKey('floating-resize')).evaluate(),
              ...find.byKey(const ValueKey('floating-scale')).evaluate(),
            ])
              if (mark.renderObject case final RenderBox box)
                (box.localToGlobal(Offset.zero) & box.size).inflate(2),
          ];
          var count = 0, far = 0;
          for (var y = (inner.top * ratio).ceil(); y < (inner.bottom * ratio).floor(); y++) {
            for (var x = (inner.left * ratio).ceil(); x < (inner.right * ratio).floor(); x++) {
              if (controls.any((r) => r.contains(Offset(x / ratio, y / ratio)))) continue;
              final i = (y * width + x) * 4;
              var most = 0;
              for (var c = 0; c < 3; c++) {
                most = math.max(most, (screen[i + c] - reference[i + c]).abs());
              }
              count++;
              if (most > 24) far++;
            }
          }
          expect(count, greaterThan(1000), reason: '$step, $where');
          expect(far / count, lessThan(0.005), reason: '$step, $where: $far of $count picture pixels differ from Flutter');
        }

        int open() => painter().frame.floatingEmbeds.where((e) => e.state == core.FloatingState.open).length;

        await settled('first view');
        await canvasMatches('first view');

        expect(core.floatEmbed(id: ids[0]), isTrue);
        await settled('floated', windows: 1);
        await canvasMatches('floated: the canvas without the picture');
        await windowMatches('floated', ids[0]);
        if (_requireGpu) expect(composer.windowGpuFrames, greaterThan(0), reason: '$where: the GPU drew it');
        if (_forceCpu) expect(composer.windowGpuFrames, 0, reason: '$where: the CPU drew it');

        final floating = painter().frame.floatingEmbeds.single;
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
        await windowMatches('moved', ids[0]);

        expect(core.moveFloatingEmbed(id: floating.id,
            rect: [rect.left + 14, rect.top + 9, rect.width * 2, rect.height * 2], commit: true), isTrue);
        await settled('resized', windows: 1);
        expect(composer.jobs, greaterThan(jobs), reason: '$where: a new size renders a new view');
        await windowMatches('resized', ids[0]);

        expect(core.setFloatingEmbedState(id: floating.id, state: core.FloatingState.minimized), isTrue);
        coreChanged(tester);
        await tester.pump();
        await tester.pump();
        expect(composer.windows, 0, reason: '$where: a minimized picture lets go of its view');
        expect(core.setFloatingEmbedState(id: floating.id, state: core.FloatingState.open), isTrue);
        await settled('restored', windows: 1);
        await windowMatches('restored', ids[0]);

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
        await windowMatches('the lower picture again, once the upper closed', ids[0]);
        expect(composer.windows, 1);

        final (canvas, window) = (composer.composedFrames, composer.windowFrames);
        final exported = await screenPng(pictures, painter().frame, size);
        expect((composer.composedFrames, composer.windowFrames), (canvas, window),
            reason: '$where: an export paints vectors and leaves floating pictures out');
        expect(exported, isNotEmpty);

        final shown = tester.getRect(find.byKey(ValueKey('floating-picture-${ids[0]}')));
        expect(core.pinEmbed(id: ids[0], shown: [shown.left, shown.top, shown.width, shown.height]), isTrue);
        await settled('pinned again');
        expect(composer.windows, 0, reason: '$where: a pinned picture has no floating view');
        await canvasMatches('pinned again: the canvas with the picture');

        debugPrint('Vello floating $where: canvas ${composer.composedFrames}, windows ${composer.windowFrames}, '
            'window gpu ${composer.windowGpuFrames}, jobs ${composer.jobs}, stale ${composer.stale}, '
            'images ${composer.heldImages}');
        await tester.pumpWidget(const SizedBox.shrink());
      }
    },
  );
}
