import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas_screen/embeds.dart' show picturesIn;
import 'package:canvelis/src/rust/api.dart' show EmbedFrame, EmbedKind, FloatingEmbedOut, FloatingState;
import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';

import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/embeds/pdf_rasters.dart';
import 'package:canvelis/screens/paper_images.dart';
import 'package:canvelis/src/rust/api.dart' show PaperPattern, PaperSpecOut;
import 'package:canvelis/src/rust/frb_generated.dart';

import '../../support/render_frames.dart' show page, paged, square, tile;
import '../../support/frames.dart';

const mb = 1 << 20;

class _Holder implements PictureHolder {
  _Holder(this.name, this.log, this.kept);

  final String name;
  final List<String> log;
  final Map<Kept, int> kept;

  @override
  int get bytes => kept.values.fold(0, (sum, bytes) => sum + bytes);

  @override
  void letGo(Kept rank, int bytes) {
    log.add('$name ${rank.name} $bytes');
    kept[rank] = 0;
  }
}

Future<Uint8List> _photo(int width, int height) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawColor(const ui.Color(0xff3366cc), ui.BlendMode.src);
  final image = await recorder.endRecording().toImage(width, height);
  final png = (await image.toByteData(format: ui.ImageByteFormat.png))!;
  image.dispose();
  return png.buffer.asUint8List();
}

class _Canvas {
  _Canvas(int limit, Uint8List Function(int) read, {this.others = const []}) {
    images = EmbedImages((id) {
      reads.add(id);
      return read(id);
    }, memory: memory = PictureMemory(limit: limit))
      ..onChanged = () => _asked = true;
    addTearDown(images.dispose);
  }

  final List<int> others;
  late final PictureMemory memory;
  late final EmbedImages images;
  final reads = <int>[];
  final shown = <int, int>{};
  final vanished = <int>{};
  int frames = 0;
  int most = 0;
  bool _asked = false;

  void frame(Map<int, ui.Size> view) {
    _asked = false;
    frames++;
    for (final MapEntry(key: id, value: size) in view.entries) {
      final image = images.lookup(id, size.longestSide, 1);
      if (image == null && shown.containsKey(id)) vanished.add(id);
      if (image != null) shown[id] = image.width;
    }
    images.follow(view, listed: others.toSet());
    if (memory.used > most) most = memory.used;
  }

  Future<void> rest(Map<int, ui.Size> view, {int atMost = 200}) async {
    shown.clear();
    frame(view);
    final before = frames;
    for (var quiet = 0; quiet < 60; quiet++) {
      await Future<void>.delayed(const Duration(milliseconds: 8));
      if (memory.used > most) most = memory.used;
      if (!_asked) continue;
      quiet = 0;
      frame(view);
      if (frames - before > atMost) fail('no rest after $atMost frames');
    }
  }
}

Map<int, ui.Size> _view(Iterable<int> ids, double width, double height) => {for (final id in ids) id: ui.Size(width, height)};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  PdfRasters pdf(PictureMemory memory) {
    final pages = PdfRasters((area, {wanted}) async => Uint8List(area.width * area.height * 4),
        const [(width: 1, height: 1)], Frames().work, memory: memory);
    addTearDown(pages.dispose);
    return pages;
  }

  Future<void> draw(PdfRasters pages) async {
    final ready = Completer<void>();
    pages.addListener(ready.complete);
    pages.want(1, [pages.wholeKey(0, 256)]);
    await ready.future.timeout(const Duration(seconds: 3));
    pages.removeListener(ready.complete);
  }

  test('shared pictures include three open PDFs alongside ink photos and copies', () async {
    await RustLib.init();
    const bytes = 256 * 256 * 4;
    final photo = await _photo(256, 256);
    final memory = PictureMemory(limit: 7 * bytes);
    final images = EmbedImages((_) => photo, memory: memory);
    final composer = VelloComposer(Frames(), compositor: _Compositor(), memory: memory);
    final ink = VelloTiles(Frames(), preferGpu: false, memory: memory);
    addTearDown(images.dispose);
    addTearDown(composer.dispose);
    addTearDown(ink.dispose);
    ink.update([tile(1, mesh: square(0, 0, 100, 100))], 1);
    images.follow(_view([1], 256, 256));
    while (images.lookup(1, 256, 1) == null || ink.debugPending > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 4));
    }
    expect(ink.bytes, greaterThan(0));
    final recording = VelloCanvas(const ui.Size.square(256), 1, composer.idOf);
    images.paint(recording, const ui.Rect.fromLTWH(0, 0, 256, 256), 1, damaged: false, pixelRatio: 1);
    composer.show(ui.Canvas(ui.PictureRecorder()), recording.finish()!, 1);
    await pumpEventQueue();
    expect(composer.heldBytes, bytes);
    final books = List.generate(3, (_) => pdf(memory));
    await Future.wait(books.map(draw));
    expect(memory.used, 6 * bytes + ink.bytes);
    expect(memory.room(bytes, Kept.shown), isTrue);
    expect(composer.heldBytes, 0);
    expect(memory.used + bytes, lessThanOrEqualTo(memory.limit));
    memory.relieve(hidden: true);
    expect(memory.used, 0);
  });

  for (final hidden in [false, true]) {
    test('shared pictures warning frees photos and PDF pages when hidden is $hidden', () async {
      final photo = await _photo(256, 256);
      final canvas = _Canvas(8 * mb, (_) => photo);
      final pages = pdf(canvas.memory);
      await canvas.rest(_view([1, 2], 256, 256));
      await draw(pages);
      if (!hidden) {
        canvas.frame(_view([1], 256, 256));
        pages.release(1);
      }
      expect(pages.whole(0, 256), isNotNull);
      canvas.memory.relieve(hidden: hidden);
      expect(canvas.images.has(2), isFalse);
      expect(canvas.images.has(1), !hidden);
      expect(pages.whole(0, 256), isNull);
      if (hidden) {
        canvas.frame(_view([1], 256, 256));
        pages.want(1, [pages.wholeKey(0, 256)]);
        await pumpEventQueue();
        expect(canvas.memory.used, 0);
        canvas.memory.resume();
        await canvas.rest(_view([1], 256, 256));
        expect(pages.whole(0, 256), isNotNull);
        expect(canvas.images.has(1), isTrue);
      }
    });
  }

  for (final (scenario, pressure, shared, returned) in [
    ('drops a released page after pressure', true, false, false),
    ('keeps a page requested again after pressure', true, false, true),
    ('keeps a page another reader still shows during pressure', true, true, false),
    ('keeps a released page for reuse without pressure', false, false, false),
  ]) {
    test('a late PDF raster $scenario', () async {
      final memory = PictureMemory();
      final pixels = Completer<Uint8List>();
      const bytes = 32 * 32 * 4;
      var renders = 0;
      final pages = PdfRasters((area, {wanted}) {
        if (area.page == 1) return Future.value(Uint8List(bytes));
        renders++;
        return pixels.future;
      }, const [(width: 1, height: 1), (width: 1, height: 1)], Frames().work, memory: memory);
      addTearDown(pages.dispose);
      final key = pages.wholeKey(0, 32);
      pages.want(1, [key]);
      expect(renders, 1);
      if (shared) pages.want(2, [key]);
      pages.release(1);
      if (pressure) memory.relieve(hidden: false);
      if (returned) pages.want(1, [key]);

      final next = pages.wholeKey(1, 32);
      final prefetched = Completer<void>();
      pages.addListener(() {
        if (pages.tile(next) != null) prefetched.complete();
      });
      pages.want(3, const [], near: [next]);
      pixels.complete(Uint8List(bytes));
      await prefetched.future.timeout(const Duration(seconds: 3));
      expect(renders, 1);
      final retained = shared || returned || !pressure;
      expect(pages.tile(key)?.width, retained ? 32 : null);
      expect(pages.shownBytes, shared || returned ? bytes : 0);
      pages.letGo(Kept.near, bytes);
      expect(pages.tile(next), isNull);
      expect(pages.bytes, retained ? bytes : 0);
      expect(memory.used, retained ? bytes : 0);
    });
  }

  test('shared pictures release paper as soon as its page leaves', () async {
    final photo = await _photo(64, 64);
    final ready = Completer<void>();
    final papers = PaperImages(memory: PictureMemory(), bytesOf: (_) => photo, coverId: () => null, onLoaded: ready.complete);
    addTearDown(papers.dispose);
    const spec = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xffffffff,
        basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
        lineColor: 0xff000000, imageCoverFit: true, imageAssetId: 1);
    papers.need(paged([page(1, [0, 0, 100, 100], [], paper: spec)]));
    await ready.future;
    expect(papers.images, contains(1));
    papers.need(paged([page(2, [0, 0, 100, 100], [])]));
    expect(papers.images, isEmpty);
  });

  test('visible paper larger than the total loads once and stays on screen', () async {
    final photo = await _photo(80, 40);
    final ready = Completer<void>();
    final memory = PictureMemory(limit: 80 * 40 * 4 - 1);
    var reads = 0;
    final papers = PaperImages(memory: memory, bytesOf: (_) {
      reads++;
      return photo;
    }, coverId: () => 1, onLoaded: ready.complete);
    addTearDown(papers.dispose);
    final frame = paged([page(1, [0, 0, 100, 100], [])]);
    papers.need(frame);
    await ready.future.timeout(const Duration(seconds: 3));
    final image = papers.images[1]!;
    papers.need(frame);
    expect(papers.images[1], same(image));
    expect(reads, 1);
    expect(memory.used, memory.limit + 1);
  });

  test('paper reserves its decoded size and gives it back on a hidden warning', () async {
    final photo = await _photo(80, 40);
    final ready = Completer<void>();
    final memory = PictureMemory(limit: 80 * 40 * 4);
    final papers = PaperImages(memory: memory, bytesOf: (_) => photo, coverId: () => 1, onLoaded: ready.complete);
    addTearDown(papers.dispose);
    final frame = paged([page(1, [0, 0, 100, 100], [])]);
    papers.need(frame);
    await ready.future;
    expect(memory.used, memory.limit);
    memory.relieve(hidden: true);
    papers.need(frame);
    await pumpEventQueue();
    expect(memory.used, 0);
  });

  test('room is made from the lowest rank first, whoever holds it, and never from the rank that asks', () {
    final log = <String>[];
    final memory = PictureMemory(limit: 100);
    final a = _Holder('a', log, {Kept.spare: 10, Kept.near: 20, Kept.shown: 30});
    final b = _Holder('b', log, {Kept.spare: 10, Kept.near: 20, Kept.shown: 0});
    memory
      ..join(a)
      ..join(b);
    expect((memory.used, memory.room(10, Kept.spare)), (90, true));
    expect(log, isEmpty);
    expect(memory.room(15, Kept.spare), isFalse);
    expect(log, isEmpty);
    expect(memory.room(25, Kept.near), isTrue);
    expect(log, ['a spare 15', 'b spare 5']);
    log.clear();
    expect(memory.room(50, Kept.shown), isTrue);
    expect(log, ['a spare 20', 'b spare 20', 'a near 20']);
    expect(memory.room(90, Kept.shown), isFalse);
    memory.leave(a);
    expect(memory.used, 0);
  });

  group('photos', () {
    late Uint8List photo;
    setUpAll(() async => photo = await _photo(1024, 768));
    const whole = 1024 * 768 * 4;

    test('too many large ones in view all show, softer, and then nothing is read or drawn again', () async {
      for (final many in [6, 12, 30]) {
        final canvas = _Canvas(5 * whole, (_) => photo);
        final view = _view([for (var id = 1; id <= many; id++) id], 1000, 750);
        await canvas.rest(view);
        expect(canvas.shown.keys, unorderedEquals(view.keys), reason: '$many photos');
        expect(canvas.vanished, isEmpty, reason: '$many photos');
        expect(canvas.memory.used, lessThanOrEqualTo(canvas.memory.limit));
        expect(canvas.most, lessThanOrEqualTo(canvas.memory.limit + whole));
        expect(canvas.shown.values, everyElement(greaterThanOrEqualTo(256)));
        final (reads, frames) = (canvas.reads.length, canvas.frames);
        await canvas.rest(view);
        expect((canvas.reads.length, canvas.frames), (reads, frames + 1), reason: '$many photos');
      }
    });

    test('more photos than fit at the smallest size leave the rest out and still rest', () async {
      final canvas = _Canvas(3 * 256 * 192 * 4, (_) => photo);
      final view = _view([1, 2, 3, 4, 5], 1000, 750);
      await canvas.rest(view);
      expect(canvas.shown, hasLength(3));
      expect(canvas.vanished, isEmpty);
      expect(canvas.memory.used, lessThanOrEqualTo(canvas.memory.limit));
    });

    test('photos already sharp make way for new ones one at a time and never vanish', () async {
      final canvas = _Canvas(5 * whole, (_) => photo);
      await canvas.rest(_view([1, 2, 3, 4, 5], 1000, 750));
      expect(canvas.shown.values, everyElement(1024));
      await canvas.rest(_view([for (var id = 1; id <= 18; id++) id], 1000, 750));
      expect(canvas.shown, hasLength(18));
      expect(canvas.vanished, isEmpty);
      expect(canvas.most, lessThanOrEqualTo(canvas.memory.limit + whole));
      expect(canvas.memory.used, lessThanOrEqualTo(canvas.memory.limit));
    });

    test('a photo left alone in view is sharp again once the view is still', () async {
      final canvas = _Canvas(2 * whole, (_) => photo);
      await canvas.rest(_view([1, 2, 3, 4, 5, 6], 1000, 750));
      expect(canvas.shown[6], lessThan(1024));
      canvas.frame(_view([6], 1000, 750));
      final reads = canvas.reads.length;
      for (var step = 0; step < 8; step++) {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        canvas.frame(_view([6], 1000.0 - step, 750));
      }
      expect(canvas.reads, hasLength(reads), reason: 'nothing is read for a view that still moves');
      await canvas.rest(_view([6], 1000, 750));
      expect(canvas.shown[6], 1024);
    });

    test('photos out of view go before one in view turns softer', () async {
      final canvas = _Canvas(5 * whole, (_) => photo);
      await canvas.rest(_view([1, 2, 3, 4, 5], 1000, 750));
      await canvas.rest(_view([5, 6, 7, 8, 9], 1000, 750));
      expect(canvas.shown.values, everyElement(1024));
      expect(canvas.vanished, isEmpty);
    });

    test('a photo zoomed out gives back what it no longer needs when others need it', () async {
      final canvas = _Canvas(5 * whole, (_) => photo);
      await canvas.rest(_view([1, 2, 3, 4, 5], 1000, 750));
      final reads = canvas.reads.length;
      await canvas.rest(_view([1, 2, 3, 4, 5], 250, 188));
      expect(canvas.reads, hasLength(reads), reason: 'a smaller photo is not read while there is room');
      await canvas.rest({..._view([1, 2, 3, 4, 5], 250, 188), ..._view([6, 7, 8, 9], 1000, 750)});
      expect([for (final id in [6, 7, 8, 9]) canvas.shown[id]], everyElement(1024));
      expect(canvas.vanished, isEmpty);
      expect(canvas.memory.used, lessThanOrEqualTo(canvas.memory.limit));
    });

    test('small photos cost what they hold, however large they are shown', () async {
      final small = await _photo(300, 200);
      final canvas = _Canvas(5 * whole, (id) => id == 1 ? photo : small);
      await canvas.rest({for (var id = 2; id <= 9; id++) id: const ui.Size(4000, 2667), 1: const ui.Size(1000, 750)});
      expect(canvas.shown[1], 1024);
    });

    test('softer photos that leave the view and come back are not read again and count once', () async {
      final canvas = _Canvas(5 * whole, (_) => photo);
      final view = _view([for (var id = 1; id <= 12; id++) id], 1000, 750);
      await canvas.rest(view);
      for (var round = 0; round < 4; round++) {
        canvas.frame(const {});
        await canvas.rest(view);
      }
      final (reads, used) = (canvas.reads.length, canvas.memory.used);
      canvas.frame(const {});
      await canvas.rest(view);
      expect((canvas.reads.length, canvas.memory.used), (reads, used));
      expect(used, lessThanOrEqualTo(12 * 512 * 384 * 4 + whole));
    });

    test('photos that cannot be read take nothing from the others', () async {
      final canvas = _Canvas(2 * whole, (id) => id == 1 ? photo : Uint8List(10));
      await canvas.rest(_view([2, 3, 4, 5, 6, 7, 1], 1000, 750));
      expect(canvas.shown, {1: 1024});
    });

    test('a thumbnail in a list goes before a photo in view', () async {
      final canvas = _Canvas(whole, (_) => photo, others: [2]);
      canvas.images.lookup(2, 100, 1);
      canvas.images.follow(const {}, listed: {2});
      await canvas.rest(const {});
      expect(canvas.images.has(2), isTrue);
      await canvas.rest(_view([1], 1000, 750));
      expect((canvas.shown[1], canvas.images.has(2)), (1024, false));
    });
  });

  group('a list beside the canvas', () {
    late Uint8List photo;
    setUpAll(() async => photo = await _photo(512, 512));
    const thumbnail = 128 * 128 * 4, whole = 512 * 512 * 4;

    Future<void> list(EmbedImages images, Iterable<int> ids, {Map<int, ui.Size> view = const {}}) async {
      for (final id in ids) {
        images.lookup(id, 128, 1);
      }
      images.follow(view, listed: ids.toSet());
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }

    test('its pictures outlive those that are neither listed nor in view', () async {
      final canvas = _Canvas(2 * whole, (_) => photo);
      await list(canvas.images, [2]);
      await canvas.rest(_view([1], 512, 512));
      await list(canvas.images, [2]);
      expect((canvas.images.has(1), canvas.images.has(2)), (true, true));
      canvas.images.follow(const {}, listed: {2});
      expect(canvas.memory.room(2 * whole - thumbnail, Kept.near), isTrue);
      expect((canvas.images.has(1), canvas.images.has(2)), (false, true));
      expect(canvas.memory.room(2 * whole, Kept.near), isFalse);
      expect(canvas.images.has(2), isTrue);
      expect(canvas.memory.room(2 * whole, Kept.shown), isTrue);
      expect(canvas.images.has(2), isFalse);
    });

    test('it waits when the photos in view leave no room', () async {
      final canvas = _Canvas(whole, (_) => photo);
      await canvas.rest(_view([1], 512, 512));
      await list(canvas.images, [2, 3], view: _view([1], 512, 512));
      expect((canvas.images.has(1), canvas.images.has(2), canvas.images.has(3)), (true, false, false));
      expect(canvas.reads, [1]);
      await list(canvas.images, [2, 3]);
      expect((canvas.images.has(2), canvas.images.has(3)), (true, true));
    });

    test('a photo listed after it was in view keeps only its small size when room is short', () async {
      final canvas = _Canvas(2 * whole, (_) => photo);
      await list(canvas.images, [1]);
      await canvas.rest(_view([1], 512, 512));
      canvas.images.follow(const {}, listed: {1});
      expect(canvas.memory.used, whole + thumbnail);
      expect(canvas.memory.room(2 * whole - thumbnail, Kept.near), isTrue);
      expect(canvas.memory.used, thumbnail);
    });
  });

  test('a photo counts from the moment it is read', () async {
    final photo = await _photo(512, 512);
    final canvas = _Canvas(4 * mb, (_) => photo);
    canvas.images.follow(_view([1], 512, 512));
    canvas.images.lookup(1, 512, 1);
    expect(canvas.reads, [1]);
    expect((canvas.images.has(1), canvas.memory.used), (false, mb));
    await canvas.rest(_view([1], 512, 512));
    expect((canvas.images.has(1), canvas.memory.used), (true, mb));
  });

  test('a photo shown without any size takes nothing and breaks nothing', () async {
    final photo = await _photo(512, 512);
    final canvas = _Canvas(4 * mb, (_) => photo);
    await canvas.rest({1: ui.Size.zero, 2: const ui.Size(512, 512)});
    expect(canvas.shown[2], 512);
  });

  test('a picture that only comes in one size counts at that size and is not asked for again', () async {
    final canvas = _Canvas(5 * mb ~/ 2, (_) => throw StateError('no photo'));
    var drawn = 0;
    canvas.images.drawPdf = (id, side) async {
      if (++drawn > 50) throw StateError('asked too often');
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      return recorder.endRecording().toImageSync(512, 512);
    };
    final view = _view([~1, ~2, ~3, ~4], 512, 512);
    await canvas.rest(view);
    final before = drawn;
    expect(canvas.vanished, isEmpty);
    expect(before, lessThan(6));
    await canvas.rest(view);
    expect(drawn, before);
  });

  test('an old PDF picture is drawn again no larger than the photos in view may be', () async {
    final canvas = _Canvas(3 * 256 * 256 * 4, (_) => throw StateError('no photo'));
    var drawn = 0;
    canvas.images.drawPdf = (id, side) async {
      if (++drawn > 50) canvas.images.dispose();
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder);
      return recorder.endRecording().toImageSync(side, side);
    };
    final view = _view([~1, ~2], 1024, 1024);
    await canvas.rest(view);
    final before = drawn;
    canvas.images.lookup(~1, 1024, 1);
    canvas.images.forgetPdf(1);
    canvas.images.follow(const {});
    canvas.images.lookup(~1, 1024, 1);
    await canvas.rest(view);
    expect((canvas.images.has(~1), canvas.images.failed(~1), drawn), (true, false, before + 1));
  }, timeout: const Timeout(Duration(seconds: 20)));

  test('copies for the composer: unused ones go first, those of a view drawn now never', () async {
    final compositor = _Compositor();
    final memory = PictureMemory(limit: 6 * mb);
    final composer = VelloComposer(Frames(), compositor: compositor, memory: memory);
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    final photo = recorder.endRecording().toImageSync(512, 512);
    final photos = [for (var i = 0; i < 4; i++) photo.clone()];
    final canvas = ui.Canvas(ui.PictureRecorder());
    Future<void> show(List<int> drawn, Object slot) async {
      final recording = VelloCanvas(const ui.Size(512, 512), 1, composer.idOf);
      for (final i in drawn) {
        recording.drawImage(photos[i], ui.Offset.zero, ui.Paint());
      }
      composer.show(canvas, recording.finish()!, 1, slot: slot);
      await pumpEventQueue();
    }

    await show([0], VelloComposer.screen);
    await show([1], 'window');
    await show([2], 'window');
    expect(memory.used, 5 * mb);
    expect(memory.room(2 * mb, Kept.near), isTrue);
    expect(compositor.dropped, [composer.idOf(photos[1])]);
    compositor.reading = Completer<bool>();
    await show([2, 3], 'window');
    expect((composer.pending, composer.heldBytes, memory.used), (true, 2 * mb, 6 * mb));
    expect(memory.room(3 * mb, Kept.shown), isFalse);
    expect((composer.heldBytes, memory.used), (mb, 5 * mb), reason: 'the copy under way still counts');
    compositor.reading!.complete(true);
    await pumpEventQueue();
    expect((composer.pending, composer.heldBytes), (false, 2 * mb));
    expect(compositor.dropped, [composer.idOf(photos[1]), composer.idOf(photos[0])]);
    composer.dispose();
    for (final photo in [photo, ...photos]) {
      photo.dispose();
    }
    expect(memory.used, 0);
  });

  test('the presenter of the canvas counts its copies with the photos', () {
    final images = EmbedImages((_) => null);
    final presenter = RendererPolicy.resolve(platform: TargetPlatform.linux, isWeb: true)
        .createPresenter(frames: Frames(), embeds: images, onRetainedAcks: (_) {});
    addTearDown(images.dispose);
    addTearDown(presenter.dispose);
    expect(presenter.composer!.memory, same(images.memory));
    expect(presenter.vello!.memory, same(images.memory));
  });

  test('photos in view are asked at the size they fill on the screen, the largest of each', () {
    EmbedFrame pinned(int id, List<double> rect, {EmbedKind kind = EmbedKind.image, bool damaged = false}) => EmbedFrame(
        id: id, assetId: id, name: '', rect: Float64List.fromList(rect), kind: kind, textStamp: 0, pageWidth: 340,
        damaged: damaged, selected: false, fullLength: false, seeThrough: kind == EmbedKind.text);
    FloatingEmbedOut floating(int id, List<double> rect, {FloatingState state = FloatingState.open, EmbedKind kind = EmbedKind.image}) =>
        FloatingEmbedOut(id: id, assetId: id, name: '', textStamp: 0, rect: Float64List.fromList(rect), state: state, kind: kind,
            pageWidth: 340, damaged: false);
    expect(picturesIn([
      pinned(1, [5, 6, 100, 50]),
      pinned(2, [0, 0, 40, 80], kind: EmbedKind.pdf),
      pinned(3, [0, 0, 40, 80], kind: EmbedKind.text),
      pinned(4, [0, 0, 40, 80], damaged: true),
    ], [
      floating(1, [0, 0, 60, 30]),
      floating(5, [0, 0, 60, 30]),
      floating(6, [0, 0, 60, 30], state: FloatingState.minimized),
      floating(7, [0, 0, 60, 30], kind: EmbedKind.pdf),
    ], 2), {1: const ui.Size(200, 100), ~2: const ui.Size(80, 160), 5: const ui.Size(120, 60)});
  });

  test('the total is twice what the card gives the GPU picture, from 192 MB to 1 GB', () {
    final memory = PictureMemory();
    expect(memory.limit, 512 * mb, reason: 'without a card');
    for (final (budget, total) in [(16, 192), (96, 192), (128, 256), (256, 512), (1024, 1024)]) {
      memory.cardBudget = budget * mb;
      expect(memory.limit, total * mb);
    }
    expect((PictureMemory(limit: 7)..cardBudget = 256 * mb).limit, 7, reason: 'a set limit stays');
  });

  test('photos get what the GPU picture and the ink in view leave, and never less than half', () {
    final memory = PictureMemory(limit: 100);
    expect((memory.photoLimit, memory.inkLimit), (100, 100));
    memory.gpuShare = 20;
    expect((memory.photoLimit, memory.inkLimit), (80, 80));
    memory.inkNeed = 10;
    expect(memory.photoLimit, 70);
    memory
      ..gpuShare = 0
      ..inkNeed = 500;
    expect(memory.photoLimit, 50);
    memory.photoNeed = 50;
    expect(memory.inkLimit, 50);
    memory
      ..gpuShare = 90
      ..inkNeed = 0;
    expect((memory.photoLimit, memory.inkLimit), (50, 0));
  });

  for (final gpu in [false, true]) {
    test('one photo of 4096 px stays that sharp at the lowest total${gpu ? ' beside the largest GPU picture' : ''}', () async {
      final photo = await _photo(4096, 4096);
      final canvas = _Canvas(192 * mb, (_) => photo);
      if (gpu) canvas.memory.gpuShare = 96 * mb;
      canvas.memory.inkNeed = 500 * mb;
      await canvas.rest(_view([1], 9000, 9000));
      expect(canvas.shown[1], 4096);
    });
  }

  test('photos in view turn softer when the GPU picture opens and sharper when it goes', () async {
    final photo = await _photo(1024, 1024);
    final canvas = _Canvas(6 * 4 * mb, (_) => photo);
    final view = _view([1, 2, 3, 4], 1024, 1024);
    await canvas.rest(view);
    expect(canvas.shown.values, everyElement(1024));
    final gpu = _Holder('gpu', [], {Kept.shown: 3 * 4 * mb});
    canvas.memory
      ..gpuShare = gpu.bytes
      ..join(gpu);
    await canvas.rest(view);
    await canvas.rest(view);
    expect(canvas.memory.used, lessThanOrEqualTo(canvas.memory.limit));
    expect(canvas.shown.values, contains(512));
    final reads = canvas.reads.length;
    await canvas.rest(view);
    expect(canvas.reads, hasLength(reads));
    expect(canvas.vanished, isEmpty);
    canvas.memory
      ..gpuShare = 0
      ..leave(gpu);
    canvas.images.follow(view);
    await Future<void>.delayed(const Duration(milliseconds: 350));
    await canvas.rest(view);
    expect(canvas.shown.values, everyElement(1024));
  });

  test('photos and their copies for the composer share one total, and the copies go first', () async {
    final photo = await _photo(512, 512);
    const bytes = 512 * 512 * 4;
    final memory = PictureMemory(limit: 5 * bytes);
    final images = EmbedImages((_) => photo, memory: memory);
    final composer = VelloComposer(Frames(), compositor: _Compositor(), memory: memory);
    addTearDown(images.dispose);
    addTearDown(composer.dispose);
    Future<void> load(List<int> ids) async {
      final view = _view(ids, 512, 512);
      images.follow(view);
      while (ids.any((id) => images.lookup(id, 512, 1) == null)) {
        images.follow(view);
        await Future<void>.delayed(const Duration(milliseconds: 4));
        expect(memory.used, lessThanOrEqualTo(memory.limit));
      }
    }

    Future<bool> compose(List<int> ids) async {
      final recording = VelloCanvas(const ui.Size(512, 512), 1, composer.idOf);
      for (final id in ids) {
        images.paint(recording, const ui.Rect.fromLTWH(0, 0, 512, 512), id, damaged: false, pixelRatio: 1);
      }
      final scene = recording.finish()!;
      final canvas = ui.Canvas(ui.PictureRecorder());
      composer.show(canvas, scene, 1);
      await pumpEventQueue();
      expect(memory.used, lessThanOrEqualTo(memory.limit));
      return composer.show(canvas, scene, 1);
    }

    await load([1, 2]);
    expect(await compose([1, 2]), isTrue);
    expect((composer.heldBytes, memory.used), (2 * bytes, 5 * bytes));
    await load([1, 2, 3]);
    expect(composer.heldBytes, lessThanOrEqualTo(bytes));
    expect(await compose([1, 2, 3]), isFalse, reason: 'the photo is drawn without the composer');
    await load([3]);
    expect(await compose([3]), isTrue, reason: 'photos out of view make room for the copy');
    composer.dispose();
    images.dispose();
    expect(memory.used, 0);
  });
}

class _Compositor implements VelloCompositor {
  Completer<bool>? reading;
  final dropped = <int>[];

  @override
  Future<bool> put(int id, ui.Image image) async => await reading?.future ?? true;

  @override
  void drop(int id) => dropped.add(id);

  @override
  Future<Composed?> compose(VelloScene scene) async {
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder);
    return (image: recorder.endRecording().toImageSync(scene.width, scene.height), gpu: false);
  }

  @override
  Future<void> trim() async {}
}
