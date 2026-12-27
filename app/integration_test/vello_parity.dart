import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' show FrameOut, SelectionOut;
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

const clearOfControls = Rect.fromLTRB(20, 345, 210, 500);

final _screenBoundary = GlobalKey();

Widget appAt(Size size) => OverflowBox(
  alignment: Alignment.topLeft,
  minWidth: 0,
  maxWidth: size.width,
  minHeight: 0,
  maxHeight: size.height,
  child: Builder(builder: (context) => MediaQuery(
    data: MediaQuery.of(context).copyWith(size: size),
    child: RepaintBoundary(key: _screenBoundary, child: SizedBox.fromSize(size: size, child: const SpikeApp())),
  )),
);

final canvasFinder = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is CanvasPainter);

CanvasPainter canvasPainter(WidgetTester tester) =>
    tester.widget<CustomPaint>(canvasFinder).painter! as CanvasPainter;

Future<ByteData> screenPixels(double ratio) async {
  final image = await (_screenBoundary.currentContext!.findRenderObject()! as RenderRepaintBoundary)
      .toImage(pixelRatio: ratio);
  final bytes = (await image.toByteData())!;
  image.dispose();
  return bytes;
}

Future<ByteData> picturePixels(ui.Picture picture, Size size, double ratio) async {
  final image = await picture.toImage((size.width * ratio).round(), (size.height * ratio).round());
  final bytes = (await image.toByteData())!;
  image.dispose();
  picture.dispose();
  return bytes;
}

int channelGap(int a, int b) {
  var most = 0;
  for (var shift = 8; shift < 32; shift += 8) {
    most = math.max(most, (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs());
  }
  return most;
}

typedef InkMatch = ({int ink, int lowerInk, int far, int stray, ByteData shown});

Future<InkMatch> matchInk(WidgetTester tester, Size size, {bool selection = false, double lowerFrom = double.infinity}) async {
  final ratio = tester.view.devicePixelRatio;
  final CanvasPainter(:frame, :presenter) = canvasPainter(tester);
  final pictures = presenter as FlutterPresenter;
  final width = (size.width * ratio).round();
  final shown = await screenPixels(ratio);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..scale(ratio);
  pictures.paint(canvas, frame, selectionChrome: selection);
  if (selection) paintShownSelection(pictures, canvas, frame);
  final vector = await picturePixels(recorder.endRecording(), size, ratio);
  final paper = vector.getUint32(0);
  final marks = selection ? cornerMarks(tester) : const <Rect>[];
  var ink = 0, lowerInk = 0, far = 0, stray = 0;
  for (var y = (clearOfControls.top * ratio).round(); y < (clearOfControls.bottom * ratio).round(); y++) {
    for (var x = (clearOfControls.left * ratio).round(); x < (clearOfControls.right * ratio).round(); x++) {
      if (marks.any((mark) => mark.contains(Offset(x / ratio, y / ratio)))) continue;
      final i = (y * width + x) * 4;
      final gap = channelGap(shown.getUint32(i), vector.getUint32(i));
      if (channelGap(vector.getUint32(i), paper) > 64) {
        ink++;
        if (y >= lowerFrom * ratio) lowerInk++;
        if (gap > 64) far++;
      } else if (gap > 64) {
        stray++;
      }
    }
  }
  return (ink: ink, lowerInk: lowerInk, far: far, stray: stray, shown: shown);
}

void expectInkMatch(InkMatch match, String step, {int oneIn = 100}) {
  final (:ink, lowerInk: _, :far, :stray, shown: _) = match;
  expect(ink, greaterThan(1000), reason: step);
  expect(far / ink, lessThan(1 / oneIn), reason: '$step: $far of $ink ink pixels differ from vectors');
  expect(stray, lessThan(ink ~/ oneIn), reason: '$step: $stray stray pixels');
}

Future<Uint8List> shot(
  FlutterPresenter presenter,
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
  FlutterPresenter presenter,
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

void paintShownSelection(FlutterPresenter pictures, ui.Canvas canvas, FrameOut frame) {
  if (frame.selection case SelectionOut(bounds: [final left, final top, final right, final bottom], :final angle, :final hasEmbed)) {
    pictures.paintSelectionBox(canvas, ui.Rect.fromLTRB(left, top, right, bottom), angle, turns: !hasEmbed);
  }
}

List<ui.Rect> cornerMarks(WidgetTester tester) => [
  for (final mark in find.byType(EmbedCornerMark).evaluate()) tester.getRect(find.byWidget(mark.widget)),
];
