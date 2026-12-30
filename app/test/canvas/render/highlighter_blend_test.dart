import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/highlighter.dart' show inkPaint;
import 'package:canvelis/settings.dart' show HighlighterOverlap;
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

class _Recording extends TestRecordingCanvas {
  @override
  Float64List getTransform() => Matrix4.identity().storage;
}

class _LayerCanvas extends Fake implements ui.Canvas {
  _LayerCanvas(this._target, {this.bounded = true});

  final ui.Canvas _target;
  final bool bounded;
  final layers = <ui.Rect?>[];

  @override
  void save() => _target.save();

  @override
  void restore() => _target.restore();

  @override
  void translate(double dx, double dy) => _target.translate(dx, dy);

  @override
  void scale(double sx, [double? sy]) => _target.scale(sx, sy);

  @override
  Float64List getTransform() => _target.getTransform();

  @override
  void drawPath(ui.Path path, ui.Paint paint) => _target.drawPath(path, paint);

  @override
  void saveLayer(ui.Rect? bounds, ui.Paint paint) {
    layers.add(bounds == null ? null : MatrixUtils.transformRect(Matrix4.fromFloat64List(_target.getTransform()), bounds));
    _target.saveLayer(bounded ? bounds : null, paint);
  }
}

const _view = ui.Rect.fromLTWH(0, 0, 160, 120);

(ui.Path, ui.Paint) _slanted(double x, double y, int color, {bool dark = false}) {
  final (ink, blend) = inkPaint(color, highlighter: true, darkPaper: dark, overlap: HighlighterOverlap.blend);
  return (
    ui.Path()..addPolygon([ui.Offset(x, y), ui.Offset(x + 30.3, y + 7.7), ui.Offset(x + 27.1, y + 18.4), ui.Offset(x - 3.2, y + 10.6)], true),
    ui.Paint()
      ..color = ui.Color(ink)
      ..blendMode = blend,
  );
}

List<Glow> _dense(double dx, double dy, {double scale = 1, bool dark = false}) => [
  (Transform(scale: scale, translateX: dx, translateY: dy), [
    for (var i = 0; i < 6; i++) _slanted(i * 5.3, i * 2.9, _yellow, dark: dark),
    _slanted(9.6, 4.2, _green, dark: dark),
  ]),
  (Transform(scale: scale * 1.37, translateX: dx + 6.6, translateY: dy + 9.1), [
    _slanted(2.2, 1.7, _green, dark: dark),
    _slanted(7.9, 3.3, _yellow, dark: dark),
  ]),
];

Future<(List<int>, List<ui.Rect?>)> _placed(
  List<Glow> glow, {
  required bool bounded,
  bool dark = false,
  void Function(ui.Canvas)? place,
}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..clipRect(_view);
  canvas.drawColor(dark ? const Color(0xff1e1f22) : const Color(0xfffff8e0), ui.BlendMode.src);
  canvas.drawRect(const ui.Rect.fromLTWH(20, 0, 9, 120), ui.Paint()..color = const Color(0xff1565c0));
  place?.call(canvas);
  final layered = _LayerCanvas(canvas, bounded: bounded);
  paintGlow(layered, glow);
  final picture = recorder.endRecording();
  final image = await picture.toImage(_view.width.toInt(), _view.height.toInt());
  final pixels = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  picture.dispose();
  return (pixels, layered.layers);
}

int _surface(List<ui.Rect?> layers) => layers.fold(0, (sum, layer) {
  final shown = (layer ?? _view).intersect(_view);
  return shown.isEmpty ? sum : sum + (shown.right.ceil() - shown.left.floor()) * (shown.bottom.ceil() - shown.top.floor());
});

Future<List<int>> _expectSamePixels(List<Glow> glow, {bool dark = false, void Function(ui.Canvas)? place}) async {
  final (pixels, _) = await _placed(glow, bounded: true, dark: dark, place: place);
  final (whole, _) = await _placed(glow, bounded: false, dark: dark, place: place);
  expect(pixels, whole);
  return pixels;
}

void main() {
  test('many highlighters of one colour are blended with the page only once', () {
    final canvas = _Recording();
    paintGlow(canvas, _glow(ui.BlendMode.darken));
    int blends(Symbol method, int at) => canvas.invocations
        .where((i) => i.invocation.memberName == method)
        .where((i) => (i.invocation.positionalArguments[at] as ui.Paint).blendMode == ui.BlendMode.darken)
        .length;
    expect((blends(#saveLayer, 1), blends(#drawPath, 1)), (1, 1));
  });

  test('white stays above earlier repeated coloured highlights', () async {
    final glow = _glow(ui.BlendMode.darken);
    glow.last.$2.add(_slanted(5, 4, 0xffffffff));
    final together = await _pixels((canvas) => paintGlow(canvas, glow));
    final ordered = await _pixels((canvas) {
      for (final (transform, paths) in glow) {
        for (final path in paths) {
          paintGlow(canvas, [(transform, [path])]);
        }
      }
    });
    expect(together, ordered);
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

  test('a blend layer covers only the marks, at the edge of the view and beyond it', () async {
    final whole = _view.width * _view.height;
    for (final (at, share) in [(const ui.Offset(50.3, 40.7), 0.35), (const ui.Offset(-40.6, -20.2), 0.15), (const ui.Offset(400, 300), 0.0)]) {
      final (_, layers) = await _placed(_dense(at.dx, at.dy), bounded: true);
      expect(layers, hasLength(2));
      expect(_surface(layers), lessThanOrEqualTo(2 * whole * share), reason: '$at');
    }
  });

  test('nothing to blend opens no layer', () async {
    final empty = (ui.Path(), _mark(0, 0, _yellow, ui.BlendMode.darken).$2);
    expect((await _placed(const [], bounded: true)).$2, isEmpty);
    expect((await _placed([(const Transform(scale: 1, translateX: 9, translateY: 9), [empty, empty])], bounded: true)).$2, isEmpty);
  });

  test('an empty path does not stretch the layer to its origin', () async {
    final empty = (ui.Path(), _slanted(0, 0, _yellow).$2);
    final (_, layers) = await _placed([
      (const Transform(scale: 1, translateX: 0, translateY: 0), [empty]),
      ..._dense(100.4, 80.6),
    ], bounded: true);
    expect(layers.first!.left, greaterThan(90));
  });

  for (final dark in [false, true]) {
    test('layer bounds keep every pixel on ${dark ? 'dark' : 'light'} paper', () async {
      final (bare, _) = await _placed(const [], bounded: true, dark: dark);
      for (final (dx, dy) in [(50.3, 40.7), (50.5, 40.5), (12.999, 7.001), (-20.6, -9.2), (140.4, 100.8)]) {
        for (final scale in [0.37, 1.0, 2.63]) {
          for (final ratio in [1.0, 1.25, 2.0]) {
            for (final darkInk in {false, dark}) {
              await _expectSamePixels(_dense(dx / ratio, dy / ratio, scale: scale, dark: darkInk),
                  dark: dark, place: (canvas) => canvas.scale(ratio));
            }
          }
        }
      }
      expect(await _expectSamePixels(_dense(50.3, 40.7, dark: dark), dark: dark), isNot(bare));
      expect(await _expectSamePixels(_dense(400, 300, dark: dark), dark: dark), bare);
    });
  }

  test('layer bounds keep every pixel when turned, stretched, shrunk or clipped', () async {
    final (bare, _) = await _placed(const [], bounded: true);
    for (final place in <void Function(ui.Canvas)>[
      (canvas) => canvas..translate(70.3, 20.8)..rotate(math.pi / 5)..scale(1.3, 0.6),
      (canvas) => canvas..translate(60.3, 50.8)..scale(0.07),
      (canvas) => canvas..translate(90.3, 60.8)..scale(-1.2, 0.9),
      (canvas) => canvas..clipRect(const ui.Rect.fromLTRB(20.4, 14.7, 41.3, 33.6)),
    ]) {
      expect(await _expectSamePixels(_dense(12.4, 9.3), place: place), isNot(bare));
    }
  });

  test('a layer leaves room for antialiasing however small the marks are drawn', () async {
    final box = _slanted(0, 0, _yellow).$1.getBounds();
    for (final scale in [0.07, 1.0, 2.63]) {
      final (_, layers) = await _placed([
        (const Transform(scale: 1, translateX: 0, translateY: 0), [_slanted(0, 0, _yellow), _slanted(0, 0, _yellow)]),
      ], bounded: true, place: (canvas) => canvas.scale(scale));
      final layer = layers.single!;
      expect(layer.left, lessThan(box.left * scale - 1));
      expect(layer.bottom, greaterThan(box.bottom * scale + 1));
    }
  });

  test('layer bounds allow for rounding far from the origin', () async {
    const far = 3e8 + 1234.567, scale = 4096.0;
    final marks = [
      for (var i = 0; i < 3; i++)
        (
          ui.Path()..addRect(ui.Rect.fromLTWH(far / scale + i * 0.004, far / scale, 0.011, 0.009)),
          _slanted(0, 0, _yellow).$2,
        ),
    ];
    final (bare, _) = await _placed(const [], bounded: true);
    for (final shift in [20.3, 33.9, 51.6]) {
      final pixels = await _expectSamePixels([(Transform(scale: scale, translateX: shift - far, translateY: shift - far), marks)]);
      expect(pixels, isNot(bare));
    }
  });
}
