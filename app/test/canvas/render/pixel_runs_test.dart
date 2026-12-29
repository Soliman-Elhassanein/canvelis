import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

typedef _Draw = void Function(ui.Canvas);

Future<ui.Image> _render(_Draw draw, {double ratio = 1}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..drawColor(const ui.Color(0xffbd9368), ui.BlendMode.src)
    ..scale(ratio);
  draw(canvas);
  final picture = recorder.endRecording();
  final image = await picture.toImage(128, 128);
  picture.dispose();
  return image;
}

Future<Uint8List> _pixels(ui.Image image) async {
  final data = await image.toByteData();
  image.dispose();
  return data!.buffer.asUint8List();
}

Uint32List _stripe(int height) => Uint32List.fromList([
  for (var y = 0; y < height; y++) ...[2, 81, y, 0x8066cc22],
]);

Uint32List _dense() => Uint32List.fromList([
  for (var i = 0; i < 8195; i++) ...[i % 100, i % 100 + 1, i ~/ 100, 0xff000000 | (i * 739 & 0xffffff)],
]);

void _direct(ui.Canvas canvas, Uint32List runs) {
  final paint = ui.Paint()..isAntiAlias = false;
  for (var i = 0; i < runs.length; i += 4) {
    final y = runs[i + 2].toDouble();
    paint.color = ui.Color(runs[i + 3]);
    canvas.drawRect(ui.Rect.fromLTRB(runs[i].toDouble(), y, runs[i + 1].toDouble(), y + 1), paint);
  }
}

void main() {
  test('a solid tile needs one quad and varying tiles reuse one batch of storage', () {
    for (final (runs, quads, bytes) in [
      (Uint32List(0), 0, 0),
      (_stripe(1024), 1, 48),
      (_dense(), 8195, 4096 * 48),
    ]) {
      final recorder = ui.PictureRecorder();
      final volume = ScreenInk.drawRuns(ui.Canvas(recorder), runs, 0, 0, ui.BlendMode.srcOver, 1);
      recorder.endRecording().dispose();
      expect(volume, (quads: quads, scratchBytes: bytes));
    }
  });

  test('vertical spans match one-row vertices at fractional ratios and preserve gaps and blend', () async {
    for (final ratio in [1.0, 1.25, 2.75]) {
      for (final blend in [ui.BlendMode.srcOver, ui.BlendMode.multiply, ui.BlendMode.darken]) {
        for (final runs in [
          _stripe(70),
          _stripe(70)..[13] = 80,
          _stripe(70)..[15] = 0x4088cc22,
          _stripe(70)..[278] = 70,
          _stripe(70)..[12] = 3,
        ]) {
          final reference = await _render((canvas) {
            for (var i = 0; i < runs.length; i += 4) {
              ScreenInk.drawRuns(canvas, Uint32List.sublistView(runs, i, i + 4), 7, 9, blend, ratio);
            }
          }, ratio: ratio);
          final actual = await _render((canvas) {
            ScreenInk.drawRuns(canvas, runs, 7, 9, blend, ratio);
          }, ratio: ratio);
          expect(await _pixels(actual), orderedEquals(await _pixels(reference)), reason: '$ratio $blend');
        }
      }
    }
  });

  test('recorded dense batches retain their colors and trim the last batch', () async {
    final runs = _dense();
    void direct(ui.Canvas canvas) => _direct(canvas, runs);
    void vertices(ui.Canvas canvas) => ScreenInk.drawRuns(canvas, runs, 0, 0, ui.BlendMode.srcOver, 1);
    final reference = await _render(direct);
    final actual = await _render(vertices);
    expect(await _pixels(actual), orderedEquals(await _pixels(reference)));

    if (const bool.fromEnvironment('PROFILE_PIXEL_RUNS')) {
      final cached = await _render(direct);
      final paint = ui.Paint();
      final paths = <String, _Draw>{
        'runs': vertices,
        'cached image': (canvas) => canvas.drawImage(cached, ui.Offset.zero, paint),
        'direct rects': direct,
      };
      final count = runs.length ~/ 4;
      debugPrint('runs=$count inputBytes=${runs.lengthInBytes} vertexBytes=${count * 48} '
          'indexBytes=${count * 12} imageBytes=${128 * 128 * 4}');
      for (final path in paths.entries) {
        (await _render(path.value)).dispose();
        final timer = Stopwatch()..start();
        for (var i = 0; i < 10; i++) {
          (await _render(path.value)).dispose();
        }
        timer.stop();
        debugPrint('${path.key} record + toImage x10: ${timer.elapsedMicroseconds} us');
      }
      cached.dispose();
    }
  });
}
