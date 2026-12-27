import 'dart:math' as math;
import 'dart:typed_data';

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';

final _boundary = GlobalKey();
final _direct = RendererPolicy.fromEnvironment().directMode;

int _gap(int a, int b) => [for (final shift in const [8, 16, 24]) (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs()].reduce(math.max);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('pulled ink looks the same before and after letting go', (tester) async {
    var next = 0;

    void line(core.Tool tool, List<Offset> points, {int color = 0xff1565c0}) {
      core.setTool(tool: tool);
      tool == core.Tool.draw
          ? core.setPenStyle(color: color, widthPx: 7)
          : core.setHighlighterStyle(color: 0xfff5c518, widthPx: 26);
      final id = BigInt.from(++next), from = next * 1000000;
      core.pointerDown(id: id, x: points.first.dx, y: points.first.dy, tUs: BigInt.from(from));
      for (final (i, p) in points.skip(1).indexed) {
        core.pointerMove(id: id, x: p.dx, y: p.dy, tUs: BigInt.from(from + (i + 1) * 4000));
      }
      core.pointerUp(id: id, tUs: BigInt.from(from + points.length * 4000));
    }

    List<Offset> hook(Offset at) => [
      for (var y = 0.0; y < 70; y += 5) at.translate(8 * math.sin(y / 12), y),
      for (var x = 0.0; x <= 90; x += 5) at.translate(x, 70 + 6 * math.sin(x / 9)),
    ];

    for (final size in const [Size(375, 700), Size(800, 700), Size(1200, 700)]) {
      for (final overlap in [HighlighterOverlap.values[size.width == 800 ? 1 : 0]]) {
        for (final (what, draw) in [
          ('a pen', (Offset at) => line(core.Tool.draw, hook(at))),
          ('highlighters', (Offset at) {
            line(core.Tool.highlight, hook(at));
            line(core.Tool.highlight, [at.translate(10, 20), at.translate(50, 30), at.translate(80, 60)]);
          }),
          ('dense ink', (Offset at) {
            for (var i = 0; i < 300; i++) {
              line(i % 9 == 0 ? core.Tool.highlight : core.Tool.draw, [
                for (var k = 0.0; k < 5; k++) at.translate((i * 7 % 80) + 3 * k, (i ~/ 12) * 2.6 + 4 * math.sin(k + i)),
              ]);
            }
          }),
        ]) {
          core.loadScene(seed: BigInt.zero, strokes: 0);
          await tester.pumpWidget(Align(
            alignment: Alignment.topLeft,
            child: RepaintBoundary(key: _boundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
          ));
          await tester.pump();
          final at = Offset(_boundary.currentContext!.size!.width / 2, 300);
          draw(at);
          coreChanged(tester);
          await tester.pump();
          CanvasPainter painter() => tester.widget<CustomPaint>(
            find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter)).painter! as CanvasPainter;
          final pictures = painter().presenter as FlutterPresenter;
          pictures.overlap = overlap;

          Future<void> settled(String step) async {
            final direct = pictures.vello;
            bool done() => _direct == DirectMode.off ||
                direct is DirectVelloTiles && direct.usedInLastPaint &&
                    (painter().frame.selection!.pivot.isEmpty ? direct.texture!.exactCovering : direct.texture!.floatingExact);
            for (var i = 0; i < 300 && !(i > 20 && done()); i++) {
              await tester.pump(const Duration(milliseconds: 10));
            }
            expect(done(), isTrue, reason: '$step reaches the texture');
          }

          Future<ByteData> screen() async {
            final image = await (_boundary.currentContext!.findRenderObject()! as RenderRepaintBoundary)
                .toImage(pixelRatio: tester.view.devicePixelRatio);
            final bytes = (await image.toByteData())!;
            image.dispose();
            return bytes;
          }

          core.setTool(tool: core.Tool.select);
          core.setSelectMode(mode: core.SelectMode.rectangle);
          final select = BigInt.from(++next);
          core.pointerDown(id: select, x: at.dx - 40, y: at.dy - 40, tUs: BigInt.from(next * 1000000));
          core.pointerMove(id: select, x: at.dx + 130, y: at.dy + 120, tUs: BigInt.from(next * 1000000 + 4000));
          core.pointerUp(id: select, tUs: BigInt.from(next * 1000000 + 8000));
          coreChanged(tester);
          await tester.pump();

          for (final (pull, by) in const [('stretched', Offset(45, 60)), ('flipped', Offset(-230, 0)), ('flipped twice', Offset(20, -260))]) {
            final step = '$what $pull, ${overlap.name}, at $size';
            await settled('$step, before');
            final from = tester.getCenter(find.byKey(const ValueKey('selection-lowerRight')));
            final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
            for (var i = 1; i <= 8; i++) {
              await gesture.moveTo(from + by * (i / 8));
              await tester.pump(const Duration(milliseconds: 8));
            }
            await settled('$step, held');
            final held = await screen();
            final [left, top, right, bottom] = painter().frame.selection!.bounds;
            final box = Rect.fromLTRB(math.max(0, left), top, math.min(_boundary.currentContext!.size!.width, right), bottom).deflate(3);
            await gesture.up();
            await tester.pump(const Duration(milliseconds: 8));
            final first = await screen();
            await settled('$step, dropped');
            final after = await screen();

            final ratio = tester.view.devicePixelRatio;
            final width = (_boundary.currentContext!.size!.width * ratio).round();
            final paper = held.getUint32((((top - 30) * ratio).round() * width + ((left - 30) * ratio).round()) * 4);
            for (final (moment, now) in [('at once', first), ('later', after)]) {
              var ink = 0, far = 0;
              for (var y = (box.top * ratio).ceil(); y < (box.bottom * ratio).floor(); y++) {
                for (var x = (box.left * ratio).ceil(); x < (box.right * ratio).floor(); x++) {
                  final i = (y * width + x) * 4;
                  if (_gap(held.getUint32(i), paper) > 40) ink++;
                  final near = [
                    for (final row in const [-1, 0, 1])
                      for (final column in const [-1, 0, 1]) held.getUint32(i + (row * width + column) * 4),
                  ];
                  final edge = const [8, 16, 24].every((shift) {
                    final seen = [for (final pixel in near) (pixel >> shift) & 0xff];
                    final value = (now.getUint32(i) >> shift) & 0xff;
                    return value > seen.reduce(math.min) - 40 && value < seen.reduce(math.max) + 40;
                  });
                  if (!edge) {
                    far++;
                  }
                }
              }
              debugPrint('pull $step, $moment: $far of $ink');
              expect(ink, greaterThan(700), reason: step);
              expect(far / ink, lessThan(0.01), reason: '$step, $moment');
            }
          }
          await tester.pumpWidget(const SizedBox.shrink());
        }
      }
    }
  });
}
