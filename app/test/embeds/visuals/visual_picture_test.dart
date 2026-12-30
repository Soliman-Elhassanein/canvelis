import 'dart:async';
import 'dart:io';
import 'dart:ui';

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('an empty visual draws a box without fetching a missing asset', () async {
    final reads = <int>[];
    final images = EmbedImages((id) {
      reads.add(id);
      return null;
    });
    addTearDown(images.dispose);
    final recorder = PictureRecorder();
    images.paint(Canvas(recorder), const Rect.fromLTWH(0, 0, 16, 16), 0, damaged: false, pixelRatio: 1);
    final picture = recorder.endRecording();
    final image = await picture.toImage(16, 16);
    addTearDown(picture.dispose);
    addTearDown(image.dispose);
    expect(reads, isEmpty);
    expect((await image.toByteData())!.getUint8(3), 255);
  });

  test('fractional visual viewport keeps the far controls of a high resolution frame', () async {
    core.newCanvas();
    const size = Size(900, 680);
    core.FrameOut frame() => core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
    frame();
    const rect = [50.0, 50.0, 400.4, 249.6 + embedBarHeight];
    final id = core.addVisual(name: 'Test', code: 'test', rect: rect);
    final recorder = PictureRecorder();
    Canvas(recorder)
      ..drawColor(const Color(0xff334455), BlendMode.src)
      ..drawCircle(const Offset(950, 575), 30, Paint()..color = const Color(0xffee2211));
    final picture = recorder.endRecording();
    addTearDown(picture.dispose);
    final image = await picture.toImage(1000, 625);
    addTearDown(image.dispose);
    final png = (await image.toByteData(format: ImageByteFormat.png))!.buffer.asUint8List();
    expect(core.setVisualPicture(id: id, png: png), isTrue);
    expect(core.pinEmbed(id: id, shown: rect), isTrue);
    final shown = frame();
    final card = shown.pinnedEmbeds.single;
    final ready = Completer<void>();
    final images = EmbedImages((id) => core.imageAssetBytes(assetId: id))..onChanged = ready.complete;
    addTearDown(images.dispose);
    images.lookup(card.picture, 1000, 1);
    await ready.future;
    final presenter = FlutterPresenter(embeds: images)..viewport = size..update(shown);
    addTearDown(presenter.dispose);
    final origin = card.pictureRect.topLeft;
    Future<int> at(int x, int y) => pixelAt(presenter, shown, origin.dx.round() + x, origin.dy.round() + y, size: size);
    expect(await at(380, 230), 0xffee2211);
    expect(await at(365, 230), 0xff334455);
    expect(await at(380, 215), 0xff334455);
  });

  for (final kind in [core.EmbedKind.visual, core.EmbedKind.web, core.EmbedKind.pdf]) {
    test('$kind keeps a square at the same place during resize, after release and on reopen', () async {
      core.newCanvas();
      const size = Size(900, 680);
      core.FrameOut frame() => core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
      frame();
      const rect = [50.0, 50.0, 400.0, 299.0];
      const url = 'https://example.org/';
      final recorder = PictureRecorder();
      Canvas(recorder)
        ..drawColor(const Color(0xff334455), BlendMode.src)
        ..drawRect(const Rect.fromLTWH(90, 90, 20, 20), Paint()..color = const Color(0xffee2211));
      final picture = recorder.endRecording();
      addTearDown(picture.dispose);
      final image = await picture.toImage(400, 250);
      final png = (await image.toByteData(format: ImageByteFormat.png))!.buffer.asUint8List();
      image.dispose();
      final id = switch (kind) {
        core.EmbedKind.visual => core.addVisual(name: 'Test', code: 'test', rect: rect),
        core.EmbedKind.web => core.addWeb(name: 'Test', address: url, rect: rect)!,
        _ => core.addPdf(name: 'Test', link: 'test.pdf', original: false, pages: [(0, 1)], rect: rect)!,
      };
      if (kind == core.EmbedKind.visual) expect(core.setVisualPicture(id: id, png: png), isTrue);
      expect(kind == core.EmbedKind.web ? core.pinWeb(id: id, shown: rect, png: png) : core.pinEmbed(id: id, shown: rect), isTrue);
      late FlutterPresenter presenter;
      Future<void> load() async {
        final ready = Completer<void>();
        final images = EmbedImages((id) => core.imageAssetBytes(assetId: id))
          ..drawPdf = ((_, _) => picture.toImage(400, 250))
          ..onChanged = () { if (!ready.isCompleted) ready.complete(); };
        addTearDown(images.dispose);
        images.lookup(frame().pinnedEmbeds.single.picture, 600, 1);
        await ready.future;
        presenter = FlutterPresenter(embeds: images)..viewport = size;
        addTearDown(presenter.dispose);
      }
      Future<void> check(String stage) async {
        final shown = frame();
        presenter.update(shown);
        final origin = shown.pinnedEmbeds.single.pictureRect.topLeft;
        Future<int> at(int x, int y) => pixelAt(presenter, shown, origin.dx.round() + x, origin.dy.round() + y, size: size);
        expect(await at(99, 99), 0xffee2211, reason: stage);
        expect(await at(113, 99), 0xff334455, reason: stage);
        expect(await at(99, 113), 0xff334455, reason: stage);
        if (stage != 'before') expect(await at(500, 99), 0xff334455, reason: stage);
      }
      await load();
      await check('before');
      for (final commit in [false, true]) {
        expect(core.resizePinnedEmbed(id: id, rect: [50, 99, 560, 212], width: 560, commit: commit), isTrue);
        await check(commit ? 'after' : 'during');
      }
      final bytes = await core.saveDocument(canvasId: List.filled(16, 1));
      core.newCanvas();
      await core.openDocument(bytes: bytes);
      await load();
      await check('reopened');
    });
  }

  test('a reopened visual paints its saved picture', () async {
    final png = File('test/fixtures/embeds/clean/opaque.png').readAsBytesSync();
    for (final width in [375.0, 820.0, 1280.0]) {
      core.newCanvas();
      core.FrameOut frame() => core.frame(width: width, height: 600, frameIntervalUs: BigInt.from(16667));
      frame();
      const rect = [50.0, 50.0, 64.0, 48.0 + embedBarHeight];
      final id = core.addVisual(name: 'Example', code: '<p>Example</p>', rect: rect);
      expect(core.setVisualPicture(id: id, png: png), isTrue);
      expect(core.pinEmbed(id: id, shown: rect), isTrue);
      final bytes = await core.saveDocument(canvasId: List.filled(16, 1));
      core.newCanvas();
      await core.openDocument(bytes: bytes);
      expect(core.visual(id: id), ('<p>Example</p>', 0, 1));
      final shown = frame();
      final visual = shown.pinnedEmbeds.single;
      expect(visual.kind, core.EmbedKind.visual);
      final ready = Completer<void>();
      final images = EmbedImages((id) => core.imageAssetBytes(assetId: id))..onChanged = ready.complete;
      addTearDown(images.dispose);
      images.lookup(visual.picture, 64, 1);
      await ready.future;
      final size = Size(width, 600);
      final presenter = FlutterPresenter(embeds: images)..viewport = size..update(shown);
      addTearDown(presenter.dispose);
      final origin = visual.pictureRect.topLeft;
      expect(await pixelAt(presenter, shown, origin.dx.round() + 8, origin.dy.round() + 8, size: size), 0xff3c5466);
    }
  });
}
