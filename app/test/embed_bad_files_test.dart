import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('Malformed and unsupported files report the reason and leave the canvas intact', () async {
    final files = Directory('test/fixtures/embeds/bad').listSync().whereType<File>().toList()
      ..sort((a, b) => a.path.compareTo(b.path));
    expect(files.length, greaterThanOrEqualTo(20));

    core.loadScene(seed: BigInt.zero, strokes: 1);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero);
    await AddImages().run(['test/fixtures/embeds/clean/opaque.png']);
    expect(core.listEmbeds(), hasLength(1));
    final id = Uint8List(16);
    final before = await core.saveDocument(canvasId: id);

    for (final file in files) {
      final name = file.uri.pathSegments.last;
      final message = switch (name.split('-').first) {
        'damaged' => "That image is damaged and can't be opened.",
        'large' => 'That image is too large. The limit is 50 MB and 100 megapixels.',
        'unsupported' => 'Canvelis can add PNG and JPEG images.',
        _ => fail('Missing expected outcome for $name'),
      };
      final messages = <String>[];
      await AddImages(
        onMessage: messages.add,
        onAdded: (_) => fail('Unexpected import of $name'),
      ).run([file.path]);
      expect(messages, [message], reason: name);
      expect(await core.saveDocument(canvasId: id), orderedEquals(before), reason: name);
    }
  });
}
