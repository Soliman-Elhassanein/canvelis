import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/frame_presenter.dart';
import 'package:canvelis/canvas/render/vello_compose.dart';
import 'package:canvelis/canvas/render/vello_screen_upload.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/analytic_presenter.dart';
import 'support/frames.dart';

const _inks = [0xFF4E342E, 0xFFC62828, 0xFF2E7D32, 0xFF6A1B9A, 0xFFEF6C00, 0xFF0277BD];
const _liveColor = 0xFF00897B;
const _floatingColor = 0xFFAD1457;
const _imageColors = [0xFF1B5E20, 0xFFFFB300];
const _canvasPixels = 64;

int _inkColor(BigInt tile) => _inks[(tile % BigInt.from(_inks.length)).toInt()];

final _assetColors = <int, int>{};
late final List<int> _assets;

Layer ink(Object tile) => Layer.ink(tile is BigInt ? tile : BigInt.from(tile as int));
Layer image(int embed) => Layer.image(embed);

abstract interface class View {
  Layer? topAt(ui.Offset point);
  bool shows(Layer layer, ui.Rect area);
}

abstract class Probe {
  FramePresenter get presenter;

  set viewport(ui.Size size) => presenter.viewport = size;
  set overlap(HighlighterOverlap overlap) => presenter.overlap = overlap;
  void update(FrameOut frame) => presenter.update(frame);

  bool _disposed = false;

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    presenter.dispose();
  }

  Future<int?> colorAt(FrameOut frame, ui.Offset point, {double? pixelRatio, double? scale}) async => null;

  void expectVello(String step, {bool composed = true}) {}

  Future<void> decoded(List<int> assets);

  Future<View> look(
    FrameOut frame, {
    double? pixelRatio,
    double? scale,
    bool chrome = false,
  });

  Future<View> lookOnce(
    FrameOut frame, {
    double? pixelRatio,
    double? scale,
    bool chrome = false,
  }) => look(frame, pixelRatio: pixelRatio, scale: scale, chrome: chrome);

  Future<View> exported(FrameOut frame, ui.Size viewport);
}

Future<ui.Image> _decodeScreenPng(Uint8List png, ui.Size viewport) async {
  final codec = await ui.instantiateImageCodec(png);
  final image = (await codec.getNextFrame()).image;
  codec.dispose();
  expect((image.width, image.height), screenPngSize(viewport), reason: 'the export is the viewport at twice its size');
  return image;
}

class _FlutterProbe extends Probe {
  _FlutterProbe([FlutterPresenter? presenter]) : presenter = presenter ?? FlutterPresenter();

  @override
  final FlutterPresenter presenter;

  final _palette = <int, Layer>{};

  void _name(int color, Layer layer) {
    final rgb = color & 0xFFFFFF;
    final known = _palette.putIfAbsent(rgb, () => layer);
    if (known != layer) throw StateError('$layer and $known share the color ${rgb.toRadixString(16)}');
  }

  void _learn(FrameOut frame) {
    if (frame.pages.isEmpty) _name(0xFFFFFFFF, Layer.paper);
    for (final page in frame.pages) {
      _name(page.paper.paperColor, Layer.paper);
    }
    _name(presenter.deskColor.toARGB32(), Layer.desk);
    _name(_liveColor, Layer.live);
    _name(_floatingColor, Layer.floating);
    _name(selectionColor.toARGB32(), Layer.chrome);
    final selection = frame.selection;
    for (final tile in [
      ...frame.tiles,
      for (final page in frame.pages) ...page.tiles,
      ...?selection?.lifted,
    ]) {
      _name(_inkColor(tile.id), ink(tile.id));
      _name(highlighterInk(_inkColor(tile.id)).toARGB32(), ink(tile.id));
    }
    for (final embed in [...frame.pinnedEmbeds, for (final page in frame.pages) ...page.pinnedEmbeds]) {
      _name(_assetColors[embed.assetId]!, image(embed.id));
    }
  }

  @override
  void update(FrameOut frame) {
    _learn(frame);
    super.update(frame);
  }

  @override
  Future<void> decoded(List<int> assets) async {
    for (final asset in assets) {
      while (presenter.embeds.lookup(asset, 12, 1) == null) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }
  }

  @override
  Future<View> look(FrameOut frame, {double? pixelRatio, double? scale, bool chrome = false}) async {
    _learn(frame);
    final zoom = scale ?? pixelRatio ?? 1;
    final width =
        (pixelRatio == null
                ? math.max(64, presenter.viewport.width * zoom)
                : presenter.viewport.width * zoom)
        .ceil()
        .clamp(1, _canvasPixels);
    final height =
        (pixelRatio == null
                ? math.max(64, presenter.viewport.height * zoom)
                : presenter.viewport.height * zoom)
            .ceil()
            .clamp(1, _canvasPixels);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)
      ..scale(zoom)
      ..clipRect(ui.Rect.fromLTWH(0, 0, width / zoom, height / zoom));
    if (pixelRatio == null) {
      final reference = presenter.createExportPresenter(decoded: presenter.embeds)
        ..viewport = ui.Size(width / zoom, height / zoom);
      try {
        reference.paintExportScreen(canvas, frame, pixelRatio: zoom, selectionChrome: chrome);
      } finally {
        reference.dispose();
      }
    } else {
      presenter.paintScreen(
        canvas,
        frame,
        pixelRatio: pixelRatio,
        deviceAligned: true,
        selectionChrome: chrome,
      );
    }
    final picture = recorder.endRecording();
    final shot = await picture.toImage(width, height);
    final data = (await shot.toByteData())!;
    shot.dispose();
    picture.dispose();
    return _PixelView(data, zoom, _palette, width: width, height: height);
  }

  @override
  Future<View> exported(FrameOut frame, ui.Size viewport) async {
    _learn(frame);
    final image = await _decodeScreenPng(
      await screenPng(
        presenter,
        frame,
        viewport,
        deskColor: presenter.deskColor,
      ),
      viewport,
    );
    final data = (await image.toByteData())!;
    final view = _PixelView(data, 2, _palette, width: image.width, height: image.height);
    image.dispose();
    final edge = [
      if (viewport.width * 2 < view.width) for (var y = 0; y < view.height; y++) (view.width - 1, y),
      if (viewport.height * 2 < view.height) for (var x = 0; x < view.width; x++) (x, view.height - 1),
    ];
    for (final (x, y) in edge) {
      expect(data.getUint8((y * view.width + x) * 4 + 3), lessThan(255),
          reason: 'the clip cuts pixel ($x, $y), half past the viewport');
    }
    return view;
  }

  @override
  Future<int?> colorAt(FrameOut frame, ui.Offset point, {double? pixelRatio, double? scale}) async =>
      (await look(frame, pixelRatio: pixelRatio, scale: scale) as _PixelView).rgbAt(point);
}

class _VelloProbe extends _FlutterProbe {
  _VelloProbe({required bool gpu}) : this._(gpu, VelloTiles(Frames(), preferGpu: gpu), VelloComposer(Frames(), preferGpu: gpu));

  _VelloProbe._(this.gpu, this.tiles, this.composer) : super(FlutterPresenter(vello: tiles, composer: composer,
      screenUpload: ScreenUpload(composer.compositor))..roundEmbeds = false);

  final bool gpu;
  final VelloTiles tiles;
  final VelloComposer composer;

  @override
  Future<View> lookOnce(FrameOut frame, {double? pixelRatio, double? scale, bool chrome = false}) =>
      super.look(frame, pixelRatio: pixelRatio, scale: scale, chrome: chrome);

  bool _composed = false;
  bool _gpuComposed = false;

  @override
  void expectVello(String step, {bool composed = true}) {
    expect(_composed, composed, reason: '$step: whether Vello composed the screen paint (${composer.refusal})');
    if (composed && gpu && Platform.environment['CANVELIS_REQUIRE_GPU'] != null) {
      expect(_gpuComposed, isTrue, reason: '$step: the GPU composed it');
    }
    if (composed && !gpu) expect(_gpuComposed, isFalse, reason: '$step: the CPU composed it');
  }

  @override
  Future<View> look(FrameOut frame, {double? pixelRatio, double? scale, bool chrome = false}) async {
    if (pixelRatio == null) return super.look(frame, scale: scale, chrome: chrome);
    final first = await super.look(frame, pixelRatio: pixelRatio, scale: scale, chrome: chrome) as _PixelView;
    var view = first;
    var idle = 0;
    _composed = false;
    for (var i = 0; i < 10000 && idle < 2; i++) {
      final (before, gpuBefore) = (composer.composedFrames, composer.gpuFrames);
      view = await super.look(frame, pixelRatio: pixelRatio, scale: scale, chrome: chrome) as _PixelView;
      if (composer.composedFrames > before) {
        _composed = true;
        _gpuComposed = composer.gpuFrames > gpuBefore;
        break;
      }
      idle = composer.pending || presenter.screenUpload.pending ? 0 : idle + 1;
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
    first.expectSameLayers(view, 'the first screen paint and the one Vello composed');
    return view;
  }
}

class _PixelView implements View {
  _PixelView(this.data, this.scale, this.palette, {this.width = _canvasPixels, this.height = _canvasPixels});

  final ByteData data;
  final double scale;
  final Map<int, Layer> palette;
  final int width;
  final int height;

  int rgbAt(ui.Offset point) {
    final i = (((point.dy * scale).floor()) * width + (point.dx * scale).floor()) * 4;
    return data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
  }

  Layer? _at(int x, int y) {
    if (x < 0 || y < 0 || x >= width || y >= height) return null;
    final i = (y * width + x) * 4;
    final alpha = data.getUint8(i + 3);
    if (alpha == 0) return null;
    final rgb = data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
    final layer = alpha == 255 ? palette[rgb] : null;
    if (layer == null) {
      throw TestFailure('pixel ($x, $y) is ${rgb.toRadixString(16)} at alpha $alpha, which is no single layer');
    }
    return layer;
  }

  @override
  Layer? topAt(ui.Offset point) => _at((point.dx * scale).floor(), (point.dy * scale).floor());

  void expectSameLayers(_PixelView other, String what) {
    Layer? layer(_PixelView view, int i) {
      if (view.data.getUint8(i + 3) != 255) return null;
      return view.palette[view.data.getUint8(i) << 16 | view.data.getUint8(i + 1) << 8 | view.data.getUint8(i + 2)];
    }
    for (var i = 0; i < data.lengthInBytes; i += 4) {
      final (a, b) = (layer(this, i), layer(other, i));
      if (a != null && b != null && a != b) {
        fail('$what differ at pixel (${i ~/ 4 % width}, ${i ~/ 4 ~/ width}): $a and $b');
      }
    }
  }

  String describeAt(ui.Offset point) {
    final x = (point.dx * scale).floor();
    final y = (point.dy * scale).floor();
    if (x < 0 || y < 0 || x >= width || y >= height) {
      return 'outside $width x $height';
    }
    final i = (y * width + x) * 4;
    return '${data.getUint8(i).toRadixString(16)}${data.getUint8(i + 1).toRadixString(16)}${data.getUint8(i + 2).toRadixString(16)}:${data.getUint8(i + 3)}';
  }

  @override
  bool shows(Layer layer, ui.Rect area) {
    for (var y = 0; y < height; y++) {
      for (var x = 0; x < width; x++) {
        if (!area.contains(ui.Offset((x + 0.5) / scale, (y + 0.5) / scale))) continue;
        final i = (y * width + x) * 4;
        final rgb = data.getUint8(i) << 16 | data.getUint8(i + 1) << 8 | data.getUint8(i + 2);
        if (data.getUint8(i + 3) == 255 && palette[rgb] == layer) return true;
      }
    }
    return false;
  }
}

class _AnalyticProbe extends Probe {
  @override
  final AnalyticPresenter presenter = AnalyticPresenter();

  @override
  Future<void> decoded(List<int> assets) async {}

  @override
  Future<View> look(FrameOut frame, {double? pixelRatio, double? scale, bool chrome = false}) async {
    final recorder = ui.PictureRecorder();
    presenter.paint(ui.Canvas(recorder), frame, selectionChrome: chrome, pixelRatio: pixelRatio);
    recorder.endRecording().dispose();
    return _ShapeView(presenter, scale ?? pixelRatio ?? 1);
  }

  @override
  Future<View> exported(FrameOut frame, ui.Size viewport) async {
    final image = await _decodeScreenPng(await screenPng(presenter, frame, viewport), viewport);
    final extent = ui.Rect.fromLTWH(0, 0, image.width / 2, image.height / 2);
    image.dispose();
    expect(presenter.paintedClip, extent, reason: 'the export paints clipped to the viewport');
    return _ShapeView(presenter, 2, extent: extent);
  }
}

class _ShapeView implements View {
  _ShapeView(this.presenter, this.scale, {this.extent});

  final AnalyticPresenter presenter;
  final double scale;

  final ui.Rect? extent;

  @override
  Layer? topAt(ui.Offset point) {
    final center = ui.Offset(((point.dx * scale).floor() + 0.5) / scale, ((point.dy * scale).floor() + 0.5) / scale);
    return extent == null || extent!.contains(center) ? presenter.topAt(center) : null;
  }

  @override
  bool shows(Layer layer, ui.Rect area) {
    final within = extent?.intersect(area) ?? area;
    return !within.isEmpty && presenter.shows(layer, within);
  }
}

void expectTop(View view, Map<(num, num), Layer?> expected, [String step = '']) {
  for (final MapEntry(key: (x, y), value: layer) in expected.entries) {
    final point = ui.Offset(x.toDouble(), y.toDouble());
    expect(
      view.topAt(point),
      layer,
      reason:
          '$step: top layer at ($x, $y)${view is _PixelView ? ' (${view.describeAt(point)})' : ''}',
    );
  }
}

Float32List f32(List<double> values) => Float32List.fromList(values);

Mesh triangles(List<double> positions) => Mesh(
  vertices: f32(positions),
  indices: Uint32List.fromList(List.generate(positions.length ~/ 2, (i) => i)),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

Mesh box(double l, double t, double r, double b) => triangles([l, t, r, t, l, b, r, t, r, b, l, b]);

Mesh square(double l, double t, double r, double b, {int copies = 1}) => Mesh(
  vertices: Float32List(0),
  indices: Uint32List(0),
  outlinePoints: f32([for (var i = 0; i < copies; i++) ...[l, t, r, t, r, b, l, b]]),
  outlineCounts: Uint32List.fromList(List.filled(copies, 4)),
);

const wide = ui.Size(2048, 1200);

Mesh spread(double left, double top, {double right = 620, double bottom = 0}) {
  final low = bottom == 0 ? 360 - top : bottom;
  final [first, second] = [square(left, top, left + 10, top + 10), square(right - 10, low - 10, right, low)];
  return Mesh(
    vertices: Float32List(0),
    indices: Uint32List(0),
    outlinePoints: f32([...first.outlinePoints, ...second.outlinePoints]),
    outlineCounts: Uint32List.fromList([4, 4]),
  );
}

StyleRun styled(Mesh mesh, int color, {bool highlighter = false}) => StyleRun(
  color: color,
  isHighlighter: highlighter,
  indexStart: 0,
  indexCount: mesh.outlineCounts.isEmpty ? mesh.indices.length : 0,
  outlineStart: 0,
  outlineCount: mesh.outlineCounts.length,
  outlinePointStart: 0,
  bounds: f32([-100, -100, 200, 200]),
);

final _bases = <BigInt, int>{};

VisibleTile tile(Object id, {Mesh? mesh, double x = 0, double y = 0, double scale = 1, bool highlighter = false, int? base}) {
  final key = id is BigInt ? id : BigInt.from(id as int);
  if (base != null || mesh != null) _bases[key] = base ?? (_bases[key] ?? 0) + 1;
  return VisibleTile(
    id: key,
    transform: Transform(scale: scale, translateX: x, translateY: y),
    changedMesh: mesh,
    changedStyles: mesh == null ? null : [styled(mesh, _inkColor(key), highlighter: highlighter)],
    bounds: Float32List(4),
    base: BigInt.from(_bases[key] ?? 1),
  );
}

EmbedFrame pinned(int id, int asset, List<double> ltwh) =>
    EmbedFrame(id: id, assetId: asset, name: '', rect: Float64List.fromList(ltwh), kind: EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: false, seeThrough: false);

SelectionOut selected({
  Mesh? mesh,
  List<VisibleTile>? lifted,
  required List<double> bounds,
  required List<double> pivot,
  List<double> outline = const [],
  double dx = 0,
  double dy = 0,
  double angle = 0,
  double scale = 1,
  Stretch? stretch,
}) => SelectionOut(
  hasEmbed: false,
  hasInk: true,
  outline: f32(outline),
  bounds: f32(pivot.isEmpty ? bounds : [
    for (final (i, side) in bounds.indexed) pivot[i % 2] + [dx, dy][i % 2] + scale * (side - pivot[i % 2]),
  ]),
  mesh: mesh,
  styles: mesh == null ? null : [styled(mesh, _floatingColor)],
  lifted: lifted,
  pivot: f32(pivot),
  scale: scale,
  angle: angle,
  stretch: stretch,
  moved: f32([dx, dy]),
);

const white = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xFFFFFFFF,
  basePattern: PaperPattern.blank, spacingMm: 8, marginEnabled: false, marginMm: 25,
  lineColor: 0xFFD6DCE6, imageCoverFit: true);
const _still = Transform(scale: 1, translateX: 0, translateY: 0);

FrameOut infinite(
  List<VisibleTile> tiles, {
  List<EmbedFrame> images = const [],
  SelectionOut? selection,
  Mesh? live,
  PaperSpecOut? paper = white,
  InfinitePatternFrame? pattern,
  int? view,
  RestedInk? rested,
  InkMark? mark,
  ChangedInk? changed,
}) => FrameOut(
  changed: changed,
  mark: mark ?? markOf(tiles),
  viewRevision: view,
  rested: rested,
  floatingEmbeds: const [],
  pinnedEmbeds: images,
  tiles: tiles,
  activeMesh: live ?? triangles([]),
  activeStyle: live == null ? null : styled(live, _liveColor),
  activeTransform: live == null ? null : _still,
  selection: selection,
  infinitePaper: paper,
  infinitePattern: pattern,
  spaceKind: SpaceKind.infinite,
  pages: const [],
  activePageIndex: 0,
  pageCount: 0,
);

PageFrameOut page(int id, List<double> ltrb, List<VisibleTile> tiles,
        {List<EmbedFrame> images = const [], Mesh? live, bool overflow = false, PaperSpecOut paper = white}) =>
    PageFrameOut(
      pinnedEmbeds: images,
      pageId: BigInt.from(id),
      pageNumber: id,
      rectScreen: f32(ltrb),
      paper: paper,
      tiles: tiles,
      activeMesh: live ?? triangles([]),
      activeStyle: live == null ? null : styled(live, _liveColor),
      activeTransform: live == null ? null : _still,
      hasOverflow: overflow,
    );

FrameOut paged(List<PageFrameOut> pages, {SelectionOut? selection, InkMark? mark, int? view, ChangedInk? changed}) => FrameOut(
  changed: changed,
  viewRevision: view,
  mark: mark ?? markOf(const []),
  floatingEmbeds: const [],
  pinnedEmbeds: const [],
  tiles: const [],
  activeMesh: triangles([]),
  selection: selection,
  spaceKind: SpaceKind.pages,
  pages: pages,
  activePageIndex: 0,
  pageCount: pages.length,
);

BigInt pageTile(int page, int tile) => BigInt.from(page) << 32 | BigInt.from(tile);

Future<void> settle(Probe p, FrameOut frame, Map<(num, num), Layer?> at, String step, {double ratio = 1}) async {
  p.update(frame);
  expectTop(await p.look(frame, pixelRatio: ratio), at, '$step, first screen paint');
  expectTop(await p.look(frame, pixelRatio: ratio), at, '$step, second screen paint');
  expectTop(await p.look(frame, scale: ratio), at, '$step, CPU reference paint');
}

final _ink = triangles([2, 2, 12, 2, 2, 12, 40, 40, 60, 40, 40, 60]);
Mesh _added(double y) => triangles([20, y, 30, y, 20, y + 10, 44, y, 60, y, 44, y + 16]);

final scenarios = <String, Future<void> Function(Probe)>{
  'F1: an infinite canvas stacks paper, images in list order, ink in tile order, live, floating, chrome':
      (p) async {
    p.viewport = const ui.Size(64, 64);
    final frame = infinite(
      [tile(1, mesh: box(10, 14, 40, 30)), tile(2, mesh: box(30, 20, 50, 36))],
      images: [pinned(1, _assets[0], [4, 4, 20, 20]), pinned(2, _assets[1], [14, 4, 20, 20])],
      live: box(40, 30, 56, 44),
      selection: selected(mesh: box(-2, -6, 14, 10), bounds: [4.5, 4.5, 60.5, 60.5], pivot: [48, 48],
          outline: [32, 25.2, 38, 25.2, 38, 25.8, 32, 25.8]),
    );
    p.update(frame);
    await p.decoded(_assets);
    for (final ratio in [null, 1.0]) {
      final view = await p.look(frame, pixelRatio: ratio);
      expectTop(view, {
        (62, 2): Layer.paper,
        (6, 6): image(1),
        (16, 6): image(2),
        (30, 6): image(2),
        (12, 16): ink(1),
        (20, 16): ink(1),
        (35, 25): ink(2),
        (45, 33): Layer.live,
        (50, 43): Layer.floating,
        (60, 53): Layer.floating,
      }, 'pixel ratio $ratio');
      expect(view.shows(Layer.chrome, const ui.Rect.fromLTWH(0, 0, 64, 64)), isFalse);
      final chrome = await p.look(frame, pixelRatio: ratio, chrome: true);
      expectTop(chrome, {(35, 25): Layer.chrome}, 'the lasso is above the ink');
      expect(chrome.shows(Layer.chrome, const ui.Rect.fromLTWH(33, 23, 5, 4)), isTrue);
    }
  },

  'F1: a page canvas stacks desk, sheet, page images, ink, live, and the selection above every sheet':
      (p) async {
    p.viewport = const ui.Size(64, 64);
    final frame = paged([
      page(1, [8, 8, 56, 56], [
        tile(pageTile(1, 1), mesh: box(16, 10, 40, 26)),
        tile(pageTile(1, 2), mesh: box(30, 20, 46, 36)),
      ], images: [pinned(1, _assets[0], [10, 10, 12, 12])], live: box(40, 30, 52, 44)),
    ], selection: selected(mesh: box(16, 16, 28, 28), bounds: [48, 48, 60, 60], pivot: [32, 32]));
    p.update(frame);
    await p.decoded([_assets[0]]);
    for (final ratio in [null, 1.0]) {
      expectTop(await p.look(frame, pixelRatio: ratio), {
        (2, 2): Layer.desk,
        (60, 20): Layer.desk,
        (20, 40): Layer.paper,
        (12, 12): image(1),
        (18, 12): ink(pageTile(1, 1)),
        (30, 12): ink(pageTile(1, 1)),
        (35, 25): ink(pageTile(1, 2)),
        (45, 33): Layer.live,
        (50, 50): Layer.floating,
        (58, 50): Layer.floating,
      }, 'pixel ratio $ratio');
    }
  },

  'F2: a tile the frame leaves out is not drawn and new content replaces the old': (p) async {
    p.viewport = const ui.Size(64, 64);
    await settle(p, infinite([tile(1, mesh: box(2, 2, 20, 20)), tile(2, mesh: box(40, 40, 60, 60))]),
        {(5, 5): ink(1), (50, 50): ink(2)}, 'both tiles');
    await settle(p, infinite([tile(1)]), {(5, 5): ink(1), (50, 50): Layer.paper}, 'the second tile left out');
    await settle(p, infinite([tile(1), tile(2)]), {(5, 5): ink(1), (50, 50): Layer.paper},
        'the second tile listed again without content shows nothing from before it left');
    await settle(p, infinite([tile(1, mesh: box(30, 2, 50, 20))]), {(5, 5): Layer.paper, (40, 10): ink(1)},
        'new content for the first tile');
    await settle(p, infinite([tile(1, x: 10)]), {(32, 10): Layer.paper, (45, 10): ink(1), (55, 10): ink(1)},
        'the kept content placed by the frame');
  },

  'F2: a page that left the screen comes back with a new mesh under the same composite id': (p) async {
    p.viewport = const ui.Size(64, 64);
    final (a, b) = (pageTile(1, 7), pageTile(2, 7));
    await settle(p, paged([
      page(1, [4, 4, 30, 60], [tile(a, mesh: box(6, 6, 20, 20))]),
      page(2, [34, 4, 60, 60], [tile(b, mesh: box(40, 6, 54, 20))]),
    ]), {(2, 2): Layer.desk, (10, 10): ink(a), (45, 10): ink(b), (20, 40): Layer.paper}, 'both pages');
    await settle(p, paged([page(2, [34, 4, 60, 60], [tile(b)])]),
        {(10, 10): Layer.desk, (45, 10): ink(b)}, 'the first page off screen');
    await settle(p, paged([
      page(1, [4, 4, 30, 60], [tile(a, mesh: box(6, 30, 20, 44))]),
      page(2, [34, 4, 60, 60], [tile(b)]),
    ]), {(10, 10): Layer.paper, (10, 35): ink(a), (45, 10): ink(b)}, 'the first page back with new content');
  },

  'F3: decode, moves, order and removal show at once over the kept pen image': (p) async {
    p.viewport = const ui.Size(32, 32);
    FrameOut over(List<EmbedFrame> images, {Mesh? mesh}) => infinite([tile(1, mesh: mesh)], images: images);
    Future<void> check(FrameOut frame, Map<(num, num), Layer?> at, String step) async {
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), at, '$step, screen paint');
      expectTop(await p.look(frame), at, '$step, CPU reference paint');
    }
    final pen = square(4, 4, 10, 10);
    await check(over([], mesh: pen), {(7, 7): ink(1), (20, 20): Layer.paper}, 'pen ink alone');
    await check(over([]), {(7, 7): ink(1), (20, 20): Layer.paper}, 'pen ink kept');
    final frame = over([pinned(1, _assets[0], [2, 2, 12, 12])]);
    p.update(frame);
        final loadingImage = p.presenter is FlutterPresenter
            ? Layer.paper
            : image(1);
        expectTop(
          await p.lookOnce(frame, pixelRatio: 1),
          {(3, 3): loadingImage, (7, 7): ink(1)},
          'an image while its decoded pixels are loading',
        );
    await p.decoded([_assets[0]]);
    await check(frame, {(3, 3): image(1), (7, 7): ink(1)}, 'the decoded image under the pen ink');
    await check(over([pinned(1, _assets[0], [16, 14, 12, 12])]),
        {(3, 3): Layer.paper, (20, 18): image(1), (7, 7): ink(1)}, 'a moved image');
    await p.decoded([_assets[1]]);
    await check(over([pinned(1, _assets[0], [16, 14, 12, 12]), pinned(2, _assets[1], [20, 18, 12, 12])]),
        {(17, 15): image(1), (24, 22): image(2)}, 'two images');
    await check(over([pinned(2, _assets[1], [20, 18, 12, 12]), pinned(1, _assets[0], [16, 14, 12, 12])]),
        {(24, 22): image(1), (30, 28): image(2)}, 'two images reordered');
    await check(over([]), {(24, 22): Layer.paper, (7, 7): ink(1)}, 'every image deleted');
  },

  'F3: a zoom drawn from the pen image keeps images at their live place': (p) async {
    p.viewport = const ui.Size(64, 64);
    final dense = square(4, 4, 10, 10, copies: 257);
    Future<void> paint(double scale, {bool record = false, bool append = false, double drift = 0, bool omitLast = false}) async {
      final frame = infinite([
        for (var i = 0; i < (omitLast ? 1 : 2); i++)
          tile(i, mesh: record || (append && i == 1) ? dense : null, scale: scale, x: i * (12 * scale + drift)),
      ], images: [pinned(1, _assets[0], [30 * scale, 30 * scale, 6 * scale, 6 * scale])]);
      if (record) await p.decoded([_assets[0]]);
      p.update(frame);
      final at = {
        (33 * scale, 33 * scale): image(1),
        (7 * scale, 7 * scale): ink(0),
        if (!omitLast) (19 * scale + drift, 7 * scale): ink(1),
      };
      expectTop(await p.look(frame, pixelRatio: 1), at, 'screen paint at ${scale}x');
      expectTop(await p.look(frame), at, 'CPU reference paint at ${scale}x');
    }
    await paint(1, record: true, omitLast: true);
    await paint(1, omitLast: true);
    await paint(1, append: true);
    await paint(1.5, drift: 2);
    await paint(1.75);
    await paint(1.75);
    await paint(1);
    await paint(1);
  },

  'F4: settled ink matches the vectors, and paints without a pixel ratio draw past the viewport': (p) async {
    p.viewport = const ui.Size(32, 32);
    Future<void> check(FrameOut frame, Map<(num, num), Layer?> screen, Map<(num, num), Layer?> beyond, String step) async {
      for (var i = 0; i < 2; i++) {
        expectTop(await p.look(frame, pixelRatio: 1), screen, '$step, screen paint $i');
      }
      expectTop(await p.look(frame), {...screen, ...beyond}, '$step, CPU reference paint');
    }
    var frame = infinite([tile(1, mesh: _ink)]);
    p.update(frame);
    await check(frame, {(4, 4): ink(1), (20, 20): Layer.paper}, {(45, 45): ink(1)}, 'settled ink');
    frame = infinite([tile(1, x: 1)]);
    p.update(frame);
    await check(frame, {(5, 4): ink(1), (1, 4): Layer.paper}, {(46, 45): ink(1)}, 'moved ink');
    frame = infinite([tile(1, mesh: triangles([14, 14, 28, 14, 14, 28, 40, 40, 60, 40, 40, 60]), x: 1)]);
    p.update(frame);
    await check(frame, {(17, 17): ink(1), (4, 4): Layer.paper}, {(46, 45): ink(1)}, 'rebuilt ink');
    p.overlap = HighlighterOverlap.darken;
    await check(frame, {(17, 17): ink(1), (4, 4): Layer.paper}, {(46, 45): ink(1)}, 'a new highlighter overlap');
    p.viewport = const ui.Size(32, 33);
    await check(frame, {(17, 17): ink(1), (4, 4): Layer.paper}, {(46, 45): ink(1)}, 'a resized viewport');
  },

  'F2: a rebuilt tile recentered under a still camera shows in place': (p) async {
    p.viewport = const ui.Size(32, 32);
    FrameOut two({Mesh? first, double firstX = 0, double secondX = 0, bool second = false}) => infinite([
      tile(1, mesh: first, x: firstX),
      tile(2, mesh: second ? triangles([40, 40, 60, 40, 40, 60]) : null, x: secondX),
    ]);
    var frame = two(first: triangles([2, 2, 12, 2, 2, 12]), second: true);
    p.update(frame);
    await p.look(frame, pixelRatio: 1);
    expectTop(await p.look(frame, pixelRatio: 1), {(4, 4): ink(1), (20, 20): Layer.paper}, 'settled');
    expectTop(await p.look(frame), {(45, 45): ink(2)}, 'settled, CPU reference paint');
    frame = two(first: triangles([-3, 2, 7, 2, -3, 12]), firstX: 5);
    p.update(frame);
    expectTop(await p.look(frame, pixelRatio: 1), {(4, 4): ink(1), (20, 20): Layer.paper}, 'recentered');
    expectTop(await p.look(frame), {(45, 45): ink(2)}, 'recentered, CPU reference paint');
    frame = two(first: triangles([-3, 2, 7, 2, -3, 12]), firstX: 7, secondX: 2);
    p.update(frame);
    expectTop(await p.look(frame, pixelRatio: 1), {(5, 4): ink(1), (2, 4): Layer.paper}, 'moved');
    expectTop(await p.look(frame), {(47, 45): ink(2), (5, 4): ink(1)}, 'moved, CPU reference paint');
  },

  'F2: at two device pixels per logical pixel ink shows where the frame puts it': (p) async {
    p.viewport = const ui.Size(32, 32);
    final frame = infinite([tile(1, mesh: triangles([2.25, 3.5, 29.75, 6.1, 5.3, 30.9]))]);
    p.update(frame);
    for (var i = 0; i < 3; i++) {
      expectTop(await p.look(frame, pixelRatio: 2), {(12, 13): ink(1), (28, 28): Layer.paper}, 'screen paint $i');
    }
    expectTop(await p.look(frame, scale: 2), {(12, 13): ink(1), (28, 28): Layer.paper}, 'CPU reference paint');
  },

  'F5: a moved selection lands where the drag puts it, turned or not': (p) async {
    p.viewport = const ui.Size(64, 64);
    FrameOut dragged(double dx, {Mesh? mesh, double angle = 0}) => infinite([], paper: null,
        selection: selected(mesh: mesh, bounds: [4, 4, 40, 40], pivot: [32, 32], dx: dx, angle: angle));
    Future<void> check(FrameOut frame, Map<(num, num), Layer?> at, String step) async {
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), at, '$step, screen paint');
      expectTop(await p.look(frame), at, '$step, CPU reference paint');
    }
    final bar = triangles([-24, -6, -18, -6, -24, 6, -18, -6, -18, 6, -24, 6]);
    await check(dragged(0, mesh: bar), {(10, 30): Layer.floating, (16, 30): null}, 'picked up');
    await check(dragged(5.4), {(10, 30): null, (16, 30): Layer.floating}, 'moved');
    await check(dragged(5.4, angle: 0.3), {(17, 25): Layer.floating, (10, 30): null}, 'turned');
  },

  'F5: a moved selection follows pixel ratio, viewport and pivot changes mid-drag': (p) async {
    p.viewport = const ui.Size(32, 32);
    FrameOut dragged({Mesh? mesh, double pivotX = 16}) => infinite([], paper: null,
        selection: selected(mesh: mesh, bounds: [3, 3, 20, 20], pivot: [pivotX, 16], dx: 2, dy: 1));
    Future<void> check(FrameOut frame, double ratio, Map<(num, num), Layer?> at, String step) async {
      expectTop(await p.look(frame, pixelRatio: ratio), at, '$step, screen paint');
      expectTop(await p.look(frame, scale: ratio), at, '$step, CPU reference paint');
    }
    var frame = dragged(mesh: triangles([-12.25, -12.5, 1.75, -9.5, -10.5, 2.25]));
    p.update(frame);
    await check(frame, 1, {(11, 10): Layer.floating, (25, 25): null}, 'one device pixel');
    frame = dragged();
    p.update(frame);
    await check(frame, 2, {(11, 10): Layer.floating, (25, 25): null}, 'two device pixels');
    p.viewport = const ui.Size(30, 32);
    await check(frame, 2, {(11, 10): Layer.floating, (25, 25): null}, 'a resized viewport');
    frame = dragged(pivotX: 18);
    p.update(frame);
    await check(frame, 2, {(13, 10): Layer.floating, (25, 25): null}, 'a new pivot');
  },

  'F5: lifted tiles move with the drag and come back where the frame puts them': (p) async {
    p.viewport = const ui.Size(32, 32);
    SelectionOut lifting({List<VisibleTile>? lifted, double dx = 0, double angle = 0}) =>
        selected(lifted: lifted, bounds: [4, 4, 26, 26], pivot: [16, 16], dx: dx, angle: angle);
    Future<void> check(FrameOut frame, Map<(num, num), Layer?> at, String step) async {
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), at, '$step, screen paint');
      expectTop(await p.look(frame), at, '$step, CPU reference paint');
    }
    final kept = {(4, 4): ink(1), (22, 4): ink(2)};
    await check(infinite([tile(1, mesh: _ink)]), {(4, 4): ink(1)}, 'base ink');
    expectTop(await p.look(infinite([tile(1)]), pixelRatio: 1), {(4, 4): ink(1)}, 'base ink kept');
    await check(infinite([tile(1), tile(2, mesh: _added(2))]), kept, 'ink added');
    await check(infinite([tile(1), tile(2), tile(3, mesh: _added(14)), tile(4, mesh: _added(20))]),
        {...kept, (22, 16): ink(3), (21, 21): ink(4)}, 'more ink on top');
    await check(infinite([tile(1), tile(2)], selection: lifting(lifted: [tile(3), tile(4)])),
        {...kept, (22, 16): ink(3), (21, 21): ink(4)}, 'lifted in place');
    await check(infinite([tile(1), tile(2)], selection: lifting(dx: 3)),
        {...kept, (22, 16): Layer.paper, (25, 16): ink(3), (24, 21): ink(4)}, 'dragged by 3');
    await check(infinite([tile(1), tile(2)], selection: lifting(dx: 3, angle: 0.4)),
        {...kept, (25, 20): ink(3)}, 'dragged and turned');
    final dropped = {...kept, (22, 16): Layer.paper, (25, 16): ink(3), (24, 21): ink(4)};
    await check(infinite([tile(1), tile(2), tile(3, mesh: _added(14), x: 3), tile(4, mesh: _added(20), x: 3)]),
        dropped, 'dropped with new content');
    await check(infinite([tile(1), tile(2), tile(3, x: 3), tile(4, x: 3)]), dropped, 'dropped and kept');
    await check(infinite([tile(1), tile(2), tile(3, x: 3)], selection: lifting(lifted: [tile(4, x: 3)])),
        dropped, 'part of the ink lifted');
    await check(infinite([tile(1), tile(2), tile(3, x: 3), tile(4, x: 3)]), {...dropped, (24, 21): ink(3)},
        'dropped again without content for the lifted tile, so only the kept tile shows');
    await check(infinite([tile(1), tile(2)], selection: lifting(lifted: [tile(3, x: 4), tile(4, x: 4)])),
        {...kept, (23, 16): Layer.paper, (26, 16): ink(3)}, 'lifted where they were not drawn');
  },

  'F6: images move under a highlighter and never stay in a combined image': (p) async {
    p.viewport = const ui.Size(32, 32);
    FrameOut over(List<EmbedFrame> images, {bool record = false}) => infinite(
        [tile(1, mesh: record ? triangles([4, 4, 28, 4, 4, 28]) : null, highlighter: true)], images: images);
    p.update(over([pinned(1, _assets[0], [2, 2, 12, 12])], record: true));
    await p.decoded([_assets[0]]);
    final settled = over([pinned(1, _assets[0], [2, 2, 12, 12])]);
    p.update(settled);
    for (var i = 0; i < 3; i++) {
      expectTop(await p.look(settled, pixelRatio: 1), {(3, 3): image(1), (20, 5): ink(1), (26, 26): Layer.paper},
          'screen paint $i');
    }
    const overlap = ui.Offset(6, 6);
    final blended = await p.colorAt(settled, overlap, pixelRatio: 1);
    if (blended != null) {
      expect(blended, await p.colorAt(settled, overlap),
          reason: 'where the highlighter covers the image, the reused screen paint matches vectors');
    }
    final moved = over([pinned(1, _assets[0], [16, 14, 12, 12])]);
    p.update(moved);
    for (final ratio in [1.0, null]) {
      expectTop(await p.look(moved, pixelRatio: ratio), {(3, 3): Layer.paper, (6, 6): ink(1), (26, 24): image(1)},
          'the image moved, pixel ratio $ratio');
    }
    final plain = await p.colorAt(moved, overlap, pixelRatio: 1);
    if (plain != null) {
      expect(plain, await p.colorAt(moved, overlap), reason: 'after the move the screen paint matches vectors');
      expect(plain, isNot(blended), reason: 'the image left the highlighter, so the pixel changed');
      expect(plain, highlighterInk(_inkColor(BigInt.one)).toARGB32() & 0xFFFFFF);
    }
    final bare = over([]);
    p.update(bare);
    for (final ratio in [1.0, 1.0, null]) {
      expectTop(await p.look(bare, pixelRatio: ratio), {(6, 6): ink(1), (26, 26): Layer.paper},
          'no images, pixel ratio $ratio');
    }
  },

  'F6: pen ink added above kept ink, then a highlighter, all show in tile order': (p) async {
    p.viewport = const ui.Size(32, 32);
    Future<void> check(FrameOut frame, Map<(num, num), Layer?> at, String step) async {
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), at, '$step, screen paint');
      expectTop(await p.look(frame), at, '$step, CPU reference paint');
    }
    var frame = infinite([tile(1, mesh: _ink)]);
    p.update(frame);
    await p.look(frame, pixelRatio: 1);
    await check(frame, {(4, 4): ink(1)}, 'base ink');
    await check(infinite([tile(1), tile(2, mesh: _added(2))]), {(4, 4): ink(1), (22, 4): ink(2)}, 'ink added');
    await check(infinite([tile(1), tile(2), tile(3, mesh: _added(14))]),
        {(4, 4): ink(1), (22, 4): ink(2), (22, 16): ink(3)}, 'more ink');
    await check(infinite([tile(1), tile(2), tile(3),
      tile(4, mesh: triangles([4, 20, 28, 20, 4, 30]), highlighter: true)]),
        {(4, 4): ink(1), (22, 4): ink(2), (22, 16): ink(3), (6, 25): ink(4)}, 'a highlighter on top');
  },

  'F2: new ink over bare paper shows while the camera moves and after it stops': (p) async {
    p.viewport = const ui.Size(32, 32);
    var frame = infinite([]);
    await settle(p, frame, {(5, 4): Layer.paper}, 'bare paper');
    for (final x in [0.0, 1.0, 2.0]) {
      frame = infinite([tile(1, mesh: x == 0 ? _ink : null, x: x)]);
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), {(5, 4): ink(1), (20, 20): Layer.paper}, 'moving at $x');
    }
    expectTop(await p.look(frame, pixelRatio: 1), {(5, 4): ink(1), (20, 20): Layer.paper}, 'stopped');
    expectTop(await p.look(frame), {(5, 4): ink(1), (47, 45): ink(1)}, 'stopped, CPU reference paint');
  },

  'F2: fully captured ink pans by fractions of a pixel and lands where the frame puts it': (p) async {
    p.viewport = const ui.Size(32, 32);
    final pen = square(4, 4, 10, 10);
    Future<void> check(List<VisibleTile> tiles) async {
      final frame = infinite(tiles);
      p.update(frame);
      final at = <(num, num), Layer?>{
        for (final t in tiles) (7 * t.transform.scale + t.transform.translateX, 7 * t.transform.scale): ink(t.id),
        (2, 20): Layer.paper,
      };
      final where = tiles.map((t) => '${t.id}@${t.transform.translateX}x${t.transform.scale}').join(' ');
      expectTop(await p.look(frame, pixelRatio: 2), at, '$where, screen paint');
      expectTop(await p.look(frame, scale: 2), at, '$where, CPU reference paint');
    }
    await check([tile(1, mesh: pen)]);
    await check([tile(1)]);
    await check([tile(1), tile(2, mesh: pen, x: 12)]);
    for (final x in [0.5, 1.5, 1.5, -6.0, 0.0]) {
      await check([tile(1, x: x), tile(2, x: x + 12)]);
    }
    await check([tile(1, x: 0.25), tile(2, x: 12.25)]);
    await check([tile(1, x: 0.25), tile(2, x: 12.25)]);
    await check([tile(1, x: 1.25), tile(2, x: 13.25)]);
    await check([tile(1, x: 1.25), tile(2, x: 13.25), tile(3, mesh: pen, x: 20)]);
    await check([tile(1, x: 1.25, scale: 2), tile(2, x: 13.25), tile(3, x: 20)]);
    await check([tile(1, x: -7)]);
    await check([tile(1, x: -7)]);
    await check([tile(1)]);
  },

  'F2: a zoom and its reversal show the ink at every scale': (p) async {
    p.viewport = const ui.Size(32, 32);
    Future<void> zoom(double scale, Map<(num, num), Layer?> at, {Mesh? mesh}) async {
      final frame = infinite([tile(1, mesh: mesh, scale: scale)]);
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), at, 'screen paint at ${scale}x');
      expectTop(await p.look(frame), at, 'CPU reference paint at ${scale}x');
    }
    final pen = square(4, 4, 10, 10);
    Map<(num, num), Layer?> at(double s) => {(7 * s, 7 * s): ink(1), (2, 25): Layer.paper};
    await zoom(1, at(1), mesh: pen);
    await zoom(1, at(1));
    for (final scale in [1.5, 2.0, 1.5, 1.0, 1.0, 2.0, 2.0]) {
      await zoom(scale, at(scale));
    }
    await zoom(1, {(14, 14): ink(1), (7, 7): Layer.paper}, mesh: triangles([12, 12, 20, 12, 12, 20]));
  },

  'F2: dense ink follows a zoom over patterned paper and settles in place': (p) async {
    p.viewport = const ui.Size(64, 64);
    const grid = PaperSpecOut(pattern: PaperPattern.grid, paperColor: 0xFFFFFFFF,
      basePattern: PaperPattern.grid, spacingMm: 8, marginEnabled: false, marginMm: 25,
      lineColor: 0xFFD6DCE6, imageCoverFit: true);
    final dense = square(4, 4, 10, 10, copies: 257);
    Future<void> paint(double scale, {bool record = false, bool append = false, double drift = 0, bool omitLast = false}) async {
      final frame = infinite([
        for (var i = 0; i < (omitLast ? 1 : 2); i++)
          tile(i, mesh: record || (append && i == 1) ? dense : null, scale: scale, x: i * (12 * scale + drift)),
      ], paper: grid, pattern: InfinitePatternFrame(coarseSpacingPx: 24 * scale, fineSpacingPx: 6 * scale,
          fineAlpha: 0.35, phaseXPx: 3 * scale, phaseYPx: 2 * scale));
      p.update(frame);
      final at = {
        (7 * scale, 7 * scale): ink(0),
        if (!omitLast && 19 * scale + drift < 62) (19 * scale + drift, 7 * scale): ink(1),
      };
      expectTop(await p.look(frame, pixelRatio: 1), at, 'screen paint at ${scale}x, drift $drift');
    }
    await paint(1, record: true, omitLast: true);
    await paint(1, omitLast: true);
    await paint(1, append: true);
    await paint(1.5, drift: 2);
    await paint(2);
    await paint(2);
    await paint(4.5, omitLast: true);
    await paint(1, omitLast: true);
    await paint(1, record: true, drift: 46);
    await paint(1, drift: 46);
    await paint(0.75, drift: 34.5);
    await paint(1.5, record: true);
  },

  'F2: a pan after ink was added on top shows every tile while moving and after': (p) async {
    p.viewport = const ui.Size(32, 32);
    var frame = infinite([tile(1, mesh: _ink)]);
    p.update(frame);
    await p.look(frame, pixelRatio: 1);
    await p.look(frame, pixelRatio: 1);
    frame = infinite([tile(1), tile(2, mesh: _added(2))]);
    p.update(frame);
    expectTop(await p.look(frame, pixelRatio: 1), {(4, 4): ink(1), (22, 4): ink(2)}, 'ink added');
    for (final x in [1.0, 2.0, 3.0]) {
      frame = infinite([tile(1, x: x), tile(2, x: x)]);
      p.update(frame);
      expectTop(await p.look(frame, pixelRatio: 1), {(4 + x, 4): ink(1), (22 + x, 4): ink(2), (16, 20): Layer.paper},
          'panning at $x');
    }
    expectTop(await p.look(frame, pixelRatio: 1), {(7, 4): ink(1), (25, 4): ink(2)}, 'stopped');
    expectTop(await p.look(frame), {(48, 45): ink(1), (49, 6): ink(2)}, 'stopped, CPU reference paint');
  },

  'F4: windows too large for one offscreen image still show ink and selection': (p) async {
    p.viewport = const ui.Size(5000, 3000);
    final frame = infinite([tile(1, mesh: triangles([2, 2, 12, 2, 2, 12]))],
        selection: selected(mesh: triangles([-8, -8, 8, -8, -8, 8]), bounds: [20, 20, 40, 40], pivot: [30, 30], dx: 3));
    p.update(frame);
    final at = {(4, 4): ink(1), (27, 24): Layer.floating, (20, 30): Layer.paper};
    for (final ratio in [2.0, 3.0]) {
      expectTop(await p.look(frame, pixelRatio: ratio, scale: 1), at, 'screen paint at $ratio');
      expectTop(await p.look(frame, pixelRatio: ratio, scale: 1), at, 'second screen paint at $ratio');
    }
    p.viewport = const ui.Size(1920, 1080);
    for (var i = 0; i < 3; i++) {
      expectTop(await p.look(frame, pixelRatio: 2, scale: 1), at, 'a 4K screen, paint $i');
    }
  },

  'F4: the screen export is the viewport at twice its size with selected ink and without chrome': (p) async {
    p.viewport = const ui.Size(64, 64);
    final frame = infinite(
      [tile(1, mesh: box(10, 14, 40, 30)), tile(2, mesh: box(30, 4, 62, 36))],
      images: [pinned(1, _assets[0], [2, 2, 6, 6])],
      selection: selected(mesh: box(-4, -4, 4, 4), bounds: [12.5, 18.5, 24.5, 28.5], pivot: [18, 23],
          outline: [24, 16.2, 31, 16.2, 31, 16.8, 24, 16.8]),
    );
    p.update(frame);
    await p.decoded([_assets[0]]);
    const viewport = ui.Size(50.5, 31.25);
    final readyScreen = await p.look(frame, pixelRatio: 2, chrome: true);
    expect(
      readyScreen.shows(Layer.chrome, const ui.Rect.fromLTWH(24, 14, 5, 5)),
      isTrue,
      reason: 'the live screen has a ready composed frame before export',
        );
    final export = await p.exported(frame, viewport);
    expectTop(export, {
      (1, 1): Layer.paper,
      (4, 4): image(1),
      (9.75, 28): Layer.paper,
      (10.25, 28): ink(1),
      (18, 23): Layer.floating,
      (24.5, 28.5): ink(1),
      (35, 25): ink(2),
      (50.25, 10): ink(2),
      (50.75, 10): null,
      (55, 25): null,
      (35, 31.75): null,
    }, 'two pixels per logical pixel, clipped to the viewport');
    expect(export.shows(Layer.chrome, ui.Offset.zero & viewport), isFalse, reason: 'no lasso');
    final screen = await p.look(frame, chrome: true);
    expect(screen.shows(Layer.chrome, const ui.Rect.fromLTWH(24, 14, 5, 5)), isTrue,
      reason: 'the screen shows the lasso the export leaves out',
        );
      },

  'F4: a cold page export beyond the screen raster budget keeps page ink and leaves the screen alone':
      (p) async {
    p.viewport = const ui.Size(800, 800);
    final frame = paged([
          page(
            1,
            [0, 0, 800, 800],
            [tile(pageTile(1, 1), mesh: box(10, 10, 790, 790))],
          ),
        ]);
    p.update(frame);
    if (p.presenter case final FlutterPresenter presenter) {
      expect(presenter.screenFrame, isNull);
        }
    final export = await p.exported(frame, const ui.Size(800, 800));
    if (export is _PixelView) {
      expect((export.width, export.height), (1600, 1600));
        }
    expectTop(export, {
      (400, 400): ink(pageTile(1, 1)),
      (2, 2): Layer.paper,
      (801, 400): null,
    }, 'a 2x cold page render beyond the viewport ink budget');
    if (p.presenter case final FlutterPresenter presenter) {
      expect(presenter.screenFrame, isNull);
        }
      },

  'F4: page exports preserve the sheet, clipped ink and no selection chrome':
      (p) async {
    p.viewport = const ui.Size(64, 64);
    const darkPaper = PaperSpecOut(
      pattern: PaperPattern.blank,
      paperColor: 0xFF303030,
      basePattern: PaperPattern.blank,
      spacingMm: 8,
      marginEnabled: false,
      marginMm: 25,
      lineColor: 0xFFD6DCE6,
      imageCoverFit: true,
        );
    final frame = paged([
          page(
            1,
            [4, 4, 60, 60],
            [tile(pageTile(1, 1), mesh: box(10, 10, 30, 30))],
            paper: darkPaper,
          ),
        ]);
    p.update(frame);
    final export = await p.exported(frame, const ui.Size(64, 64));
    expectTop(export, {
      (1, 1): Layer.desk,
      (50, 50): Layer.paper,
      (20, 20): ink(pageTile(1, 1)),
      (61, 30): Layer.desk,
    }, 'page geometry and clipping at 2x');
    expect(
      export.shows(Layer.chrome, const ui.Rect.fromLTWH(0, 0, 64, 64)),
      isFalse,
      reason: 'page export omits selection chrome',
        );
  },

  'F5: sheets clip images and ink, and overflow shows them faint past the sheet': (p) async {
    p.viewport = const ui.Size(64, 64);
    final id = pageTile(1, 1);
    FrameOut frame(bool overflow) => paged([
      page(1, [8, 8, 40, 40], [tile(id, mesh: square(2, 20, 20, 30))],
          images: [pinned(1, _assets[0], [30, 30, 20, 20])], overflow: overflow),
    ]);
    final clipped = frame(false);
    p.update(clipped);
    await p.decoded([_assets[0]]);
    final inside = {(35, 35): image(1), (12, 25): ink(id), (20, 12): Layer.paper};
    for (final ratio in [1.0, 2.0]) {
      expectTop(await p.look(clipped, pixelRatio: ratio, scale: 1),
          {...inside, (45, 45): Layer.desk, (45, 35): Layer.desk, (4, 25): Layer.desk}, 'clipped at $ratio');
      p.expectVello('clipped at $ratio');
    }
    expectTop(await p.look(clipped), {...inside, (45, 45): Layer.desk, (4, 25): Layer.desk}, 'clipped vectors');
    final faint = frame(true);
    p.update(faint);
    int mix(int under, int over) {
      var rgb = 0;
      for (final shift in [16, 8, 0]) {
        final (a, b) = ((under >> shift) & 0xFF, (over >> shift) & 0xFF);
        rgb |= (a + (b - a) * 0.32).round() << shift;
      }
      return rgb;
    }
    final desk = BrandTokens.light.desk.toARGB32();
    for (final ratio in [null, 1.0, 2.0]) {
      expectTop(await p.look(faint, pixelRatio: ratio, scale: 1), inside, 'overflow at $ratio');
      if (ratio != null) p.expectVello('overflow at $ratio');
      for (final (point, over) in [((4.0, 25.0), _inkColor(id)), ((45.0, 45.0), _imageColors[0])]) {
        final color = await p.colorAt(faint, ui.Offset(point.$1, point.$2), pixelRatio: ratio, scale: 1);
        if (color == null) continue;
        final want = mix(desk, over);
        for (final shift in [16, 8, 0]) {
          expect(((color >> shift) & 0xFF) - ((want >> shift) & 0xFF), inInclusiveRange(-3, 3),
              reason: 'a third of ${over.toRadixString(16)} over the desk at $point, ratio $ratio: '
                  '${color.toRadixString(16)} for ${want.toRadixString(16)}');
        }
      }
    }
  },

  'F6: paper, desk, images and ink keep their exact colors': (p) async {
    p.viewport = const ui.Size(48, 48);
    final open = infinite([tile(1, mesh: square(20, 4, 30, 14))], images: [pinned(1, _assets[0], [4, 4, 12, 12])]);
    final sheet = paged([
      page(1, [10, 10, 46, 46], [tile(pageTile(1, 2), mesh: square(30, 30, 40, 40))],
          images: [pinned(2, _assets[1], [14, 14, 10, 10])]),
    ]);
    p.update(open);
    await p.decoded(_assets);
    for (final ratio in [null, 1.0, 2.0]) {
      for (final (frame, at) in [
        (open, {(8, 8): _imageColors[0], (25, 8): _inkColor(BigInt.one), (40, 40): 0xFFFFFFFF}),
        (sheet, {(2, 2): BrandTokens.light.desk.toARGB32(), (18, 18): _imageColors[1],
            (35, 35): _inkColor(pageTile(1, 2)), (28, 20): 0xFFFFFFFF}),
      ]) {
        p.update(frame);
        for (final MapEntry(key: (x, y), value: color) in at.entries) {
          final shown = await p.colorAt(frame, ui.Offset(x + 0.5, y + 0.5), pixelRatio: ratio, scale: 1);
          if (shown == null) continue;
          expect(shown, color & 0xFFFFFF, reason: '($x, $y) at ratio $ratio');
          if (ratio != null) p.expectVello('${frame.spaceKind} at $ratio');
        }
      }
    }
  },

  'F6: an image replaced, moved and removed shows no stale pixels on either canvas': (p) async {
    p.viewport = const ui.Size(48, 48);
    await p.decoded(_assets);
    final pen = tile(1, mesh: square(30, 30, 40, 40));
    final sheetInk = tile(pageTile(1, 1), mesh: square(30, 30, 40, 40));
    for (final (name, make) in <(String, FrameOut Function(List<EmbedFrame>, bool))>[
      ('infinite', (images, first) => infinite([first ? pen : tile(1)], images: images)),
      ('pages', (images, first) => paged([page(1, [0, 0, 48, 48], [first ? sheetInk : tile(pageTile(1, 1))], images: images)])),
    ]) {
      final inkLayer = name == 'pages' ? ink(pageTile(1, 1)) : ink(1);
      final steps = [
        ([pinned(1, _assets[0], [4, 4, 12, 12])], {(8, 8): image(1), (35, 35): inkLayer}, 'an image'),
        ([pinned(1, _assets[1], [4, 4, 12, 12])], {(8, 8): image(1), (35, 35): inkLayer}, 'its asset replaced'),
        ([pinned(1, _assets[1], [20, 4, 12, 12])], {(8, 8): Layer.paper, (24, 8): image(1)}, 'moved'),
        ([pinned(1, _assets[1], [26, 26, 12, 12])], {(28, 28): image(1), (35, 35): inkLayer}, 'moved under the ink'),
        (<EmbedFrame>[], {(24, 8): Layer.paper, (28, 28): Layer.paper, (35, 35): inkLayer}, 'removed'),
      ];
      for (final (i, (images, at, step)) in steps.indexed) {
        final frame = make(images, i == 0);
        p.update(frame);
        expectTop(await p.look(frame, pixelRatio: 1), at, '$name: $step');
        p.expectVello('$name: $step');
        expectTop(await p.look(frame), at, '$name: $step, vectors');
        if (step == 'its asset replaced') {
          final color = await p.colorAt(frame, const ui.Offset(8, 8), pixelRatio: 1);
          if (color != null) expect(color, _imageColors[1] & 0xFFFFFF, reason: '$name: the new pixels');
        }
      }
    }
  },

  'F7: rulings stay under images and ink on the infinite canvas and on pages': (p) async {
    p.viewport = const ui.Size(64, 64);
    await p.decoded([_assets[0]]);
    const pattern = InfinitePatternFrame(coarseSpacingPx: 32, fineSpacingPx: 8, fineAlpha: 0.5, phaseXPx: 4.5,
        phaseYPx: 4.5);
    PaperSpecOut ruled(PaperPattern kind) => PaperSpecOut(pattern: kind, paperColor: 0xFFFFFFFF,
        basePattern: PaperPattern.lined, spacingMm: 25, marginEnabled: false, marginMm: 25, lineColor: 0xFF3D7BD9,
        imageCoverFit: true);
    for (final kind in [PaperPattern.grid, PaperPattern.lined, PaperPattern.dotted, PaperPattern.music]) {
      final frame = infinite([tile(1, mesh: square(36, 36, 52, 52))],
          images: [pinned(1, _assets[0], [16, 16, 16, 16])], paper: ruled(kind), pattern: pattern);
      p.update(frame);
      for (final ratio in [null, 1.0, 2.0]) {
        expectTop(await p.look(frame, pixelRatio: ratio, scale: 1),
            {(8.5, 26.5): Layer.paper, (24.5, 24.5): image(1), (40.5, 40.5): ink(1)}, '$kind at $ratio');
        if (ratio != null) p.expectVello('$kind at $ratio');
      }
    }
    final sheet = paged([
      page(1, [4, 4, 60, 60], [tile(pageTile(1, 1), mesh: square(40, 40, 52, 52))],
          images: [pinned(1, _assets[0], [20, 20, 16, 16])], paper: ruled(PaperPattern.customPattern)),
    ]);
    p.update(sheet);
    for (final ratio in [null, 1.0, 2.0]) {
      expectTop(await p.look(sheet, pixelRatio: ratio, scale: 1),
          {(10, 14): Layer.paper, (28, 27): image(1), (46, 47): ink(pageTile(1, 1)), (2, 2): Layer.desk},
          'ruled sheet at $ratio');
      if (ratio != null) p.expectVello('ruled sheet at $ratio');
    }
  },

  'F7: a damaged image keeps its placeholder, painted by Flutter': (p) async {
    p.viewport = const ui.Size(48, 48);
    final frame = infinite([tile(1, mesh: square(30, 30, 40, 40))], images: [
      EmbedFrame(id: 1, assetId: _assets[0], name: '', rect: Float64List.fromList([4, 4, 40, 40]), kind: EmbedKind.image, textStamp: 0, pageWidth: 340, damaged: true, selected: false, fullLength: false, seeThrough: false),
    ]);
    p.update(frame);
    for (final ratio in [null, 1.0]) {
      final color = await p.colorAt(frame, const ui.Offset(6, 6), pixelRatio: ratio);
      if (color != null) expect(color, BrandTokens.light.sheetPlain.toARGB32() & 0xFFFFFF, reason: 'at $ratio');
      if (ratio != null) p.expectVello('a damaged image', composed: false);
    }
    expectTop(await p.look(frame, pixelRatio: 1), {(35, 35): ink(1)}, 'ink above the placeholder');
  },

  'F7: dispose releases every picture and image the presenter made': (p) async {
    final held = <Object>{};
    ui.Picture.onCreate = held.add;
    ui.Picture.onDispose = held.remove;
    ui.Image.onCreate = held.add;
    ui.Image.onDispose = held.remove;
    addTearDown(() {
      ui.Picture.onCreate = null;
      ui.Picture.onDispose = null;
      ui.Image.onCreate = null;
      ui.Image.onDispose = null;
    });
    p.viewport = const ui.Size(32, 32);
    var frame = infinite([tile(1, mesh: square(4, 4, 10, 10))], images: [pinned(1, _assets[0], [16, 16, 8, 8])]);
    p.update(frame);
    await p.decoded([_assets[0]]);
    for (var i = 0; i < 2; i++) {
      expectTop(await p.look(frame, pixelRatio: 1), {(7, 7): ink(1), (20, 20): image(1)}, 'kept screen paint $i');
    }
    frame = infinite([tile(1), tile(2, mesh: _added(2))]);
    p.update(frame);
    await p.look(frame, pixelRatio: 1);
    frame = infinite([tile(1), tile(2)], selection: selected(mesh: box(-3, -3, 3, 3), bounds: [2, 20, 10, 28], pivot: [6, 24], dx: 1));
    p.update(frame);
    expectTop(await p.look(frame, pixelRatio: 1), {(7, 24): Layer.floating}, 'a floating selection');
    frame = infinite([tile(1)], selection: selected(lifted: [tile(2)], bounds: [20, 2, 30, 12], pivot: [24, 6], dx: 2));
    p.update(frame);
    expectTop(await p.look(frame, pixelRatio: 1), {(24, 4): ink(2), (7, 24): Layer.paper}, 'a lifted tile');
    p.dispose();
    final elapsed = Stopwatch()..start();
    while (held.isNotEmpty && elapsed.elapsed < const Duration(seconds: 20)) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(held, isEmpty, reason: 'pictures and images still held after dispose');
    final recorder = ui.PictureRecorder();
    expect(() => p.presenter.paint(ui.Canvas(recorder), frame, pixelRatio: 1), throwsStateError,
        reason: 'painting after dispose is not allowed');
    expect(() => p.presenter.update(frame), throwsStateError, reason: 'a frame after dispose is not allowed');
    recorder.endRecording().dispose();
  },
};

Future<Uint8List> _solidPng(int color) async {
  final recorder = ui.PictureRecorder();
  ui.Canvas(recorder).drawRect(const ui.Rect.fromLTWH(0, 0, 4, 4), ui.Paint()..color = ui.Color(color));
  final picture = recorder.endRecording();
  final shot = await picture.toImage(4, 4);
  final png = (await shot.toByteData(format: ui.ImageByteFormat.png))!;
  shot.dispose();
  picture.dispose();
  return png.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    newCanvas();
    _assets = [
      for (final color in _imageColors)
        registerImageAsset(bytes: await _solidPng(color), widthPx: 4, heightPx: 4, mimeIsJpeg: false),
    ];
    for (var i = 0; i < _assets.length; i++) {
      _assetColors[_assets[i]] = _imageColors[i];
    }
  });

  test('the suite has at least 12 scenarios', () => expect(scenarios.length, greaterThanOrEqualTo(12)));

  for (final (name, make) in <(String, Probe Function())>[
    ('AnalyticPresenter', _AnalyticProbe.new),
    ('VelloPresenter CPU', () => _VelloProbe(gpu: false)),
    ('VelloPresenter GPU', () => _VelloProbe(gpu: true)),
  ]) {
    group(name, () {
      for (final MapEntry(key: name, value: run) in scenarios.entries) {
        test(name, () async {
          final probe = make();
          addTearDown(probe.dispose);
          await run(probe);
        });
      }
    });
  }
}
