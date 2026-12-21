import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/src/rust/api.dart' show FrameOut;
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> shot(TilePictures presenter, FrameOut frame, double ratio, {required bool vello}) async {
  final size = presenter.viewport;
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: vello ? ratio : null, selectionChrome: false);
  final picture = recorder.endRecording();
  final image = await picture.toImage((size.width * ratio).round(), (size.height * ratio).round());
  final bytes = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return bytes;
}

Future<({int inside, double edges, int draws})> comparePaint(TilePictures presenter, FrameOut frame, double ratio) async {
  final cache = presenter.vello!;
  final reference = await shot(presenter, frame, ratio, vello: false);
  final draws = cache.debugDraws;
  final vello = await shot(presenter, frame, ratio, vello: true);
  final width = (presenter.viewport.width * ratio).round();
  final height = reference.length ~/ 4 ~/ width;
  int at(Uint8List image, int x, int y, int c) => image[(y * width + x) * 4 + c];
  var inside = 0, edges = 0;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      var diff = 0;
      for (var c = 0; c < 4; c++) {
        diff = math.max(diff, (at(reference, x, y, c) - at(vello, x, y, c)).abs());
      }
      if (diff <= 3) continue;
      var edge = false;
      for (var dy = -1; dy <= 1 && !edge; dy++) {
        for (var dx = -1; dx <= 1 && !edge; dx++) {
          final (nx, ny) = (x + dx, y + dy);
          if (nx < 0 || ny < 0 || nx >= width || ny >= height) continue;
          for (var c = 0; c < 4; c++) {
            if ((at(reference, nx, ny, c) - at(reference, x, y, c)).abs() > 8) edge = true;
          }
        }
      }
      if (edge) {
        edges++;
      } else {
        inside++;
      }
    }
  }
  return (inside: inside, edges: edges / (width * height), draws: cache.debugDraws - draws);
}

void expectVelloMatch(({int inside, double edges, int draws}) result, int draws, String step) {
  expect(result.draws, draws, reason: '$step: every layer comes from a Vello raster, not vectors');
  expect(result.inside, 0, reason: '$step: pixels that differ away from edges');
  expect(result.edges, lessThan(0.06), reason: '$step: share of edge pixels that differ');
}
