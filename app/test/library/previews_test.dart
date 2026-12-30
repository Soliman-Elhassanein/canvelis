import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart' show highlighterInk;
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/screens/image_import.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pictures.dart';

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

  test('embed-only Desk cards show stored pixels and keep the preview cache key', () async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16667));
    await AddImages().run(['test/fixtures/embeds/clean/opaque.png']);
    final path = '${root.path}/image.cnvl';
    final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
    await File(path).writeAsBytes(bytes, flush: true);
    final preview = await core.previewStrokes(bytes: bytes, maxPoints: 0);
    expect(preview.embeds, hasLength(1));
    expect(preview.embedImages, hasLength(1));
    final result = await PreviewCache(cacheDirectory: cacheDir.path).getPreview(path);
    expect(result.status, PreviewStatus.ready);
    expect(cacheDir.listSync().where((e) => e.path.endsWith('.png')).single.uri.pathSegments.last, startsWith('v6_'));
    final image = (await decodeUiImage(result.pngBytes!))!;
    try {
      final rect = preview.embeds.single;
      final data = (await image.toByteData())!;
      final x = ((rect.left + rect.right) * 0.5 * image.width).floor();
      final y = ((rect.top + rect.bottom) * 0.5 * image.height).floor();
      final pixel = data.getUint32((y * image.width + x) * 4);
      expect(pixel, isNot(anyOf(0xFFFFFFFF, 0xBDBDBDFF)));
    } finally {
      image.dispose();
    }

    final tall = (await decodeUiImage(
      File('test/fixtures/embeds/clean/tall.png').readAsBytesSync(), targetWidth: 256,
    ))!;
    expect(tall.height, 256);
    expect(tall.width, lessThan(256));
    tall.dispose();
  });

  test('legacy infinite thumbnails recover custom paper and reuse it on cache hits', () async {
    const paper = core.PaperSpecOut(
      pattern: core.PaperPattern.customPattern,
      basePattern: core.PaperPattern.grid,
      paperColor: 0xFF252932,
      lineColor: 0xFFE2E8F0,
      spacingMm: 6.5,
      marginEnabled: false,
      marginMm: 25,
      imageCoverFit: false,
    );
    expect(core.setPaper(spec: paper, allPages: true), isNull);
    final file = File('${root.path}/grid.cnvl');
    final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
    await file.writeAsBytes(bytes);
    final cache = PreviewCache(cacheDirectory: cacheDir.path);
    final cold = await cache.getPreview(file.path);
    final meta = cacheDir.listSync().whereType<File>().singleWhere((f) => f.path.endsWith('.meta'));
    final png = cacheDir.listSync().whereType<File>().singleWhere((f) => f.path.endsWith('.png'));
    final stale = await File('test/fixtures/embeds/clean/opaque.png').readAsBytes();
    expect(stale, isNot(equals(cold.pngBytes)));
    await png.writeAsBytes(stale);
    await meta.writeAsString('infinite:0:0:${cold.aspect}');
    final refreshed = await cache.getPreview(file.path);
    expect(await png.readAsBytes(), cold.pngBytes);
    expect((await meta.readAsString()).split(':').length, greaterThan(4));
    final stamp = DateTime(2020);
    await meta.setLastModified(stamp);
    final warm = await cache.getPreview(file.path);
    expect(await meta.lastModified(), stamp);
    for (final result in [cold, refreshed, warm]) {
      final spec = result.infinitePaper!;
      expect(spec.pattern, paper.pattern);
      expect(spec.basePattern, paper.basePattern);
      expect(spec.paperColor, paper.paperColor);
      expect(spec.lineColor, paper.lineColor);
      expect(spec.spacingMm, paper.spacingMm);
      expect(result.pngBytes, cold.pngBytes);
    }
    expect(await file.readAsBytes(), bytes);
  });

  test('renders and caches preview PNGs, rebuilds on mtime/content change, and handles errors', () async {
    final cache = PreviewCache(cacheDirectory: cacheDir.path);
    final path = '${root.path}/sketch.cnvl';
    await writeStrokeCanvas(path, 600);

    final first = await cache.getPreview(path);
    expect(first.status, PreviewStatus.ready);
    expect(first.pngBytes, isNotNull);
    expect(cacheDir.listSync().where((e) => e.path.endsWith('.png')).length, 1);

    final second = await cache.getPreview(path);
    expect(second.status, PreviewStatus.ready);
    expect(second.pngBytes, first.pngBytes);

    await writeStrokeCanvas(path, 900);
    File(path).setLastModifiedSync(DateTime.now().add(const Duration(seconds: 5)));
    final third = await cache.getPreview(path);
    expect(third.status, PreviewStatus.ready);
    expect(third.pngBytes, isNot(equals(first.pngBytes)));

    final corruptPath = '${root.path}/corrupt.cnvl';
    final badBytes = [1, 2, 3, 4];
    File(corruptPath).writeAsBytesSync(badBytes, flush: true);
    expect((await cache.getPreview(corruptPath)).status, PreviewStatus.corrupt);
    expect(File(corruptPath).readAsBytesSync(), badBytes);

    final newerPath = '${root.path}/newer.cnvl';
    final newerBytes = await File(path).readAsBytes();
    newerBytes[4] = 99;
    newerBytes[5] = 0;
    File(newerPath).writeAsBytesSync(newerBytes, flush: true);
    expect((await cache.getPreview(newerPath)).status, PreviewStatus.newerVersion);

    final lockedPath = '${root.path}/locked.cnvl';
    File(lockedPath).writeAsBytesSync(await File(path).readAsBytes(), flush: true);
    await Process.run('chmod', ['000', lockedPath]);
    expect((await cache.getPreview(lockedPath)).status, PreviewStatus.cantAccess);
  });

  test('thumbnails show pen colors, widths and see-through highlights', () async {
    addTearDown(() {
      core.setTool(tool: core.Tool.draw);
      core.setPenStyle(color: 0xFF202020, widthPx: 3);
      core.setHighlighterStyle(color: 0xFFF5C518, widthPx: 20);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
    void line(int id, core.Tool tool, double y) {
      core.setTool(tool: tool);
      core.pointerDown(id: BigInt.from(id), x: 100, y: y, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.from(id), x: 900, y: y, tUs: BigInt.from(1000));
      core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(2000));
    }
    core.setPenStyle(color: 0xFFD93025, widthPx: 64);
    line(1, core.Tool.draw, 300);
    core.setPenStyle(color: 0xFF202020, widthPx: 64);
    line(2, core.Tool.draw, 700);
    core.setHighlighterStyle(color: 0xFF38BDF8, widthPx: 96);
    line(3, core.Tool.highlight, 700);
    line(4, core.Tool.highlight, 1000);
    final path = '${root.path}/colors.cnvl';
    File(path).writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);

    final result = await PreviewCache(cacheDirectory: cacheDir.path).getPreview(path);
    expect(result.status, PreviewStatus.ready);
    expect(cacheDir.listSync().where((e) => e.path.endsWith('.png')).single.uri.pathSegments.last, startsWith('v6_'));
    final codec = await ui.instantiateImageCodec(result.pngBytes!);
    final image = (await codec.getNextFrame()).image;
    final data = (await image.toByteData())!;
    expect(result.aspect, PreviewCache.infiniteAspect);
    final (widthPx, heightPx) = PreviewCache.sizeFor(result.aspect);
    expect((image.width, image.height), (widthPx, heightPx));
    expect(heightPx, PreviewCache.longSidePx);
    int rgb(double x, double y) {
      final i = ((y / 1292 * heightPx).round() * widthPx
        + (x / 1000 * widthPx).round()) * 4;
      return data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
    }
    expect(rgb(500, 300), 0xD93025, reason: 'red pen');
    expect(rgb(500, 1000), highlighterInk(0xFF38BDF8).toARGB32() & 0xffffff, reason: 'highlight on paper');
    final ink = rgb(500, 700);
    expect([ink >> 16, ink >> 8 & 0xff, ink & 0xff].every((c) => c <= 0x20), isTrue,
      reason: 'dark ink under a highlight stays dark: ${ink.toRadixString(16)}');
    expect(rgb(500, 150), 0xFFFFFF, reason: 'paper between strokes stays white');
    image.dispose();

    final darker = await PreviewCache(cacheDirectory: cacheDir.path)
      .getPreview(path, overlap: HighlighterOverlap.darken);
    expect(cacheDir.listSync().where((e) => e.path.endsWith('.png')).map((file) => file.uri.pathSegments.last.split('_').take(2).join('_')).toSet(),
      {'v6_blend', 'v6_darken'}, reason: 'each overlap choice has its own thumbnail');
    expect(darker.pngBytes, isNot(result.pngBytes));
  });

  test('thumbnails stack overlapping highlights only when set to get darker', () async {
    addTearDown(() {
      core.setTool(tool: core.Tool.draw);
      core.setHighlighterStyle(color: 0xFFF5C518, widthPx: 20);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
    core.setTool(tool: core.Tool.highlight);
    core.setHighlighterStyle(color: 0xFFF5C518, widthPx: 96);
    for (final (id, x) in [(1, 470.0), (2, 530.0)]) {
      core.pointerDown(id: BigInt.from(id), x: x, y: 200, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.from(id), x: x, y: 1100, tUs: BigInt.from(1000));
      core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(2000));
    }
    final path = '${root.path}/overlap.cnvl';
    File(path).writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);
    final tint = highlighterInk(0xFFF5C518).toARGB32() & 0xffffff;
    for (final overlap in HighlighterOverlap.values) {
      final result = await PreviewCache(cacheDirectory: cacheDir.path).getPreview(path, overlap: overlap);
      final image = (await (await ui.instantiateImageCodec(result.pngBytes!)).getNextFrame()).image;
      final data = (await image.toByteData())!;
      final i = ((60 / 124 * image.height).round() * image.width + (48 / 96 * image.width).round()) * 4;
      final crossing = data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
      image.dispose();
      if (overlap == HighlighterOverlap.blend) {
        expect(crossing, tint, reason: 'blend: overlap stays even');
      } else {
        expect(crossing, isNot(tint), reason: 'darken: overlap is darker');
      }
    }
  });

  Future<String> writeImageEmbedCanvas(String name, List<Uint8List> images, {bool stroke = false}) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
    if (stroke) {
      core.pointerDown(id: BigInt.one, x: 100, y: 120, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 500, y: 160, tUs: BigInt.from(1000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
    }
    for (var i = 0; i < images.length; i++) {
      await addImages([images[i]], (300 + i * 260, 600));
    }
    final path = '${root.path}/$name';
    await File(path).writeAsBytes(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);
    return path;
  }

  Future<String> writePagedAssetCanvas(String name, Uint8List assetBytes, int widthPx, int heightPx, {required bool asCover}) async {
    core.newConfiguredCanvas(
      config: core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 210,
        pageHeightMm: 297,
        infiniteZoom: false,
        defaultPaper: core.PaperSpecOut(
          pattern: asCover ? core.PaperPattern.blank : core.PaperPattern.customImage,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.blank,
          spacingMm: 8,
          marginEnabled: false,
          marginMm: 25,
          lineColor: 0xFFCBD5E1,
          imageAssetId: asCover ? null : 1,
          imageCoverFit: true,
        ),
        cover: core.CoverSpecOut(hasCover: asCover, showTitle: asCover, imageAssetId: asCover ? 1 : null),
        assets: [core.ImageAssetIn(id: 1, mimeIsJpeg: false, widthPx: widthPx, heightPx: heightPx, bytes: assetBytes)],
      ),
    );
    final path = '${root.path}/$name';
    await File(path).writeAsBytes(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);
    return path;
  }

  Future<String> writeTypedPageCanvas(String name, Uint8List assetBytes) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
    final taken = await AddImages().takeForPage([ImageBytes(assetBytes)]);
    final assetId = taken.single.$2;
    final id = core.addTypedPage(
      name: 'Typed',
      text: 'Note\n![t](asset:$assetId)',
      images: [assetId],
      rect: const [100, 100, 420, 600],
    );
    expect(id, isNotNull);
    final path = '${root.path}/$name';
    await File(path).writeAsBytes(await core.saveDocument(canvasId: LocalStore.newCanvasId()), flush: true);
    return path;
  }

  test('reuses repeated image decodes per target size independent of order and releases on batch end', () async {
    final tallBytes = await pngOf(320, 400, (canvas) {
      canvas.drawRect(const ui.Rect.fromLTWH(0, 0, 320, 200), ui.Paint()..color = const ui.Color(0xFF1565C0));
      canvas.drawRect(const ui.Rect.fromLTWH(0, 200, 320, 200), ui.Paint()..color = const ui.Color(0xFFEF6C00));
    });
    const tallW = 320;
    const tallH = 400;

    final intra = await writeImageEmbedCanvas('intra.cnvl', [tallBytes, tallBytes]);
    final cross = await writeImageEmbedCanvas('cross.cnvl', [tallBytes], stroke: true);
    final coverA = await writePagedAssetCanvas('cover_a.cnvl', tallBytes, tallW, tallH, asCover: true);
    final coverB = await writePagedAssetCanvas('cover_b.cnvl', tallBytes, tallW, tallH, asCover: true);
    final paper = await writePagedAssetCanvas('paper.cnvl', tallBytes, tallW, tallH, asCover: false);
    final typed = await writeTypedPageCanvas('typed.cnvl', tallBytes);

    final items = [
      (path: intra, title: 'Intra'),
      (path: cross, title: 'Cross'),
      (path: coverA, title: 'Alpha'),
      (path: coverB, title: 'Beta'),
      (path: paper, title: 'Paper'),
      (path: typed, title: 'Typed'),
    ];

    final baselines = <String, Uint8List>{};
    for (var i = 0; i < items.length; i++) {
      final item = items[i];
      final res = await PreviewCache(cacheDirectory: '${cacheDir.path}/base-$i').getPreview(item.path, title: item.title);
      expect(res.status, PreviewStatus.ready);
      baselines[item.path] = res.pngBytes!;
    }

    for (final (label, ordered, concurrent) in [
      ('forward', items, false),
      ('reversed', [items[5], items[4], items[3], items[2], items[1], items[0]], false),
      ('concurrent', [items[2], items[0], items[4], items[5], items[1], items[3]], true),
    ]) {
      var decodes = 0;
      final decoded = <ui.Image>[];
      final cache = PreviewCache(
        cacheDirectory: '${cacheDir.path}/$label',
        decodeImage: (bytes, {targetWidth}) async {
          decodes++;
          final image = await decodeUiImage(bytes, targetWidth: targetWidth);
          if (image != null) decoded.add(image);
          return image;
        },
      );
      final results = await cache.runBatch(() async {
        if (concurrent) {
          return Future.wait([for (final item in ordered) cache.getPreview(item.path, title: item.title)]);
        }
        final out = <PreviewResult>[];
        for (final item in ordered) {
          out.add(await cache.getPreview(item.path, title: item.title));
        }
        return out;
      });
      for (var i = 0; i < ordered.length; i++) {
        expect(results[i].status, PreviewStatus.ready, reason: label);
        expect(results[i].pngBytes, baselines[ordered[i].path], reason: '$label ${ordered[i].title}');
      }
      expect(decodes, 2, reason: label);
      expect(cache.debugDecodedImageCount, 0, reason: label);
      expect(cache.debugDecodedBytes, 0, reason: label);
      expect(decoded.every((image) => image.debugDisposed), isTrue, reason: label);
    }
  });

  test('distinguishes changed and same-size distinct image bytes', () async {
    final blue = await quartersPng(0xFF0000FF);
    final green = await quartersPng(0xFF00FF00);
    final magenta = await quartersPng(0xFFFF00FF);
    final path = await writeImageEmbedCanvas('fresh.cnvl', [blue]);
    final other = await writeImageEmbedCanvas('other.cnvl', [magenta]);
    var decodes = 0;
    final decoded = <ui.Image>[];
    final cache = PreviewCache(
      cacheDirectory: '${cacheDir.path}/fresh',
      decodeImage: (bytes, {targetWidth}) async {
        decodes++;
        final image = await decodeUiImage(bytes, targetWidth: targetWidth);
        if (image != null) decoded.add(image);
        return image;
      },
    );

    final first = await cache.getPreview(path);
    expect(decodes, 1);

    await writeImageEmbedCanvas('fresh.cnvl', [green]);
    File(path).setLastModifiedSync(DateTime.now().add(const Duration(seconds: 5)));
    final second = await cache.getPreview(path);
    final secondBase = await PreviewCache(cacheDirectory: '${cacheDir.path}/fresh-base').getPreview(path);
    expect(decodes, 2);
    expect(second.pngBytes, isNot(equals(first.pngBytes)));
    expect(second.pngBytes, secondBase.pngBytes);

    final third = await cache.getPreview(other);
    final thirdBase = await PreviewCache(cacheDirectory: '${cacheDir.path}/other-base').getPreview(other);
    expect(decodes, 3);
    expect(third.pngBytes, thirdBase.pngBytes);

    cache.clearDecodeCache();
    expect(cache.debugDecodedImageCount, 0);
    expect(cache.debugDecodedBytes, 0);
    expect(decoded.every((image) => image.debugDisposed), isTrue);
  });

  test('no-duplicate control enforces entry and byte budgets with LRU eviction', () async {
    final paths = <String>[];
    final baselines = <Uint8List>[];
    for (final color in [0xFF102030, 0xFF405060, 0xFF708090, 0xFFA0B0C0]) {
      final path = await writeImageEmbedCanvas('uniq_$color.cnvl', [await quartersPng(color)]);
      paths.add(path);
      final base = await PreviewCache(cacheDirectory: '${cacheDir.path}/u-base-$color').getPreview(path);
      baselines.add(base.pngBytes!);
    }

    var decodes = 0;
    final decoded = <ui.Image>[];
    final cache = PreviewCache(
      cacheDirectory: '${cacheDir.path}/lru',
      maxDecodedImages: 2,
      decodeImage: (bytes, {targetWidth}) async {
        decodes++;
        final image = await decodeUiImage(bytes, targetWidth: targetWidth);
        if (image != null) decoded.add(image);
        return image;
      },
    );

    for (var i = 0; i < paths.length; i++) {
      final res = await cache.getPreview(paths[i]);
      expect(res.pngBytes, baselines[i]);
    }
    expect(decodes, 4);
    expect(cache.debugDecodedImageCount, 2);
    expect(decoded[0].debugDisposed, isTrue);
    expect(decoded[1].debugDisposed, isTrue);
    expect(decoded[2].debugDisposed, isFalse);
    expect(decoded[3].debugDisposed, isFalse);

    final copy3 = '${root.path}/copy_3.cnvl';
    final copy0 = '${root.path}/copy_0.cnvl';
    File(paths[3]).copySync(copy3);
    File(paths[0]).copySync(copy0);

    expect((await cache.getPreview(copy3)).pngBytes, baselines[3]);
    expect(decodes, 4);

    expect((await cache.getPreview(copy0)).pngBytes, baselines[0]);
    expect(decodes, 5);
    expect(decoded[2].debugDisposed, isTrue);
    expect(decoded[3].debugDisposed, isFalse);
    expect(decoded[4].debugDisposed, isFalse);

    cache.clearDecodeCache();
    expect(decoded.every((image) => image.debugDisposed), isTrue);

    final tightDecoded = <ui.Image>[];
    final tight = PreviewCache(
      cacheDirectory: '${cacheDir.path}/tight',
      maxDecodedBytes: 1024,
      decodeImage: (bytes, {targetWidth}) async {
        final image = await decodeUiImage(bytes, targetWidth: targetWidth);
        if (image != null) tightDecoded.add(image);
        return image;
      },
    );
    expect((await tight.getPreview(paths[0])).pngBytes, baselines[0]);
    expect(tight.debugDecodedImageCount, 0);
    expect(tight.debugDecodedBytes, 0);
    expect(tightDecoded.single.debugDisposed, isTrue);
  });

  test('releases decoded images on errors and does not cache null decodes', () async {
    final path = await writeImageEmbedCanvas('two.cnvl', [
      await quartersPng(0xFF112233),
      await quartersPng(0xFF445566),
    ]);
    var call = 0;
    final decoded = <ui.Image>[];
    final cache = PreviewCache(
      cacheDirectory: '${cacheDir.path}/err',
      decodeImage: (bytes, {targetWidth}) async {
        call++;
        if (call == 2) throw StateError('decode boom');
        final image = await decodeUiImage(bytes, targetWidth: targetWidth);
        if (image != null) decoded.add(image);
        return image;
      },
    );

    await expectLater(cache.getPreview(path), throwsA(isA<StateError>()));
    expect(cache.debugDecodedImageCount, 0);
    expect(cache.debugDecodedBytes, 0);
    expect(decoded.single.debugDisposed, isTrue);

    final recovered = await cache.getPreview(path);
    expect(recovered.status, PreviewStatus.ready);
    cache.clearDecodeCache();
    expect(decoded.every((image) => image.debugDisposed), isTrue);

    final batchDecoded = <ui.Image>[];
    final batchCache = PreviewCache(
      cacheDirectory: '${cacheDir.path}/batch-err',
      decodeImage: (bytes, {targetWidth}) async {
        final image = await decodeUiImage(bytes, targetWidth: targetWidth);
        if (image != null) batchDecoded.add(image);
        return image;
      },
    );
    await expectLater(
      batchCache.runBatch(() async {
        await batchCache.getPreview(path);
        throw StateError('batch boom');
      }),
      throwsA(isA<StateError>()),
    );
    expect(batchCache.debugDecodedImageCount, 0);
    expect(batchCache.debugDecodedBytes, 0);
    expect(batchDecoded.every((image) => image.debugDisposed), isTrue);

    var nullCalls = 0;
    final nullCache = PreviewCache(
      cacheDirectory: '${cacheDir.path}/null',
      decodeImage: (bytes, {targetWidth}) async {
        nullCalls++;
        if (nullCalls <= 2) return null;
        return decodeUiImage(bytes, targetWidth: targetWidth);
      },
    );
    final nullRes = await nullCache.getPreview(path);
    expect(nullRes.status, PreviewStatus.ready);
    expect(nullCache.debugDecodedImageCount, 0);
    final copyPath = '${root.path}/two_copy.cnvl';
    File(path).copySync(copyPath);
    final okRes = await nullCache.getPreview(copyPath);
    expect(okRes.status, PreviewStatus.ready);
    expect(nullCalls, 4);
    nullCache.clearDecodeCache();
  });
}
