import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:flutter_test/flutter_test.dart';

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
    expect(EmbedImages.defaultBudget, 256 * 1024 * 1024);
    const bytes = 64 * 48 * 4;
    final images = EmbedImages((_) => png, budget: 2 * bytes);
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
    expect(images.lookup(~7, 100, 1), isNull);
    await ready.future;
    expect(images.lookup(~7, 100, 1), isNotNull);
    expect(drawn, [(7, 128), (7, 128)]);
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
