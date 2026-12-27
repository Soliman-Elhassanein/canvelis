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
