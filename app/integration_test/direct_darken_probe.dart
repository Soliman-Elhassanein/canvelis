import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

Future<void> checkDirectDarken(WidgetTester tester) async {
  const size = Size(375, 700);
  const paper = 0xfffdfbf5, pen = 0xff202020, yellow = 0xfff5c518, green = 0xff40c060;
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(8333));
  expect(core.setPaper(spec: core.PaperSpecOut(
    pattern: core.PaperPattern.blank, paperColor: paper, basePattern: core.PaperPattern.blank,
    spacingMm: 5, marginEnabled: false, marginMm: 25, lineColor: 0xff8090a0, imageCoverFit: true,
  ), allPages: true), isNull);

  void stroke(int n, int color) {
    core.setTool(tool: n == 1 ? core.Tool.draw : core.Tool.highlight);
    if (n == 1) {
      core.setPenStyle(color: color, widthPx: 9);
    } else {
      core.setHighlighterStyle(color: color, widthPx: 26);
    }
    final id = BigInt.from(n), start = n * 1000000;
    core.pointerDown(id: id, x: 25, y: 432, tUs: BigInt.from(start));
    core.pointerMove(id: id, x: 205, y: 440, tUs: BigInt.from(start + 8000));
    core.pointerUp(id: id, tUs: BigInt.from(start + 16000));
  }

  stroke(1, pen);
  await tester.pumpWidget(appAt(size));
  await tester.pump();
  final presenter = canvasPainter(tester).presenter as FlutterPresenter;
  presenter.overlap = HighlighterOverlap.blend;
  final direct = presenter.vello! as DirectVelloTiles;
  final texture = direct.texture!;
  addTearDown(texture.dispose);
  final ratio = tester.view.devicePixelRatio;
  final width = (size.width * ratio).round();

  Future<(ByteData, ByteData)> capture() async {
    coreChanged(tester);
    await tester.pump();
    for (var i = 0; i < 200 && !(direct.usedInLastPaint && texture.exactCovering); i++) {
      await tester.pump(const Duration(milliseconds: 10));
    }
    expect(texture.exactCovering, isTrue);
    expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
    final shown = await screenPixels(ratio);
    final recorder = ui.PictureRecorder();
    presenter.paint(ui.Canvas(recorder)..scale(ratio), canvasPainter(tester).frame);
    return (shown, await picturePixels(recorder.endRecording(), size, ratio));
  }

  final (plain, reference) = await capture();
  stroke(2, yellow);
  stroke(3, green);
  final (marked, expected) = await capture();
  final a = highlighterInk(yellow).toARGB32(), b = highlighterInk(green).toARGB32();
  int channel(int argb, int c) => (argb >> (16 - c * 8)) & 255;
  var edges = 0, baselineGap = 0, solidGap = 0, orderedGap = 0, splitGap = 0, worst = 0;
  var detail = '';
  for (var x = (60 * ratio).ceil(); x < 170 * ratio; x++) {
    final middle = (432 + ((x + .5) / ratio - 25) * 8 / 180) * ratio;
    for (var y = (middle - 8 * ratio).ceil(); y < middle + 8 * ratio; y++) {
      final i = (y * width + x) * 4;
      final before = plain.getUint32(i);
      baselineGap = math.max(baselineGap, channelGap(before, reference.getUint32(i)));
      final gap = channelGap(marked.getUint32(i), expected.getUint32(i));
      if (before == 0x202020ff || before == 0xfdfbf5ff) {
        solidGap = math.max(solidGap, gap);
        continue;
      }
      edges++;
      for (var c = 0; c < 3; c++) {
        final background = channel(paper, c), ink = channel(pen, c);
        final tint = math.min(channel(a, c), channel(b, c));
        final base = plain.getUint8(i + c), actual = marked.getUint8(i + c);
        final coverage = (background - base) / (background - ink);
        final ordered = math.min(base, tint);
        final split = (coverage * math.min(ink, tint) + (1 - coverage) * math.min(background, tint)).round();
        orderedGap = math.max(orderedGap, (ordered - actual).abs());
        splitGap = math.max(splitGap, (split - actual).abs());
        final error = (expected.getUint8(i + c) - actual).abs();
        if (error > worst) {
          worst = error;
          detail = '($x,$y) channel=$c coverage=$coverage plain=$base ordered=$ordered split=$split '
              'reference=${expected.getUint8(i + c)} shown=$actual';
        }
      }
    }
  }
  final evidence = 'darken at 375 ratio=$ratio edgePixels=$edges max gaps penOnly=$baselineGap '
      'solid=$solidGap ordered=$orderedGap split=$splitGap painter=$worst $detail';
  debugPrint(evidence);
  await texture.dispose();
  await tester.pumpWidget(const SizedBox.shrink());
  expect(edges, greaterThan(0), reason: evidence);
  expect(baselineGap, lessThanOrEqualTo(2), reason: evidence);
  expect(solidGap, lessThanOrEqualTo(2), reason: evidence);
  expect(worst, lessThanOrEqualTo(2), reason: evidence);
}
