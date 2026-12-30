import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/paper_cache.dart';
import 'package:canvelis/canvas/render/paper_painter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/screens/paper_cover_controls.dart' show copyPaper;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:flutter_test/flutter_test.dart';

const _size = ui.Size(81.25, 57.75);
const _dots = PaperSpecOut(
  pattern: PaperPattern.customPattern,
  basePattern: PaperPattern.dotted,
  paperColor: 0xffffffff,
  lineColor: 0xa0415570,
  spacingMm: 3,
  marginEnabled: false,
  marginMm: 0,
  imageCoverFit: false,
);

InfinitePatternFrame _pattern({double step = 6.75, double x = 25, double y = 2, double alpha = 1}) =>
    InfinitePatternFrame(coarseSpacingPx: step * 4, fineSpacingPx: step, phaseXPx: x, phaseYPx: y, fineAlpha: alpha);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('live frames reuse matching dotted paper, including equivalent fresh bridge objects', () {
    final memory = PictureMemory();
    final cache = PaperCache(memory);
    VelloScene record({ui.Size size = _size, double ratio = 1.25, PaperSpecOut paper = _dots,
        InfinitePatternFrame? pattern}) =>
        cache.record(size, ratio, paper, pattern ?? _pattern())!;

    final first = record();
    expect(record(paper: copyPaper(_dots)), same(first));
    expect(memory.used, greaterThan(0));
    for (final changed in [
      () => record(pattern: _pattern(x: 24.99999)),
      () => record(pattern: _pattern(y: 2.00001)),
      () => record(pattern: _pattern(step: 6.75001)),
      () => record(pattern: _pattern(alpha: 0.02)),
      () => record(paper: copyPaper(_dots, lineColor: 0xff112233)),
      () => record(paper: copyPaper(_dots, paperColor: 0xff112233)),
      () => record(paper: copyPaper(_dots, spacingMm: 16)),
      () => record(size: const ui.Size(81.26, 57.75)),
      () => record(ratio: 1.25001),
    ]) {
      final before = record();
      expect(changed(), isNot(same(before)));
      expect(record(), same(before));
    }
    expect(cache.record(_size, 1, copyPaper(_dots, basePattern: PaperPattern.grid), _pattern()), isNull);
    expect(memory.used, greaterThan(0));
    final last = record();
    memory.relieve(hidden: false);
    expect(memory.used, 0);
    expect(record(), isNot(same(last)));
    cache.dispose();
    expect(memory.used, 0);
  });

  test('a paper larger than available memory is drawn without retention', () {
    final memory = PictureMemory(limit: 1);
    final cache = PaperCache(memory);
    expect(cache.record(_size, 1, _dots, _pattern()), isNull);
    expect(memory.used, 0);
    cache.dispose();
  });

  int packedBytes(VelloScene scene) => scene.words.lengthInBytes + scene.values.lengthInBytes +
      scene.points.lengthInBytes + scene.counts.lengthInBytes;

  test('large custom pages bypass temporary packing only when the visible contours exceed budget', () {
    const page = ui.Rect.fromLTWH(0, 0, 1900, 1900);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    VelloScene draw(ui.Size size, double ratio, {bool direct = false}) {
      final canvas = VelloCanvas(size, ratio, (_) => 0, completeFrame: true);
      if (direct) {
        paintPagePaper(canvas, page, _dots, pageWidthMm: 750, pageHeightMm: 750,
            cullRect: ui.Offset.zero & size);
      } else {
        cache.paintPage(canvas, size, page, _dots, 750, 750);
      }
      return canvas.finish()!;
    }

    final large = draw(page.size, 2, direct: true);
    expect(large.counts.length, 1 + 249 * 249);
    expect(packedBytes(large), 9672352);
    for (var i = 0; i < 2; i++) {
      expect(draw(page.size, 2).same(large), isTrue);
      expect((cache.sceneBuilds, cache.hits, cache.bytes), (0, 0, 0));
    }
    final smaller = draw(page.size, 1);
    expect(packedBytes(smaller), 6696304);
    expect(cache.bytes, packedBytes(smaller));
    expect(draw(page.size, 1).same(smaller), isTrue);
    expect((cache.sceneBuilds, cache.hits), (1, 1));
    const cropped = ui.Size(375, 640);
    final visible = draw(cropped, 2, direct: true);
    for (var i = 0; i < 2; i++) {
      expect(draw(cropped, 2).same(visible), isTrue);
    }
    expect((cache.sceneBuilds, cache.hits), (2, 2));
    expect(cache.bytes, packedBytes(smaller) + packedBytes(visible));
  });

  test('alternating Flutter fallback cannot evict the matching near-budget page', () {
    const size = ui.Size(1900, 1900);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    for (final shift in [0.0, -.375]) {
      final page = (ui.Offset.zero & size).shift(ui.Offset(shift, shift));
      final builds = cache.sceneBuilds;
      final hits = cache.hits;
      for (var i = 0; i < 2; i++) {
        final canvas = VelloCanvas(size, 1.5, (_) => 0, completeFrame: true);
        cache.paintPage(canvas, size, page, _dots, 750, 750);
        expect(packedBytes(canvas.finish()!), 8184328);
        final recorder = ui.PictureRecorder();
        cache.paintPage(ui.Canvas(recorder), size, page, _dots, 750, 750);
        recorder.endRecording().dispose();
        expect(cache.bytes, 8184328);
      }
      expect((cache.sceneBuilds - builds, cache.hits - hits), (1, 1));
    }
  });

  test('Flutter fallback preserves both packed pages across order changes and fractional pans', () async {
    const size = ui.Size(1900, 2000);
    final memory = PictureMemory();
    final cache = PaperCache(memory)..clear();
    addTearDown(cache.dispose);
    for (final dx in [0.0, -.375]) {
      final pages = [
        ui.Rect.fromLTWH(dx, dx, 1900, 957.6),
        ui.Rect.fromLTWH(dx, 1000 + dx, 1900, 957.6),
      ];
      void draw(ui.Canvas canvas, {required bool reuse, bool reverse = false}) {
        for (final rect in reverse ? pages.reversed : pages) {
          if (reuse) {
            cache.paintPage(canvas, size, rect, _dots, 750, 378);
          } else {
            paintPagePaper(canvas, rect, _dots, pageWidthMm: 750, pageHeightMm: 378,
                cullRect: ui.Offset.zero & size);
          }
        }
      }

      Future<List<int>> pixels({required bool reuse, bool reverse = false}) async {
        final recorder = ui.PictureRecorder();
        draw(ui.Canvas(recorder)..scale(.2), reuse: reuse, reverse: reverse);
        final picture = recorder.endRecording();
        final image = await picture.toImage(380, 400);
        picture.dispose();
        final data = await image.toByteData();
        image.dispose();
        return data!.buffer.asUint8List();
      }

      final builds = cache.sceneBuilds;
      final hits = cache.hits;
      final control = await pixels(reuse: false);
      for (final reverse in [false, true]) {
        final direct = VelloCanvas(size, 1.5, (_) => 0, completeFrame: true);
        draw(direct, reuse: false, reverse: reverse);
        final expected = direct.finish()!;
        for (final flipFallback in [false, true]) {
          cache.beginFrame();
          final packed = VelloCanvas(size, 1.5, (_) => 0, completeFrame: true);
          draw(packed, reuse: true, reverse: reverse);
          expect(packed.finish()!.same(expected), isTrue);
          expect(await pixels(reuse: true, reverse: reverse != flipFallback), control);
          expect(cache.sceneBuilds - builds, 2);
          expect(cache.bytes, packedBytes(expected));
          expect(memory.used, lessThanOrEqualTo(8 << 20));
        }
      }
      expect(cache.hits - hits, 6);
    }
    cache.beginFrame();
    final hits = cache.hits;
    for (var i = 0; i < 2; i++) {
      final recorder = ui.PictureRecorder();
      cache.paintPage(ui.Canvas(recorder), size, const ui.Rect.fromLTWH(0, 10, 1900, 957.6), _dots, 750, 378);
      recorder.endRecording().dispose();
    }
    expect(cache.hits - hits, 1);
    memory.relieve(hidden: false);
    expect((cache.bytes, memory.used), (0, 0));
  });

  test('visible packed pages share the remaining space with one stable Flutter picture', () {
    const size = ui.Size(1900, 2000);
    final memory = PictureMemory();
    final cache = PaperCache(memory)..clear();
    addTearDown(cache.dispose);
    for (final reverse in [false, true]) {
      for (final shift in [0.0, -.375]) {
        final pages = [
          for (final y in [0.0, 1000.0]) ui.Rect.fromLTWH(shift, y + shift, 1900, 927.2),
        ];
        for (final paper in [_dots, copyPaper(_dots, lineColor: 0xff114477)]) {
          final builds = cache.sceneBuilds;
          for (var i = 0; i < 3; i++) {
            cache.beginFrame();
            final order = reverse != (i == 2) ? pages.reversed : pages;
            void draw(ui.Canvas canvas) {
              for (final page in order) {
                cache.paintPage(canvas, size, page, paper, 750, 366);
              }
            }

            final before = cache.hits;
            final packed = VelloCanvas(size, 1.5, (_) => 0, completeFrame: true);
            draw(packed);
            expect(cache.hits - before, i == 0 ? 0 : 2);
            expect(cache.sceneBuilds - builds, 2);
            final afterPacked = cache.hits;
            final recorder = ui.PictureRecorder();
            draw(ui.Canvas(recorder)..scale(1.5));
            recorder.endRecording().dispose();
            expect(cache.hits - afterPacked, i == 0 ? 0 : 1);
            expect(memory.used, lessThanOrEqualTo(8 << 20));
          }
        }
      }
      memory.relieve(hidden: false);
      expect((cache.bytes, memory.used), (0, 0));
    }
  });

  test('over-budget pairs keep one packed page and draw the other directly', () {
    const size = ui.Size(1900, 2000);
    final memory = PictureMemory();
    final cache = PaperCache(memory)..clear();
    addTearDown(cache.dispose);
    for (final reverse in [false, true]) {
      cache.clear();
      for (final shift in [0.0, -.375]) {
        final pages = [
          for (final y in [0.0, 1000.0]) ui.Rect.fromLTWH(shift, y + shift, 1900, 988),
        ];
        void draw(ui.Canvas canvas, {required bool reuse}) {
          for (final page in reverse ? pages.reversed : pages) {
            canvas
              ..save()
              ..clipRect(page);
            if (reuse) {
              cache.paintPage(canvas, size, page, _dots, 750, 390);
            } else {
              paintPagePaper(canvas, page, _dots, pageWidthMm: 750, pageHeightMm: 390,
                  cullRect: ui.Offset.zero & size);
            }
            canvas.restore();
          }
        }

        VelloScene packed(bool reuse) {
          final canvas = VelloCanvas(size, 1.5, (_) => 0, completeFrame: true);
          draw(canvas, reuse: reuse);
          return canvas.finish()!;
        }

        final direct = packed(false);
        expect(packedBytes(direct), 8480416);
        final builds = cache.sceneBuilds;
        for (var i = 0; i < 3; i++) {
          cache.beginFrame();
          final hits = cache.hits;
          expect(packed(true).same(direct), isTrue);
          expect(cache.sceneBuilds - builds, 1);
          expect(cache.hits - hits, i == 0 ? 0 : 1);
          final recorder = ui.PictureRecorder();
          draw(ui.Canvas(recorder)..scale(1.5), reuse: true);
          recorder.endRecording().dispose();
          expect(memory.used, lessThanOrEqualTo(8 << 20));
        }
      }
      memory.relieve(hidden: false);
      expect(memory.used, 0);
    }
  });

  test('near-budget fine dots survive alternating Flutter fallback at fractional phase', () {
    const size = ui.Size(2560, 1440);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    for (final alpha in [.02, .020001]) {
      for (final phase in [0.0, -.375]) {
        final pattern = _pattern(alpha: alpha, x: phase, y: phase);
        final direct = VelloCanvas(size, 1, (_) => 0);
        paintInfinitePaper(direct, size, _dots, pattern);
        final control = direct.finish()!;
        expect(packedBytes(control), alpha > .02 ? 8214296 : 595236);
        final builds = cache.sceneBuilds;
        final hits = cache.hits;
        for (var i = 0; i < 2; i++) {
          final scene = cache.record(size, 1, _dots, pattern)!;
          expect(scene.same(control), isTrue);
          final recorder = ui.PictureRecorder();
          cache.paintInfinite(ui.Canvas(recorder), size, _dots, pattern);
          recorder.endRecording().dispose();
          expect(cache.bytes, lessThanOrEqualTo(8 << 20));
        }
        expect(cache.sceneBuilds - builds, 1);
        expect(cache.hits - hits, alpha > .02 ? 1 : 2);
        expect(cache.periodBuilds, 1);
      }
    }
  });

  test('dense infinite dots count only visible batches across the fade and fractional pan', () {
    const size = ui.Size(2560, 1440);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    var builds = 0;
    for (final alpha in [0.0, .019999, .02, .020001]) {
      for (final phase in [0.0, -2.0001]) {
        final pattern = _pattern(alpha: alpha, x: phase, y: -phase);
        VelloScene? record() => cache.record(size, 2, _dots, pattern);
        final scene = record();
        if (alpha > .02) {
          expect(scene, isNull);
          expect(record(), isNull);
        } else {
          final direct = VelloCanvas(size, 2, (_) => 0);
          paintInfinitePaper(direct, size, _dots, pattern);
          expect(scene!.same(direct.finish()), isTrue);
          if (phase == 0) {
            expect(scene.counts.length, 1 + 95 * 54);
            expect(packedBytes(scene), 800436);
          }
          expect(record(), same(scene));
          builds++;
        }
        expect((cache.sceneBuilds, cache.hits, cache.periodBuilds), (builds, builds, 1));
        expect(cache.bytes, lessThanOrEqualTo(8 << 20));
      }
    }
  });

  test('packed paper matches direct recording at phase, fade and scale boundaries with changing foreground', () {
    final cache = PaperCache(PictureMemory());
    for (final paper in [_dots, copyPaper(_dots, pattern: PaperPattern.dotted, paperColor: 0xff111111)]) {
      for (final ratio in [0.5, 1.25, 4.0]) {
        for (final pattern in [
          _pattern(alpha: 0.02),
          _pattern(alpha: 0.020001, x: -2, y: -1.999999),
          _pattern(step: 6.750001, x: 26.99999, y: 0),
          _pattern(x: -27.125, y: -28.25),
          _pattern(x: -2.000001, y: -2),
          _pattern(x: 2.25, y: -2.000001),
          _pattern(step: 1.125, x: 0.125, y: -0.625),
        ]) {
          VelloCanvas canvas() => VelloCanvas(_size, ratio, (_) => 1);
          final background = cache.record(_size, ratio, paper, pattern)!;
          expect(canvas().finish(paper: background), same(background));
          expect((canvas()..save()).finish(paper: background), isNull);
          for (final angle in [0.0, 0.75]) {
            void foreground(ui.Canvas target) {
              target.rotate(angle);
              target.drawRect(const ui.Rect.fromLTWH(2, 4, 5, 8), ui.Paint());
            }
            final direct = canvas();
            paintInfinitePaper(direct, _size, paper, pattern);
            foreground(direct);
            final overlay = canvas();
            foreground(overlay);
            final scene = overlay.finish(paper: cache.record(_size, ratio, paper, pattern))!;
            expect(scene.same(direct.finish()), isTrue);
          }
        }
      }
    }
    cache.dispose();
  });

  test('fractional pans reuse the four-row period across seams and reset on pressure', () {
    final memory = PictureMemory();
    final cache = PaperCache(memory)..clear();
    addTearDown(cache.dispose);
    for (final phase in [-2.00001, -2.0, -1.99999, 0.125, 26.9999, 27.0]) {
      final pattern = _pattern(x: phase, y: -phase);
      final scene = cache.record(_size, 2, _dots, pattern);
      final direct = VelloCanvas(_size, 2, (_) => 0);
      paintInfinitePaper(direct, _size, _dots, pattern);
      expect(scene!.same(direct.finish()), isTrue);
    }
    expect(cache.periodBuilds, 1);
    memory.relieve(hidden: true);
    expect(memory.used, 0);
    expect(cache.record(_size, 2, _dots, _pattern()), isNull);
    memory.resume();
    cache.record(_size, 2, _dots, _pattern());
    expect(cache.periodBuilds, 2);
    expect(cache.record(_size, 2, _dots, _pattern(step: 100000)), isNull);
    expect(cache.record(const ui.Size(8191, 8191), 2, _dots, _pattern(step: .51)), isNull);
  });

  test('reopening shares packed geometry and evicts the least recently used paper', () {
    final memory = PictureMemory();
    final first = PaperCache(memory)..clear();
    final original = first.record(_size, 1, _dots, _pattern())!;
    first.dispose();
    expect(first.record(_size, 1, _dots, _pattern()), isNull);
    expect(memory.used, 0);
    final other = PaperCache(PictureMemory());
    other.record(_size, 1, copyPaper(_dots, paperColor: 0xff222222), _pattern());
    other.dispose();
    final reopened = PaperCache(PictureMemory());
    addTearDown(reopened.dispose);
    expect(reopened.record(_size, 1, _dots, _pattern()), same(original));
    for (var i = 0; i < 24; i++) {
      reopened.record(_size, 1, copyPaper(_dots, lineColor: 0xff112200 + i), _pattern());
      expect(reopened.bytes, lessThanOrEqualTo(8 << 20));
    }
    expect(reopened.record(_size, 1, _dots, _pattern()), isNot(same(original)));
  });

  test('packed pages preserve clips, culling, margins, layouts and following ink', () {
    const size = ui.Size(375, 580);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    for (final kind in [PaperPattern.customPattern, PaperPattern.dotted, PaperPattern.dotGrid,
        PaperPattern.isometricDots, PaperPattern.isometricGrid, PaperPattern.hexagonGrid,
        PaperPattern.handwritingPractice, PaperPattern.polarGrid]) {
      final paper = copyPaper(_dots, pattern: kind, marginEnabled: true, marginMm: 11);
      for (final ratio in [1.0, 2.625]) {
        for (final left in [-53.125, 0.25]) {
          final rect = ui.Rect.fromLTWH(left, -27.625, 420, 594);
          VelloScene page(bool reuse) {
            final canvas = VelloCanvas(size, ratio, (_) => 1, completeFrame: true)
              ..save()
              ..clipRect(rect);
            if (reuse) {
              cache.paintPage(canvas, size, rect, paper, 210, 297);
            } else {
              paintPagePaper(canvas, rect, paper, pageWidthMm: 210, pageHeightMm: 297,
                  cullRect: ui.Offset.zero & size);
            }
            canvas
              ..restore()
              ..rotate(.375)
              ..drawRect(const ui.Rect.fromLTWH(3, 4, 8, 9), ui.Paint());
            return canvas.finish()!;
          }
          final direct = page(false);
          expect(page(true).same(direct), isTrue);
          final hits = cache.hits;
          expect(page(true).same(direct), isTrue);
          expect(cache.hits, hits + 1);
        }
      }
    }
  });

  test('page packing interleaves private images without reusing the previous document asset', () {
    const size = ui.Size(1280, 800);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    final photo = copyPaper(_dots, pattern: PaperPattern.customImage, imageAssetId: 1);
    VelloScene render(ui.Image image, bool reuse) {
      final canvas = VelloCanvas(size, 1.25, (_) => 1, completeFrame: true);
      var left = -10.5;
      for (final paper in [_dots, photo, copyPaper(_dots, pattern: PaperPattern.dotGrid)]) {
        final rect = ui.Rect.fromLTWH(left, 8.125, 400, 600);
        final asset = paper.imageAssetId == 1 ? image : null;
        if (reuse) {
          cache.paintPage(canvas, size, rect, paper, 210, 297, image: asset);
        } else {
          paintPagePaper(canvas, rect, paper, pageWidthMm: 210, pageHeightMm: 297, backgroundImage: asset,
              cullRect: ui.Offset.zero & size);
        }
        canvas.drawLine(rect.topLeft, rect.bottomRight, ui.Paint()..strokeWidth = 2);
        left += 420;
      }
      return canvas.finish()!;
    }

    for (final color in [0xff001122, 0xff00ffaa]) {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(ui.Color(color), ui.BlendMode.src);
      final picture = recorder.endRecording();
      final image = picture.toImageSync(3, 2);
      picture.dispose();
      final packed = render(image, true);
      expect(packed.same(render(image, false)), isTrue);
      expect(packed.images[1], same(image));
      image.dispose();
    }
    expect(cache.hits, 2);
  });

  test('rotated Flutter paper matches direct pixels after editing colors and margins', () async {
    const size = ui.Size(375, 640);
    const page = ui.Rect.fromLTWH(-14.75, -7.125, 450, 690);
    final cache = PaperCache(PictureMemory())..clear();
    addTearDown(cache.dispose);
    Future<List<int>> pixels(PaperSpecOut spec, bool reuse) async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder)..rotate(.075);
      if (reuse) {
        cache.paintPage(canvas, size, page, spec, 210, 297);
      } else {
        paintPagePaper(canvas, page, spec, pageWidthMm: 210, pageHeightMm: 297, cullRect: ui.Offset.zero & size);
      }
      final picture = recorder.endRecording();
      final image = await picture.toImage(375, 640);
      picture.dispose();
      final data = await image.toByteData();
      image.dispose();
      return data!.buffer.asUint8List();
    }

    for (final spec in [_dots, copyPaper(_dots, lineColor: 0xff338822, marginEnabled: true, marginMm: 22)]) {
      final direct = await pixels(spec, false);
      expect(await pixels(spec, true), direct);
      expect(await pixels(spec, true), direct);
    }
    expect(cache.hits, 2);
  });

  test('Flutter pictures release on pressure and bypass images and cheap rules', () {
    final memory = PictureMemory();
    final cache = PaperCache(memory)..clear();
    const size = ui.Size(820, 1024);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..rotate(.25);
    void draw(PaperPattern kind) => cache.paintPage(canvas, size, ui.Offset.zero & size,
        copyPaper(_dots, pattern: kind, imageAssetId: 1), 210, 297);
    for (final kind in [PaperPattern.blank, PaperPattern.lined, PaperPattern.grid, PaperPattern.customImage]) {
      draw(kind);
    }
    expect(memory.used, 0);
    draw(PaperPattern.dotted);
    draw(PaperPattern.dotted);
    expect(cache.hits, 1);
    expect(memory.used, greaterThan(0));
    memory.relieve(hidden: false);
    expect(memory.used, 0);
    draw(PaperPattern.dotted);
    cache.dispose();
    expect(memory.used, 0);
    recorder.endRecording().dispose();
  });
}
