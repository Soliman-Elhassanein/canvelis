import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/src/rust/scene.dart' show Transform;
import 'package:flutter/material.dart' hide Transform;
import 'package:flutter_test/flutter_test.dart';

(ui.Path, ui.Paint) _mark(double x, double y, int color, ui.BlendMode blend) => (
  ui.Path()..addRect(ui.Rect.fromLTWH(x, y, 30, 12)),
  ui.Paint()
    ..color = highlighterInk(color)
    ..blendMode = blend,
);

const _yellow = 0xfff5c518, _green = 0xff40c060;

List<Glow> _glow(ui.BlendMode blend) => [
  (const Transform(scale: 1, translateX: 0, translateY: 0), [
    _mark(4, 4, _yellow, blend),
    _mark(20, 10, _yellow, blend),
    _mark(10, 8, _green, blend),
  ]),
  (const Transform(scale: 1.5, translateX: 3, translateY: 5), [_mark(6, 6, _yellow, blend)]),
];

Future<List<int>> _pixels(void Function(ui.Canvas) paint) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..drawColor(const Color(0xfffff8e0), ui.BlendMode.src);
  canvas.drawRect(const ui.Rect.fromLTWH(12, 0, 6, 60), ui.Paint()..color = const Color(0xff1565c0));
  paint(canvas);
  final image = await recorder.endRecording().toImage(64, 60);
  return (await image.toByteData())!.buffer.asUint8List();
}

void main() {
  test('many highlighters of one colour are blended with the page only once', () {
    final canvas = TestRecordingCanvas();
    paintGlow(canvas, _glow(ui.BlendMode.darken));
    int blends(Symbol method, int at) => canvas.invocations
        .where((i) => i.invocation.memberName == method)
        .where((i) => (i.invocation.positionalArguments[at] as ui.Paint).blendMode == ui.BlendMode.darken)
        .length;
    expect((blends(#saveLayer, 1), blends(#drawPath, 1)), (1, 1));
  });

  for (final blend in [ui.BlendMode.darken, ui.BlendMode.multiply, ui.BlendMode.srcOver]) {
    test('highlighters look the same as when each is painted alone with ${blend.name}', () async {
      final together = await _pixels((canvas) => paintGlow(canvas, _glow(blend)));
      final alone = await _pixels((canvas) {
        for (final (transform, paths) in _glow(blend)) {
          for (final path in paths) {
            paintGlow(canvas, [(transform, [path])]);
          }
        }
      });
      expect(together, alone);
    });
  }
}
