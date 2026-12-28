import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _MeasuredScene extends Fake implements VelloScene {
  _MeasuredScene(this.scene);

  final VelloScene scene;
  final elapsed = Stopwatch();
  int comparisons = 0;

  @override
  int get outputBytes => scene.outputBytes;

  @override
  Map<int, ui.Image> get images => scene.images;

  @override
  bool same(VelloScene? other) {
    if (identical(this, other)) return true;
    if (other == null) return false;
    comparisons++;
    elapsed.start();
    final equal = scene.same((other as _MeasuredScene).scene);
    elapsed.stop();
    return equal;
  }
}

class _Compositor extends Fake implements VelloCompositor {
  _Compositor(this.image);

  final ui.Image image;

  @override
  Future<Composed?> compose(VelloScene scene) async => (image: image.clone(), gpu: false);
}

ui.Image _image() {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xffffffff), ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(8, 8);
  picture.dispose();
  return image;
}

void main() {
  final ids = VelloImageIds();
  VelloInk ink(double x) => VelloInk.of(rectMesh(x, 0, 5, 5), [outlineRun(0xff112233)])!;
  final original = ink(0);

  VelloScene record({double pan = 0, int color = 0xff112233, VelloInk? document, ui.Image? asset, int fills = 1}) {
    final canvas = VelloCanvas(const ui.Size(8, 8), 1, ids.idOf)..translate(pan, 0);
    final paint = ui.Paint();
    for (var i = 0; i < fills; i++) {
      canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 2, 2), paint);
    }
    canvas.drawInk(document ?? original);
    canvas.drawRect(const ui.Rect.fromLTWH(3, 3, 2, 2), paint..color = ui.Color(color));
    if (asset != null) canvas.drawImage(asset, ui.Offset.zero, paint);
    return canvas.finish()!;
  }

  test('returning to a scene after an edit still checks every new recording', () {
    final a = _image(), b = _image();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final shown = record(asset: a);
    for (final changed in [
      record(asset: b),
      record(asset: a, pan: 1),
      record(asset: a, color: 0xff445566),
      record(asset: a, document: ink(1)),
    ]) {
      expect(changed.same(shown), isFalse);
      expect(record(asset: a, document: ink(0)).same(shown), isTrue);
      expect(shown.same(changed), isFalse);
    }
  });

  (VelloComposer, ui.Canvas) setup() {
    final image = _image();
    addTearDown(image.dispose);
    final composer = VelloComposer(Frames(), compositor: _Compositor(image));
    addTearDown(composer.dispose);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    addTearDown(() => recorder.endRecording().dispose());
    return (composer, canvas);
  }

  test('undo while a window renders keeps the displayed scene and discards the late edit', () async {
    final (composer, canvas) = setup();
    expect(composer.show(canvas, record(), 1), isFalse);
    await Future<void>.value();
    expect(composer.show(canvas, record(), 1, slot: 'window'), isFalse);
    await Future<void>.value();
    expect(composer.show(canvas, record(pan: 1), 1, slot: 'window'), isFalse);
    expect(composer.show(canvas, record(document: ink(0)), 1, slot: 'window'), isTrue);
    await Future<void>.value();
    expect(composer.stale, 1);
    expect(composer.jobs, 3);
    expect(composer.pending, isFalse);
    expect(composer.show(canvas, record(), 1, slot: 'window'), isTrue);
  });

  for (final mode in ['idle', 'pan', 'edit']) {
    test('benchmark $mode compares each incoming scene with the displayed scene once', () async {
      final (composer, canvas) = setup();
      const fills = 1024, samples = 64;
      var comparisons = 0, ticks = 0;
      for (var i = -8; i < samples; i++) {
        final scene = _MeasuredScene(record(
          fills: fills,
          pan: mode == 'pan' ? (i % 2).toDouble() : 0,
          color: mode == 'edit' && i.isOdd ? 0xff445566 : 0xff112233,
        ));
        expect(composer.show(canvas, scene, 1), mode == 'idle' && i != -8);
        await Future<void>.value();
        expect(composer.pending, isFalse);
        if (i >= 0) {
          comparisons += scene.comparisons;
          ticks += scene.elapsed.elapsedTicks;
        }
      }
      final micros = ticks * 1000000 / Stopwatch().frequency;
      debugPrint('BENCHMARK scene $mode fills=$fills samples=$samples comparisons=$comparisons us=$micros');
      expect(comparisons, samples);
    });
  }
}
