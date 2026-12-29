import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_compose.dart' show BridgeCompositor, Composed, VelloScene;
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/canvas/render/vello_screen_upload.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart' show FrameOut;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/vello_parity.dart' show picturePixels;
import '../../support/frames.dart' show Frames;
import '../../support/render_frames.dart' show inkColor, liveColor, page, paged, spread, square, tile;

class _MiddleTile extends VelloTiles {
  _MiddleTile() : super(Frames());

  int draws = 0;

  @override
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) {}

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) => tile.id == BigInt.two;

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    draws++;
    canvas.drawRect(const ui.Rect.fromLTRB(40, 40, 80, 80), ui.Paint()..color = ui.Color(inkColor(tile.id)));
    return true;
  }
}

class _Readback extends VelloTiles {
  _Readback() : super(Frames(), preferGpu: false);

  final probes = <BigInt>[];

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) {
    if (tile.id != VelloTiles.liveId) probes.add(tile.id);
    return super.canPaint(tile, ratio, interim: interim);
  }
}

class _Declined extends BridgeCompositor {
  _Declined() : super(preferGpu: false);

  @override
  Future<Composed?> compose(VelloScene scene) async => null;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  for (final pressure in [false, true]) {
    test('stationary page probes once and preserves overlapping pen order, pressure=$pressure', () async {
      const size = ui.Size(1400, 900);
      const rect = [0.0, 0.0, 1400.0, 900.0];
      final cache = _Readback();
      final presenter = FlutterPresenter(vello: cache, screenUpload: ScreenUpload(_Declined()))..viewport = size;
      final full = FlutterPresenter(screenUpload: ScreenUpload(_Declined()))..viewport = size;
      addTearDown(presenter.dispose);
      addTearDown(full.dispose);

      final middle = tile(2, mesh: square(12, 12, 64, 64));
      presenter.update(paged([page(1, rect, [middle])]));
      final deadline = DateTime.now().add(const Duration(seconds: 10));
      while (!cache.canPaint(middle, 1)) {
        if (DateTime.now().isAfter(deadline)) fail('Middle tile never became ready');
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }

      final request = paged([page(1, rect, [
        tile(1, mesh: spread(10, 10, right: pressure ? 1390 : 100, bottom: pressure ? 890 : 100)),
        middle,
        tile(3, mesh: spread(14, 14, right: pressure ? 1375 : 110, bottom: pressure ? 875 : 110)),
        tile(4, mesh: square(80, 80, 96, 96)),
      ], live: square(20, 20, 30, 30))]);

      Future<ByteData> draw(FlutterPresenter target) async {
        target.update(request);
        cache.probes.clear();
        final recorder = ui.PictureRecorder();
        target.paintScreen(ui.Canvas(recorder), request, pixelRatio: 1, deviceAligned: true);
        final pixels = await picturePixels(recorder.endRecording(), size, 1);
        expect(target.screenFrame, same(request));
        expect(target.screenUpload.held?.frame, same(request));
        return pixels;
      }

      final before = cache.debugCpuDraws;
      final actual = await draw(presenter);
      final probes = cache.probes.toList();
      expect(cache.debugCpuDraws - before, pressure ? 0 : 1);
      final expected = await draw(full);
      expect(Uint8List.sublistView(actual), orderedEquals(Uint8List.sublistView(expected)));
      for (final (at, color) in [(11, inkColor(BigInt.one)), (13, inkColor(BigInt.two)),
          (16, inkColor(BigInt.from(3))), (22, liveColor)]) {
        expect(actual.getUint32((at * 1400 + at) * 4), (color << 8 & 0xffffffff) | 0xff);
      }
      expect(probes, [BigInt.one, BigInt.two, BigInt.from(3), if (!pressure) BigInt.from(4)]);
    });
  }

  Future<void> checkSplitPage({required bool smallTail}) async {
    const size = ui.Size(1400, 900);
    const rect = [0.0, 0.0, 1400.0, 900.0];
    final tiles = _MiddleTile();
    final presenter = FlutterPresenter(vello: tiles, screenUpload: ScreenUpload(_Declined()))..viewport = size;
    final full = FlutterPresenter(screenUpload: ScreenUpload(_Declined()))..viewport = size;
    addTearDown(presenter.dispose);
    addTearDown(full.dispose);

    Future<ByteData> paint(FlutterPresenter target, FrameOut frame) async {
      target.update(frame);
      final recorder = ui.PictureRecorder();
      target.paintScreen(ui.Canvas(recorder), frame, pixelRatio: 1, deviceAligned: true);
      final pixels = await picturePixels(recorder.endRecording(), size, 1);
      expect(target.screenFrame, same(frame));
      expect(target.screenUpload.held?.frame, same(frame));
      return pixels;
    }

    final previous = await paint(presenter, paged([page(1, rect, [
      tile(1, mesh: square(10, 10, 20, 20)),
      tile(2, mesh: square(40, 40, 80, 80)),
      tile(3, mesh: square(25, 25, 35, 35)),
    ])]));
    expect(tiles.draws, 1);
    final request = paged([page(1, rect, [
      tile(1, mesh: spread(10, 10, right: 1390, bottom: 890)),
      tile(2, mesh: square(40, 40, 80, 80)),
      tile(3, mesh: smallTail ? square(1365, 865, 1375, 875) : spread(25, 25, right: 1375, bottom: 875)),
    ], live: square(60, 60, 100, 100))]);
    final actual = await paint(presenter, request);
    expect(tiles.draws, 1);
    final expected = await paint(full, request);
    const tip = (70 * 1400 + 70) * 4;
    expect(previous.getUint32(tip), isNot(actual.getUint32(tip)));
    expect(actual.getUint32(tip), (liveColor << 8 & 0xffffffff) | 0xff);
    expect(Uint8List.sublistView(actual), orderedEquals(Uint8List.sublistView(expected)));

    final lift = paged([page(1, rect, [
      tile(1),
      tile(2),
      tile(3, mesh: spread(55, 55, right: 1375, bottom: 875)),
    ])]);
    final committed = await paint(presenter, lift);
    expect(tiles.draws, 1);
    final reference = await paint(full, lift);
    expect(committed.getUint32(tip), (inkColor(BigInt.two) << 8 & 0xffffffff) | 0xff);
    expect(committed.getUint32((60 * 1400 + 60) * 4), (inkColor(BigInt.from(3)) << 8 & 0xffffffff) | 0xff);
    expect(Uint8List.sublistView(committed), orderedEquals(Uint8List.sublistView(reference)));
  }

  test('first live page frame stays current across a cached tile splitting two large runs',
      () => checkSplitPage(smallTail: false));
  test('first live page frame stays current when active ink expands the last run',
      () => checkSplitPage(smallTail: true));

  for (final transition in ['undo', 'cancel', 'handoff']) {
    test('declined page upload stays current through $transition under split pressure', () async {
      const size = ui.Size(1400, 1000);
      const first = [0.0, 0.0, 1400.0, 900.0];
      const second = [0.0, 910.0, 1400.0, 1000.0];
      final cache = _MiddleTile();
      final presenter = FlutterPresenter(vello: cache, screenUpload: ScreenUpload(_Declined()))..viewport = size;
      final full = FlutterPresenter(screenUpload: ScreenUpload(_Declined()))..viewport = size;
      addTearDown(presenter.dispose);
      addTearDown(full.dispose);

      Future<ByteData> paint(FlutterPresenter target, FrameOut frame) async {
        target.update(frame);
        final recorder = ui.PictureRecorder();
        target.paintScreen(ui.Canvas(recorder), frame, pixelRatio: 1, deviceAligned: true);
        final pixels = await picturePixels(recorder.endRecording(), size, 1);
        expect(target.screenFrame, same(frame));
        expect(target.screenUpload.held?.frame, same(frame));
        return pixels;
      }

      final active = paged([
        page(1, first, [
          tile(1, mesh: spread(10, 10, right: 1390, bottom: 890)),
          tile(2, mesh: square(40, 40, 80, 80)),
          tile(3, mesh: spread(25, 25, right: 1375, bottom: 875)),
        ], live: square(60, 60, 100, 100)),
        page(2, second, []),
      ]);
      await paint(presenter, active);
      await paint(full, active);
      VisibleTile committed() => tile(3, mesh: spread(55, 55, right: 1375, bottom: 875));
      if (transition == 'undo') {
        final lift = paged([page(1, first, [tile(1), tile(2), committed()]), page(2, second, [])]);
        await paint(presenter, lift);
        await paint(full, lift);
      }
      final handoff = transition == 'handoff';
      final next = paged([
        page(1, first, [
          tile(1), tile(2),
          if (transition == 'cancel') tile(3)
          else if (handoff) committed()
          else tile(3, mesh: spread(25, 25, right: 1375, bottom: 875)),
        ]),
        page(2, second, [], live: handoff ? square(60, 940, 100, 980) : null),
      ]);
      final actual = await paint(presenter, next);
      final expected = await paint(full, next);
      expect(cache.draws, 0);
      expect(actual.getUint32((60 * 1400 + 60) * 4),
          (inkColor(handoff ? BigInt.from(3) : BigInt.two) << 8 & 0xffffffff) | 0xff);
      if (handoff) expect(actual.getUint32((950 * 1400 + 70) * 4), (liveColor << 8 & 0xffffffff) | 0xff);
      expect(Uint8List.sublistView(actual), orderedEquals(Uint8List.sublistView(expected)));
    });
  }

  for (final mode in ['fits', 'late blend', 'over budget']) {
    test('reversed page handoff accounts for earlier raster work and $mode', () async {
      final over = mode == 'over budget';
      final size = ui.Size(1400, over ? 1600 : 1200);
      const first = [0.0, 0.0, 1400.0, 480.0];
      const second = [0.0, 500.0, 1400.0, 1200.0];
      final cache = _MiddleTile();
      final presenter = FlutterPresenter(vello: cache, screenUpload: ScreenUpload(_Declined()))..viewport = size;
      final full = FlutterPresenter(screenUpload: ScreenUpload(_Declined()))..viewport = size;
      addTearDown(presenter.dispose);
      addTearDown(full.dispose);

      Future<ByteData> paint(FlutterPresenter target, FrameOut frame, FrameOut shown) async {
        target.update(frame);
        final recorder = ui.PictureRecorder();
        target.paintScreen(ui.Canvas(recorder), frame, pixelRatio: 1, deviceAligned: true);
        final pixels = await picturePixels(recorder.endRecording(), size, 1);
        expect(target.screenFrame, same(shown));
        expect(target.screenUpload.held?.frame, same(shown));
        return pixels;
      }

      final before = paged([page(1, first, []), page(2, second, [], live: square(60, 540, 100, 580))]);
      final previous = await paint(presenter, before, before);
      final request = paged([
        page(1, first, [], live: spread(1, 1, right: 1249, bottom: 479)),
        page(2, second, [
          tile(1, mesh: spread(1, 501, right: 1349, bottom: 1166)),
          tile(2, mesh: square(40, 40, 80, 80), x: over ? 1300 : 0, y: over ? 1518 : 500),
          tile(3, mesh: spread(55, 555, right: 1349, bottom: 1166)),
          if (mode == 'late blend') tile(4, mesh: square(56, 556, 72, 572), highlighter: true),
        ]),
      ]);
      final fits = mode == 'fits';
      final actual = await paint(presenter, request, fits ? request : before);
      expect(cache.draws, fits ? 0 : 1);
      final expected = fits ? await paint(full, request, request) : previous;
      expect(Uint8List.sublistView(actual), orderedEquals(Uint8List.sublistView(expected)));
      if (fits) {
        expect(actual.getUint32((5 * 1400 + 5) * 4), (liveColor << 8 & 0xffffffff) | 0xff);
        expect(actual.getUint32((560 * 1400 + 60) * 4), (inkColor(BigInt.from(3)) << 8 & 0xffffffff) | 0xff);
      }
    });
  }

  test('fractional page handoff fits exactly until a cached tile crosses a pixel boundary', () async {
    const size = ui.Size(1228.8, 1248);
    const ratio = 1.25;
    const first = [0.0, 0.0, 1228.8, 410.0];
    const second = [0.0, 416.0, 1228.8, 1248.0];
    final cache = _MiddleTile();
    FlutterPresenter make(VelloTiles? tiles) => FlutterPresenter(vello: tiles, screenUpload: ScreenUpload(_Declined()))
      ..viewport = size
      ..pixelRatio = ratio;
    final presenter = make(cache), full = make(null);
    addTearDown(presenter.dispose);
    addTearDown(full.dispose);

    Future<Uint8List> paint(FlutterPresenter target, FrameOut frame, FrameOut shown) async {
      target.update(frame);
      final recorder = ui.PictureRecorder();
      target.paintScreen(ui.Canvas(recorder)..scale(ratio), frame, pixelRatio: ratio, deviceAligned: true);
      final pixels = await picturePixels(recorder.endRecording(), size, ratio);
      expect(target.screenFrame, same(shown));
      expect(target.screenUpload.held?.frame, same(shown));
      return Uint8List.sublistView(pixels);
    }

    FrameOut request(double offset) => paged([
      page(1, first, [], live: spread(1, 1, right: 1023, bottom: 408.5)),
      page(2, second, [
        tile(1, mesh: spread(1, 417, right: 1124, bottom: 1234), x: .125, y: .125),
        tile(2, mesh: square(40, 40, 80, 80), x: offset, y: 420.25),
        tile(3, mesh: spread(55, 460, right: 1124, bottom: 1234), x: .125, y: .125),
      ]),
    ]);

    void checkCharge(FrameOut frame, int width) {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final ink = ScreenInk(size, ratio);
      final [live, committed] = frame.pages;
      ink.add(canvas, VelloInk.of(live.activeMesh, [live.activeStyle!], frame: true)!,
          (a: 1, b: 0, c: 0, d: 1, x: 0, y: 0));
      ink.flush(canvas);
      expect(ink.usage.pixels, 1280 * 512);
      for (final tile in committed.tiles) {
        final t = tile.transform;
        ink.add(canvas, VelloInk.of(tile.changedMesh!, tile.changedStyles, frame: true)!,
            (a: t.scale, b: 0, c: 0, d: t.scale, x: t.translateX, y: t.translateY));
      }
      if (width == 1408) {
        ink.flush(canvas);
        expect(ink.usage.pixels, ink.maxPixels);
      } else {
        expect(() => ink.flush(canvas), throwsA(isA<ScreenInkBudgetExceeded>()));
        expect(ink.usage.pixels, greaterThan(ink.maxPixels));
      }
      expect(ink.usage.pixels, 1280 * 512 + width * 1024);
      recorder.endRecording().dispose();
    }

    final before = paged([page(1, first, []), page(2, second, [], live: square(60, 440, 100, 480))]);
    await paint(presenter, before, before);
    final fits = request(1045.5);
    checkCharge(fits, 1408);
    final expected = await paint(full, fits, fits);
    expect(ByteData.sublistView(expected).getUint32(4 * (5 * 1536 + 5)), (liveColor << 8 & 0xffffffff) | 0xff);
    expect(ByteData.sublistView(expected).getUint32(4 * (600 * 1536 + 1370)), (inkColor(BigInt.two) << 8 & 0xffffffff) | 0xff);
    expect(await paint(presenter, fits, fits), orderedEquals(expected));
    expect(cache.draws, 0);
    final over = request(1045.75);
    checkCharge(over, 1409);
    expect(await paint(presenter, over, fits), orderedEquals(expected));
    expect(cache.draws, 1);
    expect(await paint(full, over, fits), orderedEquals(expected));
  });
}
