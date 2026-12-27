import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/canvas/render/vello_screen_upload.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter/painting.dart' show debugDisableShadows;
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';
import '../../support/render_frames.dart' show f32, square, styled;

final _requireGpu = Platform.environment['CANVELIS_REQUIRE_GPU'] != null;

Future<ui.Image> _image(int width, int height, void Function(ui.Canvas) draw) async {
  final recorder = ui.PictureRecorder();
  draw(ui.Canvas(recorder));
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  return image;
}

Future<Uint8List> _png(int width, int height, void Function(ui.Canvas) draw) async {
  final image = await _image(width, height, draw);
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  return png.buffer.asUint8List();
}

class _Job {
  _Job(this.scene);

  final VelloScene scene;
  final done = Completer<Composed?>();
}

class _FakeCompositor implements VelloCompositor {
  final jobs = <_Job>[];
  final put_ = <int>[];
  final dropped = <int>[];

  Completer<bool>? putGate;

  @override
  Future<bool> put(int id, ui.Image image) async {
    put_.add(id);
    return putGate?.future ?? true;
  }

  @override
  void drop(int id) => dropped.add(id);

  int trims = 0;

  @override
  Future<void> trim() async => trims++;

  @override
  Future<Composed?> compose(VelloScene scene) {
    final job = _Job(scene);
    jobs.add(job);
    return job.done.future;
  }

  Future<void> finish(int i, {bool fail = false}) async {
    final scene = jobs[i].scene;
    jobs[i].done.complete(fail ? null : (image: await _image(scene.width, scene.height, (_) {}), gpu: false));
    await Future<void>.delayed(Duration.zero);
  }
}

VelloScene _record(void Function(VelloCanvas) paint, {double ratio = 1, int Function(ui.Image)? idOf}) {
  final canvas = VelloCanvas(const ui.Size(10, 10), ratio, idOf ?? (_) => 7);
  paint(canvas);
  return canvas.finish()!;
}

PaperSpecOut _paper(PaperPattern pattern, {int color = 0xFFFFFFFF, PaperPattern base = PaperPattern.grid,
        bool margin = false, int? image, bool cover = true}) =>
    PaperSpecOut(pattern: pattern, paperColor: color, basePattern: base, spacingMm: 6, marginEnabled: margin,
        marginMm: 20, lineColor: 0xFF3D7BD9, imageAssetId: image, imageCoverFit: cover);

VisibleTile _tile(BigInt id, Mesh? mesh, int color, {bool highlighter = false, double x = 0, double y = 0,
        double scale = 1}) =>
    VisibleTile(id: id, transform: Transform(scale: scale, translateX: x, translateY: y), changedMesh: mesh,
        changedStyles: mesh == null ? null : [styled(mesh, color, highlighter: highlighter)], bounds: Float32List(4));

EmbedFrame _embed(int id, int asset, List<double> ltwh, {bool damaged = false}) =>
    EmbedFrame(id: id, assetId: asset, name: '', rect: Float64List.fromList(ltwh), kind: EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: damaged, selected: false, fullLength: false, seeThrough: false);

FrameOut _infinite(PaperSpecOut paper, List<VisibleTile> tiles, List<EmbedFrame> images,
        {InfinitePatternFrame? pattern}) =>
    FrameOut(floatingEmbeds: const [], pinnedEmbeds: images, tiles: tiles, activeMesh: _none,
        spaceKind: SpaceKind.infinite, infinitePaper: paper, infinitePattern: pattern ?? _pattern, pages: const [],
        activePageIndex: 0, pageCount: 0);

final _none = Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0),
    outlineCounts: Uint32List(0));
const _pattern = InfinitePatternFrame(coarseSpacingPx: 32, fineSpacingPx: 8, fineAlpha: 0.5, phaseXPx: 3.5,
    phaseYPx: 5.25);

PageFrameOut _page(int id, List<double> ltrb, PaperSpecOut paper, List<VisibleTile> tiles,
        {List<EmbedFrame> images = const [], bool overflow = false}) =>
    PageFrameOut(pinnedEmbeds: images, pageId: BigInt.from(id), pageNumber: id, rectScreen: f32(ltrb), paper: paper,
        tiles: tiles, activeMesh: _none, hasOverflow: overflow);

FrameOut _paged(List<PageFrameOut> pages) => FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [],
    tiles: const [], activeMesh: _none, spaceKind: SpaceKind.pages, pages: pages, activePageIndex: 0,
    pageCount: pages.length);

typedef _Diff = ({int far, int pixels, int worst});

Future<_Diff> _compare(ui.Image a, ui.Image b, {int tolerance = 24}) async {
  expect((a.width, a.height), (b.width, b.height));
  final x = (await a.toByteData())!, y = (await b.toByteData())!;
  var far = 0, worst = 0;
  for (var i = 0; i < x.lengthInBytes; i += 4) {
    var most = 0;
    for (var c = 0; c < 4; c++) {
      final d = (x.getUint8(i + c) - y.getUint8(i + c)).abs();
      if (d > most) most = d;
    }
    if (most > worst) worst = most;
    if (most > tolerance) far++;
  }
  return (far: far, pixels: x.lengthInBytes ~/ 4, worst: worst);
}

class _Rig {
  _Rig({required bool gpu, EmbedImages? embeds}) {
    vello = VelloTiles(Frames(), preferGpu: gpu);
    _ready = Completer<void>();
    final frames = Frames(() {
      if (!_ready.isCompleted) _ready.complete();
    });
    composer = VelloComposer(frames, preferGpu: gpu);
    presenter = FlutterPresenter(
      vello: vello,
      composer: composer,
      embeds: embeds,
      screenUpload: ScreenUpload(composer.compositor, frames: frames),
    );
  }

  late Completer<void> _ready;

  late final VelloTiles vello;
  late final VelloComposer composer;
  late final FlutterPresenter presenter;

  Future<ui.Image> paint(FrameOut frame, ui.Size size, double ratio, {double? pixelRatio}) =>
      _image((size.width * ratio).ceil(), (size.height * ratio).ceil(), (canvas) {
        canvas.scale(ratio);
        if (pixelRatio == null) {
          final reference = presenter.createExportPresenter(decoded: presenter.embeds);
          try {
            reference.paintExportScreen(canvas, frame, pixelRatio: ratio);
          } finally {
            reference.dispose();
          }
        } else {
          presenter.paint(canvas, frame, selectionChrome: false, pixelRatio: pixelRatio);
        }
      });

  Future<ui.Image> composed(FrameOut frame, ui.Size size, double ratio) async {
    _ready = Completer<void>();
    final before = composer.composedFrames;
    for (var attempt = 0; attempt < 10; attempt++) {
      _ready = Completer<void>();
      final image = await paint(frame, size, ratio, pixelRatio: ratio);
      image.dispose();
      if (composer.composedFrames > before) {
        await presenter.screenUpload.whenIdle.timeout(const Duration(seconds: 20));
        if (presenter.screenUpload.shownFrame == frame) {
          return paint(frame, size, ratio, pixelRatio: ratio);
        }
      }
      await _ready.future.timeout(const Duration(seconds: 20));
    }
    fail('Vello did not compose the requested frame');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  debugDisableShadows = false;
  late int photo, wide;
  setUpAll(() async {
    await RustLib.init();
    newCanvas();
    final quarters = await _png(8, 8, (c) {
      c.drawRect(const ui.Rect.fromLTWH(0, 0, 4, 4), ui.Paint()..color = const ui.Color(0xFFE53935));
      c.drawRect(const ui.Rect.fromLTWH(4, 0, 4, 4), ui.Paint()..color = const ui.Color(0xFF1E88E5));
      c.drawRect(const ui.Rect.fromLTWH(0, 4, 4, 4), ui.Paint()..color = const ui.Color(0xFF43A047));
      c.drawRect(const ui.Rect.fromLTWH(4, 4, 4, 4), ui.Paint()..color = const ui.Color(0x80FDD835));
    });
    photo = registerImageAsset(bytes: quarters, widthPx: 8, heightPx: 8, mimeIsJpeg: false);
    final band = await _png(16, 4, (c) {
      c.drawRect(const ui.Rect.fromLTWH(0, 0, 8, 4), ui.Paint()..color = const ui.Color(0xFF6D4C41));
      c.drawRect(const ui.Rect.fromLTWH(8, 0, 8, 4), ui.Paint()..color = const ui.Color(0xFF00ACC1));
    });
    wide = registerImageAsset(bytes: band, widthPx: 16, heightPx: 4, mimeIsJpeg: false);
  });

  group('VelloCanvas', () {
    test('records fills, strokes, lines, dots, clips, layers and images in device pixels', () async {
      final image = await _image(4, 2, (_) {});
      final scene = _record(ratio: 2, (c) {
        c.drawRect(const ui.Rect.fromLTRB(1, 1, 3, 3), ui.Paint()..color = const ui.Color(0xFF102030));
        c.save();
        c.translate(1, 0);
        c.clipRect(const ui.Rect.fromLTRB(0, 0, 4, 4));
        c.saveLayer(null, ui.Paint()..color = const ui.Color(0x80FFFFFF));
        c.drawRect(const ui.Rect.fromLTRB(0, 0, 4, 4), ui.Paint()
          ..color = const ui.Color(0xFF000000)
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = 1);
        c.restore();
        c.saveLayer(const ui.Rect.fromLTRB(0, 0, 2, 2), ui.Paint()..blendMode = ui.BlendMode.multiply);
        c.drawLine(ui.Offset.zero, const ui.Offset(4, 0), ui.Paint()..strokeWidth = 2);
        c.restore();
        c.restore();
        c.drawPoints(ui.PointMode.points, const [ui.Offset(5, 5)], ui.Paint()
          ..strokeWidth = 2
          ..strokeCap = ui.StrokeCap.round);
        c.drawImageRect(image, const ui.Rect.fromLTRB(0, 0, 4, 2), const ui.Rect.fromLTRB(2, 2, 6, 3), ui.Paint());
      });
      image.dispose();
      expect(scene.words, [
        0, 0xFF102030, 1,
        2, 3, 0, 0xFF000000, 2, 6,
        2, 5, 0, 0xFF000000, 1, 6, 6, 6,
        0, 0xFF000000, 1,
        1, 7, 0,
      ]);
      expect(scene.values.sublist(0, 6), [2, 0, 0, 2, 0, 0], reason: 'the fill maps logical to device pixels');
      expect(scene.values.sublist(6, 10), [2, 0, 10, 8], reason: 'the clip is in device pixels');
      expect(scene.values[10], closeTo(0.5, 0.01), reason: 'group opacity from the layer paint');
      expect(scene.values.sublist(11, 17), [2, 0, 0, 2, 2, 0]);
      expect(scene.values.sublist(17, 21), [2, 0, 6, 4], reason: 'the layer bounds clip it');
      expect(scene.values.sublist(scene.values.length - 10),
          [0, 0, 4, 2, 2, 0, 0, 1, 4, 4], reason: 'image source and its map onto the destination');
      expect(scene.counts.sublist(0, 3), [4, 4, 4], reason: 'a stroked rectangle is a ring of two contours');
      expect(scene.counts[4], greaterThanOrEqualTo(8), reason: 'a round dot is a polygon');
      expect(scene.images.keys, [7]);
    });

    test('a rounded clip keeps its corners past the edge of the screen', () {
      final scene = _record(ratio: 2, (c) {
        c.save();
        c.clipRRect(ui.RRect.fromLTRBR(1, 1, 3, 3, const ui.Radius.circular(0.5)));
        c.restore();
      });
      expect(scene.words, [8, 6]);
      expect(scene.values, [2, 2, 6, 6, 1]);
      final canvas = VelloCanvas(const ui.Size(4, 4), 1, (_) => 1, completeFrame: true)
        ..save()
        ..clipRRect(ui.RRect.fromLTRBR(2, 2, 900, 900, const ui.Radius.circular(1)))
        ..restore();
      expect(canvas.finish()!.values, [2, 2, 5, 5, 1]);
    });

    test('refuses what Vello cannot match', () async {
      final image = await _image(2, 2, (_) {});
      final paragraph = (ui.ParagraphBuilder(ui.ParagraphStyle())..addText('x')).build()
        ..layout(const ui.ParagraphConstraints(width: 20));
      for (final (name, paint) in <(String, void Function(VelloCanvas))>[
        ('path', (c) => c.drawPath(ui.Path()..addOval(const ui.Rect.fromLTWH(0, 0, 4, 4)), ui.Paint())),
        ('text', (c) => c.drawParagraph(paragraph, ui.Offset.zero)),
        ('rounded rectangle', (c) => c.drawRRect(ui.RRect.fromLTRBR(0, 0, 4, 4, const ui.Radius.circular(1)), ui.Paint())),
        ('translucent image', (c) => c.drawImage(image, ui.Offset.zero, ui.Paint()..color = const ui.Color(0x80000000))),
        ('uneven rounded clip', (c) => c.clipRRect(ui.RRect.fromLTRBAndCorners(0, 0, 4, 4, topLeft: const ui.Radius.circular(1)))),
        ('turned clip', (c) => c..rotate(0.3)..clipRect(const ui.Rect.fromLTWH(0, 0, 4, 4))),
        ('blend', (c) => c.drawRect(const ui.Rect.fromLTWH(0, 0, 4, 4), ui.Paint()..blendMode = ui.BlendMode.screen)),
        ('hairline', (c) => c.drawLine(ui.Offset.zero, const ui.Offset(4, 4), ui.Paint())),
        ('picture', (c) {
          final recorder = ui.PictureRecorder();
          ui.Canvas(recorder);
          c.drawPicture(recorder.endRecording());
        }),
      ]) {
        final canvas = VelloCanvas(const ui.Size(4, 4), 1, (_) => 1);
        paint(canvas);
        expect(canvas.refused, isNotNull, reason: name);
        expect(canvas.finish(), isNull, reason: name);
      }
      image.dispose();
      paragraph.dispose();
    });

    test('ink keeps its layers, colors and contours', () {
      final mesh = square(0, 0, 4, 4, copies: 2);
      final runs = [
        StyleRun(color: 0xFF112233, isHighlighter: false, indexStart: 0, indexCount: 0, outlineStart: 0,
            outlineCount: 1, outlinePointStart: 0, bounds: f32([0, 0, 4, 4])),
        StyleRun(color: 0xFFFFEE00, isHighlighter: true, indexStart: 0, indexCount: 0, outlineStart: 1,
            outlineCount: 1, outlinePointStart: 8, bounds: f32([0, 0, 4, 4])),
      ];
      for (final (overlap, group) in [(HighlighterOverlap.blend, 4), (HighlighterOverlap.darken, 5)]) {
        final ink = VelloInk.of(mesh, runs, overlap: overlap)!;
        final scene = _record((c) => c
          ..translate(2, 3)
          ..drawInk(ink));
        expect(scene.words, [0, 0xFF112233, 1, group, 0, ink.colors[1], 1, 6]);
        expect(scene.points, mesh.outlinePoints);
        expect(scene.values.sublist(0, 6), [1, 0, 0, 1, 2, 3]);
      }
    });
  });

  group('VelloComposer', () {
    test('page text keeps four Flutter images without keeping uploaded copies or charging the output', () async {
      final memory = PictureMemory(limit: 100 * 100 * 4);
      final fake = _FakeCompositor();
      final upload = ScreenUpload(fake, memory: memory);
      final presenter = FlutterPresenter(composer: VelloComposer(Frames(), compositor: fake, memory: memory), screenUpload: upload)
        ..viewport = const ui.Size.square(100);
      final frame = _paged([_page(1, [0, 0, 100, 100], _paper(PaperPattern.blank), [], images: [
        for (var i = 1; i < 10; i++)
          if (i.isOdd)
            EmbedFrame(id: i, name: '', assetId: 0, textStamp: 1, kind: EmbedKind.text, pageWidth: 120, damaged: false,
                selected: false, fullLength: false, seeThrough: true, rect: Float64List.fromList([0, 0, 50, 50]))
          else
            _embed(i, 0, [0, 0, 10, 10]),
      ])]);
      presenter.update(frame);
      final recorder = ui.PictureRecorder();
      presenter.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
      recorder.endRecording().dispose();
      await pumpEventQueue();
      final images = fake.jobs.single.scene.images.values;
      expect(images, hasLength(5));
      expect(images.where((image) => !image.debugDisposed), hasLength(4));
      await fake.finish(0);
      expect(fake.dropped, fake.put_);
      expect(memory.used, 0);
      expect(upload.imageBytes, 40000);
      presenter.dispose();
      expect(images.every((image) => image.debugDisposed), isTrue);
    });

    test('full picture memory keeps the first upload and still composes the next frame', () async {
      final memory = PictureMemory(limit: 64);
      final first = _FakeCompositor(), second = _FakeCompositor();
      final shown = ScreenUpload(first, memory: memory), other = ScreenUpload(second, memory: memory);
      final image = await _image(4, 4, (_) {});
      addTearDown(image.dispose);
      ScreenUploadRequest request(ScreenUpload upload, double x) => ScreenUploadRequest(
          _record(idOf: upload.ids.idOf, (c) => c.drawImage(image, ui.Offset(x, 0), ui.Paint())), _paged([]), 1, 0, const []);

      shown.submit(request(shown, 0));
      await pumpEventQueue();
      expect(first.jobs, hasLength(1));
      await first.finish(0);
      expect(memory.used, 64);
      for (var i = 0; i < 2; i++) {
        final next = request(other, i.toDouble());
        other.submit(next);
        await pumpEventQueue();
        await second.finish(i);
        expect(other.shownFrame, same(next.frame));
        expect(other.imageBytes, 400);
        expect(second.dropped, second.put_);
        expect(first.dropped, isEmpty);
        expect(memory.used, 64);
      }
      expect(second.put_, hasLength(2));
      shown.dispose();
      other.dispose();
      expect(memory.used, 0);
    });

    test('screen uploads reuse only current images and free them under pressure or after a failed composition', () async {
      final memory = PictureMemory(limit: 900);
      final fake = _FakeCompositor();
      final upload = ScreenUpload(fake, memory: memory);
      final a = await _image(4, 4, (_) {}), b = await _image(4, 4, (_) {});
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      final frame = _paged([]);
      ScreenUploadRequest request(ui.Image image, double x) {
        final canvas = VelloCanvas(const ui.Size(10, 10), 1, upload.ids.idOf);
        canvas.drawImage(image, ui.Offset(x, 0), ui.Paint());
        return ScreenUploadRequest(canvas.finish()!, frame, 1, 0, const []);
      }

      final first = request(a, 0);
      upload.submit(first);
      await pumpEventQueue();
      await fake.finish(0);
      expect(first.images, isEmpty);
      final sameView = request(a, 0);
      expect(upload.submit(sameView), isTrue);
      expect(sameView.images, isEmpty);
      upload.submit(request(a, 1));
      await pumpEventQueue();
      expect(fake.put_, hasLength(1));
      await fake.finish(1);
      expect(memory.used, 64);
      final id = fake.put_.single;
      upload.submit(request(b, 1));
      await pumpEventQueue();
      expect(fake.dropped, [id]);
      await fake.finish(2);
      final replacement = fake.put_.last;
      expect(replacement, isNot(id));
      memory.relieve(hidden: false);
      expect(fake.dropped, [id, replacement]);
      expect(memory.used, 0);
      upload.submit(request(b, 2));
      await pumpEventQueue();
      await fake.finish(3, fail: true);
      expect(fake.dropped, [id, replacement, replacement]);
      upload.submit(request(b, 2));
      await pumpEventQueue();
      await fake.finish(4);
      expect(fake.put_, [id, replacement, replacement, replacement]);
      upload.dispose();
      expect(fake.dropped, fake.put_);
      expect(memory.used, 0);
    });

    test('screen upload drops superseded clones and retires a late image once', () async {
      final fake = _FakeCompositor()..putGate = Completer<bool>();
      final memory = PictureMemory(limit: 900);
      final upload = ScreenUpload(fake, memory: memory);
      final image = await _image(4, 4, (_) {});
      addTearDown(image.dispose);
      ScreenUploadRequest at(double x) {
        final canvas = VelloCanvas(const ui.Size(10, 10), 1, upload.ids.idOf)..drawImage(image, ui.Offset(x, 0), ui.Paint());
        return ScreenUploadRequest(canvas.finish()!, _paged([]), 1, 0, const []);
      }
      final first = at(0), second = at(1), third = at(2);
      upload.submit(first);
      upload.submit(second);
      final clone = second.images.values.single;
      upload.submit(third);
      expect(clone.debugDisposed, isTrue);
      upload.dispose();
      expect(third.images, isEmpty);
      fake.putGate!.complete(true);
      await pumpEventQueue();
      if (fake.jobs.isNotEmpty) await fake.finish(0);
      await upload.whenIdle;
      expect(first.images, isEmpty);
      expect(fake.dropped, [fake.put_.single]);
      expect(memory.used, 0);
    });

    test('scene equality follows the camera, recolouring, undo, document geometry and replaced assets', () async {
      final a = await _image(4, 4, (_) {}), b = await _image(4, 4, (_) {});
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      final ids = VelloImageIds();
      VelloInk line(int color, double x) {
        final mesh = rectMesh(x, 0, 5, 5);
        return VelloInk.of(mesh, [outlineRun(color)])!;
      }
      final red = line(0xffff0000, 1);
      VelloScene scene(VelloInk ink, ui.Image img, {double camera = 0, double paper = 1}) => _record(idOf: ids.idOf, (c) {
        c.translate(camera, 0);
        c.drawImage(img, ui.Offset.zero, ui.Paint());
        c.drawInk(ink);
        c.drawRect(ui.Rect.fromLTWH(paper, 0, 2, 2), ui.Paint());
      });
      final first = scene(red, a);
      expect(first.same(scene(red, a)), isTrue);
      expect(first.same(scene(red, a, camera: 2)), isFalse);
      expect(first.same(scene(red, a, paper: 2)), isFalse);
      expect(first.same(scene(red, b)), isFalse);
      expect(first.same(scene(line(0xff0000ff, 1), a)), isFalse);
      expect(first.same(scene(line(0xffff0000, 2), a)), isFalse);
      expect(first.same(scene(line(0xffff0000, 1), a)), isTrue);
    });

    test('shows only the exact view once it renders, and drops views the screen left', () async {
      final fake = _FakeCompositor();
      var ready = 0;
      final composer = VelloComposer(Frames(() => ready++), compositor: fake);
      VelloScene view(double x) => _record((c) => c.drawRect(ui.Rect.fromLTWH(x, 0, 2, 2), ui.Paint()));
      final canvas = ui.Canvas(ui.PictureRecorder());
      expect(composer.show(canvas, view(0), 1), isFalse);
      expect(composer.show(canvas, view(0), 1), isFalse, reason: 'still rendering');
      expect(composer.show(canvas, view(1), 1), isFalse, reason: 'the view moved');
      expect(fake.jobs, hasLength(1), reason: 'one view renders at a time');
      await fake.finish(0);
      expect(composer.stale, 1);
      expect(ready, 0);
      expect(composer.show(canvas, view(0), 1), isFalse, reason: 'a late view of an old place is never shown');
      expect(fake.jobs, hasLength(2));
      expect(fake.jobs[1].scene.same(view(1)), isTrue, reason: 'the latest view renders next');
      await fake.finish(1);
      expect(composer.show(canvas, view(0), 1), isFalse);
      await fake.finish(2);
      expect(ready, 1);
      expect(composer.show(canvas, view(0), 1), isTrue);
      expect(composer.show(canvas, view(1), 1), isFalse);
      expect((composer.composedFrames, composer.gpuFrames), (1, 0));
      composer.dispose();
    });

    test('a refused view falls back without asking again until it changes', () async {
      final fake = _FakeCompositor();
      final composer = VelloComposer(Frames(), compositor: fake);
      final canvas = ui.Canvas(ui.PictureRecorder());
      final scene = _record((c) => c.drawRect(const ui.Rect.fromLTWH(0, 0, 2, 2), ui.Paint()));
      composer.show(canvas, scene, 1);
      await fake.finish(0, fail: true);
      for (var i = 0; i < 3; i++) {
        expect(composer.show(canvas, scene, 1), isFalse);
      }
      expect(fake.jobs, hasLength(1));
      composer.show(canvas, _record((c) => c.drawRect(const ui.Rect.fromLTWH(1, 0, 2, 2), ui.Paint())), 1);
      expect(fake.jobs, hasLength(2));
      composer.dispose();
    });

    test('a failed screen upload asks for a frame to try again in, up to its last attempt', () async {
      final fake = _FakeCompositor();
      var frames = 0;
      final upload = ScreenUpload(fake, frames: Frames(() => frames++));
      final frame = _infinite(_paper(PaperPattern.blank), const [], const []);
      ScreenUploadRequest request() => ScreenUploadRequest(
          _record((c) => c.drawRect(const ui.Rect.fromLTWH(0, 0, 2, 2), ui.Paint())), frame, 1, 0, const []);
      for (var i = 0; i < 4; i++) {
        expect(upload.submit(request()), isFalse);
        await pumpEventQueue();
        await fake.finish(i, fail: true);
        await pumpEventQueue();
        expect(frames, i < 3 ? i + 1 : 3);
      }
      upload.submit(request());
      await pumpEventQueue();
      expect(fake.jobs, hasLength(4));
      upload.dispose();
    });

    test('sends each image once, forgets unused ones and all on dispose', () async {
      final fake = _FakeCompositor();
      final composer = VelloComposer(Frames(), compositor: fake, keepFor: 2);
      final canvas = ui.Canvas(ui.PictureRecorder());
      final a = await _image(2, 2, (_) {}), b = await _image(2, 2, (_) {});
      VelloScene view(List<ui.Image> images, double x) => _record(idOf: composer.idOf, (c) {
        for (final image in images) {
          c.drawImage(image, ui.Offset(x, 0), ui.Paint());
        }
      });
      final idA = composer.idOf(a), idB = composer.idOf(b);
      var job = 0;
      Future<void> render(VelloScene scene) async {
        composer.show(canvas, scene, 1);
        await Future<void>.delayed(Duration.zero);
        await fake.finish(job++);
      }
      await render(view([a, b], 0));
      await render(view([a], 1));
      expect(fake.put_, [idA, idB], reason: 'an image held stays held');
      await render(view([a], 2));
      await render(view([a], 3));
      expect(fake.dropped, [idB], reason: 'unused for more than two views');
      expect(composer.heldImages, 1);
      composer.dispose();
      expect(fake.dropped, [idB, idA]);
      a.dispose();
      b.dispose();
    });
    test('disposed while an image uploads, it drops that image once and composes nothing', () async {
      final fake = _FakeCompositor()..putGate = Completer<bool>();
      var ready = 0;
      final composer = VelloComposer(Frames(() => ready++), compositor: fake);
      final image = await _image(2, 2, (_) {});
      final scene = _record(idOf: composer.idOf, (c) => c.drawImage(image, ui.Offset.zero, ui.Paint()));
      composer.show(ui.Canvas(ui.PictureRecorder()), scene, 1);
      await Future<void>.delayed(Duration.zero);
      expect(fake.put_, [composer.idOf(image)]);
      composer.dispose();
      fake.putGate!.complete(true);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(fake.dropped, [composer.idOf(image)], reason: 'the uploaded image is dropped exactly once');
      expect(composer.heldImages, 0);
      expect(fake.jobs, isEmpty, reason: 'nothing composes after dispose');
      expect(ready, 0);
      composer.dispose();
      expect(fake.dropped, hasLength(1));
      image.dispose();
    });

    test('an image disposed before its view renders fails that view quietly, sending nothing', () async {
      final fake = _FakeCompositor();
      final composer = VelloComposer(Frames(), compositor: fake);
      final canvas = ui.Canvas(ui.PictureRecorder());
      final first = await _image(2, 2, (_) {}), gone = await _image(2, 2, (_) {});
      VelloScene of(ui.Image image) => _record(idOf: composer.idOf, (c) => c.drawImage(image, ui.Offset.zero, ui.Paint()));
      composer.show(canvas, of(first), 1);
      await Future<void>.delayed(Duration.zero);
      final later = of(gone);
      composer.show(canvas, later, 1);
      gone.dispose();
      await fake.finish(0);
      expect(fake.put_, [composer.idOf(first)], reason: 'the disposed image is never read');
      expect(fake.jobs, hasLength(1));
      expect(composer.pending, isFalse);
      expect(composer.show(canvas, later, 1), isFalse);
      expect(fake.jobs, hasLength(1), reason: 'the failed view is not tried again');
      composer.dispose();
      first.dispose();
    });

    VelloScene at(double x) => _record((c) => c.drawRect(ui.Rect.fromLTWH(x, 0, 2, 2), ui.Paint()));

    Future<(VelloComposer, _FakeCompositor)> showingAWhileBRenders() async {
      final fake = _FakeCompositor();
      final composer = VelloComposer(Frames(), compositor: fake);
      final canvas = ui.Canvas(ui.PictureRecorder());
      composer.show(canvas, at(0), 1);
      await fake.finish(0);
      expect(composer.show(canvas, at(0), 1), isTrue);
      expect(composer.show(canvas, at(1), 1), isFalse);
      expect(fake.jobs, hasLength(2));
      return (composer, fake);
    }

    test('back on the view it shows, a late view of the place it left never replaces it', () async {
      final (composer, fake) = await showingAWhileBRenders();
      final canvas = ui.Canvas(ui.PictureRecorder());
      expect(composer.show(canvas, at(0), 1), isTrue);
      await fake.finish(1);
      expect(composer.stale, 1);
      expect(composer.show(canvas, at(0), 1), isTrue, reason: 'the shown view stays');
      expect(fake.jobs, hasLength(2), reason: 'nothing renders again');
      composer.dispose();
    });

    test('after a refused paint, a late view never replaces the one shown', () async {
      final (composer, fake) = await showingAWhileBRenders();
      composer.refused('text');
      await fake.finish(1);
      expect(composer.stale, 1);
      expect(composer.show(ui.Canvas(ui.PictureRecorder()), at(0), 1), isTrue);
      expect(fake.jobs, hasLength(2));
      composer.dispose();
    });

    test('a view its slot left while its images upload stops before composing and keeps what it sent', () async {
      final fake = _FakeCompositor()..putGate = Completer<bool>();
      final composer = VelloComposer(Frames(), compositor: fake);
      final canvas = ui.Canvas(ui.PictureRecorder());
      final a = await _image(2, 2, (_) {}), b = await _image(2, 2, (_) {});
      final both = _record(idOf: composer.idOf, (c) {
        c.drawImage(a, ui.Offset.zero, ui.Paint());
        c.drawImage(b, const ui.Offset(4, 0), ui.Paint());
      });
      composer.show(canvas, both, 1);
      await Future<void>.delayed(Duration.zero);
      expect(fake.put_, [composer.idOf(a)]);
      final onlyA = _record(idOf: composer.idOf, (c) => c.drawImage(a, const ui.Offset(1, 0), ui.Paint()));
      composer.show(canvas, onlyA, 1);
      fake.putGate!.complete(true);
      await Future<void>.delayed(Duration.zero);
      await Future<void>.delayed(Duration.zero);
      expect(composer.cancelled, 1);
      expect(fake.put_, [composer.idOf(a)], reason: 'the image only the left view needed is never sent');
      expect(fake.jobs.single.scene.same(onlyA), isTrue, reason: 'the latest view renders, reusing the sent image');
      await fake.finish(0);
      expect(composer.show(canvas, onlyA, 1), isTrue);
      expect(composer.show(canvas, both, 1), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(fake.put_, [composer.idOf(a), composer.idOf(b)], reason: 'the cancelled view is not taken for failed');
      expect(fake.jobs, hasLength(2));
      composer.dispose();
      a.dispose();
      b.dispose();
    });

    test('floating slots share one image budget: held pixels never pass it and every view still renders',
        () async {
      final fake = _FakeCompositor();
      final composer = VelloComposer(Frames(), compositor: fake, memory: PictureMemory(limit: 2 * 4 * 4 * 4));
      final canvas = ui.Canvas(ui.PictureRecorder());
      final images = [for (var i = 0; i < 6; i++) await _image(4, 4, (_) {})];
      VelloScene pair(int i) => _record(idOf: composer.idOf, (c) {
        c.drawImage(images[2 * i], ui.Offset.zero, ui.Paint());
        c.drawImage(images[2 * i + 1], const ui.Offset(4, 0), ui.Paint());
      });
      final slots = [VelloComposer.screen, 'window 1', 'window 2'];
      var job = 0;
      for (var round = 0; round < 3; round++) {
        for (final (i, slot) in slots.indexed) {
          if (composer.show(canvas, pair(i), 1, slot: slot)) continue;
          await Future<void>.delayed(Duration.zero);
          expect(composer.heldBytes, lessThanOrEqualTo(composer.memory.limit));
          await fake.finish(job++);
          expect(composer.heldBytes, lessThanOrEqualTo(composer.memory.limit), reason: 'round $round slot $slot');
          expect(composer.show(canvas, pair(i), 1, slot: slot), isTrue, reason: 'round $round slot $slot');
        }
      }
      expect(fake.dropped, isNotEmpty, reason: 'images made room for other slots');
      final tooMany = _record(idOf: composer.idOf, (c) {
        for (final (i, image) in images.take(3).indexed) {
          c.drawImage(image, ui.Offset(i * 4.0, 0), ui.Paint());
        }
      });
      final sent = fake.put_.length;
      expect(composer.show(canvas, tooMany, 1, slot: 'window 3'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(fake.put_, hasLength(sent), reason: 'a view over the budget alone is left to Flutter, sending nothing');
      expect(fake.jobs, hasLength(job));
      expect(composer.heldBytes, lessThanOrEqualTo(composer.memory.limit));
      composer.dispose();
      expect(composer.heldBytes, 0);
      for (final image in images) {
        image.dispose();
      }
    });

    test('while a stroke is drawn only the canvas renders, and windows catch up after', () async {
      final fake = _FakeCompositor();
      final composer = VelloComposer(Frames(), compositor: fake)..writing = true;
      final canvas = ui.Canvas(ui.PictureRecorder());
      composer.show(canvas, at(0), 1, slot: 'window');
      await Future<void>.delayed(Duration.zero);
      expect(fake.jobs, isEmpty, reason: 'windows wait while writing');
      composer.show(canvas, at(1), 1);
      expect(fake.jobs.single.scene.same(at(1)), isTrue, reason: 'the canvas renders');
      await fake.finish(0);
      expect(fake.jobs, hasLength(1));
      composer.writing = false;
      expect(fake.jobs.last.scene.same(at(0)), isTrue, reason: 'the window renders once writing ends');
      await fake.finish(1);
      expect(composer.show(canvas, at(0), 1, slot: 'window'), isTrue);
      composer.dispose();
    });

    test('memory pressure frees windows and images the canvas does not need, then views render again', () async {
      final fake = _FakeCompositor();
      var ready = 0;
      final composer = VelloComposer(Frames(() => ready++), compositor: fake);
      final canvas = ui.Canvas(ui.PictureRecorder());
      final a = await _image(2, 2, (_) {}), b = await _image(2, 2, (_) {});
      VelloScene of(ui.Image image) => _record(idOf: composer.idOf, (c) => c.drawImage(image, ui.Offset.zero, ui.Paint()));
      composer.show(canvas, of(a), 1);
      await Future<void>.delayed(Duration.zero);
      await fake.finish(0);
      composer.show(canvas, of(b), 1, slot: 'window');
      await Future<void>.delayed(Duration.zero);
      await fake.finish(1);
      expect(composer.show(canvas, of(b), 1, slot: 'window'), isTrue);
      final before = ready;
      composer.relieve();
      expect((composer.heldImages, fake.trims), (1, 1));
      expect(fake.dropped, [composer.idOf(b)]);
      expect(ready, before + 1, reason: 'the screen repaints');
      expect(composer.show(canvas, of(a), 1), isTrue, reason: 'the canvas keeps its view');
      expect(composer.show(canvas, of(b), 1, slot: 'window'), isFalse, reason: 'the window draws with Flutter');
      await Future<void>.delayed(Duration.zero);
      await fake.finish(2);
      expect(composer.show(canvas, of(b), 1, slot: 'window'), isTrue, reason: 'and renders again');
      composer.dispose();
      a.dispose();
      b.dispose();
    });
  });

  test('ink beside a card keeps its color, because the shadow lies under it', () async {
    const size = ui.Size(160, 120);
    final tiles = [_tile(BigInt.from(900), square(10, 82, 150, 100), 0xFF1565C0)];
    final frame = _infinite(_paper(PaperPattern.blank), tiles, [_embed(1, photo, [30, 20, 100, 60])]);
    final presenter = FlutterPresenter();
    addTearDown(presenter.dispose);
    presenter
      ..viewport = size
      ..pixelRatio = 1
      ..update(frame);
    final image = await _image(160, 120, (canvas) => CanvasPainter(frame, presenter).paint(canvas, size));
    final pixels = (await image.toByteData())!;
    image.dispose();
    expect(pixels.getUint32((90 * 160 + 80) * 4), 0x1565C0FF);
    expect(pixels.getUint32((108 * 160 + 80) * 4), isNot(0xFFFFFFFF), reason: 'the paper there is in the shadow');
  });

  for (final gpu in [false, true]) {
    group(gpu ? 'Vello GPU view' : 'Vello CPU view', () {
      late _Rig rig;
      setUp(() => rig = _Rig(gpu: gpu));
      tearDown(() => rig.presenter.dispose());

      Future<void> parity(FrameOut frame, String name, {List<int> assets = const [], double ratio = 2,
          ui.Size size = const ui.Size(160, 120), Map<int, ui.Image> paper = const {}, int allowed = 0}) async {
        rig.presenter
          ..viewport = size
          ..pixelRatio = ratio
          ..assets = paper;
        rig.presenter.update(frame);
        for (final asset in assets) {
          while (rig.presenter.embeds.lookup(asset, 64, ratio) == null) {
            await Future<void>.delayed(const Duration(milliseconds: 2));
          }
        }
        final shown = await rig.composed(frame, size, ratio);
        final vectors = await rig.paint(frame, size, ratio);
        final diff = await _compare(shown, vectors);
        shown.dispose();
        vectors.dispose();
        if (_requireGpu && gpu) expect(rig.composer.gpuFrames, greaterThan(0), reason: '$name: the GPU drew it');
        if (!gpu) expect(rig.composer.gpuFrames, 0, reason: '$name: the CPU drew it');
        expect(diff.far, lessThanOrEqualTo(allowed + diff.pixels ~/ 500),
            reason: '$name: ${diff.far} of ${diff.pixels} pixels differ by more than 24, at most ${diff.worst}');
      }

      final ink = square(20, 20, 60, 44);
      final bar = square(10, 30, 120, 40);
      List<VisibleTile> inkTiles(int base) => [
        _tile(BigInt.from(base), ink, 0xFF263238),
        _tile(BigInt.from(base + 1), bar, 0xFFFFEB3B, highlighter: true),
        _tile(BigInt.from(base + 2), square(0, 0, 10, 10), 0xFFC62828, x: 70, y: 70, scale: 2),
      ];

      test('paper rulings, images and ink on the infinite canvas', () async {
        for (final (i, pattern) in [
          PaperPattern.blank, PaperPattern.lined, PaperPattern.grid, PaperPattern.dotted, PaperPattern.music,
          PaperPattern.customPattern,
        ].indexed) {
          await parity(
            _infinite(_paper(pattern, base: PaperPattern.dotted), inkTiles(i * 10 + 1),
                [_embed(1, photo, [30, 10, 40, 40]), _embed(2, wide, [50, 30, 64, 16])]),
            'infinite $pattern', assets: [photo, wide]);
        }
        await parity(_infinite(_paper(PaperPattern.grid, color: 0xFF20242C), inkTiles(100), [_embed(1, photo, [4, 4, 20, 20])]),
            'dark grid', assets: [photo]);
      });

      test('page sheets with rulings, images, clipped ink, overflow and borders', () async {
        final sheet = _png(24, 32, (c) {
          c.drawRect(const ui.Rect.fromLTWH(0, 0, 24, 32), ui.Paint()..color = const ui.Color(0xFFFFF3E0));
          c.drawRect(const ui.Rect.fromLTWH(4, 4, 16, 8), ui.Paint()..color = const ui.Color(0xFF8E24AA));
        });
        final codec = await ui.instantiateImageCodec(await sheet);
        final background = (await codec.getNextFrame()).image;
        codec.dispose();
        var n = 200;
        for (final (name, paper) in [
          ('blank', _paper(PaperPattern.blank)),
          ('lined', _paper(PaperPattern.lined)),
          ('grid', _paper(PaperPattern.grid)),
          ('dotted', _paper(PaperPattern.dotted)),
          ('cornell', _paper(PaperPattern.cornell)),
          ('music', _paper(PaperPattern.music)),
          ('custom with margin', _paper(PaperPattern.customPattern, base: PaperPattern.lined, margin: true)),
          ('dark dotted', _paper(PaperPattern.dotted, color: 0xFF1E2128)),
          ('image cover', _paper(PaperPattern.customImage, image: 1)),
          ('image contain', _paper(PaperPattern.customImage, image: 1, cover: false)),
        ]) {
          BigInt id(int tile) => BigInt.from(n++) << 32 | BigInt.from(tile);
          await parity(_paged([
            _page(1, [8.5, 6.25, 78, 110], paper, [
              _tile(id(1), ink, 0xFF263238, x: 10),
              _tile(id(2), bar, 0xFF80DEEA, highlighter: true),
            ], images: [_embed(1, photo, [50, 60, 40, 40])], overflow: true),
            _page(2, [84, 6, 154, 110], paper, [_tile(id(3), square(-20, 50, 100, 70), 0xFF2E7D32, x: 84)],
                images: [_embed(2, wide, [70, 20, 64, 16])]),
          ]), 'page $name', assets: [photo, wide], paper: {1: background});
        }
        background.dispose();
      });

      test('ratios, zoomed ink and highlighter overlap modes', () async {
        for (final ratio in [1.0, 1.5, 3.0]) {
          await parity(_infinite(_paper(PaperPattern.grid), inkTiles(300 + (ratio * 10).round()),
              [_embed(1, photo, [33.3, 12.7, 41.1, 39.9])]), 'ratio $ratio', assets: [photo], ratio: ratio);
        }
        rig.presenter.overlap = HighlighterOverlap.darken;
        await parity(_paged([
          _page(1, [8, 8, 150, 110], _paper(PaperPattern.lined), [
            _tile(BigInt.from(9) << 32, bar, 0xFFFFEB3B, highlighter: true),
            _tile(BigInt.from(9) << 32 | BigInt.one, square(60, 20, 70, 100), 0xFFE91E63, highlighter: true),
          ]),
        ]), 'darken highlighters on a page');
      });

      test('a damaged image is left to Flutter, and an image not decoded yet shows paper', () async {
        const size = ui.Size(40, 40);
        final frame = _infinite(_paper(PaperPattern.blank), const [], [_embed(1, photo, [4, 4, 30, 30])]);
        final covered = _infinite(_paper(PaperPattern.blank), const [], [_embed(1, photo, [-20, -20, 80, 80])]);
        final damaged = _infinite(_paper(PaperPattern.blank), const [], [_embed(1, photo, [4, 4, 30, 30], damaged: true)]);
        rig.presenter
          ..viewport = size
          ..pixelRatio = 1;
        rig.presenter.update(damaged);
        (await rig.paint(damaged, size, 1, pixelRatio: 1)).dispose();
        expect(rig.composer.refusal, 'text', reason: 'the placeholder label is text');
        expect(rig.composer.jobs, 0);

        final embeds = EmbedImages((id) => imageAssetBytes(assetId: id), memory: PictureMemory(limit: 0));
        final never = _Rig(gpu: gpu, embeds: embeds);
        addTearDown(() {
          never.presenter.dispose();
          embeds.dispose();
        });
        never.presenter
          ..viewport = size
          ..pixelRatio = 1
          ..update(covered);
        final early = await never.composed(covered, size, 1);
        final vectors = await never.paint(covered, size, 1);
        expect((await early.toByteData())!.getUint32((20 * 40 + 20) * 4), 0xFFFFFFFF,
            reason: 'paper where the image is not decoded');
        expect((await _compare(early, vectors)).worst, 0, reason: 'the vectors show the paper too');
        early.dispose();
        vectors.dispose();

        rig.presenter.update(frame);
        while (rig.presenter.embeds.lookup(photo, 30, 1) == null) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
        final decoded = await rig.composed(frame, size, 1);
        expect((await decoded.toByteData())!.getUint32((8 * 40 + 8) * 4), 0xE53935FF,
            reason: 'the decoded image once it arrives');
        decoded.dispose();
      });
    });
  }
}
