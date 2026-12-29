import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_frame_queue.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart' show RustLib;
import 'package:canvelis/src/rust/stroke.dart' show Mesh;
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _MutableScene extends Fake implements VelloScene {
  _MutableScene(VelloScene scene)
      : width = scene.width,
        height = scene.height,
        words = Uint32List.fromList(scene.words),
        values = Float64List.fromList(scene.values),
        points = Float32List.fromList(scene.points),
        counts = Uint32List.fromList(scene.counts),
        images = Map.of(scene.images);

  @override
  final int width;
  @override
  final int height;
  @override
  final Uint32List words;
  @override
  final Float64List values;
  @override
  final Float32List points;
  @override
  final Uint32List counts;
  @override
  final Map<int, ui.Image> images;
}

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
  final uploads = <int>[];

  @override
  Future<bool> put(int id, ui.Image image) async {
    uploads.add(id);
    return true;
  }

  @override
  void drop(int id) {}

  @override
  Future<Composed?> compose(VelloScene scene) async => (image: image.clone(), gpu: false);
}

ui.Image _image([ui.Color color = const ui.Color(0xffffffff)]) {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(color, ui.BlendMode.src);
  final picture = recorder.endRecording();
  final image = picture.toImageSync(8, 8);
  picture.dispose();
  return image;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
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

  test('a mutable external scene is compared by its current public fields', () {
    final a = _image(), b = _image();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final shown = record(asset: a);
    final peer = _MutableScene(shown);
    expect(shown.same(peer), isTrue);
    for (final buffer in <List<num>>[peer.words, peer.values, peer.points, peer.counts]) {
      final original = buffer.last;
      buffer.last = original + 1;
      expect(shown.same(peer), isFalse);
      buffer.last = original;
      expect(shown.same(peer), isTrue);
    }
    final id = peer.images.keys.single;
    peer.images[id] = b;
    expect(shown.same(peer), isFalse);
    peer.images[id] = a;
    expect(shown.same(peer), isTrue);
  });

  test('borrowing the same ink again observes edits to points, contours and paint', () {
    final mesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([0, 0, 1, 0, 1, 1, 0, 1, 2, 2, 3, 2, 3, 3, 2, 3]),
      outlineCounts: Uint32List.fromList([4, 4]),
    );
    final borrowed = VelloInk.of(mesh, null)!;
    final revision = borrowed.revision;
    VelloScene snapshot() => record(document: borrowed);
    final shown = snapshot();
    expect(snapshot().same(shown), isTrue);
    mesh.outlinePoints[4] = 2;
    final edited = snapshot();
    expect(borrowed.revision, same(revision));
    expect(edited.same(shown), isFalse);
    mesh.outlinePoints[4] = 1;
    mesh.outlineCounts.setAll(0, [3, 5]);
    expect(snapshot().same(shown), isFalse);
    mesh.outlineCounts.setAll(0, [4, 4]);
    final color = borrowed.colors.first;
    borrowed.colors[0] = color ^ 1;
    expect(snapshot().same(shown), isFalse);
    borrowed.colors[0] = color;
    expect(snapshot().same(shown), isTrue);
    expect(shown.same(edited), isFalse);
  });

  test('replacing a cached pair keeps matches and mismatches separate in both directions', () {
    final shown = record(), copy = record(), moved = record(pan: 1);
    expect(shown.same(copy), isTrue);
    expect(copy.same(shown), isTrue);
    expect(shown.same(moved), isFalse);
    expect(moved.same(shown), isFalse);
    expect(shown.same(copy), isTrue);
    expect(copy.same(moved), isFalse);
    expect(moved.same(shown), isFalse);
    expect(copy.same(shown), isTrue);
  });

  test('a finished scene keeps its compared buffers read-only', () {
    final a = record(), b = record();
    expect(a.same(b), isTrue);
    expect(() => a.words[1] = 0, throwsUnsupportedError);
    expect(() => a.values[4] = 1, throwsUnsupportedError);
    expect(() => a.points[0] = 2, throwsUnsupportedError);
    expect(() => a.counts[0] = 3, throwsUnsupportedError);
    expect(b.same(a), isTrue);
  });

  test('matching commands still require the same viewport and image generation', () {
    final a = _image(), b = _image();
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    VelloScene view(ui.Image image, double width) {
      final canvas = VelloCanvas(ui.Size(width, 8), 1, (_) => 1);
      canvas.drawImage(image, ui.Offset.zero, ui.Paint());
      return canvas.finish()!;
    }

    final shown = view(a, 8);
    expect(shown.same(view(a, 8)), isTrue);
    expect(shown.same(view(a, 9)), isFalse);
    expect(shown.same(view(b, 8)), isFalse);
  });

  test('switching documents retires a matching comparison and its late reply', () async {
    final previous = record(), current = record(document: ink(0));
    expect(previous.same(current), isTrue);
    final published = <VelloScene>[], released = <VelloScene>[];
    final queue = VelloFrameQueue<VelloScene, VelloScene>(
      (scene) async => scene,
      publish: (_, scene) => published.add(scene),
      releaseRequest: (_) {},
      releaseResult: released.add,
      equivalent: (a, b) => a.same(b),
    );
    addTearDown(queue.dispose);
    queue.submit(previous);
    queue.invalidate();
    queue.submit(current);
    await queue.whenIdle;
    expect(released, [previous]);
    expect(published, [current]);
  });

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

  test('replacing an image uses the composer ID and reuses the original on return', () async {
    final a = _image(), b = _image(const ui.Color(0xffad1457));
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    final bridge = _Compositor(a);
    final composer = VelloComposer(Frames(), compositor: bridge);
    addTearDown(composer.dispose);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    addTearDown(() => recorder.endRecording().dispose());
    VelloScene picture(ui.Image image) {
      final recording = VelloCanvas(const ui.Size(8, 8), 1, composer.idOf);
      recording.drawImage(image, ui.Offset.zero, ui.Paint());
      return recording.finish()!;
    }

    expect(composer.idOf(a), isNot(composer.idOf(b)));
    for (final image in [a, b, a]) {
      expect(composer.show(canvas, picture(image), 1), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(composer.pending, isFalse);
      expect(composer.show(canvas, picture(image), 1), isTrue);
    }
    expect(bridge.uploads, [composer.idOf(a), composer.idOf(b)]);
    expect(composer.jobs, 3);
  });

  test('Rust undo and canvas replacement invalidate the displayed recording', () async {
    await RustLib.init();
    final (composer, canvas) = setup();
    VelloScene snapshot() {
      final frame = core.frame(width: 120, height: 120, frameIntervalUs: BigInt.from(8333));
      final recording = VelloCanvas(const ui.Size(120, 120), 1, composer.idOf);
      for (final tile in frame.tiles) {
        final at = tile.transform;
        recording.save();
        recording.translate(at.translateX, at.translateY);
        recording.scale(at.scale);
        recording.drawInk(VelloInk.of(tile.changedMesh!, tile.changedStyles)!);
        recording.restore();
      }
      return recording.finish()!;
    }

    VelloScene draw(double y) {
      core.setTool(tool: core.Tool.draw);
      core.pointerDown(id: BigInt.one, x: 20, y: y, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 60, y: y, tUs: BigInt.from(1000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
      final scene = snapshot();
      expect(scene.points, isNotEmpty);
      return scene;
    }

    Future<void> display(VelloScene scene) async {
      expect(composer.show(canvas, scene, 1), isFalse);
      await Future<void>.value();
      expect(composer.show(canvas, scene, 1), isTrue);
    }

    core.newCanvas();
    final empty = snapshot();
    final first = draw(20);
    await display(first);
    core.undo();
    final undone = snapshot();
    expect(undone.same(empty), isTrue);
    await display(undone);
    core.redo();
    final restored = snapshot();
    expect(restored.same(first), isTrue);
    await display(restored);
    core.newCanvas();
    expect(snapshot().same(empty), isTrue);
    final second = draw(60);
    expect(second.same(first), isFalse);
    await display(second);
    expect(composer.jobs, 4);
  });

  test('switching documents and back replaces the displayed ink at the same viewport', () async {
    final (composer, canvas) = setup();
    final second = ink(1);
    for (final document in [original, second, original]) {
      expect(composer.show(canvas, record(document: document), 1), isFalse);
      await Future<void>.value();
      expect(composer.show(canvas, record(document: document), 1), isTrue);
    }
    expect(composer.jobs, 3);
    expect(composer.pending, isFalse);
  });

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

  test('benchmark fresh idle recordings against one displayed ink scene', () async {
    final (composer, canvas) = setup();
    const strokes = 1024, samples = 64;
    final document = List.generate(strokes, (i) {
      final x = (i % 32) / 4, y = (i ~/ 32) / 4;
      return VelloInk.of(rectMesh(x, y, x + 0.2, y + 0.1), [outlineRun(0xff112233)])!;
    });
    _MeasuredScene snapshot() {
      final recording = VelloCanvas(const ui.Size(8, 8), 1, ids.idOf);
      for (final stroke in document) {
        recording.drawInk(stroke);
      }
      return _MeasuredScene(recording.finish()!);
    }

    final shown = snapshot();
    expect(composer.show(canvas, shown, 1), isFalse);
    await Future<void>.value();
    var ticks = 0;
    for (var i = -8; i < samples; i++) {
      final incoming = snapshot();
      expect(composer.show(canvas, incoming, 1), isTrue);
      expect(incoming.comparisons, 1);
      if (i >= 0) ticks += incoming.elapsed.elapsedTicks;
    }
    expect(shown.comparisons, 0);
    expect(composer.jobs, 1);
    final micros = ticks * 1000000 / Stopwatch().frequency / samples;
    debugPrint('BENCHMARK scene fresh idle strokes=$strokes floats=${shown.scene.points.length} '
        'samples=$samples usPerComparison=$micros');
  });

  for (final mode in ['idle', 'rebuilt idle', 'pan', 'edit']) {
    test('benchmark $mode repeated comparisons of finished recordings', () {
      const samples = 64, repeats = 32;
      final mesh = Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List(65536),
        outlineCounts: Uint32List.fromList(List.filled(1024, 32)),
      );
      final borrowed = VelloInk.of(mesh, null)!;
      final shown = record(document: borrowed);
      final unchanged = mode == 'idle' || mode == 'rebuilt idle';
      final first = Stopwatch(), repeated = Stopwatch();
      var matches = 0;
      for (var i = -8; i < samples; i++) {
        if (mode == 'edit') mesh.outlinePoints.last = i + 10.0;
        final document = mode == 'edit' || mode == 'rebuilt idle' ? VelloInk.of(mesh, null)! : borrowed;
        final next = record(document: document, pan: mode == 'pan' ? 1 : 0);
        if (i >= 0) first.start();
        final equal = next.same(shown);
        first.stop();
        expect(equal, unchanged);
        if (i >= 0) repeated.start();
        for (var j = 0; j < repeats; j++) {
          if (shown.same(next)) matches++;
        }
        repeated.stop();
      }
      expect(matches, unchanged ? (samples + 8) * repeats : 0);
      debugPrint('BENCHMARK scene $mode floats=${shown.points.length} samples=$samples repeats=$repeats '
          'firstUs=${first.elapsedMicroseconds / samples} repeatedUs=${repeated.elapsedMicroseconds / samples / repeats}');
    });
  }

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
