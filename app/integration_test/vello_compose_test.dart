import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vello_parity.dart';

final _policy = RendererPolicy.fromEnvironment();
final _forceCpu = !_policy.composePreferGpu;
const _requireGpu = bool.fromEnvironment('REQUIRE_GPU');
final _direct = _policy.directMode;
final _boundary = GlobalKey();

const _clear = Rect.fromLTRB(20, 345, 210, 500);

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

Future<List<int>> _addImages(List<(Uint8List, int, int)> images, (double, double) at) async {
  final ticket = core.beginAddImages(at: at);
  final items = <core.IntakeItem>[];
  for (final (bytes, _, _) in images) {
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

core.PaperSpecOut _paper(core.PaperPattern pattern) => core.PaperSpecOut(pattern: pattern, paperColor: 0xFFFFFFFF,
    basePattern: core.PaperPattern.grid, spacingMm: 8, marginEnabled: true, marginMm: 25, lineColor: 0xFF3D7BD9,
    imageCoverFit: true);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'Vello composes paper, rulings, pages and images under ink in the running app',
    (tester) async {
      final quarters = await _png(64, 64, (c) {
        for (final (i, color) in [0xFFE53935, 0xFF1E88E5, 0xFF43A047, 0xFFFDD835].indexed) {
          c.drawRect(Rect.fromLTWH(i % 2 * 32, i ~/ 2 * 32, 32, 32), Paint()..color = Color(color));
        }
      });
      final band = await _png(96, 32, (c) {
        c.drawRect(const Rect.fromLTWH(0, 0, 48, 32), Paint()..color = const Color(0xFF6D4C41));
        c.drawRect(const Rect.fromLTWH(48, 0, 48, 32), Paint()..color = const Color(0xFF00ACC1));
      });
      for (final size in [const Size(375, 700), const Size(800, 700), const Size(1200, 700)]) {
        for (final kind in [core.SpaceKind.infinite, core.SpaceKind.pages]) {
          core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: kind,
              infiniteZoom: kind == core.SpaceKind.infinite).toNewCanvasConfig());
          core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
          core.setPaper(spec: _paper(kind == core.SpaceKind.infinite ? core.PaperPattern.grid : core.PaperPattern.customPattern),
              allPages: true);
          final ids = await _addImages([(quarters, 64, 64), (band, 96, 32)], (size.width / 2, 380));
          core.setTool(tool: core.Tool.draw);
          core.setPenStyle(color: 0xff1565c0, widthPx: 3);
          for (var n = 0; n < 24; n++) {
            _stroke(size.width / 2 - 120, 330 + n * 4, size.width / 2 + 120, 340 + n * 4);
          }
          for (var n = 0; n < 8; n++) {
            _stroke(40, 360 + n * 16, 190, 368 + n * 16);
          }
          if (kind == core.SpaceKind.pages) _stroke(-40, 360, size.width / 2, 365);
          await tester.pumpWidget(Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
          ));
          final target = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
          await tester.pump();
          CanvasPainter painter() => tester.widget<CustomPaint>(target).painter! as CanvasPainter;
          final pictures = painter().presenter as TilePictures;
          final VelloComposer composer = pictures.composer!;
          final where = '$kind at ${size.width.toInt()}';

          Future<void> settled(String step) async {
            final before = composer.composedFrames;
            for (var i = 0; i < 200; i++) {
              await tester.pump(const Duration(milliseconds: 20));
              if (composer.composedFrames > before && !composer.pending && pictures.vello?.moving != true &&
                  pictures.lastCompositionPath == CompositionPresentationPath.velloComposed) {
                break;
              }
            }
            expect(pictures.vello?.moving, isFalse, reason: '$step, $where: the camera has settled');
            expect(composer.composedFrames, greaterThan(before), reason: '$step, $where: Vello composed the screen');
            expect(pictures.lastCompositionPath, CompositionPresentationPath.velloComposed, reason: '$step, $where');
            expect(composer.refusal, isNull, reason: '$step, $where');
          }

          final directInk = kind == core.SpaceKind.infinite && _direct != DirectMode.off;

          Future<({int inside, double edges})> compareRecording() async {
            final shown = painter();
            final ratio = pictures.pixelRatio;
            final width = (size.width * ratio).round();
            final height = (size.height * ratio).round();
            final reference = await shot(pictures, shown.frame, ratio, vello: false);
            final recorder = ui.PictureRecorder();
            (ui.Canvas(recorder)..scale(ratio)).drawPicture(shown.recording!);
            final picture = recorder.endRecording();
            final image = await picture.toImage(width, height);
            try {
              return comparePixels(reference, (await image.toByteData())!.buffer.asUint8List(), width);
            } finally {
              image.dispose();
              picture.dispose();
            }
          }

          Future<int> screenFar(String step) async {
            final direct = pictures.vello! as DirectVelloTiles;
            bool ready() => direct.usedInLastPaint && direct.texture?.exactCovering == true;
            for (var i = 0; i < 200 && !ready(); i++) {
              await tester.pump(const Duration(milliseconds: 20));
            }
            expect(ready(), isTrue, reason: '$where: the texture shows the ink over the Vello view');
            final boundary = _boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary;
            final ratio = pictures.pixelRatio;
            final image = await boundary.toImage(pixelRatio: ratio);
            final screen = (await image.toByteData())!.buffer.asUint8List();
            image.dispose();
            final vectors = await shot(pictures, painter().frame, ratio, vello: false);
            final width = (size.width * ratio).round();
            int gap(Uint8List a, int i, List<int> b, int j) =>
                [for (var c = 0; c < 3; c++) (a[i + c] - b[j + c]).abs()].reduce(math.max);
            var content = 0, far = 0, stray = 0;
            for (var y = (_clear.top * ratio).round(); y < (_clear.bottom * ratio).round(); y++) {
              for (var x = (_clear.left * ratio).round(); x < (_clear.right * ratio).round(); x++) {
                final i = (y * width + x) * 4;
                final g = gap(screen, i, vectors, i);
                if (gap(vectors, i, const [255, 255, 255], 0) > 64) {
                  content++;
                  if (g > 64) far++;
                } else if (g > 64) {
                  stray++;
                }
              }
            }
            expect(content, greaterThan(1000), reason: '$step, $where');
            expect(far / content, lessThan(0.01),
                reason: '$step, $where: $far of $content ink, ruling and image pixels on screen differ from the CPU reference');
            expect(stray, lessThan(content ~/ 100), reason: '$step, $where: $stray stray pixels on screen');
            return far;
          }

          Future<void> parity(String step) async {
            if (directInk) {
              await settled('$step with direct ink');
              await screenFar(step);
              return;
            }
            expect(pictures.lastCompositionPath, CompositionPresentationPath.velloComposed,
                reason: '$step, $where: the checked recording is Vello');
            final result = await compareRecording();
            expect(result.inside, 0, reason: '$step, $where: pixels away from edges that differ from the CPU reference');
            expect(result.edges, lessThan(0.15), reason: '$step, $where: share of edge pixels that differ');
          }

          Future<void> fresh(String step, {bool zoom = false}) async {
            final previous = painter().frame;
            final before = composer.composedFrames;
            (tester.state(find.byType(CanvasScreen)) as dynamic).setState(() {});
            await tester.pump();
            expect(painter().frame, isNot(same(previous)), reason: '$step, $where: request a new frame');
            expect(composer.composedFrames, before, reason: '$step, $where: no Vello view of the old frame');
            expect(painter().presentedFrame, same(painter().frame), reason: '$step, $where: show the requested frame');
            if (directInk || zoom && pictures.vello!.moving) return;
            final result = await compareRecording();
            expect(result.inside, 0, reason: '$step, $where: the first paint matches the requested frame');
          }

          await settled('first view');
          await parity('first view');
          if (_requireGpu) expect(composer.gpuFrames, greaterThan(0), reason: '$where: the GPU composed');
          if (_forceCpu) expect(composer.gpuFrames, 0, reason: '$where: the CPU composed');

          for (var i = 0; i < 6; i++) {
            core.pan(dx: 7, dy: -3.5);
            await fresh('pan $i');
          }
          await settled('pan');
          await parity('pan');
          core.zoomAt(x: _clear.center.dx, y: _clear.center.dy, factor: 1.6);
          await fresh('zoom', zoom: true);
          await settled('zoom');
          await parity('zoom');

          expect(core.reorderEmbed(id: ids[0], step: core.LayerStep.top), isTrue);
          await fresh('reordered images');
          await settled('reordered images');
          await parity('reordered images');
          expect(core.deleteEmbed(id: ids[1]), isTrue);
          await fresh('a removed image');
          await settled('a removed image');
          await parity('a removed image');
          final replaced = await _addImages([(band, 96, 32)], (size.width / 2, 380));
          await fresh('a new image in its place');
          await settled('a new image in its place');
          await parity('a new image in its place');
          core.undo();
          await fresh('undone');
          await settled('undone');
          await parity('undone');
          expect(replaced, hasLength(1));

          if (directInk) {
            final direct = pictures.vello! as DirectVelloTiles;
            final far = await screenFar('direct ink over the last Vello view');
            debugPrint('Vello direct $where: texture frames ${direct.texture!.shownFrames}, rendered '
                '${direct.texture!.rendered}, far $far');
          }
          debugPrint('Vello compose $where: composed ${composer.composedFrames}, gpu ${composer.gpuFrames}, '
              'fallback ${composer.fallbackFrames}, jobs ${composer.jobs}, stale ${composer.stale}, '
              'images ${composer.heldImages}');
          await tester.pumpWidget(const SizedBox.shrink());
        }
      }
    },
  );
}
