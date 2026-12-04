import 'dart:io';

import 'package:canvelis/local_store.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory cacheDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-preview-');
    cacheDir = Directory('${root.path}/cache')..createSync();
    addTearDown(() async {
      for (final f in root.listSync(followLinks: false)) {
        if (f is File) await Process.run('chmod', ['600', f.path]);
      }
      await root.delete(recursive: true);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  Future<void> writeStrokeCanvas(String path, double xEnd) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
    core.pointerDown(id: BigInt.one, x: 100, y: 200, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: xEnd, y: 500, tUs: BigInt.from(1000));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
    final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
    await File(path).writeAsBytes(bytes, flush: true);
  }

  test('renders and caches preview PNGs, rebuilds on mtime/content change, and handles errors', () async {
    final cache = PreviewCache(cacheDirectory: cacheDir.path);
    final path = '${root.path}/sketch.cnvl';
    await writeStrokeCanvas(path, 600);

    final first = await cache.getPreview(path);
    expect(first.status, PreviewStatus.ready);
    expect(first.pngBytes, isNotNull);
    expect(cacheDir.listSync().where((e) => e.path.endsWith('.png')).length, 1);

    // Second call hits cache.
    final second = await cache.getPreview(path);
    expect(second.status, PreviewStatus.ready);
    expect(second.pngBytes, first.pngBytes);

    // Changing content and modified time rebuilds the preview.
    await writeStrokeCanvas(path, 900);
    File(path).setLastModifiedSync(DateTime.now().add(const Duration(seconds: 5)));
    final third = await cache.getPreview(path);
    expect(third.status, PreviewStatus.ready);
    expect(third.pngBytes, isNot(equals(first.pngBytes)));

    // Corrupt file gives corrupt status and leaves bytes unchanged.
    final corruptPath = '${root.path}/corrupt.cnvl';
    final badBytes = [1, 2, 3, 4];
    File(corruptPath).writeAsBytesSync(badBytes, flush: true);
    expect((await cache.getPreview(corruptPath)).status, PreviewStatus.corrupt);
    expect(File(corruptPath).readAsBytesSync(), badBytes);

    // Newer version gives newerVersion status.
    final newerPath = '${root.path}/newer.cnvl';
    final newerBytes = await File(path).readAsBytes();
    newerBytes[4] = 2;
    newerBytes[5] = 0;
    File(newerPath).writeAsBytesSync(newerBytes, flush: true);
    expect((await cache.getPreview(newerPath)).status, PreviewStatus.newerVersion);

    // Unreadable file gives cantAccess.
    final lockedPath = '${root.path}/locked.cnvl';
    File(lockedPath).writeAsBytesSync(await File(path).readAsBytes(), flush: true);
    await Process.run('chmod', ['000', lockedPath]);
    expect((await cache.getPreview(lockedPath)).status, PreviewStatus.cantAccess);
  });
}
