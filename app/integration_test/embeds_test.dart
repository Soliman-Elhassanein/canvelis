import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/ports.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_drop.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' show ExternalLibrary;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pills.dart';

final _id = Uint8List.fromList(List.filled(16, 7));

core.FrameOut _frame() =>
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.from(16667));

void _start(core.SpaceKind kind) {
  core.newConfiguredCanvas(config: CanvasSetupDefaults(
    spaceKind: kind, infiniteZoom: kind == core.SpaceKind.infinite,
  ).toNewCanvasConfig());
  _frame();
}

Future<core.IntakeItem> _fixture(String name) async {
  var bytes = await File('test/fixtures/embeds/clean/$name').readAsBytes();
  if (name == 'tall.png') {
    final codec = await ui.instantiateImageCodec(bytes, targetHeight: 4096);
    final image = (await codec.getNextFrame()).image;
    codec.dispose();
    bytes = (await image.toByteData(format: ui.ImageByteFormat.png))!.buffer.asUint8List();
    image.dispose();
  }
  return _intake(bytes, core.beginAddImages());
}

Future<core.IntakeItem> _intake(Uint8List bytes, core.AddTicket ticket) async =>
    (await core.intakeBytes(bytes: bytes, budgetLeft: core.addBudget(ticket: ticket))).item!;

List<core.EmbedFrame> _visible(core.FrameOut frame) => [
  ...frame.pinnedEmbeds, for (final page in frame.pages) ...page.pinnedEmbeds,
];

void _stroke(core.Tool tool) {
  core.setTool(tool: tool);
  core.pointerDown(id: BigInt.one, x: 380, y: 300, tUs: BigInt.zero);
  for (var i = 1; i <= 8; i++) {
    core.pointerMove(id: BigInt.one, x: 380.0 + 5 * i, y: 300, tUs: BigInt.from(i * 5000));
  }
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(45000));
}

Future<Uint8List> _pixels(FlutterPresenter pictures, core.FrameOut frame, {int width = 800, int height = 600}) async {
  pictures.viewport = Size(width.toDouble(), height.toDouble());
  pictures.update(frame);
  final recorder = ui.PictureRecorder();
  pictures.paint(Canvas(recorder), frame);
  final picture = recorder.endRecording();
  final image = await picture.toImage(width, height);
  picture.dispose();
  final pixels = (await image.toByteData())!.buffer.asUint8List();
  image.dispose();
  return pixels;
}

Uint8List _orient(Uint8List input, int orientation, bool jpeg) {
  final tiff = [
    73,
    73,
    42,
    0,
    8,
    0,
    0,
    0,
    1,
    0,
    18,
    1,
    3,
    0,
    1,
    0,
    0,
    0,
    orientation,
    0,
    0,
    0,
    0,
    0,
    0,
    0,
  ];
  if (jpeg) {
    return Uint8List.fromList([
      ...input.take(2),
      255,
      225,
      0,
      tiff.length + 8,
      ...'Exif'.codeUnits,
      0,
      0,
      ...tiff,
      ...input.skip(2),
    ]);
  }
  final chunk = [...'eXIf'.codeUnits, ...tiff];
  var crc = 0xffffffff;
  for (final byte in chunk) {
    crc ^= byte;
    for (var i = 0; i < 8; i++) {
      crc = (crc >> 1) ^ ((crc & 1) == 0 ? 0 : 0xedb88320);
    }
  }
  final checksum = ByteData(4)..setUint32(0, crc ^ 0xffffffff);
  return Uint8List.fromList([
    ...input.take(33),
    0,
    0,
    0,
    tiff.length,
    ...chunk,
    ...checksum.buffer.asUint8List(),
    ...input.skip(33),
  ]);
}

Future<Uint8List> _addedImage(Uint8List source) async {
  _start(core.SpaceKind.infinite);
  final dir = await Directory.systemTemp.createTemp('image-test');
  try {
    final file = await File('${dir.path}/renamed.bin').writeAsBytes(source);
    await AddImages().run([file.path]);
    return core.imageAssetBytes(assetId: _visible(_frame()).single.assetId)!;
  } finally {
    await dir.delete(recursive: true);
  }
}

Future<(int, int, Uint8List)> _decoded(Uint8List bytes) async {
  final codec = await ui.instantiateImageCodec(bytes);
  ui.Image? image;
  ui.Image? shown;
  try {
    image = (await codec.getNextFrame()).image;
    final recorder = ui.PictureRecorder();
    ui.Canvas(recorder).drawImage(image, ui.Offset.zero, ui.Paint());
    final picture = recorder.endRecording();
    try {
      shown = await picture.toImage(image.width, image.height);
    } finally {
      picture.dispose();
    }
    final data = await shown.toByteData(format: ui.ImageByteFormat.rawRgba);
    return (shown.width, shown.height, data!.buffer.asUint8List());
  } finally {
    shown?.dispose();
    image?.dispose();
    codec.dispose();
  }
}

Uint8List _profile(Uint8List png) {
  final data = ByteData.sublistView(png);
  for (var i = 8; i + 12 <= png.length; i += 12 + data.getUint32(i)) {
    if (data.getUint32(i + 4) == 0x69434350) {
      final payload = Uint8List.sublistView(
        png,
        i + 8,
        i + 8 + data.getUint32(i),
      );
      final end = payload.indexOf(0);
      expect(String.fromCharCodes(payload.take(end)), 'ICC Profile');
      return Uint8List.fromList(
        ZLibDecoder().convert(payload.sublist(end + 2)),
      );
    }
  }
  fail('Missing color profile');
}

void _intakeCases() {
  Future<Uint8List> fixture(String name) =>
      File('test/fixtures/embeds/intake/$name').readAsBytes();
  const order = [
    'RGBY',
    'GRYB',
    'YBGR',
    'BYRG',
    'RBGY',
    'BRYG',
    'YGBR',
    'GYRB',
  ];
  for (final ext in ['png', 'jpg']) {
    testWidgets('All eight $ext orientations are applied exactly once', (
      _,
    ) async {
      final input = await fixture('corners.$ext');
      for (var i = 1; i <= 8; i++) {
        final stored = await _addedImage(_orient(input, i, ext == 'jpg'));
        final (w, h, pixels) = await _decoded(stored);
        expect((w, h), i < 5 ? (64, 48) : (48, 64));
        String sample(int x, int y) {
          final p = (y * w + x) * 4;
          if (pixels[p + 2] > 180) return 'B';
          if (pixels[p] > 180) return pixels[p + 1] > 180 ? 'Y' : 'R';
          expect(pixels[p + 1], greaterThan(180));
          return 'G';
        }

        expect(
          [
            for (final y in [8, h - 9])
              for (final x in [8, w - 9]) sample(x, y),
          ].join(),
          order[i - 1],
          reason: 'orientation $i',
        );
      }
    });
  }
  for (final name in [
    'p3-profile.jpg',
    'cmyk-profile.jpg',
    'broken-profile.jpg',
    'device.png',
  ]) {
    testWidgets('Cleaning $name preserves colors and removes device fields', (
      _,
    ) async {
      final input = await fixture(name);
      final stored = await _addedImage(input);
      final (_, _, before) = await _decoded(input);
      final (_, _, after) = await _decoded(stored);
      expect(after.length, before.length);
      var maximum = 0;
      for (var i = 0; i < after.length; i++) {
        maximum = math.max(maximum, (after[i] - before[i]).abs());
      }
      expect(maximum, lessThanOrEqualTo(3));
      for (final data in [stored, if (name == 'device.png') _profile(stored)]) {
        final text = String.fromCharCodes(data);
        expect(text, isNot(contains('CNVL')));
        expect(text, isNot(contains('\x00C\x00N\x00V\x00L')));
      }
      if (name == 'p3-profile.jpg') {
        final rotated = await _addedImage(_orient(input, 6, true));
        final (w, h, output) = await _decoded(rotated);
        expect((w, h), (48, 64));
        for (final y in [8, 39]) {
          for (final x in [8, 55]) {
            for (var c = 0; c < 3; c++) {
              expect(
                output[4 * (x * w + 47 - y) + c],
                closeTo(before[4 * (y * 64 + x) + c], 6),
              );
            }
          }
        }
      }
    });
  }
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    final bundled = File('${File(Platform.resolvedExecutable).parent.path}/lib/libcanvelis_core.so');
    await RustLib.init(externalLibrary: kDebugMode && Platform.isLinux && bundled.existsSync()
        ? ExternalLibrary.open(bundled.path) : null);
  });

  _intakeCases();
  _finalRegressionCases();
  for (final kind in core.SpaceKind.values) {
    testWidgets('Pinned images remain visible across device sizes on $kind', (_) async {
      _start(kind);
      final pictures = FlutterPresenter();
      addTearDown(pictures.dispose);
      final item = await _fixture('opaque.png');
      core.addImages(ticket: core.beginAddImages(), items: [item]);
      final ready = Completer<void>();
      pictures.embeds.onChanged = ready.complete;
      pictures.embeds.lookup(_visible(_frame()).single.assetId, 64, 1);
      await ready.future.timeout(const Duration(seconds: 10));
      pictures.embeds.onChanged = null;
      for (final (w, h) in [(375, 740), (820, 1180), (1440, 900)]) {
        final frame = core.frame(width: w.toDouble(), height: h.toDouble(), frameIntervalUs: BigInt.from(16667));
        final rect = _visible(frame).single.rect;
        final pixels = await _pixels(pictures, frame, width: w, height: h);
        final center = ((rect[1] + rect[3] / 2).floor() * w + (rect[0] + rect[2] / 2).floor()) * 4;
        expect(pixels[center + 3], 255);
        expect(pixels[center], lessThan(250));
      }
    });

    testWidgets('Images keep their positions through navigation and reopen on $kind', (_) async {
      _start(kind);
      final items = [for (final name in ['opaque.png', 'baseline.jpg', 'transparent.png',
        '1x1.png', 'tall.png']) await _fixture(name)];
      final added = core.addImages(ticket: core.beginAddImages(), items: items);
      final before = _visible(_frame());
      expect(before.map((e) => e.id), orderedEquals(added.added));
      expect(before, hasLength(5));
      final zoom = core.zoomGauge().currentLog10;
      core.pan(dx: 8, dy: 0);
      _frame();
      core.pan(dx: -8, dy: 0);
      for (final target in [-1.0, math.log(16) / math.ln10,
          if (kind == core.SpaceKind.infinite) 6.0, zoom]) {
        core.setZoomLog10(targetLog10: target, keepHistory: false);
        _frame();
      }
      final bytes = await core.saveDocument(canvasId: _id);
      core.newCanvas();
      expect(await core.openDocument(bytes: bytes), orderedEquals(_id));
      final after = _visible(_frame());
      expect(after.map((e) => e.id), orderedEquals(added.added));
      for (final (i, e) in after.indexed) {
        for (var axis = 0; axis < 4; axis++) {
          expect(e.rect[axis], closeTo(before[i].rect[axis], 1));
        }
      }
    });

    testWidgets('Paper, transparent image, pen and stroke eraser on $kind', (_) async {
      _start(kind);
      final pictures = FlutterPresenter();
      addTearDown(pictures.dispose);
      final blank = await _pixels(pictures, _frame());
      final item = await _fixture('transparent.png');
      core.addImages(ticket: core.beginAddImages(), items: [item]);
      final frame = _frame();
      final embed = _visible(frame).single;
      final ready = Completer<void>();
      pictures.embeds.onChanged = ready.complete;
      pictures.embeds.lookup(embed.assetId, 64, 1);
      await ready.future.timeout(const Duration(seconds: 10));
      pictures.embeds.onChanged = null;
      final pinned = await _pixels(pictures, frame);
      const middle = (300 * 800 + 400) * 4;
      expect(pinned[middle], lessThan(blank[middle]));
      expect(pinned[middle - 30 * 4], blank[middle - 30 * 4]);
      core.setPenStyle(color: 0xff000000, widthPx: 8);
      _stroke(core.Tool.draw);
      final ink = await _pixels(pictures, _frame());
      expect(ink[middle], lessThan(pinned[middle]));
      _stroke(core.Tool.eraseStroke);
      final erased = await _pixels(pictures, _frame());
      expect(erased[middle], pinned[middle]);
      expect(_visible(_frame()).single.id, embed.id);
    });
  }

  testWidgets('Page edges clip the full-strength pass and leave faint overflow', (_) async {
    _start(core.SpaceKind.pages);
    final frame = _frame();
    final page = frame.pages.single;
    final pictures = FlutterPresenter()..deskColor = Colors.black;
    addTearDown(pictures.dispose);
    final left = page.rectScreen.first;
    final crossing = core.EmbedFrame(id: 1, assetId: 1, name: '', kind: core.EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: true, selected: false,
        fullLength: false, seeThrough: false, rect: Float64List.fromList([left - 30, 200, 60, 220]));
    final sample = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [], tiles: const [], activeMesh: frame.activeMesh,
      spaceKind: core.SpaceKind.pages, activePageIndex: 0, pageCount: 1,
      pages: [core.PageFrameOut(pageId: page.pageId, pageNumber: 1,
        rectScreen: page.rectScreen, paper: page.paper, tiles: const [],
        activeMesh: page.activeMesh, pinnedEmbeds: [crossing], hasOverflow: true)],
    );
    final pixels = await _pixels(pictures, sample);
    int red(int dx) => pixels[(205 * 800 + left.round() + dx) * 4];
    expect(red(-40), 0);
    expect(red(-15), closeTo(255 * 0.32, 2));
    expect(red(15), 255);
  });

  testWidgets('Page operations undo and a deleted ticket target falls back', (_) async {
    _start(core.SpaceKind.pages);
    final item = await _fixture('opaque.png');
    final original = _frame().pages.first.pageId;
    core.addImages(ticket: core.beginAddImages(), items: [item]);
    core.addPage(afterActive: true);
    void check(int index, BigInt? id) {
      core.jumpToPage(index: index, fitMode: 1);
      final page = _frame().pages.singleWhere((p) => p.pageNumber == index + 1);
      if (id != null) expect(page.pageId, id);
      expect(page.pinnedEmbeds, hasLength(1));
    }
    expect(core.movePage(fromIndex: 0, toIndex: 1), isTrue);
    check(1, original);
    core.undo();
    check(0, original);
    expect(core.duplicatePage(index: 0), isTrue);
    check(1, null);
    core.undo();
    expect(core.listPages(), hasLength(2));
    check(0, original);
    expect(core.deletePage(index: 0), isNull);
    expect(_visible(_frame()), isEmpty);
    core.undo();
    check(0, original);
    final ticket = core.beginAddImages();
    core.deletePage(index: 0);
    _frame();
    final lateItem = await _fixture('baseline.jpg');
    core.addImages(ticket: ticket, items: [lateItem]);
    check(0, null);
  });

  testWidgets('An older canvas upgrades and a future version is refused', (_) async {
    _start(core.SpaceKind.infinite);
    final blank = await core.saveDocument(canvasId: _id);
    const input = String.fromEnvironment('EMBED_V5_INPUT');
    final old = input.isEmpty ? (blank.sublist(0, blank.length - 8)..[4] = 5)
        : await File(input).readAsBytes();
    expect(old[4], 5);
    final originalId = await core.openDocument(bytes: old);
    expect(_visible(_frame()), isEmpty);
    final saved = await core.saveDocument(canvasId: originalId);
    expect(saved[4], 6);
    const output = String.fromEnvironment('EMBED_V6_OUTPUT');
    if (output.isNotEmpty) {
      await File(output).create(exclusive: true);
      await File(output).writeAsBytes(saved, flush: true);
    }
    final newer = Uint8List.fromList(saved)..[4] = 255;
    final copy = Uint8List.fromList(newer);
    expect(await core.inspectCanvasBytes(bytes: newer), core.FileClass.newerVersion);
    await expectLater(core.openDocument(bytes: newer), throwsA(anything));
    expect(newer, orderedEquals(copy));
  });

  _floating(binding);
  if (const bool.fromEnvironment('EMBED_BENCH')) {
    _benchmarks(binding);
  }
  const photos = String.fromEnvironment('EMBED_PHOTO_BENCH_DIR');
  if (photos.isNotEmpty) _photoBench(photos);
}

Uint8List _fiveMiB(int seed) {
  const width = 1280;
  const height = 1023;
  final pixels = Uint8List(height * (1 + width * 4));
  for (var y = 0; y < height; y++) {
    var i = y * (1 + width * 4) + 1;
    for (var x = 0; x < width; x++) {
      pixels[i++] = x;
      pixels[i++] = y;
      pixels[i++] = seed;
      pixels[i++] = 255;
    }
  }
  final png = BytesBuilder(copy: false)..add([137, 80, 78, 71, 13, 10, 26, 10]);
  Uint8List word(int value) => (ByteData(4)..setUint32(0, value)).buffer.asUint8List();
  final crcTable = List.generate(256, (n) {
    for (var i = 0; i < 8; i++) {
      n = (n >> 1) ^ (n.isOdd ? 0xedb88320 : 0);
    }
    return n;
  });
  void chunk(String type, List<int> data) {
    var crc = 0xffffffff;
    for (final b in type.codeUnits.followedBy(data)) {
      crc = crcTable[(crc ^ b) & 255] ^ (crc >> 8);
    }
    png..add(word(data.length))..add(type.codeUnits)..add(data)..add(word(crc ^ 0xffffffff));
  }
  chunk('IHDR', [...word(width), ...word(height), 8, 6, 0, 0, 0]);
  final packed = ZLibCodec(level: 0).encode(pixels);
  chunk('IDAT', [...packed, ...Uint8List(5 * 1024 * 1024 - png.length - 24 - packed.length)]);
  chunk('IEND', const []);
  return png.takeBytes();
}

Future<List<int>> _fill(int round) async {
  final ids = <int>[];
  for (var i = 0; i < 20; i++) {
    final ticket = core.beginAddImages(at: (160.0 + (i % 5) * 120, 150.0 + (i ~/ 5) * 100));
    ids.add(core.addImages(ticket: ticket, items: [await _intake(_fiveMiB(round * 20 + i), ticket)]).added.single);
  }
  expect(core.addBudget(ticket: core.beginAddImages()).bytesLeft, 0);
  expect(_frame().pinnedEmbeds, hasLength(20));
  return ids;
}

void _benchmarks(IntegrationTestWidgetsFlutterBinding binding) {
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;

  testWidgets('Pan, zoom, pen, autosave and reopen with twenty images', (tester) async {
    final dir = await Directory.systemTemp.createTemp('canvelis-images-');
    addTearDown(() => dir.delete(recursive: true));
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(800, 600);
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    final path = '${dir.path}/test.cnvl';
    final journal = '${dir.path}/journal';
    final pictures = FlutterPresenter();
    addTearDown(pictures.dispose);
    _start(core.SpaceKind.infinite);
    Future<void> paint() async {
      final frame = _frame();
      pictures.update(frame);
      await tester.pumpWidget(CustomPaint(painter: CanvasPainter(frame, pictures)));
    }

    for (final count in [0, 20]) {
      var peak = ProcessInfo.currentRss;
      if (count > 0) {
        await _fill(0);
        final loaded = Completer<void>();
        var decoded = 0;
        pictures.embeds.onChanged = () {
          peak = math.max(peak, ProcessInfo.currentRss);
          if (++decoded == count) loaded.complete();
        };
        await paint();
        await loaded.future.timeout(const Duration(seconds: 30));
        pictures.embeds.onChanged = null;
        expect(_frame().pinnedEmbeds.any((e) => pictures.embeds.failed(e.assetId)), isFalse);
      }
      await paint();
      peak = math.max(peak, ProcessInfo.currentRss);
      final timer = Stopwatch();
      await binding.watchPerformance(() async {
        timer.start();
        for (var i = 0; i < 120; i++) {
          final forward = i % 40 < 20;
          core.pan(dx: forward ? 1 : -1, dy: 0);
          core.zoomAt(x: 400, y: 300, factor: forward ? 1.005 : 1 / 1.005);
          await paint();
          peak = math.max(peak, ProcessInfo.currentRss);
        }
        timer.stop();
        await Future<void>.delayed(const Duration(seconds: 2));
      }, reportKey: 'pan$count');
      debugPrint('images=$count pan120Us=${timer.elapsedMicroseconds} peakRss=$peak '
          '${binding.reportData!['pan$count']}');
      final timings = <ui.FrameTiming>[];
      final inputs = <int>[];
      binding.addTimingsCallback(timings.addAll);
      await binding.watchPerformance(() async {
        core.setTool(tool: core.Tool.draw);
        core.pointerDown(id: BigInt.one, x: 300, y: 300, tUs: BigInt.zero);
        for (var i = 1; i <= 90; i++) {
          inputs.add(developer.Timeline.now);
          core.pointerMove(id: BigInt.one, x: 300.0 + i, y: 300, tUs: BigInt.from(i * 16667));
          await paint();
        }
        core.pointerUp(id: BigInt.one, tUs: BigInt.from(1600000));
        await paint();
      }, reportKey: 'pen$count');
      await Future<void>.delayed(const Duration(seconds: 2));
      binding.removeTimingsCallback(timings.addAll);
      final delays = <int>[];
      for (final input in inputs) {
        final timing = timings.firstWhere((t) =>
            t.timestampInMicroseconds(ui.FramePhase.buildStart) >= input);
        delays.add(timing.timestampInMicroseconds(ui.FramePhase.rasterFinish) - input);
      }
      delays.sort();
      debugPrint('images=$count inputToRasterMedianUs=${delays[delays.length ~/ 2]} '
          'inputToRasterP95Us=${delays[(delays.length * 0.95).floor()]}');
      debugPrint('images=$count pen ${binding.reportData!['pen$count']}');
      if (count == 0) core.undo();
    }

    final created = await core.saveCanvas(target: core.createTarget(path: path, journalDir: journal),
        canvasId: _id);
    expect(created.status, core.SaveStatus.saved);
    final done = Completer<core.SaveStatus>();
    final elapsed = Stopwatch();
    final autosave = Autosave(_SaveTo(() async {
      final result = await core.saveCanvas(canvasId: _id,
          target: core.saveTarget(handle: created.handle!, journalDir: journal));
      elapsed.stop();
      done.complete(result.status);
    }), onFailure: done.completeError);
    await binding.watchPerformance(() async {
      _stroke(core.Tool.draw);
      elapsed.start();
      autosave.edited();
      core.pointerDown(id: BigInt.one, x: 20, y: 200, tUs: BigInt.zero);
      var i = 0;
      while (!done.isCompleted && elapsed.elapsed < const Duration(seconds: 15)) {
        i++;
        core.pointerMove(id: BigInt.one, x: 20.0 + i % 600, y: 200, tUs: BigInt.from(i * 16667));
        await paint();
      }
      core.pointerUp(id: BigInt.one, tUs: BigInt.from((i + 1) * 16667));
      expect(await done.future.timeout(const Duration(seconds: 15)), core.SaveStatus.saved);
      await Future<void>.delayed(const Duration(seconds: 2));
    }, reportKey: 'autosave');
    debugPrint('autosaveUs=${elapsed.elapsedMicroseconds} ${binding.reportData!['autosave']}');
    core.newCanvas();
    final open = Stopwatch()..start();
    final file = await core.canvasFileOpen(path: path);
    await core.openDocument(bytes: file.bytes);
    open.stop();
    expect(_frame().pinnedEmbeds, hasLength(20));
    debugPrint('openUs=${open.elapsedMicroseconds}');
  });

  testWidgets('Memory retained after repeated image deletion', (_) async {
    _start(core.SpaceKind.infinite);
    debugPrint('beforeRss=${ProcessInfo.currentRss}');
    for (var round = 0; round < 3; round++) {
      for (final id in await _fill(round)) {
        expect(core.deleteEmbed(id: id), isTrue);
      }
      debugPrint('round=$round afterDeleteRss=${ProcessInfo.currentRss}');
    }
  });

  for (final count in [1000, 100000]) {
    testWidgets('Open, draw and save $count strokes', (_) async {
      core.loadScene(seed: BigInt.from(42), strokes: count);
      final bytes = await core.saveDocument(canvasId: _id);
      core.newCanvas();
      final timer = Stopwatch()..start();
      await core.openDocument(bytes: bytes);
      final open = timer.elapsedMicroseconds;
      timer.reset();
      _frame();
      _stroke(core.Tool.draw);
      _frame();
      final draw = timer.elapsedMicroseconds;
      timer.reset();
      await core.saveDocument(canvasId: _id);
      debugPrint('strokes=$count openUs=$open drawUs=$draw saveUs=${timer.elapsedMicroseconds}');
    });
  }
}

void _photoBench(String dir) {
  testWidgets('Photo add time to visible and decoder peak memory', (_) async {
    for (final name in ['photo12mp.jpg', 'big100mp.png', 'huge50mb.jpg']) {
      _start(core.SpaceKind.infinite);
      final pictures = FlutterPresenter();
      var peak = ProcessInfo.currentRss;
      final before = peak;
      final sampler = Timer.periodic(const Duration(milliseconds: 5),
          (_) => peak = math.max(peak, ProcessInfo.currentRss));
      final timer = Stopwatch()..start();
      await AddImages().run(['$dir/$name']);
      final added = timer.elapsedMilliseconds;
      final frame = _frame();
      final shown = Completer<void>();
      pictures.embeds.onChanged = () {
        if (!shown.isCompleted) shown.complete();
      };
      final embed = _visible(frame).single;
      pictures.embeds.lookup(embed.assetId, embed.rect[2].toDouble(), 1);
      await shown.future.timeout(const Duration(seconds: 30));
      timer.stop();
      sampler.cancel();
      peak = math.max(peak, ProcessInfo.currentRss);
      debugPrint('$name addedMs=$added visibleMs=${timer.elapsedMilliseconds} '
          'rssBeforeMb=${before >> 20} peakRssMb=${peak >> 20}');
      pictures.dispose();
    }
  });
}

const _floatSettings = DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left,
    seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

Future<int> _floatingCanvas(WidgetTester tester, core.SpaceKind kind, Size size, double zoom, Rect rect,
    {int pages = 1}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  await tester.pumpWidget(const SizedBox.shrink());
  core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: kind, infiniteZoom: true).toNewCanvasConfig());
  for (var i = 1; i < pages; i++) {
    core.addPage(afterActive: false);
  }
  core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
  if (zoom != 1) expect(core.setZoomLog10(targetLog10: math.log(zoom) / math.ln10, keepHistory: false), isTrue);
  core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
  final id = core.addImages(ticket: core.beginAddImages(), items: [await _fixture('opaque.png')]).added.single;
  final shown = [rect.left, rect.top, rect.width, rect.height];
  expect(core.floatEmbed(id: id), isTrue);
  expect(core.moveFloatingEmbed(id: id, rect: shown, commit: true), isTrue);
  expect(core.pinEmbed(id: id, shown: shown), isTrue);
  await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false, settings: _floatSettings,
    onUpdateSettings: (next) async => next)));
  await tester.pump();
  await tester.tap(find.byTooltip('Select').first);
  await tester.pump();
  return id;
}

Future<void> _keys(WidgetTester tester, LogicalKeyboardKey key, {bool control = false, bool shift = false}) async {
  if (control) await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft, physicalKey: PhysicalKeyboardKey.controlLeft);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft, physicalKey: PhysicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key, physicalKey: switch (key) {
    LogicalKeyboardKey.keyZ => PhysicalKeyboardKey.keyZ,
    LogicalKeyboardKey.escape => PhysicalKeyboardKey.escape,
    _ => throw UnsupportedError("Missing physical key for $key"),
  });
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft, physicalKey: PhysicalKeyboardKey.shiftLeft);
  if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft, physicalKey: PhysicalKeyboardKey.controlLeft);
  await tester.pump();
}

Rect? _pinnedOnScreen(Size size) {
  final embeds = _visible(core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero));
  if (embeds.isEmpty) return null;
  final r = embeds.single.rect;
  return Rect.fromLTWH(r[0], r[1], r[2], r[3]);
}

double _change(Rect a, Rect b) => [a.left - b.left, a.top - b.top, a.width - b.width, a.height - b.height]
    .map((d) => d.abs()).reduce(math.max);

void _floating(IntegrationTestWidgetsFlutterBinding binding) {
  testWidgets('Float and pin switch within 100 ms without moving the picture, and Undo returns it', (tester) async {
    final policy = binding.framePolicy;
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    addTearDown(() => binding.framePolicy = policy);
    addTearDown(tester.view.reset);
    final timings = <ui.FrameTiming>[];
    binding.addTimingsCallback(timings.addAll);
    addTearDown(() => binding.removeTimingsCallback(timings.addAll));

    Future<int> timedTap(Finder button) async {
      final before = timings.length;
      final tapped = developer.Timeline.now;
      await tester.tap(button);
      await tester.pump();
      for (var i = 0; i < 50 && !timings.skip(before).any((t) =>
          t.timestampInMicroseconds(ui.FramePhase.buildStart) >= tapped); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final frame = timings.skip(before).firstWhere((t) => t.timestampInMicroseconds(ui.FramePhase.buildStart) >= tapped);
      return frame.timestampInMicroseconds(ui.FramePhase.rasterFinish) - tapped;
    }

    const sizes = [Size(375, 740), Size(820, 1180), Size(1180, 820), Size(1440, 900)];
    const zooms = [0.1, 1.0, 16.0, 1e6, 1e100];
    final combos = [
      for (final size in sizes) for (final kind in core.SpaceKind.values) for (final zoom in zooms) (size, kind, zoom),
    ];
    var slowest = 0, floats = 0, pins = 0;
    var largest = 0.0, largestUndo = 0.0;
    for (final (i, (size, kind, zoom)) in combos.indexed) {
      final rect = Rect.fromCenter(center: Offset(size.width / 2 + (size.width < 600 ? -20 : 20), size.height / 2),
          width: 160, height: 120);
      final id = await _floatingCanvas(tester, kind, size, zoom, rect);
      final picture = find.byKey(ValueKey('floating-picture-$id'));
      for (var round = 0; round < (i < 50 - combos.length ? 2 : 1); round++) {
        final pinned = _pinnedOnScreen(size)!;
        largest = math.max(largest, _change(pinned, rect));
        await tester.tapAt(pinned.center);
        await openPill(tester, id);
        slowest = math.max(slowest, await timedTap(find.byTooltip('Float on screen')));
        floats++;
        expect(_pinnedOnScreen(size), isNull);
        final floating = tester.getRect(picture);
        largest = math.max(largest, _change(floating, pinned));
        await _keys(tester, LogicalKeyboardKey.keyZ, control: true);
        expect(picture, findsNothing);
        largestUndo = math.max(largestUndo, _change(_pinnedOnScreen(size)!, pinned));
        await _keys(tester, LogicalKeyboardKey.keyZ, control: true, shift: true);
        expect(tester.getRect(picture), floating);

        await tester.tapAt(floating.center);
        await tester.pump();
        await tester.tapAt(floating.center);
        await openPill(tester, id);
        slowest = math.max(slowest, await timedTap(find.byTooltip('Pin to canvas')));
        pins++;
        expect(picture, findsNothing);
        largest = math.max(largest, _change(_pinnedOnScreen(size)!, floating));
        await _keys(tester, LogicalKeyboardKey.keyZ, control: true);
        largestUndo = math.max(largestUndo, _change(tester.getRect(picture), floating));
        await _keys(tester, LogicalKeyboardKey.keyZ, control: true, shift: true);
        expect(picture, findsNothing);
        await _keys(tester, LogicalKeyboardKey.escape);
      }
      debugPrint('switch ${size.width.toInt()}x${size.height.toInt()} ${kind.name} zoom=$zoom '
          'slowestUs=$slowest largestPx=$largest');
    }
    debugPrint('SWITCH floats=$floats pins=$pins slowestUs=$slowest largestChangePx=$largest '
        'largestUndoChangePx=$largestUndo');
    expect((floats, pins), (50, 50));
    expect(slowest, lessThanOrEqualTo(100000));
    expect(largest, lessThanOrEqualTo(1));
    expect(largestUndo, lessThanOrEqualTo(1));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('A floating picture stays put through 60 s of pan, pinch, zoom, Home, Fit and page changes',
      (tester) async {
    final policy = binding.framePolicy;
    binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
    addTearDown(() => binding.framePolicy = policy);
    addTearDown(tester.view.reset);
    const size = Size(1440, 900);
    final id = await _floatingCanvas(tester, core.SpaceKind.pages, size, 1, const Rect.fromLTWH(900, 300, 240, 180),
        pages: 4);
    await tester.tapAt(const Rect.fromLTWH(900, 300, 240, 180).center);
    await openPill(tester, id);
    await tester.tap(find.byTooltip('Float on screen'));
    await tester.pump();
    final picture = find.byKey(ValueKey('floating-picture-$id'));
    final first = tester.getRect(picture);
    var samples = 0;
    var drift = 0.0;
    final views = <(String, int, double, double)>{};
    Future<void> frames([int count = 1]) async {
      for (var i = 0; i < count; i++) {
        await tester.pump(const Duration(milliseconds: 16));
        drift = math.max(drift, _change(tester.getRect(picture), first));
        final frame = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.zero);
        views.add((core.zoomReadout(), frame.activePageIndex, frame.pages.first.rectScreen[0],
          frame.pages.first.rectScreen[1]));
        samples++;
      }
    }

    final clock = Stopwatch()..start();
    var round = 0;
    while (clock.elapsed < const Duration(seconds: 60)) {
      round++;
      await tester.tap(find.byTooltip('Hand').first);
      await frames();
      final pan = await tester.startGesture(const Offset(400, 500), kind: PointerDeviceKind.mouse);
      for (var i = 0; i < 20; i++) {
        await pan.moveBy(Offset(round.isEven ? 6 : -6, 4));
        await frames();
      }
      await pan.up();
      await frames();
      final a = await tester.startGesture(const Offset(500, 450), kind: PointerDeviceKind.touch, pointer: 801);
      final b = await tester.startGesture(const Offset(600, 450), kind: PointerDeviceKind.touch, pointer: 802);
      for (var i = 0; i < 15; i++) {
        await a.moveBy(Offset(round.isEven ? -3 : 3, 0));
        await b.moveBy(Offset(round.isEven ? 3 : -3, 0));
        await frames();
      }
      await a.up();
      await b.up();
      await frames();
      for (final dy in [-240.0, 240.0]) {
        await tester.sendEventToBinding(PointerScrollEvent(position: const Offset(550, 450), scrollDelta: Offset(0, dy)));
        await frames(30);
      }
      await tester.tap(find.byKey(const ValueKey('header-bookmarks')));
      await frames(20);
      await tester.tap(find.text('Home'));
      await frames(30);
      await tester.tap(find.byKey(const ValueKey('gauge-menu')));
      await frames(20);
      await tester.tap(find.text('Fit everything'));
      await frames(30);
      await tester.sendKeyEvent(LogicalKeyboardKey.pageDown, physicalKey: PhysicalKeyboardKey.pageDown);
      await frames(20);
      await tester.sendKeyEvent(round.isEven ? LogicalKeyboardKey.pageUp : LogicalKeyboardKey.pageDown,
          physicalKey: round.isEven ? PhysicalKeyboardKey.pageUp : PhysicalKeyboardKey.pageDown);
      await frames(20);
    }
    final zooms = views.map((v) => v.$1).toSet(), pages = views.map((v) => v.$2).toSet();
    final pans = views.map((v) => (v.$3, v.$4)).toSet();
    debugPrint('STEADY rounds=$round frames=$samples driftPx=$drift views=${views.length} '
        'zooms=${zooms.length} pages=$pages pans=${pans.length}');
    expect(drift, 0);
    expect(zooms.length, greaterThan(3), reason: 'the view zoomed');
    expect(pages.length, greaterThan(1), reason: 'the page changed');
    expect(pans.length, greaterThan(20), reason: 'the view panned');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}


void _finalRegressionCases() {
  for (final logZoom in [0.0, 6.0, 100.0]) {
    testWidgets('A pinned image returns within 1 px at 10^$logZoom zoom', (_) async {
      _start(core.SpaceKind.infinite);
      if (logZoom != 0) {
        expect(core.setZoomLog10(targetLog10: logZoom, keepHistory: false), isTrue);
      }
      expect(core.zoomGauge().currentLog10, closeTo(logZoom, 1e-5));
      final pictures = FlutterPresenter();
      addTearDown(pictures.dispose);
      final blank = await _pixels(pictures, _frame());
      final item = await _fixture('opaque.png');
      final id = core.addImages(ticket: core.beginAddImages(at: (445, 320)), items: [item]).added.single;
      final first = _pinnedOnScreen(const Size(800, 600))!;

      Future<void> checkPosition(FlutterPresenter renderer) async {
        final frame = _frame();
        final embed = frame.pinnedEmbeds.single;
        expect(embed.id, id);
        final rect = Rect.fromLTWH(embed.rect[0], embed.rect[1], embed.rect[2], embed.rect[3]);
        for (final (actual, expected) in [
          (rect.left, first.left), (rect.top, first.top),
          (rect.right, first.right), (rect.bottom, first.bottom),
        ]) {
          expect(actual, closeTo(expected, 1));
        }
        final ready = Completer<void>();
        renderer.embeds.onChanged = ready.complete;
        try {
          if (renderer.embeds.lookup(embed.assetId, rect.longestSide, 1) == null) {
            await ready.future.timeout(const Duration(seconds: 10));
          }
          expect(renderer.embeds.lookup(embed.assetId, rect.longestSide, 1), isNotNull);
        } finally {
          renderer.embeds.onChanged = null;
        }
        final pixels = await _pixels(renderer, frame);
        final center = (first.center.dy.floor() * 800 + first.center.dx.floor()) * 4;
        expect(pixels.sublist(center, center + 4), isNot(orderedEquals(blank.sublist(center, center + 4))));
      }

      await checkPosition(pictures);
      expect(core.saveBookmark(name: 'Original view'), isNull);
      core.pan(dx: 38, dy: -23);
      expect(_change(_pinnedOnScreen(const Size(800, 600))!, first), greaterThan(1));
      expect(core.setZoomLog10(targetLog10: logZoom - 1, keepHistory: false), isTrue);
      expect(core.setZoomLog10(targetLog10: logZoom, keepHistory: false), isTrue);
      core.pan(dx: -38, dy: 23);
      await checkPosition(pictures);

      core.pan(dx: -31, dy: 47);
      expect(core.setZoomLog10(targetLog10: logZoom - 1, keepHistory: false), isTrue);
      final bytes = await core.saveDocument(canvasId: _id);
      core.newCanvas();
      expect(await core.openDocument(bytes: bytes), orderedEquals(_id));
      expect(core.zoomGauge().currentLog10, closeTo(logZoom - 1, 1e-5));
      expect(core.jumpToBookmark(index: 0), isTrue);
      expect(core.zoomGauge().currentLog10, closeTo(logZoom, 1e-5));
      final reopenedPictures = FlutterPresenter();
      addTearDown(reopenedPictures.dispose);
      await checkPosition(reopenedPictures);
    });
  }

  testWidgets('the drop area may appear while a floating window shows a tooltip', (tester) async {
    final answer = Completer<bool>();
    const clipboard = MethodChannel('canvelis/clipboard');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(clipboard, (call) async => call.method == 'isAvailable' ? answer.future : null);
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(clipboard, null));
    _start(core.SpaceKind.infinite);
    final id = core.addImages(ticket: core.beginAddImages(), items: [await _fixture('opaque.png')]).added.single;
    expect(core.floatEmbed(id: id), isTrue);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false, settings: _floatSettings, onUpdateSettings: (next) async => next)));
    await tester.pump();
    await openPill(tester, id);
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    await mouse.addPointer(location: tester.getCenter(find.byKey(const ValueKey('floating-resize'))));
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(seconds: 1));
    await tester.pump(const Duration(milliseconds: 300));
    expect(find.text('Resize'), findsOneWidget);
    answer.complete(true);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byType(CanvasDropRegion), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('200 floating image gestures preserve ink and the view', (tester) async {
    const size = Size(800, 600);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);

    Future<Object> ink() async {
      final geometry = await core.exportGeometry(
        snapshot: core.exportSnapshot(viewportW: size.width, viewportH: size.height),
        range: geo.ExportRange.wholeCanvas,
        unit: geo.ExportUnit.px,
      );
      final page = geometry.pages.single;
      expect(geometry.droppedDeepInk, 0);
      expect(page.strokes, isNotEmpty);
      return [
        page.width, page.height,
        page.mesh.vertices, page.mesh.indices, page.mesh.outlinePoints, page.mesh.outlineCounts,
        for (final stroke in page.strokes) [
          stroke.color, stroke.highlighter, stroke.indexStart, stroke.indexCount,
          stroke.outlineStart, stroke.outlineCount, stroke.outlinePointStart, stroke.bounds,
        ],
      ];
    }

    var total = 0;
    var combination = 0;
    for (final palmRejection in [true, false]) {
      for (final (tool, eraser) in [
        ('Pen', EraserMode.part), ('Highlighter', EraserMode.part),
        ('Eraser', EraserMode.part), ('Eraser', EraserMode.stroke),
        ('Select', EraserMode.part), ('Hand', EraserMode.part),
      ]) {
        for (final kind in [PointerDeviceKind.stylus, PointerDeviceKind.touch, PointerDeviceKind.mouse]) {
          final scenario = '$tool ${eraser.name}, ${kind.name}, palm rejection $palmRejection';
          await tester.pumpWidget(const SizedBox.shrink());
          _start(core.SpaceKind.infinite);
          _stroke(core.Tool.draw);
          final id = core.addImages(ticket: core.beginAddImages(), items: [await _fixture('opaque.png')]).added.single;
          expect(core.floatEmbed(id: id), isTrue);
          expect(core.moveFloatingEmbed(id: id, rect: [280, 210, 240, 180], commit: true), isTrue);
          final witness = core.addImages(ticket: core.beginAddImages(at: (640, 440)), items: [await _fixture('opaque.png')]);
          expect(witness.added, hasLength(1));
          await tester.pumpWidget(MaterialApp(home: CanvasScreen(
            inkLayer: false,
            settings: _floatSettings.copyWith(palmRejection: palmRejection, eraserMode: eraser),
            onUpdateSettings: (next) async => next,
          )));
          await tester.pump();
          if (tool != 'Pen') {
            await tester.tap(find.byTooltip(tool).first);
            await tester.pump();
          }

          final picture = find.byKey(ValueKey('floating-picture-$id'));
          final resize = find.byKey(const ValueKey('floating-resize'));
          final before = await ink();
          final view = _frame().pinnedEmbeds.single.rect;
          final zoom = core.zoomGauge().currentLog10;

          void checkView() {
            expect(_frame().pinnedEmbeds.single.rect, orderedEquals(view), reason: scenario);
            expect(core.zoomGauge().currentLog10, zoom, reason: scenario);
          }

          Future<void> gesture(Offset start, {Offset? delta}) async {
            final pointer = await tester.startGesture(start, kind: kind);
            await tester.pump();
            checkView();
            if (delta != null) {
              await pointer.moveBy(delta);
              await tester.pump();
              checkView();
            }
            await pointer.up();
            await tester.pump();
            checkView();
            expect(await ink(), equals(before), reason: scenario);
            total++;
          }

          final initial = tester.getRect(picture);
          await gesture(initial.center, delta: const Offset(24, 0));
          expect(tester.getRect(picture).left, greaterThan(initial.left), reason: scenario);
          if (combination++ < 20) {
            await gesture(tester.getCenter(picture), delta: const Offset(-24, 0));
          }
          await tester.pump(const Duration(milliseconds: 400));
          await gesture(tester.getCenter(picture));
          await gesture(tester.getCenter(picture));
          await openPill(tester, id);
          final width = tester.getSize(picture).width;
          await gesture(tester.getCenter(resize), delta: const Offset(28, 21));
          expect(tester.getSize(picture).width, greaterThan(width), reason: scenario);
          await openSettings(tester, id);
          await gesture(tester.getCenter(find.byTooltip('Minimize to Embeds').last));
          await tester.pump();
          expect(picture, findsNothing, reason: scenario);
          expect(_frame().floatingEmbeds.single.state, core.FloatingState.minimized);
        }
      }
    }
    expect(total, 200);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

class _SaveTo implements CanvasStore {
  _SaveTo(this._save);

  final Future<void> Function() _save;

  @override
  Future<void> save() => _save();
}
