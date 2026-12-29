import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/embeds/pdf_rasters.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late PictureMemory memory;
  late PdfRasters pages;
  late PdfRasterKey key;
  late List<Completer<Uint8List>> renders;
  late List<ui.Image> images;
  var disposed = false;

  setUp(() {
    disposed = false;
    memory = PictureMemory(limit: 40 * 40 * 4);
    renders = [];
    images = [];
    final previous = ui.Image.onCreate;
    ui.Image.onCreate = images.add;
    pages = PdfRasters((area, {wanted}) {
      final render = Completer<Uint8List>();
      renders.add(render);
      return render.future;
    }, const [(width: 1, height: 1)], WorkOrder(), memory: memory);
    key = pages.wholeKey(0, 16);
    addTearDown(() {
      ui.Image.onCreate = previous;
      if (!disposed) pages.dispose();
    });
  });

  Future<void> expectSkipped() async {
    expect(pages.bytes, 16 * 16 * 4);
    renders.single.complete(Uint8List(16 * 16 * 4));
    await pumpEventQueue();
    expect(pages.bytes, 0);
    expect(images, isEmpty);
    expect(pages.whole(0, 16), isNull);
  }

  Future<void> publish(int width) async {
    final ready = Completer<void>();
    pages.addListener(ready.complete);
    renders.last.complete(Uint8List(width * width * 4));
    await ready.future.timeout(const Duration(seconds: 3));
    pages.removeListener(ready.complete);
    expect(pages.whole(0, width), same(images.last));
    expect(images.last.width, width);
    await pumpEventQueue();
  }

  Future<void> failRender() async {
    renders.last.completeError(StateError('render failed'));
    await pumpEventQueue();
  }

  test('identical visible demand retries a transient failure without losing the fallback', () async {
    pages.want(1, [key], trim: true);
    await publish(16);
    final sharp = pages.wholeKey(0, 32);
    pages.want(1, [sharp], trim: true);
    await failRender();
    expect(renders, hasLength(2));
    expect(pages.whole(0, 32), same(images.single));
    pages.want(1, [sharp], trim: true);
    expect(renders, hasLength(3));
    await publish(32);
    expect(images.first.debugDisposed, isTrue);
    expect(pages.upToDate(0), isTrue);
  });

  test('permanent failure stops after one retry until explicit redraw', () async {
    pages.want(1, [key]);
    await failRender();
    pages.want(1, [key]);
    expect(renders, hasLength(2));
    await failRender();
    for (var i = 0; i < 20; i++) {
      pages.want(1, [key]);
    }
    await pumpEventQueue();
    expect(renders, hasLength(2));
    expect(pages.bytes, 0);
    expect(pages.upToDate(0), isFalse);
    pages.redraw(0);
    expect(renders, hasLength(3));
    await publish(16);
    expect(pages.upToDate(0), isTrue);
  });

  test('a late error does not block a newer explicit redraw', () async {
    pages.want(1, [key]);
    pages.redraw(0);
    await failRender();
    expect(renders, hasLength(2));
    await publish(16);
  });

  test('failed demand resets only after the last reader releases it', () async {
    pages.want(1, [key]);
    await failRender();
    pages.want(2, [key]);
    expect(renders, hasLength(2));
    await failRender();
    pages.release(1);
    pages.want(2, [key]);
    expect(renders, hasLength(2));
    pages.release(2);
    pages.want(1, [key]);
    expect(renders, hasLength(3));
    await publish(16);
  });

  test('disposal skips conversion of a late raster', () async {
    pages.want(1, [key]);
    pages.dispose();
    disposed = true;
    await expectSkipped();
    expect(memory.used, 0);
  });

  test('a released untrimmed decode cannot restore an older page after a redraw', () async {
    pages.want(1, [key]);
    final created = Completer<void>();
    ui.Image.onCreate = (image) {
      images.add(image);
      pages.release(1);
      pages.redraw(0);
      created.complete();
    };
    renders.single.complete(Uint8List(16 * 16 * 4));
    await created.future.timeout(const Duration(seconds: 3));
    await pumpEventQueue();
    expect(images.single.debugDisposed, isTrue);
    expect(memory.used, 0);
    ui.Image.onCreate = images.add;
    pages.want(2, [pages.wholeKey(0, 32)]);
    expect(pages.whole(0, 32), isNull);
    await publish(32);
  });

  test('reacquiring a released key skips its previous render and starts the new version', () async {
    pages.want(1, [key]);
    pages.release(1);
    pages.redraw(0);
    pages.want(2, [key]);
    renders.single.complete(Uint8List(16 * 16 * 4));
    await pumpEventQueue();
    expect(images, isEmpty);
    expect(renders, hasLength(2));
    await publish(16);
    expect(pages.versionOf(images.single), 1);
  });

  test('closing the last trimmed view skips conversion', () async {
    pages.want(1, [key], trim: true);
    pages.release(1);
    await expectSkipped();
  });

  test('a new trim request excludes a pending offscreen page', () async {
    pages.want(1, [key]);
    pages.want(1, [], trim: true);
    await expectSkipped();
  });

  test('another reader can still use a trimmed page nearby', () async {
    pages.want(1, [key], trim: true);
    pages.want(2, [], near: [key]);
    pages.release(1);
    await publish(16);
    expect(images, hasLength(1));
  });

  test('starting trim during zoom keeps the pending whole page until its replacement arrives', () async {
    pages.want(1, [key]);
    final sharp = pages.wholeKey(0, 32);
    pages.want(2, [sharp], trim: true);
    pages.release(1);
    await publish(16);
    expect(pages.whole(0, 32), same(images.single));
    await publish(32);
    expect(images.first.debugDisposed, isTrue);
    expect(memory.used, 32 * 32 * 4);
  });

  test('identical demand retries a render that failed while hidden', () async {
    pages.want(1, [key]);
    memory.relieve(hidden: true);
    renders.single.completeError(StateError('interrupted'));
    await pumpEventQueue();
    expect(memory.used, 0);
    memory.resume();
    pages.want(1, [key]);
    expect(renders, hasLength(2));
    await publish(16);
  });

  test('a warning skips a newly offscreen page until requested again', () async {
    pages.want(1, [key]);
    pages.want(1, [], near: [key]);
    memory.relieve(hidden: false);
    await expectSkipped();
    pages.want(1, [key]);
    expect(renders, hasLength(2));
    await publish(16);
  });

  test('a warning keeps a page now visible in another reader', () async {
    pages.want(1, [], near: [key]);
    memory.relieve(hidden: false);
    pages.want(2, [key]);
    await publish(16);
    expect(renders, hasLength(1));
  });

  test('a visible document can take the space reserved for a nearby page', () async {
    pages.want(1, [], near: [key]);
    final pixels = Completer<Uint8List>();
    final other = PdfRasters((area, {wanted}) => pixels.future,
        const [(width: 1, height: 1)], WorkOrder(), memory: memory);
    addTearDown(other.dispose);
    other.want(2, [other.wholeKey(0, 40)]);
    expect(memory.used, greaterThan(memory.limit));
    await expectSkipped();
    expect(memory.used, memory.limit);
    final ready = Completer<void>();
    other.addListener(ready.complete);
    pixels.complete(Uint8List(40 * 40 * 4));
    await ready.future.timeout(const Duration(seconds: 3));
    expect(images.single.width, 40);
  });

  test('a warning during conversion disposes the nearby image', () async {
    pages.want(1, [], near: [key]);
    final created = Completer<void>();
    ui.Image.onCreate = (image) {
      images.add(image);
      memory.relieve(hidden: false);
      created.complete();
    };
    renders.single.complete(Uint8List(16 * 16 * 4));
    await created.future.timeout(const Duration(seconds: 3));
    await pumpEventQueue();
    expect(images.single.debugDisposed, isTrue);
    expect(memory.used, 0);
  });

  test('hiding skips conversion and resuming renders the visible page', () async {
    pages.want(1, [key]);
    memory.relieve(hidden: true);
    await expectSkipped();
    memory.resume();
    expect(renders, hasLength(2));
    await publish(16);
  });

  test('an untrimmed result bridges zoom until the sharp page replaces it', () async {
    pages.want(1, [key]);
    final sharp = pages.wholeKey(0, 32);
    pages.want(1, [sharp]);
    await publish(16);
    expect(pages.whole(0, 32), same(images.single));
    pages.want(1, [sharp], trim: true);
    expect(pages.whole(0, 32), same(images.single));
    await publish(32);
    expect(images.first.debugDisposed, isTrue);
    expect(memory.used, 32 * 32 * 4);
  });
}
