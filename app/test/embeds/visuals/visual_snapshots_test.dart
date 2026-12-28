import 'dart:async';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/canvas_prefs.dart';
import 'package:canvelis/embeds/visual_windows.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

class _Engine extends RustEngine {
  final saved = <(int, int)>[];

  @override
  (String, int, int) visual(int id) => ('', 0, 0);

  @override
  bool setVisualPicture(int id, Uint8List png) {
    saved.add((id, png.single));
    return true;
  }
}

class _Snapshot extends Fake implements ui.Image {
  final encoded = Completer<ByteData>();
  int reads = 0;
  ui.ImageByteFormat? encoding;
  int releases = 0;

  @override
  Future<ByteData?> toByteData({ui.ImageByteFormat format = ui.ImageByteFormat.rawRgba}) {
    encoding = format;
    reads++;
    return encoded.future;
  }

  @override
  void dispose() => releases++;

  void finish(int pixel) => encoded.complete(ByteData(1)..setUint8(0, pixel));
}

class _Source extends Fake implements ui.Image {
  _Source(this.copy);

  final _Snapshot copy;
  int releases = 0;

  @override
  ui.Image clone() => copy;

  @override
  void dispose() => releases++;
}

void main() {
  testWidgets('rest flushes the last image per visual and releases every superseded clone', (tester) async {
    final engine = _Engine();
    final windows = VisualWindows(
      engine: engine, frames: Frames(), pinnedRect: (_) => null, edited: () {}, accepts: (_) => true,
      prefs: CanvasPrefs(const DeviceSettings(), highlighting: () => false, writers: () => (enqueue: null, update: null)),
      openAiSettings: (_) async {}, start: SealedPage.new, focusCanvas: () {}, hand: () => false,
      canvasInput: (_, {draw = false}) {},
    );
    addTearDown(windows.dispose);
    final images = List.generate(4, (_) => _Snapshot());
    Future<void> snapshot(int target, _Snapshot image) {
      final page = SealedPage('', program: '');
      page.onVisualEvent({'event': 'alive'});
      final source = _Source(image);
      page.picture.value = source;
      windows
        ..id = target
        ..page = page;
      final flush = windows.rest();
      expect(source.releases, 1);
      return flush;
    }

    final first = snapshot(1, images.first);
    await tester.pump();
    expect(images.first.reads, 1);
    final other = snapshot(2, images[1]);
    final replaced = snapshot(1, images[2]);
    var flushed = false;
    final last = snapshot(1, images.last).then((_) { flushed = true; });
    expect(images[2].releases, 1);
    images.first.finish(1);
    images[1].finish(2);
    await tester.pump();
    expect(flushed, isFalse);
    expect(engine.saved, [(2, 2)]);
    images.last.finish(4);
    await Future.wait<void>([first, other, replaced, last]);
    expect(engine.saved, [(2, 2), (1, 4)]);
    expect(images.map((image) => image.reads), [1, 1, 0, 1]);
    expect(images.where((image) => image.reads > 0).map((image) => image.encoding), everyElement(ui.ImageByteFormat.png));
    expect(images.map((image) => image.releases), everyElement(1));
  });
}
