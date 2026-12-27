import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/frames.dart';

Map<int, ui.Size> _view(Set<int> ids) => {for (final id in ids) id: const ui.Size.square(64)};

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();

  test('rounds physical size up and keeps the smaller image until ready', () async {
    var ready = Completer<void>();
    final images = EmbedImages((_) => png)..onChanged = () => ready.complete();
    addTearDown(images.dispose);
    expect(images.lookup(1, 8, 2), isNull);
    await ready.future;
    final small = images.lookup(1, 8, 2)!;
    expect(small.width, 16);
    ready = Completer<void>();
    expect(images.lookup(1, 8.1, 2), same(small));
    await ready.future;
    expect(images.lookup(1, 8.1, 2)!.width, 32);
    ready = Completer<void>();
    images.lookup(1, 400, 3);
    await ready.future;
    expect(images.lookup(1, 400, 3)!.width, 64);
  });

  test('evicts least recently drawn pixels within the byte budget', () async {
    const bytes = 64 * 48 * 4;
    final images = EmbedImages((_) => png, memory: PictureMemory(limit: 2 * bytes));
    addTearDown(images.dispose);
    for (final id in [1, 2, 3]) {
      final ready = Completer<void>();
      images.onChanged = ready.complete;
      if (id == 3) expect(images.lookup(1, 64, 1), isNotNull);
      images.lookup(id, 64, 1);
      await ready.future;
    }
    expect(images.lookup(1, 64, 1), isNotNull);
    expect(images.lookup(3, 64, 1), isNotNull);
    expect(images.lookup(2, 64, 1), isNull);
  });

  test('a closed canvas ignores pending decodes and drops queued reads', () async {
    final reads = <int>[];
    final images = EmbedImages((id) {
      reads.add(id);
      return png;
    })..onChanged = () => fail('Repaint after disposal');
    images.lookup(1, 64, 1);
    images.lookup(2, 64, 1);
    images.dispose();
    await Future<void>.delayed(Duration.zero);
    expect(reads, [1]);
    expect(images.lookup(1, 64, 1), isNull);
  });

  test('a PDF picture is drawn again once its view has moved', () async {
    var ready = Completer<void>();
    final drawn = <(int, int)>[];
    final images = EmbedImages((_) => fail('a PDF has no image bytes'))
      ..onChanged = () {
        if (!ready.isCompleted) ready.complete();
      }
      ..drawPdf = (id, side) async {
        drawn.add((id, side));
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder);
        return recorder.endRecording().toImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);
    images.lookup(~7, 100, 1);
    await ready.future;
    expect(images.lookup(~7, 100, 1)!.width, 128);
    ready = Completer<void>();
    images.forgetPdf(7);
    ready = Completer<void>();
    final old = images.lookup(~7, 100, 1);
    expect(old, isNotNull);
    expect(images.has(~7), isFalse);
    await ready.future;
    expect(images.has(~7), isTrue);
    expect(images.lookup(~7, 100, 1), isNot(same(old)));
    expect(drawn, [(7, 128), (7, 128)]);
  });

  test('an old PDF picture stays until the largest size asked for is there', () async {
    final gates = <Completer<void>>[];
    final images = EmbedImages((_) => fail('a PDF has no image bytes'))
      ..drawPdf = (id, side) async {
        gates.add(Completer());
        await gates.last.future;
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder);
        return recorder.endRecording().toImage(side, side ~/ 2);
      };
    addTearDown(images.dispose);
    Future<void> draw() async {
      gates.last.complete();
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }

    for (final (side, width) in [(60.0, 64), (500.0, 512)]) {
      images.lookup(~7, side, 1);
      await draw();
      expect(images.lookup(~7, side, 1)!.width, width);
    }
    images.forgetPdf(7);
    images.lookup(~7, 60, 1);
    expect(images.lookup(~7, 500, 1)!.width, 512);
    await draw();
    expect(images.lookup(~7, 500, 1)!.width, 512);
    expect((images.has(~7), gates.length), (false, 4));
    await draw();
    expect(images.lookup(~7, 500, 1)!.width, 512);
    expect((images.has(~7), gates.length), (true, 4));
    expect(images.lookup(~7, 60, 1)!.width, 512, reason: 'the old small picture is gone too');
  });

  test('a picture out of view is not read until it is back, and one in a list waits its turn', () async {
    final reads = <int>[];
    final frames = Frames();
    final images = EmbedImages((id) {
      reads.add(id);
      return png;
    }, frames: frames);
    addTearDown(images.dispose);
    Future<void> read(int count) async {
      while (frames.asked.length < count) {
        await Future<void>.delayed(const Duration(milliseconds: 1));
      }
    }

    images
      ..follow(_view({1}))
      ..lookup(1, 64, 1)
      ..lookup(2, 64, 1)
      ..lookup(3, 64, 1)
      ..lookup(4, 64, 1)
      ..follow(_view({1, 3}), listed: {4});
    await read(3);
    await pumpEventQueue();
    expect(reads, [1, 3, 4]);
    images.follow(_view({2}));
    await read(4);
    expect(reads, [1, 3, 4, 2]);
    expect(frames.asked.toSet(), {FrameReason.image});
  });

  test('remembers a broken asset across zoom levels', () async {
    var reads = 0;
    final ready = Completer<void>();
    final images = EmbedImages((_) {
      reads++;
      return Uint8List(10);
    })..onChanged = ready.complete;
    addTearDown(images.dispose);
    images.lookup(2, 50, 1);
    await ready.future;
    expect(images.failed(2), isTrue);
    expect(images.lookup(2, 200, 1), isNull);
    expect(reads, 1);
  });
}
