import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/src/rust/api.dart' show FrameOut, SelectionOut;
import 'package:flutter_test/flutter_test.dart';

Future<Uint8List> shot(
  TilePictures presenter,
  FrameOut frame,
  double ratio, {
  required bool vello,
}) async {
  final size = presenter.viewport;
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..scale(ratio);
  if (vello) {
    presenter.paint(canvas, frame, pixelRatio: ratio, selectionChrome: false);
  } else {
    final reference = presenter.createExportPresenter(decoded: presenter.embeds);
    try {
      reference.paintExportScreen(canvas, frame, pixelRatio: ratio);
    } finally {
      reference.dispose();
    }
  }
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (size.width * ratio).round(),
    (size.height * ratio).round(),
  );
  final bytes = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return bytes;
}

Future<({int inside, double edges, int draws})> comparePaint(
  TilePictures presenter,
  FrameOut frame,
  double ratio,
) async {
  final reference = await shot(presenter, frame, ratio, vello: false);
  final before = presenter.vello!.debugDraws;
  final vello = await shot(presenter, frame, ratio, vello: true);
  final width = (presenter.viewport.width * ratio).round();
  final result = comparePixels(reference, vello, width);
  return (inside: result.inside, edges: result.edges, draws: presenter.vello!.debugDraws - before);
}

({int inside, double edges}) comparePixels(
  Uint8List reference,
  Uint8List vello,
  int width,
) {
  expect(vello.length, reference.length);
  final height = reference.length ~/ 4 ~/ width;
  int at(Uint8List image, int x, int y, int c) =>
      image[(y * width + x) * 4 + c];
  var inside = 0, edges = 0;
  for (var y = 0; y < height; y++) {
    for (var x = 0; x < width; x++) {
      var diff = 0;
      for (var c = 0; c < 4; c++) {
        diff = math.max(
          diff,
          (at(reference, x, y, c) - at(vello, x, y, c)).abs(),
        );
      }
      if (diff <= 3) continue;
      var edge = false;
      for (var dy = -1; dy <= 1 && !edge; dy++) {
        for (var dx = -1; dx <= 1 && !edge; dx++) {
          final (nx, ny) = (x + dx, y + dy);
          if (nx < 0 || ny < 0 || nx >= width || ny >= height) continue;
          for (var c = 0; c < 4; c++) {
            if ((at(reference, nx, ny, c) - at(reference, x, y, c)).abs() > 8) {
              edge = true;
            }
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
  return (inside: inside, edges: edges / (width * height));
}

void expectVelloMatch(({int inside, double edges, int draws}) result, int draws, String step) {
  expect(result.draws, draws, reason: '$step: every layer comes from a Vello raster');
  expect(result.inside, 0, reason: '$step: pixels that differ away from edges');
  expect(result.edges, lessThan(0.06), reason: '$step: share of edge pixels that differ');
}

void paintShownSelection(TilePictures pictures, ui.Canvas canvas, FrameOut frame) {
  if (frame.selection case SelectionOut(bounds: [final left, final top, final right, final bottom], :final angle, :final hasEmbed)) {
    pictures.paintSelectionBox(canvas, ui.Rect.fromLTRB(left, top, right, bottom), angle, turns: !hasEmbed);
  }
}

List<ui.Rect> cornerMarks(WidgetTester tester) => [
  for (final mark in find.byType(EmbedCornerMark).evaluate()) tester.getRect(find.byWidget(mark.widget)),
];
