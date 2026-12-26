import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/api.dart' as rust;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' as core_scene show Transform;
import 'package:canvelis/src/rust/scene.dart' show StyleRun, VisibleTile;
import 'package:canvelis/src/rust/stroke.dart' show Mesh;
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/frames.dart';
import 'render_contract_test.dart' show infinite, page, paged, pinned, selected, spread, square, styled, tile, triangles, white, wide;

class _Render {
  _Render(this.target, this.generation, this.changed, this.keep, this.picture);

  final int target;
  final int generation;
  final List<VelloInkTile> changed;
  final List<BigInt> keep;
  final VelloPicture picture;
  final done = Completer<VelloDirectFrame>();

  int get width => picture.width;
  int get height => picture.height;
  List<VelloPlacement> get placements => picture.placements;
}

class _Core implements DirectCore {
  _Core({this.fails = false, this.openError = 'no Vulkan device', this.maxSide = 8192, this.budgetBytes = 256 << 20});

  bool fails;
  String openError;
  int maxSide;
  int budgetBytes;
  var opens = 0;
  final renders = <_Render>[];
  final discarded = <(int, int)>[];
  final closed = <int>[];
  final pendingOpens = <Completer<void>>[];
  bool holdOpens = false;
  VelloDirectStatus? Function(_Render)? answer = (_) => VelloDirectStatus.ready;
  var _slot = 0;
  var _opened = 0;

  List<_Render> of(int n) => [for (final render in renders) if (render.target == 7 + n) render];

  @override
  Future<VelloDirectTarget> open() async {
    opens++;
    if (holdOpens) {
      final gate = Completer<void>();
      pendingOpens.add(gate);
      await gate.future;
    }
    if (fails) throw StateError(openError);
    return VelloDirectTarget(id: 7 + _opened++, slots: 3, adapter: 'fake', deviceUuid: Uint8List(16), driverUuid: Uint8List(16),
        entry: 1, maxSide: maxSide, budgetBytes: BigInt.from(budgetBytes));
  }

  @override
  Future<VelloDirectFrame> render(int target, int generation, List<VelloInkTile> changed, List<BigInt> keep, VelloPicture picture) {
    final call = _Render(target, generation, changed, keep, picture);
    renders.add(call);
    final status = answer?.call(call);
    if (status != null) finish(call, status);
    return call.done.future;
  }

  void finish(_Render call, [VelloDirectStatus status = VelloDirectStatus.ready, int? reusedSlot]) {
    final slot = reusedSlot ?? (status == VelloDirectStatus.ready ? _slot++ % 3 : 0);
    call.done.complete(VelloDirectFrame(
        status: status, slot: slot, generation: call.generation, width: call.width, height: call.height));
  }

  @override
  VelloDirectStatus discard(int target, int slot, int generation) {
    discarded.add((slot, generation));
    return VelloDirectStatus.ready;
  }

  final closeGates = <int, Completer<void>>{};

  @override
  Future<void> close(int target) async {
    closed.add(target);
    final gate = closeGates[target];
    if (gate != null) await gate.future;
  }
}

class _Present {
  _Present(this.slot, this.generation, this.retire, this.drop, this.width, this.height);

  final int slot;
  final int generation;
  final List<(int, int)> retire;
  final List<(int, int)> drop;
  final int? width;
  final int? height;
}

class _Transport implements InkTextureTransport {
  _Transport({this.refuse});

  String? refuse;
  final presented = <_Present>[];
  final dropped = <(int, int)>[];
  final closed = <int>[];
  final opened = <int>[];
  final pendingOpens = <Completer<void>>[];
  bool holdOpens = false;
  Completer<void>? presentGate;
  void Function(int target, String reason)? failed;

  @override
  set onFailed(void Function(int target, String reason)? callback) => failed = callback;

  @override
  Future<List<int>> open(VelloDirectTarget target) async {
    if (holdOpens) {
      final gate = Completer<void>();
      pendingOpens.add(gate);
      await gate.future;
    }
    if (refuse case final reason?) throw DirectUnavailable(reason);
    opened.add(target.id);
    return [for (var i = 0; i < target.slots; i++) 10 + i];
  }

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {
    presented.add(_Present(slot, generation, retire, drop, width, height));
    await presentGate?.future;
  }

  @override
  Future<void> dropUnused(int target, int slot, int generation) async => dropped.add((slot, generation));

  @override
  Future<void> close(int target) async => closed.add(target);

  @override
  Future<Map<String, Object?>> stats(int target) async => {'presented': presented.length};
}

class _Fallback extends VelloTiles {
  _Fallback() : super(Frames());

  final updates = <List<VisibleTile>>[];
  ui.Size? size;
  bool? checkedInterim;
  bool? paintedInterim;
  var relieved = 0;

  @override
  void relieve() => relieved++;

  @override
  set viewport(ui.Size value) => size = value;

  @override
  bool get moving => true;

  @override
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) =>
      updates.add(visible);

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) {
    checkedInterim = interim;
    return true;
  }

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    paintedInterim = interim;
    return true;
  }
}

VisibleTile _ink(int id, {double x = 0, double y = 0, int? color, bool highlighter = false}) {
  final base = tile(id, mesh: square(0, 0, 10, 10), x: x, y: y, highlighter: highlighter);
  if (color == null) return base;
  final run = base.changedStyles!.single;
  return VisibleTile(
    base: base.base,
    id: base.id,
    transform: base.transform,
    changedMesh: base.changedMesh,
    changedStyles: [
      StyleRun(color: color, isHighlighter: highlighter, indexStart: 0, indexCount: 0, outlineStart: 0,
          outlineCount: run.outlineCount, outlinePointStart: 0, bounds: run.bounds),
    ],
    bounds: base.bounds,
  );
}

core_scene.Transform _at(double x, double y) => core_scene.Transform(scale: 1, translateX: x, translateY: y);

Mesh _both(Mesh a, Mesh b) => Mesh(vertices: Float32List(0), indices: Uint32List(0),
    outlinePoints: Float32List.fromList([...a.outlinePoints, ...b.outlinePoints]),
    outlineCounts: Uint32List.fromList([...a.outlineCounts, ...b.outlineCounts]));

int _darkest(int a, int b) => [for (final shift in [0, 8, 16, 24]) math.min((a >> shift) & 0xff, (b >> shift) & 0xff) << shift]
    .reduce((x, y) => x | y);

RestedInk _rested(double x, double y, double angle, double scale) => RestedInk(
  x: x,
  y: y,
  xx: scale * math.cos(angle),
  xy: -scale * math.sin(angle),
  yx: scale * math.sin(angle),
  yy: scale * math.cos(angle),
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  late _Core core;
  late _Transport transport;
  late int changes;

  Future<VelloTexture> opened({DirectMode mode = DirectMode.on, _Core? withCore, _Transport? withTransport,
      Duration recoveryDelay = const Duration(milliseconds: 250)}) async {
    core = withCore ?? _Core();
    transport = withTransport ?? _Transport();
    changes = 0;
    final texture = VelloTexture(frames: Frames(() => changes++), mode: mode, core: core, transport: transport,
        recoveryDelay: recoveryDelay)
      ..orderAllows = true
      ..viewport = const ui.Size(100, 50);
    try {
      await texture.open();
      return texture;
    } on Object {
      await texture.dispose();
      rethrow;
    }
  }

  test('the define picks the mode and anything unknown is off', () {
    expect(DirectMode.fromDefine('on'), DirectMode.on);
    expect(DirectMode.fromDefine('force'), DirectMode.force);
    expect(DirectMode.fromDefine(''), DirectMode.off);
    expect(DirectMode.fromDefine('yes'), DirectMode.off);
  });

  test('off never opens the GPU', () async {
    final texture = await opened(mode: DirectMode.off);
    expect(texture.opened, isFalse);
    expect(texture.failure, isNotNull);
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(core.renders, isEmpty);
  });

  test('when the platform refuses, on falls back quietly and closes the GPU target', () async {
    final texture = await opened(withTransport: _Transport(refuse: 'Flutter renders in software'));
    expect(texture.opened, isFalse);
    expect(texture.failure, 'Flutter renders in software');
    expect(core.closed, [7]);
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(core.renders, isEmpty);
    expect(texture.layer, isNull);
  });

  testWidgets('force turns any fallback into an error', (tester) async {
    await expectLater(opened(mode: DirectMode.force, withTransport: _Transport(refuse: 'no GL import')),
        throwsA(isA<DirectUnavailable>().having((e) => e.reason, 'reason', 'no GL import')));
    expect(core.closed, [7]);
    await expectLater(opened(mode: DirectMode.force, withCore: _Core(fails: true)), throwsA(isA<DirectUnavailable>()));
  });

  test('a still frame renders once at physical size and then covers the ink', () async {
    final texture = await opened();
    texture.show([_ink(1, x: 3, y: 4), _ink(2, x: 20)], 2);
    expect(texture.covering, isFalse, reason: 'nothing is rendered yet');
    await pumpEventQueue();
    final render = core.renders.single;
    expect((render.width, render.height), (200, 100));
    expect(render.changed.map((t) => t.id), [BigInt.one, BigInt.two]);
    expect(render.keep, [BigInt.one, BigInt.two]);
    expect([for (final p in render.placements) (p.tile, p.scale, p.dx, p.dy)],
        [(BigInt.one, 2.0, 6.0, 8.0), (BigInt.two, 2.0, 40.0, 0.0)]);
    expect(transport.presented.single.slot, 0);
    expect(transport.presented.single.retire, isEmpty);
    expect(changes, 2, reason: 'once opened and once the frame is ready');

    texture.show([tile(1, x: 3, y: 4), tile(2, x: 20)], 2);
    expect(texture.covering, isTrue);
    expect(texture.shownFrames, 1);
    final layer = texture.layer!;
    expect(layer, isA<IgnorePointer>());
    expect(((layer as IgnorePointer).child! as Texture).textureId, 10);
    await pumpEventQueue();
    expect(core.renders, hasLength(1), reason: 'a covered frame needs no new render');
  });

  test('a pan reuses sent tiles and retires the image the screen used', () async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    texture.show([tile(1)], 1);
    expect(texture.covering, isTrue);

    texture.show([tile(1, x: 5)], 1);
    expect(texture.kept, const ui.Rect.fromLTRB(6, 0, 100, 50), reason: 'ink cut off at the left edge is drawn afresh');
    await pumpEventQueue();
    expect(core.renders.last.changed, isEmpty, reason: 'Rust already holds the tile');
    expect(core.renders.last.placements.single.dx, 5);
    final present = transport.presented.last;
    expect((present.slot, present.generation), (1, 2));
    expect(present.retire, [(0, 1)]);
    expect(present.drop, isEmpty);
  });

  test('a presented image no screen frame used goes back at once', () async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    texture.show([tile(1, scale: 3)], 1, mark: mark(3, 0, 0, canvas: 2));
    await pumpEventQueue();
    expect(transport.presented.last.drop, [(0, 1)]);
    expect(transport.presented.last.retire, isEmpty);
  });

  test('a frame finished after the screen moved on is discarded, never shown', () async {
    final texture = await opened();
    core.answer = null;
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    texture.show([tile(1, scale: 3)], 1, mark: mark(3, 0, 0, canvas: 2));
    core.finish(core.renders.single);
    await pumpEventQueue();
    expect(core.discarded, [(0, 1)]);
    expect(texture.lateFrames, 1);
    expect(transport.presented, isEmpty);
    expect(core.renders, hasLength(2), reason: 'the wanted frame renders next');
    expect(core.renders.last.placements.single.scale, 3);
    core.finish(core.renders.last);
    await pumpEventQueue();
    expect(transport.presented.single.generation, 2);
    texture.show([tile(1, scale: 3)], 1);
    expect(texture.covering, isTrue);
  });

  test('new ink in a tile is sent again', () async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    texture.show([_ink(1)], 1);
    expect((texture.covering, texture.exactCovering), (true, false), reason: 'the old image stays until the next is up');
    await pumpEventQueue();
    expect(core.renders.last.changed, hasLength(1));
  });

  test('frames the texture cannot draw in order stay with the painter', () async {
    final texture = await opened();
    texture.orderAllows = false;
    texture.show([_ink(1)], 1);
    texture.orderAllows = true;
    texture.show([_ink(3, color: 0x80112233)], 1);
    texture.viewport = const ui.Size(100.5, 50);
    texture.show([_ink(4)], 1);
    texture.viewport = const ui.Size(100, 50);
    texture.show([tile(5)], 1);
    texture.show([], 1);
    await pumpEventQueue();
    expect(core.renders, isEmpty);
    expect(texture.covering, isFalse);

    texture.viewport = const ui.Size(100.5, 50);
    texture.show([_ink(6)], 2);
    await pumpEventQueue();
    expect((core.renders.single.width, core.renders.single.height), (201, 100),
        reason: 'a fractional logical size is fine when the physical size is whole');
  });

  test('mixed pen colors and triangle-only pen ink go to the texture as contiguous runs', () async {
    final texture = await opened();
    final fan = triangles([0, 0, 10, 0, 0, 10, 10, 10, 10, 0, 0, 10]);
    final mixed = Mesh(
      vertices: fan.vertices,
      indices: fan.indices,
      outlinePoints: square(0, 0, 4, 4, copies: 2).outlinePoints,
      outlineCounts: square(0, 0, 4, 4, copies: 2).outlineCounts,
    );
    StyleRun run(int color, {int outlines = 0, int start = 0, int points = 0, bool highlighter = false}) => StyleRun(
        color: color, isHighlighter: highlighter, indexStart: 0, indexCount: 6, outlineStart: start,
        outlineCount: outlines, outlinePointStart: points, bounds: Float32List(0));
    VisibleTile tileOf(List<StyleRun> runs) => VisibleTile(base: BigInt.one, id: BigInt.one, transform: tile(1).transform,
        changedMesh: mixed, changedStyles: runs, bounds: Float32List(4));
    texture.show([tileOf([run(0xff1565c0, outlines: 1), run(0xffc62828, outlines: 1, start: 1, points: 8)])], 1);
    await pumpEventQueue();
    final sent = core.renders.single.changed.single;
    expect([for (final r in sent.runs) (r.color, r.outlineStart, r.outlineCount, r.outlinePointStart)],
        [(0xff1565c0, 0, 1, 0), (0xffc62828, 1, 1, 8)]);
    final triangleOnly = Mesh(vertices: fan.vertices, indices: fan.indices, outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0));
    texture.show([VisibleTile(base: BigInt.one, id: BigInt.two, transform: tile(2).transform, changedMesh: triangleOnly,
        changedStyles: [run(0xff202020)], bounds: Float32List(4))], 1);
    await pumpEventQueue();
    final triangle = core.renders.last.changed.single;
    expect(triangle.counts, [3, 3], reason: 'each triangle becomes a contour');
    expect([for (final r in triangle.runs) (r.outlineStart, r.outlineCount)], [(0, 2)]);
    texture.show([tileOf([run(0x80202020, outlines: 2)])], 1);
    expect(texture.eligible, isFalse, reason: 'translucent pen ink stays with the painter');

    final glow = [run(0xff1565c0, outlines: 1), run(0xfff5c518, outlines: 1, start: 1, points: 8, highlighter: true)];
    Future<List<(int, VelloTint?)>> sentAs(VisibleTile content, VelloStyle style) async {
      texture.show([content], 1, style: style);
      await pumpEventQueue();
      return [for (final r in core.renders.last.changed.single.runs) (r.color, r.tint)];
    }

    final light = highlighterInk(0xfff5c518).toARGB32();
    expect(await sentAs(tileOf(glow), const VelloStyle()), [(0xff1565c0, null), (light, VelloTint.darken)]);
    expect(await sentAs(tile(1), const VelloStyle(overlap: HighlighterOverlap.darken)),
        [(0xff1565c0, null), (light, VelloTint.multiply)], reason: 'a new overlap setting sends the kept ink again');
    expect(await sentAs(tile(1), VelloStyle(overlap: HighlighterOverlap.darken, darkPaper: {BigInt.one})),
        [(0xff1565c0, null), (0x70f5c518, VelloTint.normal)], reason: 'so does dark paper');
  });

  test('a copied highlighter tile goes by its own paper and its own id', () async {
    final one = BigInt.one, two = BigInt.two;
    for (final (name, paper, wanted) in [
      ('dark', {one, two}, VelloTint.normal),
      ('light', {one}, VelloTint.darken),
    ]) {
      final texture = await opened();
      VisibleTile copy({BigInt? of}) =>
          VisibleTile(id: two, transform: tile(2).transform, bounds: Float32List(4), base: one, clonedFrom: of);
      Future<VelloInkTile> sent(List<VisibleTile> tiles, VelloStyle style) async {
        texture.show(tiles, 1, style: style);
        await pumpEventQueue();
        return core.renders.expand((render) => render.changed).last;
      }

      await sent([_ink(1, highlighter: true)], VelloStyle(darkPaper: {one}));
      final copied = await sent([tile(1), copy(of: one)], VelloStyle(darkPaper: paper));
      expect((copied.id, copied.runs.single.tint), (two, wanted), reason: 'copied to $name paper');
      final alone = await sent([copy()], VelloStyle(darkPaper: {...paper}..remove(one)));
      expect((alone.id, alone.runs.single.tint), (two, wanted), reason: 'on $name paper once the first has gone');
      final again = await sent([copy()], VelloStyle(overlap: HighlighterOverlap.darken, darkPaper: {...paper}..remove(one)));
      expect((again.id, again.runs.single.tint), (two, name == 'dark' ? VelloTint.normal : VelloTint.multiply),
          reason: 'a new overlap on $name paper');
      expect(core.renders.last.keep, [two]);
      await texture.dispose();
    }
  });

  for (final size in [const ui.Size(375, 667), const ui.Size(768, 1024), const ui.Size(1920, 1080)]) {
    test('a translucent pen between overlapping pens keeps its place on the texture at $size', () async {
      final texture = await opened();
      final presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)..viewport = size;
      addTearDown(presenter.dispose);
      const paper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xffffffff, basePattern: PaperPattern.blank,
          spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: 0xffffffff, imageCoverFit: true);
      presenter.update(infinite([
        _ink(1, color: 0xff0000ff), _ink(2, x: 5, color: 0x80ff0000), _ink(3, x: 12, color: 0xff00ff00),
      ], paper: paper));
      await pumpEventQueue();
      final still = infinite([tile(1), tile(2, x: 5), tile(3, x: 12)], paper: paper);
      presenter.update(still);
      expect(texture.covering, isTrue);
      final sent = core.renders.single;
      expect(sent.placements.map((p) => (p.tile.toInt(), p.dx)), [(1, 0), (2, 5), (3, 12)]);
      expect(sent.changed.map((t) => (t.runs.single.color, t.runs.single.tint)),
          [(0xff0000ff, null), (0x80ff0000, VelloTint.normal), (0xff00ff00, null)]);
      final recorder = ui.PictureRecorder();
      presenter.paint(ui.Canvas(recorder), still, pixelRatio: 1);
      final picture = recorder.endRecording();
      final image = await picture.toImage(size.width.toInt(), size.height.toInt());
      final data = (await image.toByteData())!;
      int pixel(int x) => data.getUint32((size.width.toInt() * 5 + x) * 4);
      expect(pixel(3), 0xffffffff);
      expect(pixel(11), 0xff7f7fff);
      expect(pixel(18), 0xffffffff);
      expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
      image.dispose();
      picture.dispose();
    });
  }

  for (final byPoints in [false, true]) {
    test('an oversized middle tile splits only between fills by ${byPoints ? 'points' : 'runs'}', () async {
      final texture = await opened();
      final count = byPoints ? 2 : 1025;
      final contours = byPoints ? 25001 : 1;
      final mesh = square(0, 0, 4, 4, copies: count * contours);
      final middle = VisibleTile(
        id: BigInt.two, transform: _at(2, 3), changedMesh: mesh, bounds: Float32List(4),
        changedStyles: [
          for (var i = 0; i < count; i++)
            StyleRun(color: 0xff336600 + i, isHighlighter: false, indexStart: 0, indexCount: 0, outlineStart: i * contours,
                outlineCount: contours, outlinePointStart: i * 8 * contours, bounds: Float32List(4)),
        ],
      );
      texture.show([_ink(1), middle, _ink(3)], 1);
      await pumpEventQueue();
      expect(texture.eligible, isTrue);
      final call = core.renders.single;
      expect(call.keep.toSet(), hasLength(4));
      expect(call.placements.map((p) => p.dx), [0, 2, 2, 0]);
      final parts = call.placements.sublist(1, 3).map((p) => call.changed.singleWhere((t) => t.id == p.tile));
      expect(parts.expand((t) => t.runs).map((r) => r.color), [for (var i = 0; i < count; i++) 0xff336600 + i]);
      expect(parts.expand((t) => t.counts), mesh.outlineCounts);
      expect(parts.expand((t) => t.points), mesh.outlinePoints);
      for (final part in parts) {
        expect(part.runs.length, lessThanOrEqualTo(1024));
        expect(part.points.length, lessThanOrEqualTo(400000));
        expect(part.runs.first.outlineStart, 0);
        expect(part.runs.first.outlinePointStart, 0);
      }
    });
  }

  test('a split avoids a real tile id, including when the next frame needs a previous spare', () async {
    final texture = await opened();
    final largest = (BigInt.one << 63) - BigInt.one;
    VisibleTile real(BigInt id) => VisibleTile(id: id, transform: _at(4, 0), changedMesh: square(0, 0, 10, 10),
        changedStyles: [outlineRun(0xff009900)], bounds: Float32List(4));
    final middle = VisibleTile(id: BigInt.one, transform: _at(0, 0), bounds: Float32List(4),
        changedMesh: square(0, 0, 1, 1, copies: 1025), changedStyles: [
          for (var n = 0; n < 1025; n++)
            StyleRun(color: 0xff001122, isHighlighter: false, indexStart: 0, indexCount: 0, outlineStart: n,
                outlineCount: 1, outlinePointStart: 8 * n, bounds: Float32List(4)),
        ]);
    texture.show([middle, real(largest)], 1);
    await pumpEventQueue();
    final spill = core.renders.single.placements[1].tile;
    expect(spill, isNot(largest));
    texture.show([tile(1), real(largest), real(spill)], 1);
    await pumpEventQueue();
    final next = core.renders.last;
    expect(next.keep.toSet(), hasLength(4));
    expect(next.changed.singleWhere((t) => t.id == spill).runs.single.color, 0xff009900);
    expect(next.changed.singleWhere((t) => t.id == next.placements[1].tile).runs.single.color, 0xff001122);
  });

  test('a mix of translucent pen and highlighter or a single oversized fill stays with the painter', () async {
    final texture = await opened();
    texture.show([_ink(1), _ink(2, color: 0x80aa0000), _ink(3, highlighter: true)], 1);
    expect(texture.eligible, isFalse);
    texture.show([_ink(1), tile(2, mesh: square(0, 0, 4, 4, copies: 50001))], 1);
    expect(texture.eligible, isFalse);
    expect(core.renders, isEmpty);
  });

  test('a tile with hundreds of highlighter strokes still goes to the texture', () async {
    final texture = await opened();
    VisibleTile crowded(int strokes) => VisibleTile(
          base: BigInt.one,
          id: BigInt.one,
          transform: tile(1).transform,
          changedMesh: square(0, 0, 4, 4, copies: strokes),
          changedStyles: [
            for (var i = 0; i < strokes; i++)
              StyleRun(color: 0xfff5c518, isHighlighter: true, indexStart: 0, indexCount: 0, outlineStart: i,
                  outlineCount: 1, outlinePointStart: i * 8, bounds: Float32List(4)),
          ],
          bounds: Float32List(4),
        );
    texture.show([crowded(1000)], 1);
    await pumpEventQueue();
    expect(core.renders.single.changed.single.runs, hasLength(1000));
    texture.show([crowded(1025)], 1);
    expect(texture.eligible, isFalse, reason: 'the GPU takes at most 1,024 runs in a tile');
  });

  test('order holds without live ink or a selection', () {
    final still = infinite([tile(1)]);
    expect(VelloTexture.keepsOrder(still), isTrue);
    expect(VelloTexture.keepsOrder(infinite([tile(1)], live: triangles([0, 0, 1, 0, 0, 1]))), isFalse);
    expect(VelloTexture.keepsOrder(infinite([tile(1)], selection: selected(bounds: [0, 0, 1, 1], pivot: [0, 0]))),
        isFalse);
    PageFrameOut sheet({Mesh? live}) => page(1, [0, 0, 60, 60], [tile(1)], live: live);
    final writing = paged([sheet(), sheet(live: triangles([0, 0, 1, 0, 0, 1]))]);
    expect(VelloTexture.keepsOrder(paged([sheet()])), isTrue);
    expect(VelloTexture.keepsOrder(writing), isFalse);
    expect(VelloTexture.keepsOrder(writing, liveAbove: true), isTrue);
    final dragging = selected(bounds: [0, 0, 1, 1], pivot: [0, 0]);
    expect(VelloTexture.keepsOrder(paged([sheet()], selection: dragging), liveAbove: true), isTrue);
    expect(VelloTexture.keepsOrder(paged(writing.pages, selection: dragging), liveAbove: true), isFalse);
  });

  test('each tile is drawn on its own page, and a new page needs a new image', () async {
    final texture = await opened();
    InkPages sheets(List<ui.Rect> rects) => (rects: rects, of: {BigInt.one: 0, BigInt.two: 1});
    const first = ui.Rect.fromLTRB(1, 2, 30, 20), second = ui.Rect.fromLTRB(1, 24, 30, 48);
    texture.show([_ink(1), _ink(2, y: 24)], 2, pages: sheets([first, second]));
    await pumpEventQueue();
    final picture = core.renders.single.picture;
    expect([for (final p in picture.placements) (p.tile, p.page)], [(BigInt.one, 0), (BigInt.two, 1)]);
    expect([for (final p in picture.pages) (p.left, p.top, p.right, p.bottom)], [(2, 4, 60, 40), (2, 48, 60, 96)]);

    texture.show([tile(1), tile(2, y: 24)], 2, pages: sheets([first, second]));
    expect(texture.exactCovering, isTrue);
    texture.show([tile(1), tile(2, y: 24)], 2, pages: sheets([first, second, const ui.Rect.fromLTRB(1, 49, 30, 50)]));
    expect((texture.covering, texture.exactCovering), (true, false));
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(core.renders.last.picture.pages, hasLength(3));
  });

  test('scrolling from highlighters on light paper to dark paper keeps the image, and new paper under them does not', () async {
    final texture = await opened();
    VelloStyle dark(Set<int> ids) => VelloStyle(darkPaper: {for (final id in ids) BigInt.from(id)});
    final top = _ink(1, y: -5, highlighter: true), low = _ink(2, y: 30, highlighter: true);
    texture.show([top, low], 1, style: dark({2}));
    await pumpEventQueue();
    texture.show([tile(1, y: -5), tile(2, y: 30)], 1, style: dark({2}));
    expect(texture.exactCovering, isTrue);
    texture.show([tile(2, y: 10)], 1, mark: mark(1, 0, -25), style: dark({2}));
    expect(texture.covering, isTrue, reason: 'the light page only left the view');
    texture.show([tile(2, y: 10)], 1, mark: mark(1, 0, -25), style: dark({}));
    expect(texture.covering, isFalse, reason: 'the highlighter has another colour now');
  });

  test('a tile with thousands of outlines goes to the image', () async {
    final texture = await opened();
    texture.show([tile(1, mesh: square(0, 0, 10, 10, copies: 5000))], 1);
    await pumpEventQueue();
    expect(core.renders.single.changed.single.counts, hasLength(5000));
  });

  test('a busy GPU is retried and the tiles are not sent twice', () async {
    final texture = await opened();
    var first = true;
    core.answer = (_) {
      final status = first ? VelloDirectStatus.busy : VelloDirectStatus.ready;
      first = false;
      return status;
    };
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(core.renders, hasLength(1));
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(core.renders, hasLength(2));
    expect(core.renders.last.changed, isEmpty);
    expect(transport.presented, hasLength(1));
    expect(changes, 3, reason: 'once opened, once for the retry and once the frame is ready');
  });

  const scales = [1.0, 3.0, 9.0, 27.0];

  test('a full ring reclaims the bound image that never entered a layer tree', () async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    for (var i = 0; i < 2; i++) {
      texture.update([tile(1, scale: scales[i])], 1);
      expect(texture.layer, isNotNull);
      texture.update([tile(1, scale: scales[i + 1])], 1);
      await pumpEventQueue();
    }

    expect(transport.presented, hasLength(3));
    expect(texture.layer, isNull);
    core.answer = (_) => transport.dropped.isEmpty ? VelloDirectStatus.busy : null;
    texture.update([tile(1, scale: 27)], 1);
    await pumpEventQueue();
    expect(transport.dropped, [(2, 3)]);
    expect(core.renders.last.placements.single.scale, 27);
    core.finish(core.renders.last, VelloDirectStatus.ready, 2);
    await pumpEventQueue();
    texture.show([tile(1, scale: 27)], 1);
    expect(texture.covering, isTrue);
    expect(transport.presented.last.slot, 2);
    expect(texture.failure, isNull);
    await texture.dispose();
  });

  testWidgets('skipped raster trees can fill the ring without reusing a referenced slot', (tester) async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      texture.update([tile(1, scale: scales[i])], 1);
      expect(texture.layer, isNotNull);
      if (i == 2) core.answer = (_) => VelloDirectStatus.busy;
      texture.update([tile(1, scale: scales[i + 1])], 1);
      expect(texture.covering, isFalse);
      await tester.pump();
    }

    expect(transport.presented, hasLength(3));
    expect(transport.presented.skip(1).map((frame) => frame.retire), [[(0, 1)], [(1, 2)]]);
    expect(transport.presented.every((frame) => frame.drop.isEmpty), isTrue);
    for (var i = 0; i < 40 && texture.opened; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(texture.failure, contains('did not retire'));
    expect(texture.layer, isNull);
    expect(core.discarded, isEmpty);
    expect(transport.closed, [7]);
    expect(core.closed, [7]);
    final renders = core.renders.length;
    await tester.pump(const Duration(seconds: 2));
    expect(core.renders, hasLength(renders));
  });

  test('the live stroke goes to the fallback and never into the texture', () async {
    final texture = await opened();
    final fallback = _Fallback();
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    texture.orderAllows = false;
    final live = VisibleTile(base: BigInt.one, id: VelloTiles.liveId, transform: tile(1).transform,
        changedMesh: square(0, 0, 4, 4), changedStyles: _ink(1).changedStyles, bounds: Float32List(4));
    hook.update([_ink(1), live], 1);
    expect(fallback.updates.single.map((t) => t.id), [BigInt.one, VelloTiles.liveId]);
    texture.orderAllows = true;
    hook.update([_ink(1), live], 1);
    await pumpEventQueue();
    expect(core.renders.single.changed.map((t) => t.id), [BigInt.one]);
    expect(core.renders.single.keep, [BigInt.one]);
  });

  test('on pages, where the texture never draws, the composed view gets its ink from the fallback', () {
    final fallback = VelloTiles(Frames(), rasterizer: _Rasterizer((_) => Completer<VelloResult?>().future));
    addTearDown(fallback.dispose);
    final hook = DirectVelloTiles(Frames(), fallback: fallback);
    hook.update([_ink(1)], 1);
    expect(hook.inkOf(BigInt.one), isNotNull);
    expect(hook.inkOf(BigInt.one), same(fallback.inkOf(BigInt.one)));
  });

  test('while the texture covers committed ink, the live stroke is not claimed by it', () async {
    final texture = await opened();
    final pending = Completer<VelloResult?>();
    final fallback = VelloTiles(Frames(), rasterizer: _Rasterizer((_) => pending.future));
    addTearDown(fallback.dispose);
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    final live = VisibleTile(base: BigInt.one, id: VelloTiles.liveId, transform: tile(1).transform,
        changedMesh: square(0, 0, 4, 4), changedStyles: _ink(1).changedStyles, bounds: Float32List(4));
    hook.update([_ink(1)], 1);
    await pumpEventQueue();
    hook.update([tile(1), live], 1);
    expect(texture.covering, isTrue);
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    expect(hook.canPaint(live, 1), isFalse, reason: 'the texture holds no live ink');
    expect(hook.paint(canvas, live, 1), isFalse);
    expect(hook.usedInLastPaint, isFalse, reason: 'painting live ink leaves nothing to the texture');
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    expect(hook.usedInLastPaint, isTrue);
    hook.update([tile(1), live], 1);
    expect(fallback.debugPending, 1, reason: 'a held live stroke is rasterized beside the texture');
    recorder.endRecording().dispose();
  });

  test('live pen ink goes to the layer above a covering texture exactly once', () async {
    final texture = await opened();
    final hook = DirectVelloTiles(Frames())..texture = texture;
    final presenter = FlutterPresenter(vello: hook)..viewport = const ui.Size(100, 50);
    addTearDown(presenter.dispose);
    final stroke = square(40, 10, 60, 30);
    presenter.update(infinite([_ink(1)]));
    await pumpEventQueue();
    Future<(int, int)> colors(void Function(ui.Canvas) paint) async {
      final recorder = ui.PictureRecorder();
      paint(ui.Canvas(recorder));
      final image = await recorder.endRecording().toImage(100, 50);
      final bytes = (await image.toByteData())!;
      image.dispose();
      return (bytes.getUint32((5 * 100 + 5) * 4), bytes.getUint32((20 * 100 + 50) * 4));
    }

    const paper = 0xffffffff, live = 0x00897bff, ink = 0xc62828ff, clear = 0;
    final moving = infinite([tile(1)], live: stroke);
    expect(VelloTexture.keepsOrder(moving), isFalse, reason: 'without a layer above, live ink breaks order');
    expect(VelloTexture.keepsOrder(moving, liveAbove: true), isTrue);
    presenter.update(moving);
    expect(texture.covering, isTrue, reason: 'committed ink stays on the texture while the pen moves');
    expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1)), (paper, paper),
        reason: 'the screen paint leaves committed ink to the texture and live ink above it');
    expect(presenter.leftAbove, isTrue);
    expect(await colors(presenter.paintAbove), (clear, live), reason: 'the layer above holds only live ink');
    expect(await colors((c) => presenter.paint(c, moving)), (ink, live), reason: 'the CPU reference contains both ink layers');
    expect(presenter.leftAbove, isFalse);

    final released = infinite([tile(1)]);
    presenter.update(released);
    expect(await colors((c) => presenter.paint(c, released, pixelRatio: 1)), (paper, paper));
    expect(presenter.leftAbove, isFalse, reason: 'no live ink, no layer above');

    texture.orderAllows = false;
    presenter.update(moving);
    expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1)), (ink, live),
        reason: 'without the texture the painter draws everything in order');
    expect(presenter.leftAbove, isFalse);

    final highlight = FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [], tiles: [tile(1)],
        activeMesh: stroke, activeStyle: StyleRun(color: 0xfff5c518, isHighlighter: true, indexStart: 0,
            indexCount: 0, outlineStart: 0, outlineCount: 1, outlinePointStart: 0, bounds: Float32List.fromList([40, 10, 60, 30])),
        activeTransform: tile(1).transform, infinitePaper: moving.infinitePaper, spaceKind: SpaceKind.infinite,
        pages: const [], activePageIndex: 0, pageCount: 0);
    texture.orderAllows = VelloTexture.keepsOrder(highlight, liveAbove: true);
    presenter.update(highlight);
    expect(await colors((c) => presenter.paint(c, highlight, pixelRatio: 1)), (paper, paper));
    expect(presenter.leftAbove, isTrue);
    final light = highlighterInk(0xfff5c518).toARGB32();
    expect(await colors((c) {
      c.drawColor(const ui.Color(0xff1565c0), ui.BlendMode.src);
      presenter.paintAbove(c);
    }), (0x1565c0ff, (_darkest(0xff1565c0, light) << 8 & 0xffffffff) | 0xff), reason: 'a live highlighter darkens what is below it');
  });

  for (final (name, overlap, paperColor, onPaper) in [
    ('light paper', HighlighterOverlap.blend, 0xffffffff, highlighterInk(0xfff5c518).toARGB32()),
    ('light paper, darker overlaps', HighlighterOverlap.darken, 0xffffffff, highlighterInk(0xfff5c518).toARGB32()),
    ('dark paper', HighlighterOverlap.blend, 0xff000000, 0xff5c4a09),
  ]) {
    test('a committed highlighter is painted under the texture on $name', () async {
      final texture = await opened();
      final presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)
        ..viewport = const ui.Size(100, 50)
        ..overlap = overlap;
      final paper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: paperColor, basePattern: PaperPattern.blank,
          spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: paperColor, imageCoverFit: true);
      Future<List<int>> colors(FrameOut frame, List<(int, int)> at) async {
        final recorder = ui.PictureRecorder();
        presenter.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
        final image = await recorder.endRecording().toImage(100, 50);
        final bytes = (await image.toByteData())!;
        image.dispose();
        return [for (final (x, y) in at) bytes.getUint32((y * 100 + x) * 4) >>> 8 | 0xff000000];
      }

      presenter.update(infinite([_ink(1), _ink(2, x: 40, color: 0xfff5c518, highlighter: true)], paper: paper));
      await pumpEventQueue();
      final still = infinite([tile(1), tile(2, x: 40)], paper: paper);
      presenter.update(still);
      expect(texture.covering, isTrue);
      final [pen, glow, empty] = await colors(still, [(5, 5), (45, 5), (80, 40)]);
      expect((pen, empty), (paperColor, paperColor), reason: 'pen ink is left to the texture');
      for (final shift in [0, 8, 16]) {
        expect((glow >> shift) & 0xff, closeTo((onPaper >> shift) & 0xff, 1));
      }
      expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
      expect(presenter.leftAbove, isFalse);

      final panned = infinite([tile(1, x: 10), tile(2, x: 50)], paper: paper);
      await pumpEventQueue();
      presenter.update(panned);
      await pumpEventQueue();
      presenter.update(panned);
      final [before, after] = await colors(panned, [(45, 5), (55, 5)]);
      expect((before, after), (paperColor, glow), reason: 'it moves with the view');
      presenter.dispose();
    });
  }

  for (final overlap in HighlighterOverlap.values) {
    test('a strip coming into view shows its highlighters over its pens when they ${overlap.name}', () async {
      final texture = await opened();
      final presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)
        ..viewport = const ui.Size(100, 50)
        ..overlap = overlap;
      final painter = FlutterPresenter()
        ..viewport = const ui.Size(100, 50)
        ..overlap = overlap;
      const white = 0xffffffff;
      const paper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: white, basePattern: PaperPattern.blank,
          spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: white, imageCoverFit: true);
      Future<List<int>> colors(FlutterPresenter from, FrameOut frame) async {
        final recorder = ui.PictureRecorder();
        from.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
        final image = await recorder.endRecording().toImage(100, 50);
        final bytes = (await image.toByteData())!;
        image.dispose();
        return [for (final (x, y) in [(3, 5), (3, 25), (45, 5), (98, 5)]) bytes.getUint32((y * 100 + x) * 4)];
      }

      VisibleTile pen(double x, {bool send = false}) => send ? _ink(1, x: x, color: 0xff2060c0) : tile(1, x: x);
      VisibleTile glow(int id, double x, double y, {bool send = false}) =>
          send ? _ink(id, x: x, y: y, color: 0xfff5c518, highlighter: true) : tile(id, x: x, y: y);
      final first = infinite([pen(-8, send: true), glow(2, -8, 0, send: true), glow(3, 40, 0, send: true)], paper: paper);
      presenter.update(first);
      painter.update(first);
      await pumpEventQueue();
      presenter.update(infinite([pen(-8), glow(2, -8, 0), glow(3, 40, 0)], paper: paper));
      core.answer = null;
      final moved = infinite([pen(0), glow(2, 0, 0), glow(3, 48, 0), glow(4, -2, 20, send: true)], paper: paper);
      presenter.update(moved);
      painter.update(moved);
      expect(texture.kept, const ui.Rect.fromLTRB(9, 0, 100, 50));
      expect(await colors(presenter, moved), await colors(painter, moved));
      expect(presenter.lastInkPath, InkPresentationPath.mixed);
      presenter.dispose();
      painter.dispose();
    });
  }

  group('on a screen too large to draw sharp at once', () {
    late EmbedImages images;
    late FlutterPresenter presenter;
    late VelloTexture texture;

    setUp(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const ui.Color(0xff3366cc), ui.BlendMode.src);
      final png = (await (await recorder.endRecording().toImage(8, 8)).toByteData(format: ui.ImageByteFormat.png))!;
      images = EmbedImages((_) => png.buffer.asUint8List());
      texture = await opened()
        ..viewport = wide;
      presenter = FlutterPresenter(embeds: images, vello: DirectVelloTiles(Frames())..texture = texture)..viewport = wide;
    });

    tearDown(() {
      presenter.dispose();
      images.dispose();
    });

    Future<List<int>> colors(FrameOut frame, List<ui.Offset> at) async {
      presenter.update(frame);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      presenter.paint(canvas, frame, pixelRatio: 1);
      if (presenter.leftOver) presenter.paintOver(canvas);
      final image = await recorder.endRecording().toImage(wide.width.toInt(), wide.height.toInt());
      final bytes = (await image.toByteData())!;
      image.dispose();
      return [for (final ui.Offset(:dx, :dy) in at) bytes.getUint32((dy.toInt() * image.width + dx.toInt()) * 4)];
    }

    for (final live in [false, true]) {
      test('a view the last image can not show has paper, pictures and all ink at once${live ? ' with a live page' : ''}', () async {
        if (live) presenter.livePages = {1};
        final picture = [pinned(1, 5, [900, 300, 200, 200])];
        await colors(infinite([
          tile(1, mesh: spread(10, 10)),
          tile(2, mesh: spread(10, 40), highlighter: true),
          tile(3, mesh: spread(10, 70)),
        ], images: picture), const []);
        await pumpEventQueue();
        final still = infinite([tile(1), tile(2), tile(3)], images: picture);
        await colors(still, const []);
        expect(texture.covering, isTrue);

        core.answer = null;
        final zoomed = infinite([for (var id = 1; id <= 3; id++) tile(id, scale: 3)], images: picture, mark: mark(3, 0, 0, canvas: 2));
        const at = [ui.Offset(600, 600), ui.Offset(1000, 400), ui.Offset(45, 45), ui.Offset(45, 135), ui.Offset(45, 225),
          ui.Offset(1845, 1045), ui.Offset(1845, 955), ui.Offset(1845, 865)];
        final shown = await colors(zoomed, at);
        expect(texture.covering, isFalse, reason: 'the last image is of another canvas');
        final [paper, blue, pen, marker, other, penFar, markerFar, otherFar] = shown;
        expect((paper, blue), (0xffffffff, 0x3366ccff));
        expect({pen, marker, other}, hasLength(3));
        expect({pen, marker, other}, isNot(contains(paper)));
        expect((penFar, markerFar, otherFar), (pen, marker, other));
        expect(presenter.screenFrame, same(zoomed));
        expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
      });
    }

    test('a strip coming into view keeps its ink when there is too much to draw sharp', () async {
      const pairs = 140;
      List<VisibleTile> ink({bool send = false, double scale = 1}) => [
        for (var n = 0; n <= pairs * 2; n++)
          tile(n + 1, mesh: send ? spread(-600, n < pairs * 2 ? -300 : -240, right: 2600, bottom: n < pairs * 2 ? -10 : -70) : null,
              scale: scale, x: scale == 1 ? 0 : 500, y: scale == 1 ? 0 : 300, highlighter: n.isOdd),
      ];
      await colors(infinite(ink(send: true)), const []);
      await pumpEventQueue();
      core.answer = null;
      final [paper, near, far, top, topFar] = await colors(infinite(ink(scale: .55)),
          const [ui.Offset(1000, 200), ui.Offset(172, 137), ui.Offset(1927, 292),
            ui.Offset(172, 170), ui.Offset(1927, 259)]);
      expect(texture.kept, isNotNull);
      expect(paper, 0xffffffff);
      expect({near, top}, isNot(contains(paper)));
      expect((far, topFar), (near, top));
    });
  });

  group('the last good image', () {
    const paper = 0xffffffff, clear = 0;
    late VelloTexture texture;
    late FlutterPresenter presenter;

    Future<List<int>> colors(void Function(ui.Canvas) paint, List<(int, int)> at) async {
      final recorder = ui.PictureRecorder();
      paint(ui.Canvas(recorder));
      final image = await recorder.endRecording().toImage(100, 50);
      final bytes = (await image.toByteData())!;
      image.dispose();
      return [for (final (x, y) in at) bytes.getUint32((y * 100 + x) * 4)];
    }

    VisibleTile grown(int id, double x, {int? base, int after = 0, bool highlighter = false, double by = 20}) {
      final whole = _ink(id, x: x), added = square(0, by, 10, by + 10);
      final last = BigInt.from(base ?? whole.base!.toInt() - 1);
      final run = tile(id, mesh: added, highlighter: highlighter, base: last.toInt()).changedStyles;
      return VisibleTile(id: whole.id, transform: whole.transform, changedMesh: whole.changedMesh,
          changedStyles: whole.changedStyles, bounds: whole.bounds, base: last, addedMesh: added, addedStyles: run, addedAfter: after);
    }

    Future<void> settle(FrameOut frame) async {
      core.answer = (_) => VelloDirectStatus.ready;
      for (var i = 0; i < 3; i++) {
        presenter.update(frame);
        await pumpEventQueue();
      }
      core.answer = null;
    }

    Future<List<bool>> behind(FrameOut frame, List<(int, int)> at) async =>
        [for (final color in await colors((c) => presenter.paint(c, frame, pixelRatio: 1), at)) color != paper];

    Future<List<bool>> above(FrameOut frame, List<(int, int)> at) async {
      await behind(frame, at);
      return [for (final color in await colors(presenter.paintAbove, at)) color != clear];
    }

    FrameOut seen(List<VisibleTile> tiles, {double scale = 1, double x = 0, double y = 0, int canvas = 1}) =>
        infinite(tiles, mark: mark(scale, x, y, canvas: canvas));

    setUp(() async {
      texture = await opened();
      presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)..viewport = const ui.Size(100, 50);
    });

    tearDown(() => presenter.dispose());

    for (final (what, before, after, ref) in [
      ('an old tile', () => [_ink(1), _ink(2, x: 40)], () => [tile(1), grown(2, 40)], () => [tile(1), tile(2, x: 40)]),
      ('a new tile', () => [_ink(1)], () => [tile(1), grown(2, 40, base: 7)], () => [tile(1), tile(2, x: 40)]),
      ('the only tile', () => [_ink(2, x: 40)], () => [grown(2, 40)], () => [tile(2, x: 40)]),
    ]) {
      test('a stroke added to $what is drawn above it in the same frame, and only until the next image is up', () async {
        await settle(seen(before()));
        const stroke = [(45, 25), (5, 5), (45, 5)];
        final written = seen(after());
        presenter.update(written);
        expect((texture.covering, texture.exactCovering), (true, false));
        expect(await behind(written, stroke), [false, false, false], reason: 'the painter draws none of the old ink');
        expect(await above(written, stroke), [true, false, false]);
        expect(presenter.lastInkPath, InkPresentationPath.mixed);

        final still = seen(ref());
        presenter.update(still);
        expect(await above(still, stroke), [true, false, false]);
        core.finish(core.renders.last);
        await pumpEventQueue();
        presenter.update(still);
        expect(texture.exactCovering, isTrue);
        expect(await behind(still, stroke), [false, false, false]);
        expect(presenter.leftAbove, isFalse);
        expect(texture.motionRejectReasons.keys, ['no_shown'], reason: 'only the first frame had no image');
      });
    }

    test('of three quick strokes each shows once, before and after each image', () async {
      await settle(seen([_ink(1)]));
      const at = [(5, 15), (5, 25), (5, 35)];
      final frames = <FrameOut>[];
      for (final (n, highlighter) in [false, true, false].indexed) {
        frames.add(seen([grown(1, 0, highlighter: highlighter, by: 10.0 * (n + 1), base: 9)]));
        if (n == 0) await settle(seen([tile(1, base: 9)]));
        presenter.update(frames.last);
        expect(await above(frames.last, at), [true, n > 0, n > 1]);
      }
      final still = seen([tile(1)]);
      core.finish(core.renders.last);
      await pumpEventQueue();
      presenter.update(still);
      expect(await above(still, at), [false, true, true], reason: 'the image holds the first stroke only');
      core.finish(core.renders.last);
      await pumpEventQueue();
      presenter.update(still);
      expect(texture.exactCovering, isTrue);
      expect(await above(still, at), [false, false, false]);
    });

    for (final outlines in [2000, 2001]) {
      test('changed ink at $outlines outlines respects the patch limit', () async {
        await settle(seen([_ink(1)]));
        final count = core.renders.length;
        presenter.update(infinite([tile(1, mesh: square(0, 0, 9, 9, copies: outlines))],
            changed: const ChangedInk(left: 0, top: 0, right: 10, bottom: 10, onlyAdded: false)));
        expect(texture.covering, isTrue);
        expect(core.renders.length, count + (outlines > 2000 ? 1 : 0));
      });
    }

    testWidgets('a late picture drops only the area it already holds', (tester) async {
      final view = mark(1, 0, 0);
      presenter.update(infinite([_ink(1), _ink(2, x: 75, y: 30), _ink(3, x: 40)], mark: view));
      await tester.pump();
      core.answer = null;
      presenter.update(infinite([tile(2, x: 75, y: 30), tile(3, x: 40)], mark: view,
          changed: const ChangedInk(left: 0, top: 0, right: 10, bottom: 10, onlyAdded: false)));
      await tester.pump(const Duration(milliseconds: 250));
      final late = core.renders.last;
      presenter.update(infinite([tile(3, x: 40)], mark: view,
          changed: const ChangedInk(left: 75.2, top: 30.1, right: 84.8, bottom: 39.9, onlyAdded: false)));
      expect(texture.patch, isNull);
      core.finish(late);
      await tester.pump();
      presenter.update(infinite([tile(3, x: 40)], mark: view));
      expect(texture.patch, const ui.Rect.fromLTRB(73, 28, 87, 42));
      presenter.dispose();
    });

    testWidgets('changed ink asks for a picture as soon as the 65th piece arrives', (tester) async {
      final initial = _ink(1);
      presenter.update(seen([initial]));
      await tester.pump();
      for (var i = 0; i < 65; i++) {
        expect(core.renders, hasLength(1));
        presenter.update(infinite([grown(1, 0, base: initial.base!.toInt(), after: i)], mark: mark(1, 0, 0),
            changed: const ChangedInk(left: 0, top: 20, right: 10, bottom: 30, onlyAdded: true)));
      }
      expect(core.renders, hasLength(2));
      await tester.pump();
    });

    testWidgets('changed ink waits 250 ms after ten quick additions for one picture', (tester) async {
      final initial = _ink(1);
      presenter.update(seen([initial]));
      await tester.pump();
      presenter.update(seen([tile(1)]));
      for (var i = 0; i < 10; i++) {
        presenter.update(infinite([grown(1, 0, base: initial.base!.toInt(), after: i)], mark: mark(1, 0, 0),
            changed: const ChangedInk(left: 0, top: 20, right: 10, bottom: 30, onlyAdded: true)));
        await tester.pump(const Duration(milliseconds: 20));
      }
      await tester.pump(const Duration(milliseconds: 229));
      expect(core.renders, hasLength(1));
      await tester.pump(const Duration(milliseconds: 1));
      expect(core.renders, hasLength(2));
    });

    for (final (name, wait, view) in [
      ('250 ms after the edit', 250, (int step) => mark(1, step * 0.5, 0)),
      ('at once when ink comes in past an edge', 16, (int step) => mark(1, step * 10.0, 0)),
      ('at once when zoomed far', 16, (int step) => mark(1.0 + step * 2, 0, 0)),
    ]) {
      testWidgets('changed ink asks for a picture $name while the view keeps moving', (tester) async {
        FrameOut frame(InkMark at, {bool send = false, ChangedInk? changed}) {
          VisibleTile placed(int id, double x) => tile(id,
              x: at.x + x * at.scale, y: at.y + 40 * at.scale, scale: at.scale, mesh: send ? square(0, 0, 10, 10) : null);
          return infinite([if (send) placed(1, 40), placed(2, 60), placed(3, -5)], mark: at, changed: changed);
        }
        presenter.update(frame(mark(1, 0, 0), send: true));
        await tester.pump();
        core.answer = null;
        presenter.update(frame(mark(1, 0, 0), changed: const ChangedInk(left: 40, top: 40, right: 50, bottom: 50, onlyAdded: false)));
        expect(texture.patch, isNotNull);
        expect(core.renders, hasLength(1));
        for (var step = 1; step * 10 <= wait + 10; step++) {
          await tester.pump(const Duration(milliseconds: 10));
          presenter.update(frame(view(step)));
        }
        expect(core.renders, hasLength(2));
        presenter.dispose();
      });
    }

    test('added ink moves with the image and never reaches past its part of the screen', () async {
      await settle(seen([_ink(1), _ink(2, x: 90)]));
      presenter.update(seen([tile(1), grown(2, 90)]));
      final panned = seen([tile(1, x: -30), tile(2, x: 60)], x: -30);
      presenter.update(panned);
      expect(await above(panned, const [(65, 25), (95, 25)]), [true, false]);
      expect(texture.kept, const ui.Rect.fromLTRB(0, 0, 69, 50));
      expect((await above(panned, const [(68, 25), (69, 25)])), [true, false]);
    });

    test('taken away ink stays until the next image, and a long erase shows images as it goes', () async {
      await settle(seen([_ink(1), _ink(2, x: 40)]));
      final shown = <int>{};
      for (var step = 0; step < 5; step++) {
        final frame = seen([tile(1), _ink(2, x: 40)]);
        presenter.update(frame);
        shown.add(((texture.layer! as IgnorePointer).child! as Texture).textureId);
        expect((texture.covering, texture.exactCovering), (true, false));
        expect(await behind(frame, const [(5, 5), (45, 5)]), [false, false]);
        core.finish(core.renders.last);
        await pumpEventQueue();
      }
      expect(shown, hasLength(3), reason: 'each finished image is shown though the ink changed again');
      final still = seen([tile(1), tile(2, x: 40)]);
      presenter.update(still);
      expect(texture.exactCovering, isTrue);
      presenter.update(seen([tile(1)]));
      expect((texture.covering, texture.exactCovering), (true, false), reason: 'a tile that lost all its ink');
    });

    test('a zoom of any size stretches the image and asks for a sharp one at once', () async {
      for (final (scale, kept) in [(3.0, null), (0.3, const ui.Rect.fromLTRB(0, 0, 29, 14))]) {
        await settle(seen([_ink(1), _ink(2, x: 95)]));
        final renders = core.renders.length;
        presenter.update(seen([tile(1, scale: scale), if (scale < 1) tile(2, x: 95 * scale, scale: scale)], scale: scale));
        expect((texture.covering, texture.kept), (true, kept), reason: 'at $scale');
        final clip = (texture.layer! as IgnorePointer).child! as ClipRect;
        expect((clip.child! as Transform).transform.storage[0], closeTo(scale, 1e-9));
        expect(core.renders, hasLength(renders + 1));
        core.finish(core.renders.last);
        await pumpEventQueue();
      }
    });

    test('a zoom that only leaves out a tile with no stroke in view waits for the next image', () async {
      await settle(seen([_ink(1, x: 45, y: 20), tile(2, mesh: spread(0, 0, right: 100, bottom: 50))]));
      final renders = core.renders.length;
      presenter.update(seen([tile(1, x: 43.5, y: 18.5, scale: 1.3)], scale: 1.3, x: -15, y: -7.5));
      expect((texture.covering, texture.kept), (true, null));
      expect(core.renders, hasLength(renders));
    });

    VisibleTile numbered(int id, {required int generation, required int base, double x = 0, bool changed = true, int? after}) {
      final whole = _ink(id, x: x), added = after == null ? null : grown(id, x);
      return VisibleTile(id: whole.id, transform: whole.transform, changedMesh: changed ? whole.changedMesh : null,
          changedStyles: changed ? whole.changedStyles : null, bounds: whole.bounds, contentGeneration: BigInt.from(generation),
          base: BigInt.from(base), addedMesh: added?.addedMesh, addedStyles: added?.addedStyles, addedAfter: after);
    }

    for (final (what, changed) in [
      ('written', () => numbered(1, generation: 2, base: 1, after: 1)),
      ('erased', () => numbered(1, generation: 2, base: 2)),
    ]) {
      for (final moreInk in [false, true]) {
        test('undoing ink just $what throws away the image under way${moreInk ? ', also when the tile changes once more' : ''}', () async {
          await settle(seen([numbered(1, generation: 1, base: 1)]));
          final before = transport.presented.length;
          presenter.update(seen([changed()]));
          final late = core.renders.last;
          presenter.update(seen([numbered(1, generation: 1, base: 3)]));
          expect((texture.exactCovering, texture.added.length), (true, 0), reason: 'the image holds this very ink');
          if (moreInk) presenter.update(seen([numbered(1, generation: 4, base: 4)]));
          core.finish(late);
          await pumpEventQueue();
          expect((transport.presented.length, core.discarded.length), (before, 1));
          expect(texture.covering, isTrue);
        });
      }
    }

    VisibleTile first(double x) => numbered(1, generation: 1, base: 1, x: x, changed: false);
    for (final (what, id, written, erased) in [
      ('other ink', 1, () => [numbered(1, generation: 2, base: 1, x: 3, after: 1)], () => [numbered(1, generation: 3, base: 3, x: 6)]),
      ('it', 2, () => [first(3), numbered(2, generation: 2, base: 7, x: 3, after: 0)], () => [first(6)]),
    ]) {
      test('a new stroke outlives erasing $what and an undo while an image without the erased ink is under way', () async {
        await settle(seen([numbered(1, generation: 1, base: 1)]));
        presenter.update(seen([first(3)], x: 3));
        final moved = core.renders.last;
        presenter.update(seen(written(), x: 3));
        presenter.update(seen(erased(), x: 6));
        core.finish(moved);
        await pumpEventQueue();
        presenter.update(seen(erased(), x: 6));
        final late = core.renders.last, before = transport.presented.length;
        expect(late, isNot(moved));
        final undone = seen([if (id == 2) first(6), numbered(id, generation: 2, base: 9, x: 6)], x: 6);
        presenter.update(undone);
        expect(await above(undone, const [(11, 25)]), [true]);
        core.finish(late);
        await pumpEventQueue();
        presenter.update(undone);
        expect(transport.presented, hasLength(before));
        expect(await above(undone, const [(11, 25)]), [true]);
      });
    }

    test('undoing the last of two quick strokes takes it away at once, and the image under way does not bring it back', () async {
      await settle(seen([numbered(1, generation: 1, base: 1)]));
      presenter.update(seen([first(3)], x: 3));
      final moved = core.renders.last;
      for (final generation in [2, 3]) {
        presenter.update(seen([numbered(1, generation: generation, base: 1, x: 3, after: generation - 1)], x: 3));
      }
      core.finish(moved);
      await pumpEventQueue();
      presenter.update(seen([numbered(1, generation: 3, base: 1, x: 3)], x: 3));
      expect(texture.added, hasLength(2));
      final late = core.renders.last, before = transport.presented.length;
      final undone = seen([numbered(1, generation: 2, base: 4, x: 3)], x: 3);
      presenter.update(undone);
      expect((texture.covering, texture.added.length), (true, 1));
      core.finish(late);
      await pumpEventQueue();
      presenter.update(undone);
      expect((transport.presented.length, texture.added.length), (before, 1));
    });

    for (final (what, written, left) in [
      ('taken back with its new tile', () => [tile(1), grown(2, 40, base: 7)], () => [tile(1, x: 3)]),
      ('in a tile whose other ink was never sent', () => [tile(1)], () => [tile(1, x: 3), grown(2, 43, base: 8, after: 3)]),
    ]) {
      testWidgets('an image counts as old with ink $what', (tester) async {
        presenter.update(seen([_ink(1)]));
        await tester.pump();
        presenter.update(seen([tile(1)]));
        core.answer = null;
        presenter.update(seen(written()));
        presenter.update(seen(left(), x: 3));
        expect(texture.covering, isTrue);
        await tester.pump(texture.staleLimit);
        presenter.update(seen(left(), x: 3));
        expect((texture.covering, texture.lastMotionRejectReason), (false, 'picture_too_late'));
        presenter.dispose();
        await tester.pump(const Duration(seconds: 5));
      });
    }

    test('ink the painter left out does not come back when a new tile gets the same number', () async {
      await settle(seen([_ink(1)]));
      presenter.update(seen([tile(1), grown(2, 40, base: 7)]));
      presenter.update(seen([tile(1)], canvas: 2));
      expect(texture.covering, isFalse);
      presenter.update(seen([tile(1), grown(2, 40, base: 9)]));
      expect((texture.covering, texture.added.length), (true, 1));
    });

    for (final x in [0.0, 3.0]) {
      test('an image made while the painter drew holds the next erase too${x > 0 ? ' after a pan' : ''}', () async {
        core.answer = null;
        presenter.update(seen([_ink(1, x: 5)], x: 5));
        presenter.update(seen([tile(1, x: 5)], x: 5));
        core.finish(core.renders.single);
        await pumpEventQueue();
        presenter.update(seen([tile(1, x: 5 + x)], x: 5 + x));
        expect(texture.exactCovering, x == 0);
        presenter.update(seen([_ink(1, x: 5 + x)], x: 5 + x));
        expect((texture.covering, texture.lastMotionRejectReason), (true, 'no_shown'));
      });
    }

    test('an image that is behind only where the screen is too still comes up', () async {
      await settle(seen([_ink(1), _ink(2, x: 40)]));
      presenter.update(seen([tile(1), _ink(2, x: 40)]));
      final late = core.renders.last, before = transport.presented.length;
      presenter.update(seen([tile(1), tile(2, x: 40)]));
      presenter.update(seen([_ink(1), tile(2, x: 40)]));
      core.finish(late);
      await pumpEventQueue();
      expect(transport.presented, hasLength(before + 1));
    });

    for (final picture in [200, 1100, 3000]) {
      testWidgets('a long erase never waits for the painter when an image takes $picture ms', (tester) async {
        presenter.update(seen([_ink(1)]));
        await tester.pump();
        presenter.update(seen([tile(1)]));
        core.answer = null;
        final done = <_Render, Timer>{};
        final painted = <int>[];
        for (var now = 0; now < 9000; now += 100) {
          presenter.update(seen([_ink(1)]));
          if (!texture.covering) painted.add(now);
          for (final render in core.renders.skip(1)) {
            done[render] ??= Timer(Duration(milliseconds: picture), () => core.finish(render));
          }
          await tester.pump(const Duration(milliseconds: 100));
        }
        expect(painted, isEmpty);
        expect(transport.presented.length, greaterThan(9000 ~/ (picture + 200)));
        presenter.dispose();
        await tester.pump(const Duration(seconds: 5));
      });
    }

    test('a frame between two images still shows one', () async {
      await settle(seen([_ink(1)]));
      texture.motionRejectReasons.clear();
      transport.presentGate = Completer<void>();
      presenter.update(seen([grown(1, 0)]));
      core.finish(core.renders.last);
      await pumpEventQueue();
      expect(transport.presented, hasLength(2));
      presenter.update(seen([tile(1)]));
      expect(texture.covering, isTrue);
      transport.presentGate!.complete();
      await pumpEventQueue();
      final renders = core.renders.length;
      await pumpEventQueue();
      expect(core.renders, hasLength(renders), reason: 'no third image before a frame has used the second');
      presenter.update(seen([tile(1, x: 3)], x: 3));
      expect(texture.covering, isTrue);
      expect(texture.motionRejectReasons, isEmpty);
    });

    test('an image never brings back what the painter already replaced', () async {
      await settle(seen([_ink(1)]));
      presenter.update(seen([_ink(1)], canvas: 2));
      expect(texture.covering, isFalse, reason: 'ink of another canvas');
      presenter.update(seen([_ink(1)]));
      expect((texture.covering, texture.lastMotionRejectReason), (false, 'older_than_screen'));
    });

    test('a resized window keeps the image at its own size', () async {
      await settle(seen([_ink(1)]));
      texture.viewport = presenter.viewport = const ui.Size(140, 70);
      presenter.update(seen([tile(1, x: 20, y: 10)], x: 20, y: 10));
      expect(texture.covering, isTrue);
      final box = (((texture.layer! as IgnorePointer).child! as ClipRect).child! as Transform).child! as OverflowBox;
      expect((box.maxWidth, box.maxHeight, box.alignment), (100, 50, Alignment.topLeft));
      expect((core.renders.last.width, core.renders.last.height), (140, 70));
    });
  });

  group('pages on the image', () {
    const size = ui.Size(120, 120), first = [10.0, 5.0, 90.0, 55.0], second = [10.0, 60.0, 90.0, 110.0];
    const pen = 0xff1565c0, red = 0xffc62828, marker = 0xfff5c518;
    const night = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xff14161a, basePattern: PaperPattern.blank,
        spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: 0xff3a4150, imageCoverFit: true);
    late EmbedImages images;
    late VelloTexture texture;
    late FlutterPresenter presenter, painter;

    setUp(() async {
      final recorder = ui.PictureRecorder();
      ui.Canvas(recorder).drawColor(const ui.Color(0xff3aa06a), ui.BlendMode.src);
      final png = (await (await recorder.endRecording().toImage(8, 8)).toByteData(format: ui.ImageByteFormat.png))!;
      images = EmbedImages((_) => png.buffer.asUint8List());
      texture = await opened()
        ..viewport = size;
      presenter = FlutterPresenter(embeds: images, vello: DirectVelloTiles(Frames())..texture = texture)..viewport = size;
      painter = FlutterPresenter(embeds: images)..viewport = size;
    });

    tearDown(() {
      presenter.dispose();
      painter.dispose();
      images.dispose();
    });

    VisibleTile box(int id, double l, double t, double r, double b,
        {int color = pen, bool marks = false, double x = 0, double y = 0, bool send = true, double? then, BigInt? base}) {
      final key = BigInt.from(id);
      final whole = then == null ? square(l, t, r, b) : _both(square(l, t, r, b), square(l, then, r, then + 6));
      final added = then == null ? null : square(l, then, r, then + 6);
      StyleRun run(Mesh mesh) => StyleRun(color: color, isHighlighter: marks, indexStart: 0, indexCount: 0, outlineStart: 0,
          outlineCount: mesh.outlineCounts.length, outlinePointStart: 0, bounds: Float32List(4));
      final old = BigInt.one, now = then == null ? old : BigInt.two;
      return VisibleTile(id: key, transform: _at(x, y), changedMesh: send ? whole : null, changedStyles: send ? [run(whole)] : null,
          bounds: Float32List(4), base: base ?? (send && then != null ? old : now), addedMesh: send ? added : null,
          addedStyles: send && added != null ? [run(added)] : null, addedAfter: 0);
    }

    void outlines(ui.Canvas canvas, _Render render, int? page, {required bool marks}) {
      final sent = {for (final call in core.renders) if (call.target == render.target && call.generation <= render.generation) for (final tile in call.changed) tile.id: tile};
      for (final placement in render.placements.where((placement) => placement.page == page)) {
        final tile = sent[placement.tile]!;
        canvas
          ..save()
          ..translate(placement.dx, placement.dy)
          ..scale(placement.scale);
        for (final run in tile.runs) {
          if (run.tint != null && !marks) continue;
          var at = run.outlinePointStart;
          final path = ui.Path();
          for (final count in tile.counts.skip(run.outlineStart).take(run.outlineCount)) {
            path.addPolygon([for (var i = at; i < at + count * 2; i += 2) ui.Offset(tile.points[i], tile.points[i + 1])], true);
            at += count * 2;
          }
          canvas.drawPath(path, ui.Paint()
            ..color = ui.Color(run.color)
            ..blendMode = switch (run.tint) {
              VelloTint.darken => ui.BlendMode.darken,
              VelloTint.multiply => ui.BlendMode.multiply,
              _ => ui.BlendMode.srcOver,
            });
        }
        canvas.restore();
      }
    }

    void image(ui.Canvas canvas, _Render render) {
      final sheets = [for (final page in render.picture.pages) ui.Rect.fromLTRB(page.left, page.top, page.right, page.bottom)];
      outlines(canvas, render, null, marks: false);
      for (var page = 0; page < sheets.length; page++) {
        canvas.save();
        for (final sheet in sheets) {
          canvas.clipRect(sheet, clipOp: ui.ClipOp.difference);
        }
        canvas.saveLayer(null, ui.Paint()..color = const ui.Color(0xffffffff).withValues(alpha: 0.32));
        outlines(canvas, render, page, marks: true);
        canvas
          ..restore()
          ..restore()
          ..save()
          ..clipRect(sheets[page]);
        outlines(canvas, render, page, marks: false);
        canvas.restore();
      }
    }

    Future<ByteData> screen(FlutterPresenter from, FrameOut frame, {Set<int> live = const {}}) async {
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder)..clipRect(ui.Offset.zero & size);
      from.vello == null ? from.paintExportScreen(canvas, frame, pixelRatio: 1) : from.paint(canvas, frame, pixelRatio: 1);
      for (final id in live) {
        canvas
          ..save()
          ..clipRRect(frame.pinned.firstWhere((embed) => embed.id == id).card(size))
          ..drawColor(const ui.Color(0xff8040a0), ui.BlendMode.src);
        from.paintOnPage(canvas, frame.pinned, id);
        canvas.restore();
      }
      if (from.leftOver) from.paintOver(canvas);
      if (from.vello case final DirectVelloTiles tiles when tiles.usedInLastPaint) {
        _Render shown(int target) => core.renders.lastWhere((call) =>
            call.target == target && transport.presented.any((frame) => frame.generation == call.generation));
        if (texture.layer != null) {
          canvas.save();
          var layer = (texture.layer! as IgnorePointer).child;
          while (layer is ClipPath) {
            canvas.clipPath(layer.clipper!.getClip(size), doAntiAlias: layer.clipBehavior != Clip.hardEdge);
            layer = layer.child;
          }
          if (texture.kept case final kept?) canvas.clipRect(kept);
          if (texture.moved case final moved?) canvas.transform(moved.storage);
          image(canvas, shown(7));
          canvas.restore();
        }
        void layer(void Function(ui.Canvas) paint) {
          final recorder = ui.PictureRecorder();
          paint(ui.Canvas(recorder));
          canvas.drawPicture(recorder.endRecording());
        }

        if (from.leftBetween) layer(from.paintBetween);
        if (texture.showsFloating) image(canvas, shown(8));
        if (from.leftAbove) layer(from.paintAbove);
      }
      final shot = await recorder.endRecording().toImage(size.width.toInt(), size.height.toInt());
      final bytes = (await shot.toByteData())!;
      shot.dispose();
      return bytes;
    }

    Future<void> looksPainted(FrameOut frame, String what, {Set<int> live = const {}, int within = 4}) async {
      expect(texture.covering, isTrue, reason: '$what: the image stays (${texture.lastMotionRejectReason})');
      final shown = await screen(presenter, frame, live: live);
      expect((presenter.vello! as DirectVelloTiles).usedInLastPaint, isTrue, reason: '$what: the image is used');
      painter.livePages = live;
      final wanted = await screen(painter, frame, live: live);
      final off = [
        for (var i = 0; i < shown.lengthInBytes; i += 4)
          if ([for (var c = i; c < i + 3; c++) (shown.getUint8(c) - wanted.getUint8(c)).abs()].reduce(math.max) case final by when by > within)
            '(${i ~/ 4 % 120}, ${i ~/ 480}) ${(shown.getUint32(i) >>> 8).toRadixString(16)} for ${(wanted.getUint32(i) >>> 8).toRadixString(16)}',
      ];
      expect(off.length, 0, reason: '$what is off at ${off.take(4)} … ${off.reversed.take(4)}');
    }

    void both(FrameOut frame) {
      presenter.update(frame);
      painter.update(frame);
    }

    Future<void> settled(FrameOut Function({bool send}) of) async {
      both(of(send: true));
      await pumpEventQueue();
      final still = of(send: false);
      both(still);
      while (still.pinned.any((embed) => !embed.fullLength && images.lookup(embed.assetId, 12, 1) == null)) {
        await Future<void>.delayed(const Duration(milliseconds: 2));
      }
    }

    for (final pages in [false, true]) {
      for (final undo in [false, true]) {
        test('changed ink shows ${undo ? 'undo' : 'erase'} immediately on ${pages ? 'two pages' : 'dark paper'}', () async {
          FrameOut frame({bool send = false, bool edit = false, double x = 0}) {
            final tiles = [
              box(1, 15, 20, 45, 28, x: x, send: send),
              if (!edit || !undo)
                box(2, 21, 17, edit ? 25 : 33, 31, marks: true, color: marker, x: x, send: send || edit && x == 0,
                    base: edit ? BigInt.two : BigInt.one),
            ];
            final other = [box(3, 20, 70, 40, 80, x: x, send: send)];
            final change = edit && x == 0 ? const ChangedInk(left: 21, top: 17, right: 33, bottom: 31, onlyAdded: false) : null;
            final view = mark(1, x, 0);
            return pages ? paged([
              page(1, [10 + x, 5, 90 + x, 55], tiles, paper: night),
              page(2, [10 + x, 60, 90 + x, 110], other),
            ], mark: view, changed: change) : infinite([...tiles, ...other], paper: night, mark: view, changed: change);
          }
          await settled(frame);
          core.answer = null;
          final edited = frame(edit: true);
          both(edited);
          await looksPainted(edited, 'first frame');
          final moved = frame(edit: true, x: 7);
          both(moved);
          await looksPainted(moved, 'moved');
        });
      }
    }

    test('changed ink joins distant edits even when the first frame was never painted', () async {
      FrameOut frame({bool send = false, int step = 0}) => infinite([
        if (step < 1) box(1, 10, 10, 20, 20, send: send),
        if (step < 2) box(2, 80, 80, 90, 90, send: send),
        box(3, 50, 50, 55, 55, send: send),
      ], mark: mark(1, 0, 0), changed: switch (step) {
        1 => const ChangedInk(left: 10, top: 10, right: 20, bottom: 20, onlyAdded: false),
        2 => const ChangedInk(left: 80, top: 80, right: 90, bottom: 90, onlyAdded: false),
        _ => null,
      });
      await settled(frame);
      core.answer = null;
      final before = await screen(presenter, frame());
      both(frame(step: 1));
      expect(core.renders, hasLength(1));
      both(frame(step: 2));
      expect(core.renders, hasLength(2));
      expect((await screen(presenter, frame(step: 2))).buffer.asUint8List(), before.buffer.asUint8List());
    });

    test('ink past an edge is faint beside the page, and the edge line lies over ink', () async {
      FrameOut frame({bool send = false}) => paged([
        page(1, first, [box(1, 70, 20, 100, 30, send: send), box(2, 20, 50, 30, 58, color: red, send: send)], overflow: true),
        page(2, second, [box(3, 20, 57, 40, 70, send: send)], overflow: true),
      ]);
      await settled(frame);
      await looksPainted(frame(), 'ink past an edge');
    });

    for (final (name, card) in [('', [70.0, 30.0, 28.0, 40.0]), (' that ends between pixels', [70.4, 30.4, 28.2, 40.1])]) {
      test('a card past an edge$name keeps the ink of both pages that lies on it', () async {
        FrameOut frame({bool send = false}) => paged([
          page(1, first, [box(1, 75, 45, 94, 57, send: send)], images: [pinned(1, 5, card)], overflow: true),
          page(2, second, [box(2, 80, 50, 96, 75, color: red, send: send)], overflow: true),
        ]);
        await settled(frame);
        await looksPainted(frame(), 'a card past an edge');
      });
    }

    for (final grabbed in [false, true]) {
      test('ink ${grabbed ? 'picked up from' : 'erased on'} a card past an edge leaves all of the card at once', () async {
        FrameOut frame({bool send = false, bool gone = false, Mesh? mesh}) => paged([
          page(1, first, [
            gone ? box(1, 20, 10, 30, 14, send: send, base: BigInt.two) : box(1, 75, 45, 96, 50, send: send),
            box(2, 75, 55, 96, 60, color: red, send: send && !gone),
          ], images: [pinned(1, 5, [70, 30, 28, 40])], overflow: true),
        ], view: 1, selection: grabbed
            ? selected(mesh: mesh, bounds: [75, 45, 96, 50], pivot: gone ? [85, 47] : [], dy: gone ? -20 : 0)
            : null);
        await settled(frame);
        both(frame());
        expect(texture.exactCovering, isTrue);
        final before = await screen(presenter, frame());
        core.answer = null;
        both(frame(send: true, gone: true, mesh: grabbed ? square(75, 45, 96, 50) : null));
        expect((texture.covering, texture.exactCovering, texture.holdsScreen), (true, false, grabbed));
        final held = await screen(presenter, frame(gone: true)), after = await screen(painter, frame(gone: true));
        int apart(ByteData a, ByteData b, int x) => [
          for (var c = (47 * 120 + x) * 4, i = 0; i < 3; i++) (a.getUint8(c + i) - b.getUint8(c + i)).abs(),
        ].reduce(math.max);
        expect(apart(held, before, 80), 0, reason: 'the old image stays on the page');
        expect(apart(before, after, 93), greaterThan(20), reason: 'the ink shows past the edge');
        expect(apart(held, before, 93), lessThan(apart(held, after, 93)), reason: 'and so it stays past the edge');
        if (grabbed) return;
        core.finish(core.renders.last);
        await pumpEventQueue();
        both(frame(gone: true));
        expect(texture.exactCovering, isTrue);
        await looksPainted(frame(gone: true), 'the next image');
      });
    }

    test('highlighters keep to their page on light and dark paper', () async {
      FrameOut frame({bool send = false}) => paged([
        page(1, first, [box(1, 70, 20, 100, 30, color: marker, marks: true, send: send)], overflow: true),
        page(2, second, [
          box(2, 70, 70, 100, 80, color: marker, marks: true, send: send),
          box(3, 20, 70, 30, 80, color: 0xffe8eaf0, send: send),
        ], overflow: true, paper: night),
      ]);
      await settled(frame);
      await looksPainted(frame(), 'highlighters');
    });

    for (final raised in [false, true]) {
      test('a full PDF between photos and ink on the ${raised ? 'raised' : 'base'} pass', () async {
        images.paintColumn = (canvas, id, rect, viewport, ratio) =>
            canvas.drawRect(rect, ui.Paint()..color = const ui.Color(0xff8040a0));
        EmbedFrame item(int id, List<double> at, {bool book = false}) => EmbedFrame(
            id: id, assetId: book ? 0 : 5, name: '', rect: Float64List.fromList(at), kind: book ? EmbedKind.pdf : EmbedKind.image,
            textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: book, seeThrough: false,
            inkFrom: raised && id > 1 ? 1 : null);
        FrameOut frame({bool send = false}) => infinite([
          box(1, 16, 20, 70, 26, send: send),
          box(2, 30, 34, 80, 40, color: red, send: send),
        ], images: [
          item(1, [10, 45, 36, 26]),
          item(2, [20, -100000, 60, 200000], book: true),
          item(3, [54, 45, 40, 26]),
        ], mark: mark(1, 0, 0));
        await settled(frame);
        final shown = await screen(presenter, frame());
        int at(int x, int y) => shown.getUint32((y * 120 + x) * 4) >>> 8;
        expect(at(40, 23), raised ? 0x8040a0 : pen & 0xffffff);
        expect(at(40, 37), red & 0xffffff);
        expect(at(36, 60), 0x8040a0);
        expect(at(64, 60), 0x3aa06a);
        await looksPainted(frame(), 'full PDF');
      });
    }

    test('ink lies on a live website past an edge', () async {
      presenter.livePages = {1};
      FrameOut frame({bool send = false}) => paged([
        page(1, first, [box(1, 60, 46, 97, 50, send: send), box(2, 86, 40, 97, 44, color: marker, marks: true, send: send)],
            images: [pinned(1, 5, [70, 30, 28, 22])], overflow: true),
        page(2, second, [box(3, 20, 70, 30, 80, send: send)]),
      ]);
      await settled(frame);
      await looksPainted(frame(), 'a live website', live: {1}, within: 8);
    });

    for (final pages in [false, true]) {
      test('a raised live page on ${pages ? 'a page' : 'an endless canvas'} hides older ink and photos and shows later ink', () async {
        EmbedFrame raised(int id, List<double> at, int from) => EmbedFrame(id: id, assetId: 5, name: '', rect: Float64List.fromList(at), kind: EmbedKind.image,
            textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: false, seeThrough: false, inkFrom: from);
        FrameOut frame({bool send = false}) {
          final tiles = [box(1, 16, 20, 70, 26, send: send), box(2, 30, 34, 80, 40, color: red, send: send)];
          final cards = [raised(2, [20, 16, 24, 30], 1), raised(1, [36, 14, 28, 32], 1)];
          return pages
              ? paged([page(1, [10, 5, 90, 55], tiles, images: cards)], view: 1)
              : infinite(tiles, images: cards, mark: mark(1, 0, 0));
        }

        presenter.livePages = {1};
        await settled(frame);
        final shown = await screen(presenter, frame(), live: {1});
        int at(int x, int y) => shown.getUint32((y * 120 + x) * 4) >>> 8;
        expect(at(50, 23), 0x8040a0, reason: 'older ink stays under the live page');
        expect(at(40, 30), 0x8040a0, reason: 'so does the lower photo');
        expect(at(50, 37), red & 0xffffff, reason: 'later ink lies on the live page');
        expect(at(68, 23), isNot(0x8040a0));
        await looksPainted(frame(), 'a raised live page', live: {1}, within: 8);
      });
    }

    for (final card in [false, true]) {
      test('while writing over an edge${card ? ' and a card' : ''}, each stroke shows once and keeps to its page', () async {
        final pictures = [if (card) pinned(1, 5, [70, 30, 28, 40])];
        FrameOut frame({bool send = false, Mesh? live, double? then}) => paged([
          page(1, first, [box(1, 80, 10, 96, 20, send: send || then != null, then: then)], images: pictures, live: live, overflow: true),
          page(2, second, [box(2, 20, 57, 40, 70, color: red, send: send)], overflow: true),
        ]);
        await settled(frame);
        core.answer = null;
        final writing = frame(live: square(78, 32, 95, 38));
        both(writing);
        await looksPainted(writing, 'the live stroke');
        final written = frame(then: 32);
        both(written);
        await looksPainted(written, 'the new stroke');
        core.finish(core.renders.last);
        await pumpEventQueue();
        final after = FrameOut(mark: written.mark, floatingEmbeds: const [], pinnedEmbeds: const [], tiles: const [],
            activeMesh: triangles([]), spaceKind: SpaceKind.pages, activePageIndex: 0, pageCount: 2, pages: [
          page(1, first, [VisibleTile(id: BigInt.one, transform: _at(0, 0), bounds: Float32List(4), base: BigInt.two)],
              images: pictures, overflow: true),
          written.pages.last,
        ]);
        both(after);
        expect(texture.exactCovering, isTrue);
        await looksPainted(after, 'the next image');
      });
    }

    test('scrolled ink fills the strip that comes in, page by page', () async {
      FrameOut frame({bool send = false, double y = 0}) => paged([
        page(1, [10, 5 + y, 90, 55 + y], [box(1, 70, 20, 100, 30, y: y, send: send), box(2, 20, 50, 30, 58, y: y, color: red, send: send)],
            overflow: true),
        page(2, [10, 60 + y, 90, 110 + y], [box(3, 20, 57, 40, 135, y: y, send: send), box(4, 60, 112, 80, 140, y: y, color: marker, marks: true, send: send)],
            overflow: true, paper: night),
      ], mark: mark(1, 0, y));
      await settled(frame);
      core.answer = null;
      final scrolled = frame(y: -20);
      both(scrolled);
      expect(texture.kept, isNotNull);
      await looksPainted(scrolled, 'a scrolled page');
    });

    test('dragged ink lies over the edge lines', () async {
      FrameOut frame({bool send = false, SelectionOut? selection}) => paged([
        page(1, first, [box(1, 70, 20, 100, 30, send: send)], overflow: true),
        page(2, second, [box(2, 20, 57, 40, 70, color: red, send: send)], overflow: true),
      ], selection: selection);
      await settled(frame);
      SelectionOut drag({Mesh? mesh}) =>
          selected(mesh: mesh, bounds: [50, 35, 70, 65], pivot: [0, 0]);
      for (var i = 0; i < 4; i++) {
        both(frame(selection: drag(mesh: i == 0 ? square(50, 35, 70, 65) : null)));
        await pumpEventQueue();
      }
      expect(texture.showsFloating, isTrue);
      await looksPainted(frame(selection: drag()), 'dragged ink');
    });

    for (final width in [375.0, 768.0, 1280.0]) {
      test('changed ink survives a real undo at width $width', () async {
        final view = ui.Size(width, 720);
        presenter.viewport = view;
        rust.loadScene(seed: BigInt.zero, strokes: 0);
        FrameOut read() => rust.frame(width: width, height: view.height, frameIntervalUs: BigInt.from(16000));
        read();
        for (final i in [1, 2]) {
          final id = BigInt.from(i), time = BigInt.from(i * 100000);
          rust.pointerDown(id: id, x: 100, y: i * 100.0, pressure: 0.5, tUs: time);
          rust.pointerMove(id: id, x: 140, y: i * 100.0, pressure: 0.5, tUs: time + BigInt.from(8000));
          rust.pointerUp(id: id, tUs: time + BigInt.from(16000));
        }
        presenter.update(read());
        await pumpEventQueue();
        presenter.update(read());
        expect(texture.exactCovering, isTrue);
        core.answer = null;
        rust.undo();
        final undone = read();
        expect(undone.changed?.onlyAdded, isFalse);
        presenter.update(undone);
        expect(texture.layer, isA<IgnorePointer>().having((layer) => layer.child, 'clip', isA<ClipPath>()));
      });
    }

    test('no image of the pages before shows once a page with ink has come or gone at the end', () async {
      const view = ui.Size(800, 600);
      final sheets = await opened()
        ..viewport = view;
      final shown = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = sheets,
          onRetainedAcks: (acks) => rust.acknowledgeRetainedTiles(acks: acks))..viewport = view;
      addTearDown(shown.dispose);
      rust.loadScene(seed: BigInt.zero, strokes: 0);
      rust.newConfiguredCanvas(config: const NewCanvasConfig(spaceKind: SpaceKind.pages, pageWidthMm: 100, pageHeightMm: 60,
          infiniteZoom: true, defaultPaper: white, cover: CoverSpecOut(hasCover: false, showTitle: false), assets: []));
      rust.acknowledgeRetainedTiles(acks: const []);
      void show() => shown.update(rust.frame(width: view.width, height: view.height, frameIntervalUs: BigInt.from(16000)));
      Future<void> settle() async {
        core.answer = (_) => VelloDirectStatus.ready;
        show();
        for (var i = 0; i < 100 && !sheets.exactCovering; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
          show();
        }
        expect(sheets.exactCovering, isTrue);
      }

      show();
      rust.pointerDown(id: BigInt.one, x: 380, y: 285, pressure: 0.5, tUs: BigInt.from(100000));
      rust.pointerMove(id: BigInt.one, x: 420, y: 285, pressure: 0.5, tUs: BigInt.from(108000));
      rust.pointerUp(id: BigInt.one, tUs: BigInt.from(116000));
      await settle();
      for (final (what, act, stays) in <(String, void Function(), bool)>[
        ('an empty page added', () => rust.addPage(afterActive: false), true),
        ('the empty page deleted', () => rust.deletePage(index: 1), false),
        ('the page with ink copied', () => rust.duplicatePage(index: 0), false),
        ('the copy undone', rust.undo, false),
        ('the copy back', rust.redo, false),
        ('the copy deleted', () => rust.deletePage(index: 1), false),
        ('the deleted copy back', rust.undo, false),
      ]) {
        rust.home();
        await settle();
        core.answer = null;
        rust.zoomAt(x: 400, y: 300, factor: 0.9);
        show();
        await Future<void>.delayed(sheets.motionSettleDelay * 1.5);
        final late = core.renders.last, before = transport.presented.length;
        expect(late.done.isCompleted, isFalse, reason: 'an image is under way before: $what');
        act();
        rust.home();
        rust.zoomAt(x: 400, y: 300, factor: 0.9);
        show();
        expect(sheets.covering, stays, reason: what);
        core.finish(late);
        await pumpEventQueue();
        show();
        expect(sheets.covering, stays, reason: '$what, with the image that was under way');
        if (!stays) expect(transport.presented, hasLength(before), reason: what);
        for (final render in core.renders.where((render) => !render.done.isCompleted)) {
          core.finish(render);
        }
      }
    });

    test('a page with nothing past its edge opens no faint layer', () {
      FrameOut frame({bool send = false, Mesh? live, bool past = false}) => paged([
        page(1, first, [box(1, 20, 20, past ? 100 : 40, 30, send: send)], live: live, overflow: true),
      ]);
      for (final (past, live, wanted) in [(false, null, 0), (false, square(30, 30, 40, 40), 0), (true, null, 1), (false, square(80, 30, 99, 40), 1)]) {
        final sent = frame(send: true, live: live, past: past), before = painter.debugFaintLayers;
        painter.update(sent);
        painter.paintExportScreen(ui.Canvas(ui.PictureRecorder()), sent, pixelRatio: 1);
        expect(painter.debugFaintLayers - before, wanted, reason: 'ink past the edge: $past, live: ${live?.outlinePoints}');
      }
    });
  });

  testWidgets('an old image leaves when no next one comes, also on a still canvas', (tester) async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await tester.pump();
    texture.show([tile(1)], 1);
    core.answer = null;
    texture.show([_ink(1)], 1);
    expect((texture.covering, texture.exactCovering), (true, false));
    final asked = changes;
    await tester.pump(texture.staleLimit);
    expect(changes, asked + 1, reason: 'nothing else draws a still canvas');
    texture.show([tile(1)], 1);
    expect((texture.covering, texture.lastMotionRejectReason), (false, 'picture_too_late'));
    core.finish(core.renders.last);
    await tester.pump();
    texture.show([tile(1)], 1);
    expect(texture.exactCovering, isTrue);
    await texture.dispose();
  });

  group('selection drags', () {
    const paper = 0xffffffff, clear = 0;
    late VelloTexture texture;
    late FlutterPresenter presenter;

    Future<List<int>> colors(void Function(ui.Canvas) paint, List<(int, int)> at) async {
      final recorder = ui.PictureRecorder();
      paint(ui.Canvas(recorder));
      final image = await recorder.endRecording().toImage(100, 50);
      final bytes = (await image.toByteData())!;
      image.dispose();
      return [for (final (x, y) in at) bytes.getUint32((y * 100 + x) * 4)];
    }

    List<(int, double, double, double, double)> placed(_Render render) => [
      for (final p in render.placements) (p.tile.toInt(), p.scale, p.angle, p.dx, p.dy),
    ];

    FrameOut drag({List<VisibleTile>? lifted, Mesh? mesh, double angle = 0, double dx = 20, double scale = 1,
            List<VisibleTile>? tiles, int? view, List<double> bounds = const [40, 10, 50, 20]}) =>
        infinite(tiles ?? [tile(1)], view: view, selection: selected(lifted: lifted, mesh: mesh, bounds: bounds,
            pivot: [45, 15], dx: dx, angle: angle, scale: scale));

    setUp(() async {
      texture = await opened();
      presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)..viewport = const ui.Size(100, 50);
      presenter.update(infinite([_ink(1), _ink(2, x: 40, y: 10)]));
      await pumpEventQueue();
    });

    tearDown(() => presenter.dispose());

    test('keep order only with a layer above and no live ink between', () {
      final selection = drag();
      expect(VelloTexture.keepsOrder(selection), isFalse);
      expect(VelloTexture.keepsOrder(selection, liveAbove: true), isTrue);
      final lasso = infinite([tile(1)], selection: selected(bounds: [0, 0, 1, 1], pivot: []),
          live: triangles([0, 0, 1, 0, 0, 1]));
      expect(VelloTexture.keepsOrder(lasso, liveAbove: true), isTrue, reason: 'a box without floating ink');
      final both = infinite([tile(1)], selection: drag().selection, live: triangles([0, 0, 1, 0, 0, 1]));
      expect(VelloTexture.keepsOrder(both, liveAbove: true), isFalse,
          reason: 'live ink would have to sit between committed and floating ink');
    });

    ui.Offset shownAt(Widget layer, ui.Offset p) {
      Widget? child = layer;
      while (child is IgnorePointer || child is ClipRect) {
        child = child is IgnorePointer ? child.child : (child as ClipRect).child;
      }
      if (child is! Transform) return p;
      final m = child.transform;
      return ui.Offset(m.entry(0, 0) * p.dx + m.entry(0, 1) * p.dy + m.entry(0, 3),
          m.entry(1, 0) * p.dx + m.entry(1, 1) * p.dy + m.entry(1, 3));
    }

    test('moving floating ink renders on its own target and shows at every frame\'s pose', () async {
      final lifting = drag(lifted: [tile(2, x: 40, y: 10)]);
      presenter.update(lifting);
      expect(texture.covering, isFalse, reason: 'the lifted tile left committed ink, so the old image is stale');
      final at = [(5, 5), (65, 15), (45, 15)];
      final first = await colors((c) => presenter.paint(c, lifting, pixelRatio: 1, selectionChrome: false), at);
      expect([first[0] != paper, first[1] != paper, first[2]], [true, true, paper],
          reason: 'the painter draws the frame a drag starts');
      await pumpEventQueue();
      expect(core.of(0).last.changed, isEmpty);
      expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)], reason: 'the lifted tile left committed ink');
      expect(core.of(0).last.keep, [BigInt.one, BigInt.two], reason: 'the committed target keeps the lifted ink');
      expect(core.of(1), isEmpty, reason: 'the floating target opened during the first frame');

      final moving = drag(dx: 20);
      presenter.update(moving);
      expect((texture.covering, texture.coversFloating), (true, false),
          reason: 'committed ink is on the texture while the floating ink waits for its first render');
      expect(texture.floatingLayer, isNull);
      expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1, selectionChrome: false), at), [paper, paper, paper]);
      final above = await colors(presenter.paintAbove, at);
      expect([above[0], above[1] != clear, above[2]], [clear, true, clear],
          reason: 'until then the painter draws the floating ink once, above the texture');
      await pumpEventQueue();
      expect(core.of(1).single.changed.map((t) => t.id), [BigInt.two], reason: 'the floating target gets the ink once');
      expect(placed(core.of(1).single), [(2, 1.0, 0.0, 60.0, 10.0)], reason: 'only floating ink, at the frame\'s pose');
      expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)], reason: 'committed ink renders without it');

      final draws = texture.floatingFrames;
      var drawnAt = 20.0;
      for (final (step, dx) in [(1, 23.0), (2, 26.5), (3, 30.0)]) {
        final pose = drag(dx: dx);
        presenter.update(pose);
        expect((texture.covering, texture.coversFloating, texture.floatingExact), (true, true, false),
            reason: 'step $step shows the last floating image moved to this frame\'s pose');
        final shown = shownAt(texture.floatingLayer!, ui.Offset(40 + drawnAt, 10));
        expect(shown.dx, closeTo(40 + dx, 0.5), reason: 'step $step places the ink where the drag holds it now');
        final shift = shown.dx - (40 + drawnAt);
        expect(shift, shift.roundToDouble(), reason: 'by whole pixels, so the shift needs no filtering');
        expect(shown.dy, closeTo(10, 1e-9));
        drawnAt = dx;
        expect(await colors((c) => presenter.paint(c, pose, pixelRatio: 1, selectionChrome: false), at), [paper, paper, paper],
            reason: 'the screen paint leaves committed and floating ink to the textures');
        expect(await colors(presenter.paintAbove, at), [clear, clear, clear], reason: 'only chrome goes above');
        await pumpEventQueue();
        expect(placed(core.of(1).last), [(2, 1.0, 0.0, 40 + dx, 10.0)], reason: 'the next image renders at this pose');
        expect(core.of(1).last.changed, isEmpty, reason: 'and reuses the ink the floating target holds');
      }
      expect(texture.floatingFrames - draws, 3);
      presenter.update(drag(dx: 30));
      expect(texture.floatingExact, isTrue, reason: 'a held pose shows its own image, untransformed');
      final export = await colors((c) => presenter.paint(c, drag(dx: 30), selectionChrome: false), [(5, 5), (75, 15), (45, 15)]);
      expect([export[0] != paper, export[1] != paper, export[2]], [true, true, paper],
          reason: 'the CPU reference includes every stroke where the drag holds it');

      final turning = drag(angle: math.pi / 2, dx: 30);
      presenter.update(turning);
      expect((texture.covering, texture.coversFloating), (true, true), reason: 'a turn reuses the image too');
      final corner = shownAt(texture.floatingLayer!, const ui.Offset(70, 10));
      expect([corner.dx, corner.dy], [closeTo(80, 1e-9), closeTo(10, 1e-9)],
          reason: 'the image turns about the pivot to this frame\'s angle');
      await pumpEventQueue();
      final turned = placed(core.of(1).last).single;
      expect(turned.$3, math.pi / 2);
      expect([turned.$4, turned.$5], [closeTo(80, 1e-9), closeTo(10, 1e-9)]);
      presenter.update(turning);
      expect(texture.floatingExact, isTrue);

      presenter.update(drag(dx: 30, scale: 2));
      expect(texture.coversFloating, isFalse, reason: 'an image scaled that far would blur, so the painter draws it');
      await pumpEventQueue();
      presenter.update(drag(dx: 30, scale: 2));
      expect(texture.floatingExact, isTrue, reason: 'until the image at that scale is ready');
    });

    test('while ink is stretched, the last image shows at the new stretch and mirrors, and never in another drag', () async {
      FrameOut pull(double x, double y, {int drag = 1, bool baked = true}) {
        final mesh = square(math.min(0, 10 * x), math.min(0, 10 * y), math.max(0, 10 * x), math.max(0, 10 * y));
        return infinite([tile(1)], selection: selected(mesh: baked ? mesh : null, bounds: [
          40 + math.min(0, 10 * x), 20 + math.min(0, 10 * y), 40 + math.max(0, 10 * x), 20 + math.max(0, 10 * y),
        ], pivot: [40, 20], stretch: Stretch(drag: drag, x: x, y: y)));
      }

      Future<void> held(double x, double y) async {
        for (var i = 0; i < 3; i++) {
          await pumpEventQueue();
          presenter.update(pull(x, y, baked: false));
        }
      }

      presenter.update(pull(1, 1));
      await held(1, 1);
      expect(texture.coversFloating, isTrue);
      var far = const ui.Offset(50, 30);
      for (final (x, y, corner) in const [
        (1.1, 1.0, ui.Offset(51, 30)),
        (1.1, 0.9, ui.Offset(51, 29)),
        (-1.1, 0.9, ui.Offset(29, 29)),
        (-1.1, -0.9, ui.Offset(29, 11)),
      ]) {
        final from = core.of(1).last.placements.single;
        final last = texture.floatingExact;
        presenter.update(pull(x, y));
        expect(texture.coversFloating, isTrue, reason: 'stretched by $x and $y');
        expect((last, texture.floatingExact), (true, false));
        expect((from.dx, from.dy), (40.0, 20.0));
        final shown = shownAt(texture.floatingLayer!, far);
        expect((shown - corner).distance, lessThan(1e-6), reason: 'the far corner at $x and $y');
        far = corner;
        await held(x, y);
        expect(texture.floatingExact, isTrue, reason: 'then an image of the ink as it is now');
      }
      presenter.update(pull(-2, -0.9));
      expect(texture.coversFloating, isFalse, reason: 'pulled that far at once, the painter draws it');
      await held(-2, -0.9);
      expect(texture.floatingExact, isTrue);
      presenter.update(pull(-2, -0.9, drag: 2));
      expect(texture.coversFloating, isFalse, reason: 'another drag never shows an image of this one');
    });

    test('an image holding all the floating ink follows a drag past the edge of the screen', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      presenter.update(drag());
      await pumpEventQueue();
      presenter.update(drag(dx: 21));
      await pumpEventQueue();
      for (final dx in [50.0, 51.0, 60.0, 51.0, 30.0]) {
        presenter.update(drag(dx: dx));
        expect(texture.coversFloating, isTrue, reason: 'at $dx');
        expect(shownAt(texture.floatingLayer!, const ui.Offset(61, 10)).dx, closeTo(40 + dx, 1e-9));
        await pumpEventQueue();
      }
      presenter.update(drag(dx: 30));
      expect(texture.floatingExact, isTrue, reason: 'back inside, the drag renders again');
    });

    test('ink grabbed partly past the edge of the screen still gets an image of all of it', () async {
      for (final (dx, scale, angle, drawnAt) in [
        (57.0, 1.0, 0.0, 88.0),
        (-45.0, 1.0, 0.0, 2.0),
        (55.0, 2.0, 0.0, 78.0),
        (57.0, 1.0, math.pi / 2, 98.0),
      ]) {
        presenter.update(infinite([_ink(1), _ink(2, x: 40, y: 10)], view: 1));
        await pumpEventQueue();
        presenter.update(infinite([tile(1), tile(2, x: 40, y: 10)], view: 1));
        for (final lifted in [[tile(2, x: 40, y: 10)], null, null]) {
          presenter.update(drag(lifted: lifted, dx: dx, scale: scale, angle: angle, view: 1));
          expect(texture.coversFloating, isTrue, reason: 'the last image or the new one holds the ink at $dx');
          await pumpEventQueue();
        }
        presenter.update(drag(dx: dx, scale: scale, angle: angle, view: 1));
        expect(texture.showsFloating, isTrue, reason: 'at $dx');
        final render = placed(core.of(1).last).single;
        expect(render.$4, closeTo(drawnAt, 1e-9), reason: 'drawn whole, two pixels inside the screen');
        final shown = shownAt(texture.floatingLayer!, ui.Offset(render.$4, render.$5));
        final corner = angle == 0 ? ui.Offset(45 + dx - 5 * scale, 15 - 5 * scale) : ui.Offset(50 + dx, 10);
        expect((shown - corner).distance, lessThan(1e-9), reason: 'and shown where the drag holds it');
        final renders = core.of(1).length;
        presenter.update(drag(dx: dx + 1, scale: scale, angle: angle, view: 1));
        await pumpEventQueue();
        expect(texture.showsFloating, isTrue);
        expect(core.of(1), hasLength(renders), reason: 'the image only moves while the ink reaches past the edge');
        presenter.update(infinite([_ink(1), _ink(2, x: 40, y: 10)], view: 2));
        await pumpEventQueue();
      }
    });

    test('a frame never shows a floating image of other ink, nor one the ink did not fit in', () async {
      const taller = [40.0, 0.0, 50.0, 60.0];
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)], dx: 50, bounds: taller));
      await pumpEventQueue();
      presenter.update(drag(dx: 50, bounds: taller));
      await pumpEventQueue();
      expect(placed(core.of(1).single).single.$4, 90);
      final cutOff = drag(dx: 51, bounds: taller);
      presenter.update(cutOff);
      expect(texture.coversFloating, isFalse, reason: 'an image drawn with the ink cut off is never shown');
      await colors((c) => presenter.paint(c, cutOff, pixelRatio: 1, selectionChrome: false), const []);
      final cut = await colors(presenter.paintAbove, [(95, 15)]);
      expect(cut.single != clear, isTrue, reason: 'the painter draws the floating ink instead');

      final other = drag(mesh: square(-5, -5, 5, 5), tiles: [tile(1), tile(2, x: 40, y: 10)]);
      presenter.update(other);
      expect(texture.coversFloating, isFalse, reason: 'another drag\'s ink never shows an older drag\'s image');
    });

    test('a release shows vectors until the texture holds the dropped ink, never both', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      presenter.update(drag());
      await pumpEventQueue();
      presenter.update(drag(dx: 22));
      expect(texture.coversFloating, isTrue);
      final dropped = infinite([tile(1), _ink(2, x: 62, y: 10)], selection: selected(bounds: [62, 10, 72, 20], pivot: []));
      presenter.update(dropped);
      expect((texture.covering, texture.coversFloating), (false, false));
      expect(texture.floatingLayer, isNull, reason: 'the floating image goes the frame the drag ends');
      final at = [(5, 5), (67, 15), (45, 15)];
      final vectors = await colors((c) => presenter.paint(c, dropped, pixelRatio: 1, selectionChrome: false), at);
      expect([vectors[0] != paper, vectors[1] != paper, vectors[2]], [true, true, paper],
          reason: 'no frame misses the dropped ink');
      expect(presenter.leftAbove, isFalse);
      await pumpEventQueue();
      expect(core.of(0).last.changed.map((t) => t.id), [BigInt.two]);
      expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0), (2, 1.0, 0.0, 62.0, 10.0)]);
      final settled = infinite([tile(1), tile(2, x: 62, y: 10)], selection: dropped.selection);
      presenter.update(settled);
      expect((texture.covering, texture.coversFloating), (true, false));
      expect(await colors((c) => presenter.paint(c, settled, pixelRatio: 1, selectionChrome: false), at), [paper, paper, paper]);
    });

    test('a cancelled drag shows the ink where it was, with no floating frame', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      presenter.update(drag());
      await pumpEventQueue();
      presenter.update(drag(dx: 24));
      expect(texture.coversFloating, isTrue);
      final cancelled = infinite([tile(1), _ink(2, x: 40, y: 10)], selection: selected(bounds: [40, 10, 50, 20], pivot: []));
      presenter.update(cancelled);
      expect((texture.covering, texture.coversFloating, texture.floatingLayer), (false, false, null));
      final at = [(5, 5), (45, 15), (65, 15)];
      final vectors = await colors((c) => presenter.paint(c, cancelled, pixelRatio: 1, selectionChrome: false), at);
      expect([vectors[0] != paper, vectors[1] != paper, vectors[2]], [true, true, paper],
          reason: 'the ink shows where it was, and nowhere else');
      await pumpEventQueue();
      expect(core.of(0).last.changed.map((t) => t.id), [BigInt.two]);
      expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0), (2, 1.0, 0.0, 40.0, 10.0)]);
      presenter.update(infinite([tile(1), tile(2, x: 40, y: 10)], selection: cancelled.selection));
      expect((texture.covering, texture.coversFloating), (true, false));
    });

    test('a floating mesh is sent once, and the painter draws new highlighter ink above', () async {
      final mesh = square(-5, -5, 5, 5);
      final tiles = [tile(1), tile(2, x: 40, y: 10)];
      presenter.update(drag(mesh: mesh, tiles: tiles));
      await pumpEventQueue();
      presenter.update(drag(tiles: tiles));
      await pumpEventQueue();
      expect(core.of(1).single.changed.map((t) => t.id), [VelloTiles.floatingId]);
      expect(placed(core.of(1).single), [(-2, 1.0, 0.0, 65.0, 15.0)]);
      presenter.update(drag(tiles: tiles));
      expect(texture.floatingExact, isTrue);
      presenter.update(drag(angle: 0.25, tiles: tiles));
      expect(texture.coversFloating, isTrue);
      await pumpEventQueue();
      expect(core.of(1).last.changed, isEmpty);
      expect(placed(core.of(1).last).single.$3, 0.25);

      final glow = SelectionOut(hasEmbed: false, hasInk: true, outline: Float32List(0),
          bounds: Float32List.fromList([40, 10, 50, 20]), mesh: mesh,
          styles: [StyleRun(color: 0xfff5c518, isHighlighter: true, indexStart: 0, indexCount: 0, outlineStart: 0,
              outlineCount: 1, outlinePointStart: 0, bounds: Float32List.fromList([-5, -5, 5, 5]))],
          pivot: Float32List.fromList([45, 15]), scale: 1, angle: 0, moved: Float32List.fromList([20, 0]));
      final highlighted = infinite(tiles, selection: glow);
      presenter.update(highlighted);
      expect((texture.covering, texture.coversFloating), (true, false));
      expect(await colors((c) => presenter.paint(c, highlighted, pixelRatio: 1, selectionChrome: false), [(65, 15), (5, 5)]),
          [paper, paper]);
      final above = await colors(presenter.paintAbove, [(65, 15), (5, 5)]);
      expect([above[0] != clear, above[1]], [true, clear], reason: 'it blends with the texture from the layer above');
    });

    for (final (name, color, tint) in [
      ('light', 0xffffffff, VelloTint.darken),
      ('dark', 0xff1c1c1e, VelloTint.normal),
    ]) {
      test('lifted highlighters are tinted for $name paper', () async {
        final spec = PaperSpecOut(pattern: PaperPattern.blank, paperColor: color, basePattern: PaperPattern.blank,
            spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: color, imageCoverFit: true);
        final from = drag(mesh: square(-5, -5, 5, 5)).selection!;
        final glow = SelectionOut(hasEmbed: false, hasInk: true, outline: from.outline, bounds: from.bounds, mesh: from.mesh,
            styles: _ink(9, color: 0xfff5c518, highlighter: true).changedStyles, pivot: from.pivot, scale: 1, angle: 0,
            moved: from.moved);
        presenter.update(infinite([tile(1)], paper: spec, selection: glow));
        await pumpEventQueue();
        presenter.update(infinite([tile(1)], paper: spec, selection: drag().selection));
        await pumpEventQueue();
        expect(core.of(1).single.changed.single.runs.single.tint, tint);
      });
    }

    Mesh rings(int contours, int points) => Mesh(
          vertices: Float32List(0),
          indices: Uint32List(0),
          outlinePoints: Float32List.fromList([
            for (var c = 0; c < contours; c++)
              for (var i = 0; i < points; i++) ...[
                5 * math.cos(2 * math.pi * i / points), 5 * math.sin(2 * math.pi * i / points),
              ],
          ]),
          outlineCounts: Uint32List.fromList(List.filled(contours, points)),
        );

    for (final (what, mesh, sizes) in [
      ('over 1,024 contours', () => square(-5, -5, 5, 5, copies: 2500), [1024, 1024, 452]),
      ('over 400,000 floats', () => rings(5, 50000), [4, 1]),
    ]) {
      test('a floating mesh $what stays on the textures in pieces', () async {
        final tiles = [tile(1), tile(2, x: 40, y: 10)];
        final whole = mesh();
        presenter.update(drag(mesh: whole, tiles: tiles));
        await pumpEventQueue();
        presenter.update(drag(tiles: tiles));
        await pumpEventQueue();
        final sent = core.of(1).single;
        expect(sent.changed.map((piece) => piece.counts.length), sizes);
        expect(sent.placements.map((place) => place.tile), sent.changed.map((piece) => piece.id));
        expect([for (final piece in sent.changed) ...piece.points], whole.outlinePoints);
        presenter.update(drag(dx: 23, tiles: tiles));
        expect((texture.covering, texture.coversFloating), (true, true));
        await pumpEventQueue();
        expect(core.of(1).last.changed, isEmpty, reason: 'a move sends no ink again');
        final still = drag(dx: 23, tiles: tiles);
        presenter.update(still);
        expect(await colors((c) => presenter.paint(c, still, pixelRatio: 1, selectionChrome: false), [(5, 5), (68, 15)]),
            [paper, paper], reason: 'the painter leaves all ink to the textures');
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
      });
    }

    test('one contour too large for the GPU leaves all ink to the painter', () async {
      final tiles = [tile(1), tile(2, x: 40, y: 10)];
      presenter.update(drag(mesh: rings(1, 200001), tiles: tiles));
      await pumpEventQueue();
      final moving = drag(tiles: tiles);
      presenter.update(moving);
      expect((texture.covering, texture.coversFloating), (false, false));
      final painted = await colors((c) => presenter.paint(c, moving, pixelRatio: 1, selectionChrome: false), [(5, 5), (65, 15)]);
      expect(painted.every((color) => color != paper), isTrue);
    });

    FrameOut embedDrag({Mesh? mesh, double dx = 20, double angle = 0, double scale = 1}) {
      final at = drag(dx: dx, angle: angle, scale: scale).selection!;
      return infinite([tile(1), tile(2, x: 40, y: 10)], selection: SelectionOut(hasEmbed: true, hasInk: false,
          outline: at.outline, bounds: at.bounds, mesh: mesh, styles: mesh == null ? null : const [], pivot: at.pivot,
          scale: at.scale, angle: at.angle, moved: at.moved));
    }

    test('dragging an embed alone leaves the ink on the texture', () async {
      for (final (what, frame) in [
        ('the start', embedDrag(mesh: triangles([]), dx: 0)),
        ('a move', embedDrag()),
        ('a resize', embedDrag(scale: 1.5)),
        ('a turn', embedDrag(angle: 0.25)),
      ]) {
        presenter.update(frame);
        expect(texture.exactCovering, isTrue, reason: what);
        expect(await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), [(5, 5), (45, 15)]),
            [paper, paper], reason: 'the painter leaves all ink to the texture at $what');
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect, reason: what);
      }
    });

    test('dragging an embed right after ink shows none of the ink dragged before', () async {
      final tiles = [tile(1), tile(2, x: 40, y: 10)];
      for (final mesh in [triangles([]), null]) {
        presenter.update(drag(mesh: square(-5, -5, 5, 5), tiles: tiles));
        await pumpEventQueue();
        presenter.update(drag(tiles: tiles));
        await pumpEventQueue();
        presenter.update(drag(tiles: tiles));
        expect(texture.floatingLayer, isNotNull);
        presenter.update(embedDrag(mesh: mesh));
        await pumpEventQueue();
        presenter.update(embedDrag(dx: 21));
        expect(texture.floatingLayer, isNull,
            reason: mesh == null ? 'without a floating mesh' : 'with an empty floating mesh');
      }
    });

    test('a drag of everything on screen shows the floating texture alone', () async {
      presenter.update(drag(lifted: [tile(1), tile(2, x: 40, y: 10)], tiles: []));
      await pumpEventQueue();
      presenter.update(drag(tiles: []));
      await pumpEventQueue();
      final moving = drag(dx: 22, tiles: []);
      presenter.update(moving);
      expect((texture.covering, texture.coversFloating, texture.eligible), (false, true, true));
      final at = [(27, 5), (67, 15), (5, 5)];
      expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1, selectionChrome: false), at),
          [paper, paper, paper]);
      expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
      final unaligned = await colors(
          (c) => presenter.paintScreen(c, moving, pixelRatio: 1, deviceAligned: false, selectionChrome: false), at);
      expect([unaligned[0] != paper, unaligned[1] != paper, unaligned[2]], [true, true, paper],
          reason: 'an unaligned paint cannot use a texture');

      final dropped = infinite([_ink(1, x: 22), _ink(2, x: 62, y: 10)], selection: selected(bounds: [62, 10, 72, 20], pivot: []));
      presenter.update(dropped);
      expect((texture.coversFloating, texture.floatingLayer), (false, null));
      final settled = await colors((c) => presenter.paint(c, dropped, pixelRatio: 1, selectionChrome: false), at);
      expect(texture.covering || (settled[0] != paper && settled[1] != paper), isTrue,
          reason: 'the dropped ink is on the texture or in the painting');
      expect(settled[2], paper);
    });

    test('floating ink waits while committed ink on screen has no image', () async {
      final tiles = [tile(1), tile(2, x: 40, y: 10)];
      presenter.update(drag(mesh: square(-5, -5, 5, 5), tiles: tiles));
      await pumpEventQueue();
      presenter.update(drag(tiles: tiles));
      await pumpEventQueue();
      presenter.update(drag(tiles: tiles));
      expect(texture.coversFloating, isTrue);
      presenter.update(drag(tiles: [_ink(1, x: 3), tile(2, x: 40, y: 10)]));
      expect((texture.covering, texture.coversFloating), (false, false));
    });

    test('the last floating image stays up until the next one is presented', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      presenter.update(drag());
      await pumpEventQueue();
      final gate = transport.presentGate = Completer<void>();
      presenter.update(drag(dx: 21));
      await pumpEventQueue();
      expect(transport.presented.last.retire, isNotEmpty);
      presenter.update(drag(dx: 24));
      expect(texture.coversFloating, isTrue, reason: 'the next image is not up yet');
      final shown = shownAt(texture.floatingLayer!, const ui.Offset(60, 10));
      expect(shown.dx, closeTo(64, 1e-9), reason: 'the last image follows the drag');
      transport.presentGate = null;
      gate.complete();
      await pumpEventQueue();
      presenter.update(drag(dx: 24));
      await pumpEventQueue();
      presenter.update(drag(dx: 24));
      expect(texture.floatingExact, isTrue);
    });

    test('a new floating image is shown before the next one renders', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      presenter.update(drag());
      await pumpEventQueue();
      final before = transport.presented.length;
      final gate = transport.presentGate = Completer<void>();
      presenter.update(drag(dx: 21));
      await pumpEventQueue();
      presenter.update(drag(dx: 22));
      transport.presentGate = null;
      gate.complete();
      await pumpEventQueue();
      expect(placed(core.of(1).last).single.$4, 61, reason: 'no frame has shown the image of that pose yet');
      final next = transport.presentGate = Completer<void>();
      presenter.update(drag(dx: 23));
      expect(texture.coversFloating, isTrue);
      await pumpEventQueue();
      presenter.update(drag(dx: 24));
      expect(texture.coversFloating, isTrue);
      transport.presentGate = null;
      next.complete();
      await pumpEventQueue();
      expect(transport.presented.skip(before).every((frame) => frame.drop.isEmpty), isTrue);
    });

    test('an image that goes back unused is never shown while the next one is presented', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      presenter.update(drag());
      await pumpEventQueue();
      presenter.update(drag(scale: 2));
      final gate = transport.presentGate = Completer<void>();
      await pumpEventQueue();
      expect(transport.presented.last.drop, isNotEmpty);
      presenter.update(drag(dx: 21));
      expect(texture.coversFloating, isFalse);
      transport.presentGate = null;
      gate.complete();
      await pumpEventQueue();
    });

    test('a floating target that fails leaves floating ink to the painter and committed ink on the texture', () async {
      presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
      await pumpEventQueue();
      core.answer = (render) => render.target == 8 ? VelloDirectStatus.lost : VelloDirectStatus.ready;
      presenter.update(drag());
      await pumpEventQueue();
      expect(texture.floatingFailure, contains('lost'));
      expect(texture.failure, isNull);
      expect(transport.closed, [8]);
      presenter.update(drag(dx: 25));
      await pumpEventQueue();
      presenter.update(drag(dx: 25));
      expect((texture.covering, texture.coversFloating), (true, false));
      await colors((c) => presenter.paint(c, drag(dx: 25), pixelRatio: 1, selectionChrome: false), const []);
      final above = await colors(presenter.paintAbove, [(70, 15)]);
      expect(above.single != clear, isTrue, reason: 'the painter draws the floating ink above the texture');
    });

    group('holds the images it has', () {
      const at = [(5, 5), (45, 15), (67, 15)];
      final home = _rested(45, 15, 0, 1);
      final away = _rested(67, 15, 0, 1);

      Future<List<bool>> painted(FrameOut frame) async =>
          [for (final color in await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), at))
            color != paper];

      FrameOut still({RestedInk? rested, List<VisibleTile>? tiles, int view = 1}) => infinite(
          tiles ?? [tile(1), tile(2, x: 40, y: 10)], view: view, rested: rested,
          selection: selected(bounds: [40, 10, 50, 20], pivot: []));

      FrameOut part({Mesh? mesh, double dx = 0, int view = 1, double scale = 1, double angle = 0}) =>
          drag(mesh: mesh, dx: dx, view: view, scale: scale, angle: angle);

      Future<void> settle(FrameOut frame) async {
        for (var i = 0; i < 6; i++) {
          presenter.update(frame);
          await pumpEventQueue();
        }
        presenter.update(frame);
      }

      Future<void> dragging() async {
        await settle(still());
        presenter.update(part(mesh: square(-5, -5, 5, 5)));
        await settle(part(dx: 22));
        expect((texture.covering, texture.coversFloating), (true, true));
      }

      setUp(() => settle(still()));

      for (final x in [2.0, 0.5, -1.0]) {
        test('floating highlighter follows the direct texture at stretch $x', () async {
          final left = math.min(0.0, 20 * x), right = math.max(0.0, 20 * x);
          final mesh = square(left, 0, right, 10);
          FrameOut pull({bool send = false}) => infinite([tile(1)], view: 1, selection: SelectionOut(
            hasEmbed: false, hasInk: true, outline: Float32List(0),
            bounds: Float32List.fromList([40 + left, 10, 40 + right, 20]),
            mesh: send ? mesh : null, styles: send ? [styled(mesh, 0xfff5c518, highlighter: true)] : null,
            pivot: Float32List.fromList([40, 10]), scale: 1, angle: 0, moved: Float32List(2),
            stretch: Stretch(drag: 1, x: x, y: 1),
          ));
          presenter.update(pull(send: true));
          await settle(pull());
          expect(texture.floatingExact, isTrue);
          expect(placed(core.of(1).last).single, (-2, 1.0, 0.0, 40.0, 10.0));
          await painted(pull());
          final pixels = await colors(presenter.paintBetween, [
            for (final px in [39 + left, 41 + left, 39 + right, 41 + right]) (px.toInt(), 15),
          ]);
          expect(pixels.map((color) => color != clear), [false, true, true, false]);
        });
      }

      test('a grab keeps the screen on its last image until both new images are up', () async {
        core.answer = null;
        final grab = part(mesh: square(-5, -5, 5, 5));
        presenter.update(grab);
        expect(texture.floatingLayer, isNull);
        expect(await painted(grab), [false, false, false], reason: 'no ink is painted on the CPU');
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
        expect(texture.layer, isNotNull);
        await pumpEventQueue();
        presenter.update(part(dx: 3));
        await pumpEventQueue();
        expect(core.of(0), hasLength(1), reason: 'the committed image waits, or it would replace the held one');
        core.finish(core.of(1).single);
        await pumpEventQueue();

        presenter.update(part(dx: 6));
        expect((texture.covering, texture.floatingLayer), (true, null), reason: 'the ink would show twice');
        await pumpEventQueue();
        expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)]);
        core.finish(core.of(0).last);
        await pumpEventQueue();
        final both = part(dx: 9);
        presenter.update(both);
        expect(texture.floatingLayer, isNotNull);
        expect(shownAt(texture.floatingLayer!, const ui.Offset(0, 0)).dx, greaterThan(0));
        expect(await painted(both), [false, false, false]);
      });

      test('a grab of everything switches as soon as the floating image is up', () async {
        core.answer = null;
        final lifted = [tile(1), tile(2, x: 40, y: 10)];
        final grab = drag(lifted: lifted, tiles: [], dx: 0, view: 1);
        presenter.update(grab);
        expect(await painted(grab), [false, false, false]);
        expect(texture.layer, isNotNull);
        await pumpEventQueue();
        presenter.update(drag(tiles: [], dx: 0, view: 1));
        await pumpEventQueue();
        core.finish(core.of(1).single);
        await pumpEventQueue();
        presenter.update(drag(tiles: [], dx: 4, view: 1));
        expect((texture.layer, texture.floatingLayer != null), (null, true));
      });

      test('a grab that cannot reach the GPU goes to the painter', () async {
        core.answer = (render) => render.target == 8 ? VelloDirectStatus.lost : VelloDirectStatus.ready;
        presenter.update(part(mesh: square(-5, -5, 5, 5)));
        expect(texture.covering, isTrue);
        await pumpEventQueue();
        presenter.update(part(dx: 22));
        await pumpEventQueue();
        final after = part(dx: 22);
        presenter.update(after);
        expect(texture.floatingFailure, isNotNull);
        await painted(after);
        expect((await colors(presenter.paintAbove, at)).map((color) => color != clear), [false, false, true]);
      });

      test('a pan during a held grab goes to the painter', () async {
        core.answer = null;
        presenter.update(part(mesh: square(-5, -5, 5, 5)));
        expect(texture.covering, isTrue);
        final panned = part(dx: 22, view: 2);
        presenter.update(panned);
        expect((texture.covering, texture.coversFloating), (false, false));
        expect(await painted(panned), [true, false, true]);
      });

      test('a drop keeps both images, with the ink where it came to rest, until the merged one is up', () async {
        await dragging();
        presenter.update(part(dx: 24));
        await pumpEventQueue();
        core.answer = null;
        List<VisibleTile> merged({bool sent = false}) => [
              tile(1), sent ? tile(2, x: 62, y: 10) : _ink(2, x: 62, y: 10),
            ];
        final drop = still(rested: _rested(70, 15, 0, 1), tiles: merged());
        presenter.update(drop);
        expect((texture.covering, texture.coversFloating, texture.exactCovering), (true, true, false));
        expect(shownAt(texture.floatingLayer!, const ui.Offset(69, 15)).dx, 70);
        expect(await painted(drop), [false, false, false]);
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
        await pumpEventQueue();
        final again = still(rested: drop.rested, tiles: merged(sent: true));
        presenter.update(again);
        expect((texture.covering, texture.coversFloating), (true, true));
        core.finish(core.of(0).last);
        await pumpEventQueue();
        presenter.update(again);
        expect((texture.exactCovering, texture.floatingLayer), (true, null));
      });

      test('a grab of everything keeps the highlighters until the floating image is up', () async {
        final glow = _ink(2, x: 40, y: 10, color: 0xfff5c518, highlighter: true);
        await settle(still(tiles: [tile(1), glow]));
        await settle(still());
        Future<bool> shows(FrameOut frame) async =>
            (await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), [(45, 15)])).single != paper;
        expect(await shows(still()), isTrue);

        core.answer = null;
        final grab = drag(lifted: [tile(1), tile(2, x: 40, y: 10)], tiles: [], dx: 0, view: 1);
        presenter.update(grab);
        expect((texture.coversFloating, texture.floatingLayer), (true, null));
        expect(await shows(grab), isTrue);
      });

      for (final again in [false, true]) {
        test('highlighters stay with the image that shows their pens${again ? ' when grabbed again' : ''}', () async {
          const spots = [(45, 15), (67, 15)];
          Future<List<bool>> glows(FrameOut frame) async {
            final base = await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), spots);
            final between = presenter.leftBetween ? await colors(presenter.paintBetween, spots) : [clear, clear];
            return [for (final color in base) color != paper, for (final color in between) color != clear];
          }

          VisibleTile glow(double x) => _ink(2, x: x, y: 10, color: 0xfff5c518, highlighter: true);
          final grab = drag(lifted: [tile(2, x: 40, y: 10)], dx: 0, view: 1);
          const none = [false, false], left = [true, false], right = [false, true];
          await settle(still(tiles: [tile(1), glow(40)]));
          await settle(still());
          expect(await glows(still()), [...left, ...none]);

          core.answer = null;
          presenter.update(grab);
          expect(texture.coversFloating, isTrue);
          expect(await glows(grab), [...left, ...none], reason: 'the grab holds the whole screen');
          core.answer = (_) => VelloDirectStatus.ready;
          await pumpEventQueue();
          for (final render in [...core.renders]) {
            if (!render.done.isCompleted) core.finish(render);
          }
          for (var i = 0; i < 6; i++) {
            presenter.update(part(dx: 22));
            await glows(part(dx: 22));
            await pumpEventQueue();
          }
          presenter.update(part(dx: 22));
          expect(texture.floatingLayer, isNotNull);
          expect(await glows(part(dx: 22)), [...none, ...right], reason: 'the drag carries it above the committed ink');

          core.answer = null;
          final drop = still(rested: away, tiles: [tile(1), glow(62)]);
          presenter.update(drop);
          expect(texture.floatingLayer, isNotNull);
          expect(await glows(drop), [...none, ...right], reason: 'the drop holds both images');
          await pumpEventQueue();
          if (again) {
            final regrab = infinite([tile(1)], view: 1, rested: away, selection: selected(
                lifted: [tile(2, x: 62, y: 10)], bounds: [62, 10, 72, 20], pivot: [67, 15], dx: 0));
            presenter.update(regrab);
            expect((texture.holdsScreen, texture.floatingLayer != null), (true, true));
            expect(await glows(regrab), [...none, ...right], reason: 'the new grab starts from the held images');
            return;
          }
          core.finish(core.of(0).last);
          await pumpEventQueue();
          final rested = still(rested: away, tiles: [tile(1), tile(2, x: 62, y: 10)]);
          presenter.update(rested);
          expect((texture.exactCovering, texture.floatingLayer), (true, null));
          expect(await glows(rested), [...right, ...none], reason: 'the merged image takes over');
        });
      }

      for (final (what, angle, scale) in [('turned', 0.4, 1.0), ('resized', 0.0, 1.1)]) {
        test('$what ink is held at the pose it rests in', () async {
          await dragging();
          await settle(part(angle: angle, scale: scale));
          core.answer = null;
          presenter.update(still(rested: _rested(45, 15, angle, scale), tiles: [tile(1), _ink(2, x: 40, y: 10)]));
          expect((texture.covering, texture.floatingExact), (true, true));
        });
      }

      test('a dropped selection of everything stays on its floating image', () async {
        presenter.update(drag(lifted: [tile(1), tile(2, x: 40, y: 10)], tiles: [], dx: 0, view: 1));
        await settle(drag(tiles: [], angle: 0.4, dx: 0, view: 1));
        core.answer = null;
        final drop = still(rested: _rested(45, 15, 0.4, 1), tiles: [_ink(1), _ink(2, x: 41, y: 10)]);
        presenter.update(drop);
        expect((texture.covering, texture.layer, texture.floatingLayer != null), (true, null, true));
        expect(await painted(drop), [false, false, false]);
      });

      test('a cancelled drag rests at home', () async {
        await dragging();
        core.answer = null;
        presenter.update(still(rested: home, tiles: [tile(1), _ink(2, x: 40, y: 10)]));
        expect(shownAt(texture.floatingLayer!, const ui.Offset(67, 15)).dx, 45);
      });

      for (final (what, next) in [
        ('an undo or another edit', () => still(tiles: [tile(1), tile(2, x: 40, y: 10)])),
        ('a pan or a zoom', () => still(view: 2, rested: away, tiles: [tile(1), tile(2, x: 40, y: 10)])),
      ]) {
        test('$what right after a drop shows the ink of that frame', () async {
          await dragging();
          core.answer = null;
          presenter.update(still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]));
          expect(texture.coversFloating, isTrue);
          final frame = next();
          presenter.update(frame);
          expect((texture.covering, texture.floatingLayer), (false, null));
          expect(await painted(frame), [true, true, false]);
        });
      }

      test('a second grab right after a drop never shows the first drag\'s images', () async {
        await dragging();
        core.answer = null;
        presenter.update(still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]));
        final grab = infinite([_ink(1)], view: 1, selection: selected(mesh: square(-5, -5, 5, 5),
            bounds: [62, 10, 72, 20], pivot: [67, 15], dx: 0));
        presenter.update(grab);
        expect((texture.covering, texture.floatingLayer), (false, null));
        expect(await painted(grab), [true, false, true]);
      });

      group('the same ink grabbed again right after a drop', () {
        final dropped = [tile(1), tile(2, x: 62, y: 10)];
        FrameOut again({Mesh? mesh, double dx = 0, double? carried, List<VisibleTile>? tiles, int view = 1}) =>
            infinite(tiles ?? [tile(1)], view: view,
                rested: _rested(67 + (carried ?? dx), 15, 0, 1),
                selection: selected(mesh: mesh, bounds: [62, 10, 72, 20], pivot: [67, 15], dx: dx));

        setUp(() async {
          await dragging();
          core.answer = null;
          presenter.update(still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]));
          await pumpEventQueue();
        });

        test('moves on its old image, then on its new one', () async {
          final grab = again(mesh: square(-5, -5, 5, 5), dx: 4, tiles: [_ink(1)]);
          presenter.update(grab);
          expect((texture.covering, texture.coversFloating), (true, true));
          expect(shownAt(texture.floatingLayer!, const ui.Offset(67, 15)).dx, 71);
          expect(await painted(grab), [false, false, false], reason: 'no ink is painted on the CPU');
          expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
          await pumpEventQueue();
          for (final render in [...core.of(0)]) {
            if (!render.done.isCompleted) core.finish(render);
          }
          await pumpEventQueue();
          presenter.update(again(dx: 6));
          expect((texture.covering, texture.coversFloating), (true, true));

          final fresh = core.of(1).last;
          core.finish(fresh);
          await pumpEventQueue();
          presenter.update(again(dx: 8));
          expect((texture.covering, texture.coversFloating), (true, true));
          expect(shownAt(texture.floatingLayer!, ui.Offset(fresh.placements.single.dx, 15)).dx, 75);
          await pumpEventQueue();
          core.finish(core.of(0).last);
          await pumpEventQueue();
          final settled = again(dx: 9);
          presenter.update(settled);
          expect((texture.covering, texture.coversFloating), (true, true));
          expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)]);
          expect(await painted(settled), [false, false, false]);
        });

        test('moves on its old image over ink that is already up', () async {
          final grab = again(mesh: square(-5, -5, 5, 5), dx: 4);
          presenter.update(grab);
          expect((texture.covering, texture.coversFloating), (true, true));
          expect(await painted(grab), [false, false, false]);
        });

        test('goes to the painter when it is dropped before its new image is up', () async {
          presenter.update(again(mesh: square(-5, -5, 5, 5), dx: 4, tiles: [_ink(1)]));
          final drop = still(rested: _rested(71, 15, 0, 1),
              tiles: [tile(1), _ink(2, x: 66, y: 10)]);
          presenter.update(drop);
          expect((texture.covering, texture.floatingLayer), (false, null));
          expect(await painted(drop), [true, false, true]);
        });

        test('goes to the painter when the view moves', () async {
          presenter.update(again(mesh: square(-5, -5, 5, 5), dx: 4, tiles: [_ink(1)]));
          presenter.update(again(dx: 4, view: 2));
          expect((texture.covering, texture.floatingLayer), (false, null));
        });

        test('waits on the merged image when that came up just before the grab', () async {
          core.finish(core.of(0).last);
          await pumpEventQueue();
          final grab = again(mesh: square(-5, -5, 5, 5), tiles: [_ink(1)]);
          presenter.update(grab);
          expect((texture.covering, texture.floatingLayer), (true, null));
          expect(await painted(grab), [false, false, false], reason: 'no ink is painted on the CPU');
          await pumpEventQueue();
          core.finish(core.of(1).last);
          await pumpEventQueue();
          presenter.update(again(dx: 2));
          await pumpEventQueue();
          core.finish(core.of(0).last);
          await pumpEventQueue();
          presenter.update(again(dx: 3));
          expect((texture.covering, texture.floatingLayer != null), (true, true));
          final merged = core.of(0)[core.of(0).length - 2].generation;
          expect(transport.presented.last.retire.map((image) => image.$2), [merged],
              reason: 'the screen used the merged image, so its slot must be released and not dropped');
          expect(transport.presented.last.drop, isEmpty);
        });

        test('waits on the merged image when that comes up during the grab', () async {
          final gate = transport.presentGate = Completer<void>();
          core.finish(core.of(0).last);
          await pumpEventQueue();
          presenter.update(again(mesh: square(-5, -5, 5, 5), tiles: [_ink(1)]));
          expect((texture.covering, texture.floatingLayer != null), (true, true));
          transport.presentGate = null;
          gate.complete();
          await pumpEventQueue();
          final next = again(dx: 1);
          presenter.update(next);
          expect((texture.covering, texture.floatingLayer), (true, null));
          expect(await painted(next), [false, false, false], reason: 'no ink is painted on the CPU');
        });

        test('waits on the screen it has when nothing changed since the drop settled', () async {
          core.finish(core.of(0).last);
          await pumpEventQueue();
          presenter.update(still(rested: away, tiles: dropped));
          expect(texture.exactCovering, isTrue);
          presenter.update(again(mesh: square(-5, -5, 5, 5), tiles: [_ink(1)]));
          expect((texture.covering, texture.floatingLayer), (true, null));
        });
      });

      test('a drop before the grabbed images are up keeps the old screen until the next image is up', () async {
        core.answer = null;
        presenter.update(part(mesh: square(-5, -5, 5, 5)));
        final drop = still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]);
        presenter.update(drop);
        expect((texture.covering, texture.exactCovering, texture.coversFloating), (true, false, false));
        expect(await painted(drop), [false, false, false]);
        core.finish(core.of(0).last);
        await pumpEventQueue();
        final after = still(rested: away, tiles: [tile(1), tile(2, x: 62, y: 10)]);
        presenter.update(after);
        expect((texture.covering, texture.exactCovering, texture.coversFloating), (true, true, false));
        expect(await painted(after), [false, false, false]);
      });

      test('losing the GPU during a held grab or drop hands the ink to the painter', () async {
        await dragging();
        core.answer = (_) => VelloDirectStatus.lost;
        final drop = still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]);
        presenter.update(drop);
        expect(texture.covering, isTrue);
        await pumpEventQueue();
        final after = still(rested: away, tiles: [tile(1), tile(2, x: 62, y: 10)]);
        presenter.update(after);
        expect((texture.covering, texture.coversFloating), (false, false));
        expect(await painted(after), [true, false, true]);
      });
    });
  });

  test('coverage and paint use the same path and fallback receives missed deltas', () async {
    final texture = await opened();
    final fallback = _Fallback();
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final one = _ink(1);
    final two = _ink(2);
    hook.viewport = const ui.Size(73, 47);
    hook.update([one, two], 2);
    expect(fallback.size, const ui.Size(73, 47));
    expect(hook.canPaint(one, 2, interim: true), isFalse);
    expect(fallback.updates, isEmpty);
    await pumpEventQueue();
    expect((core.renders.single.width, core.renders.single.height), (146, 94));

    hook.update([tile(1), tile(2)], 2);
    expect(hook.ready, 2);
    expect(hook.canPaint(one, 2, interim: true), isTrue);
    expect(hook.canPaint(two, 2, interim: true), isTrue);
    expect(hook.paint(canvas, one, 2, interim: true), isTrue);
    expect(hook.paint(canvas, two, 2, interim: true), isTrue);
    expect(fallback.updates, isEmpty);

    texture.orderAllows = false;
    hook.update([tile(1, x: 5), tile(2)], 2);
    expect(hook.usedInLastPaint, isFalse);
    expect(texture.layer, isNull);
    expect(fallback.updates.single.first.changedMesh, same(one.changedMesh));
    expect(fallback.updates.single.first.transform.translateX, 5);
    expect(fallback.updates.single.last.changedStyles, same(two.changedStyles));
    expect(hook.moving, isTrue);
    expect(hook.canPaint(one, 2, interim: true), isTrue);
    expect(hook.paint(canvas, one, 2, interim: true), isTrue);
    expect(fallback.checkedInterim, isTrue);
    expect(fallback.paintedInterim, isTrue);
    expect(hook.usedInLastPaint, isFalse);

    recorder.endRecording().dispose();
    hook.dispose();
    await pumpEventQueue();
  });

  for (final status in [VelloDirectStatus.lost, VelloDirectStatus.gone, VelloDirectStatus.invalid]) {
    test('a ${status.name} frame frees the target, and a new one starts from the latest ink', () async {
      final texture = await opened(recoveryDelay: Duration.zero);
      texture.show([_ink(1), _ink(2, x: 20)], 1);
      await pumpEventQueue(times: 1);
      texture.show([tile(1), tile(2, x: 20)], 1);
      expect(texture.covering, isTrue);
      core.answer = (_) => status;
      texture.show([tile(1, x: 1), tile(2, x: 20)], 1);
      await pumpEventQueue(times: 1);
      expect(texture.failure, contains(status.name));
      expect(texture.opened, isFalse);
      expect(texture.covering, isFalse);
      expect(texture.layer, isNull);
      expect(transport.closed, [7]);
      expect(core.closed, [7]);
      final edited = _ink(1, color: 0xff445566);
      texture.show([edited, tile(2, x: 20)], 1);
      expect(core.renders, hasLength(2), reason: 'a failed texture renders nothing');

      core.answer = (_) => VelloDirectStatus.ready;
      await pumpEventQueue();
      expect((texture.recoveries, texture.failure, texture.opened), (1, null, true));
      texture.show([tile(1), tile(2, x: 20)], 1);
      await pumpEventQueue();
      final fresh = core.of(1).single;
      expect(fresh.changed.map((t) => t.id), [BigInt.one, BigInt.two], reason: 'the new target is sent every tile');
      expect(fresh.changed.first.runs.single.color, 0xff445566, reason: 'ink edited while failed is not lost');
      expect(transport.presented.last.retire, isEmpty, reason: 'nothing of the old target is retired on the new');
      texture.show([tile(1), tile(2, x: 20)], 1);
      expect(texture.covering, isTrue);
      await texture.dispose();
      expect(transport.closed, [7, 8]);
    });
  }

  testWidgets('recovery is bounded: targets that will not open leave the ink to the painter for good', (tester) async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await tester.pump();
    core
      ..fails = true
      ..answer = (_) => VelloDirectStatus.lost;
    texture.show([_ink(1, x: 2)], 1);
    await tester.pump(const Duration(seconds: 3));
    expect(texture.recoveries, VelloTexture.maxRecoveries);
    expect(core.opens, 1 + VelloTexture.maxRecoveries);
    expect(texture.failure, contains('no Vulkan device'));
    expect(texture.opened, isFalse);
    core.fails = false;
    await tester.pump(const Duration(seconds: 3));
    expect(core.opens, 1 + VelloTexture.maxRecoveries, reason: 'no more attempts');
    texture.show([_ink(1)], 1);
    await tester.pump();
    expect(core.renders, hasLength(2));
    await texture.dispose();
  });

  testWidgets('losses far apart never add up, and losses one after another still end it', (tester) async {
    final texture = await opened();
    Future<void> lose({required Duration after}) async {
      texture.show([_ink(1)], 1);
      await tester.pump();
      expect(texture.opened, isTrue);
      await tester.pump(after);
      transport.failed!(texture.targetId!, 'surface lost');
      await tester.pump(const Duration(seconds: 3));
    }

    for (var n = 0; n < 2 * VelloTexture.maxRecoveries; n++) {
      await lose(after: texture.heldAfter);
      expect((texture.opened, texture.recoveries), (true, 1), reason: 'loss $n');
    }
    for (var n = 1; n < VelloTexture.maxRecoveries; n++) {
      await lose(after: texture.heldAfter ~/ 2);
      expect((texture.opened, texture.recoveries), (true, 1 + n));
    }
    await lose(after: Duration.zero);
    await tester.pump(const Duration(minutes: 1));
    expect((texture.opened, texture.recoveries), (false, VelloTexture.maxRecoveries));
    await texture.dispose();
  });

  testWidgets('a GPU lost while the app is hidden comes back with the app, however often that happens', (tester) async {
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    final texture = await opened();
    for (var n = 1; n <= 2 * VelloTexture.maxRecoveries; n++) {
      texture.show([_ink(1)], 1);
      await tester.pump();
      final pressed = n.isEven;
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      pressed ? texture.relieve() : transport.failed!(texture.targetId!, 'surface lost');
      await tester.pump(const Duration(minutes: 1));
      expect((texture.opened, core.opens), (false, n), reason: 'nothing opens while hidden');
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      await tester.pump();
      expect((texture.opened, core.opens), (true, n + 1), reason: 'return $n');
    }
    await texture.dispose();
  });

  testWidgets('dragged ink that failed gets an image in a later drag, and none once it fails each time', (tester) async {
    final texture = await opened();
    Future<bool> drag({required bool works}) async {
      core.answer = (render) =>
          render.placements.any((placed) => placed.tile == BigInt.two) && !works ? VelloDirectStatus.lost : VelloDirectStatus.ready;
      var shown = false;
      for (var n = 0; n < 6; n++) {
        texture.show([n == 0 ? _ink(1) : tile(1)], 1,
            floating: VelloFloating([n == 0 ? _ink(2, x: 40, y: 10) : tile(2, x: 40, y: 10)],
                box: const ui.Rect.fromLTWH(40, 10, 10, 10), at: const ui.Offset(45, 15), scale: 1, angle: 0));
        await tester.pump();
        shown = texture.showsFloating;
      }
      texture.show([tile(1)], 1);
      await tester.pump(texture.floatingIdleDelay);
      return shown;
    }

    for (var n = 0; n < 2 * VelloTexture.maxRecoveries; n++) {
      expect(await drag(works: false), isFalse);
      expect(await drag(works: true), isTrue, reason: 'drag $n');
    }
    for (var n = 0; n < VelloTexture.maxRecoveries; n++) {
      expect(await drag(works: false), isFalse);
    }
    final opens = core.opens;
    expect(await drag(works: true), isFalse);
    expect((core.opens, texture.failure), (opens, null));
    await texture.dispose();
  });

  testWidgets('a full card keeps the image it has and is asked again, at once for another size', (tester) async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await tester.pump();
    core.answer = (render) => render.width > 100 ? VelloDirectStatus.full : VelloDirectStatus.ready;
    texture.viewport = const ui.Size(120, 50);
    for (var n = 0; n < 5; n++) {
      texture.show([_ink(1)], 1);
      await tester.pump(const Duration(seconds: 2));
    }
    expect((texture.failure, texture.recoveries, core.opens), (null, 0, 1));
    expect(transport.closed, isEmpty);
    final asked = core.renders.length;
    expect(asked, inInclusiveRange(3, 9));
    texture.viewport = const ui.Size(90, 50);
    texture.show([_ink(1)], 1);
    await tester.pump(texture.motionSettleDelay);
    expect((core.renders.length, transport.presented.last.width), (asked + 1, 90));
    texture.viewport = const ui.Size(120, 50);
    texture.show([_ink(1)], 1);
    await tester.pump(texture.motionSettleDelay);
    core.answer = (_) => VelloDirectStatus.ready;
    await tester.pump(const Duration(seconds: 1));
    expect(transport.presented.last.width, 120, reason: 'a card with room again gets the picture');
    await texture.dispose();
  });

  testWidgets('shared pictures keep the main texture until a second warning inside the cooldown', (tester) async {
    final texture = await opened();
    texture.show([_ink(1)], 1);
    await tester.pump();
    texture.memory.relieve(hidden: false);
    expect(texture.opened, isTrue);
    await tester.pump(texture.pressureCooldown);
    texture.memory.relieve(hidden: false);
    expect(texture.opened, isTrue);
    texture.memory.relieve(hidden: false);
    expect(texture.opened, isFalse);
    await texture.dispose();
  });

  testWidgets('shared pictures stay gone after a hidden warning until shown', (tester) async {
    final texture = await opened();
    addTearDown(texture.dispose);
    texture.show([_ink(1)], 1);
    await tester.pump();
    texture.memory.relieve(hidden: true);
    expect(texture.bytes, 0);
    await tester.pump(texture.pressureCooldown * 2);
    expect(core.opens, 1);
    texture.memory.resume();
    await tester.pump();
    expect(core.opens, 2);
  });

  test('a large card reserves at most half the picture limit', () async {
    final memory = PictureMemory();
    final texture = VelloTexture(frames: Frames(), core: _Core(budgetBytes: (24576 << 20) ~/ 16),
        transport: _Transport(), memory: memory)
      ..orderAllows = true
      ..viewport = const ui.Size(6016, 3384);
    await texture.open();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(memory.limit, 1024 << 20);
    expect(memory.gpuShare, 6016 * 3384 * 16);
    expect(memory.gpuShare, lessThanOrEqualTo(memory.limit ~/ 2));
    await texture.dispose();
  });

  testWidgets('its images count in the shared memory, and those of the last drag go before a photo turns away', (tester) async {
    const lane = 100 * 50 * 4 * 4;
    final memory = PictureMemory(limit: 4 * lane);
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(frames: Frames(), core: core, transport: transport, memory: memory)
      ..orderAllows = true
      ..viewport = const ui.Size(100, 50);
    await texture.open();
    texture.show([_ink(1)], 1);
    await tester.pump();
    expect((memory.used, memory.gpuShare), (lane, 2 * lane), reason: 'room for dragged ink is kept free');
    final floating = VelloFloating([_ink(2, x: 40, y: 10)],
        box: const ui.Rect.fromLTWH(40, 10, 10, 10), at: const ui.Offset(45, 15), scale: 1, angle: 0);
    for (var n = 0; n < 3; n++) {
      texture.show([_ink(1)], 1, floating: floating);
      await tester.pump();
    }
    expect((memory.used, memory.gpuShare), (2 * lane, 2 * lane));
    expect(memory.room(3 * lane, Kept.shown), isFalse, reason: 'a drag keeps its image');
    texture.show([_ink(1)], 1);
    expect(memory.room(3 * lane, Kept.shown), isTrue);
    expect((memory.used, texture.opened), (lane, true));
    expect(transport.closed, [8]);
    texture.orderAllows = false;
    texture.show([_ink(1)], 1);
    expect(memory.gpuShare, 2 * lane, reason: 'photos keep their size while the painter draws');
    texture.relieve();
    expect(memory.used, 0);
    await texture.dispose();
    expect(memory.gpuShare, 0);
  });

  test('a GPU that will not open at first is tried again, a platform that cannot show images is not', () async {
    final retried = await opened(withCore: _Core(fails: true), recoveryDelay: Duration.zero);
    expect(retried.failure, contains('no Vulkan device'));
    core.fails = false;
    await pumpEventQueue();
    expect((retried.opened, retried.recoveries), (true, 1));
    await retried.dispose();

    final refused = await opened(withTransport: _Transport(refuse: 'Flutter renders in software'),
        recoveryDelay: Duration.zero);
    await pumpEventQueue();
    expect((refused.opened, refused.recoveries, core.opens), (false, 0, 1));
    await refused.dispose();
  });

  testWidgets('a canvas stays busy until a texture retry answers', (tester) async {
    final texture = await opened(withCore: _Core(fails: true));
    final tiles = DirectVelloTiles(Frames())..texture = texture;
    expect(tiles.debugPending, 1);
    core
      ..fails = false
      ..holdOpens = true;
    await tester.pump(texture.recoveryDelay);
    expect(tiles.debugPending, 1);
    core.pendingOpens.single.complete();
    await tester.pump();
    expect(tiles.debugPending, 0);
    tiles.dispose();
  });

  testWidgets('recovery waits while a stroke is drawn and backs off between attempts', (tester) async {
    final texture = await opened();
    final hook = DirectVelloTiles(Frames(), fallback: _Fallback())..texture = texture;
    hook.update([_ink(1)], 1);
    await tester.pump();
    core
      ..fails = true
      ..answer = (_) => VelloDirectStatus.lost;
    hook.update([_ink(1, x: 1)], 1);
    await tester.pump();
    expect(texture.failure, contains('lost'));
    final live = tile(-1, mesh: square(0, 0, 4, 4));
    hook.update([tile(1, x: 1), live], 1);
    expect(texture.writing, isTrue);
    await tester.pump(const Duration(seconds: 2));
    expect(core.opens, 1, reason: 'no new target while writing');
    hook.update([tile(1, x: 1)], 1);
    await tester.pump(const Duration(milliseconds: 260));
    expect(core.opens, 2, reason: 'the first attempt follows the stroke');
    await tester.pump(const Duration(milliseconds: 400));
    expect(core.opens, 2, reason: 'the second waits twice as long');
    await tester.pump(const Duration(milliseconds: 200));
    expect(core.opens, 3);
    core.fails = false;
    await tester.pump(const Duration(seconds: 1));
    expect((core.opens, texture.opened), (4, true));
    hook.dispose();
    await tester.pump();
  });

  testWidgets('a platform failure stops the texture, and force reports it', (tester) async {
    final reported = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = previous);
    final texture = await opened(mode: DirectMode.force);
    texture.show([_ink(1)], 1);
    await tester.pump();
    transport.failed!(8, 'another target');
    expect(texture.failure, isNull);
    transport.failed!(7, 'GL import failed');
    await tester.pump();
    expect(texture.failure, 'GL import failed');
    expect(reported.single.exception, isA<DirectUnavailable>());
    expect(transport.closed, [7]);
    await texture.dispose();
  });

  testWidgets('a platform failure mid-render hands the latest ink to the fallback, and the late frame never shows',
      (tester) async {
    final texture = await opened(recoveryDelay: const Duration(seconds: 10));
    final fallback = _Fallback();
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder);
    final first = _ink(1);
    final second = _ink(2);
    hook.update([first, second], 1);
    await tester.pump();
    hook.update([tile(1), tile(2)], 1);
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    expect(hook.skippedTiles, 1);

    core.answer = null;
    final newer = _ink(1, color: 0xff445566);
    hook.update([newer, tile(2)], 1);
    await tester.pump();
    expect(core.renders, hasLength(2), reason: 'the new ink is rendering');
    transport.failed!(7, 'GL import failed');
    expect(texture.layer, isNull);

    hook.update([tile(1), tile(2)], 1);
    expect(texture.layer, isNull);
    expect(fallback.updates, hasLength(2));
    expect(fallback.updates.last, hasLength(2));
    final styleBatch = fallback.updates.lastWhere(
      (batch) => batch.any((tile) => tile.changedStyles != null),
    );
    expect(styleBatch, hasLength(2));
    expect(styleBatch[0].changedStyles, same(newer.changedStyles));
    expect(styleBatch[1].changedStyles, same(second.changedStyles));
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    expect(hook.usedInLastPaint, isFalse);
    expect(hook.skippedTiles, 1, reason: 'the painter draws the ink again');

    core.finish(core.renders.last);
    await tester.pump(const Duration(seconds: 2));
    expect(transport.presented, hasLength(1), reason: 'the late frame is never shown');
    expect(core.renders, hasLength(2), reason: 'no retries before the recovery');
    expect(transport.closed, [7]);
    expect(core.closed, [7]);
    transport.failed!(7, 'the old target fails again');
    expect(texture.failure, 'GL import failed');

    core.answer = (_) => VelloDirectStatus.ready;
    await tester.pump(const Duration(seconds: 10));
    expect(texture.opened, isTrue);
    hook.update([tile(1), tile(2)], 1);
    await tester.pump();
    expect(core.of(1).single.changed.first.runs.single.color, 0xff445566, reason: 'the new target gets the edit');
    hook.update([tile(1), tile(2)], 1);
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    expect(hook.usedInLastPaint, isTrue, reason: 'the texture covers again');
    recorder.endRecording().dispose();
    hook.dispose();
    await tester.pump();
  });

  testWidgets('a busy give-up hands the ink to the fallback without reusing a slot', (tester) async {
    final texture = await opened(recoveryDelay: const Duration(seconds: 10));
    final fallback = _Fallback();
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    final canvas = ui.Canvas(ui.PictureRecorder());
    final one = _ink(1);
    hook.update([one], 1);
    await tester.pump();
    for (var i = 0; i < 3; i++) {
      hook.update([tile(1, scale: scales[i])], 1);
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      if (i == 2) core.answer = (_) => VelloDirectStatus.busy;
      hook.update([tile(1, scale: scales[i + 1])], 1);
      await tester.pump();
    }
    final skipped = hook.skippedTiles;
    for (var i = 0; i < 40 && texture.opened; i++) {
      await tester.pump(const Duration(milliseconds: 16));
    }
    expect(texture.failure, contains('did not retire'));

    hook.update([tile(1, scale: 27)], 1);
    expect(fallback.updates, hasLength(6));
    expect(fallback.updates.last, hasLength(1));
    final meshBatch = fallback.updates.lastWhere(
      (batch) => batch.any((tile) => tile.changedMesh != null),
    );
    expect(meshBatch, hasLength(1));
    expect(meshBatch.single.changedMesh, same(one.changedMesh));
    expect(meshBatch.single.transform.scale, 27);
    expect(hook.paint(canvas, tile(1, scale: 27), 1), isTrue);
    expect((hook.usedInLastPaint, hook.skippedTiles), (false, skipped));
    expect(texture.layer, isNull);
    final renders = core.renders.length;
    await tester.pump(const Duration(seconds: 2));
    expect(core.renders, hasLength(renders), reason: 'no retries on the stalled target');
    expect(transport.presented, hasLength(3));
    expect(core.discarded, isEmpty);
    expect(transport.dropped, isEmpty);
    expect(core.closed, [7]);
    core.answer = (_) => VelloDirectStatus.ready;
    await tester.pump(const Duration(seconds: 10));
    hook.update([tile(1, scale: 27)], 1);
    await tester.pump();
    expect(core.of(1), hasLength(1), reason: 'a new target recovers from the stall');
    hook.update([tile(1, scale: 27)], 1);
    expect(texture.covering, isTrue);
    hook.dispose();
    await tester.pump();
  });

  test('dispose while opening closes the new target', () async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(frames: Frames(), core: core, transport: transport);
    final opening = texture.open();
    await texture.dispose();
    await opening;
    expect(texture.opened, isFalse);
    expect(transport.opened, isEmpty);
    expect(transport.closed, isEmpty);
    expect(core.closed, [7]);

    core = _Core();
    transport = _Transport()..holdOpens = true;
    final second = VelloTexture(frames: Frames(), core: core, transport: transport);
    final openingTransport = second.open();
    await pumpEventQueue();
    expect(transport.pendingOpens, hasLength(1));
    final disposing = second.dispose();
    transport.holdOpens = false;
    transport.pendingOpens.removeAt(0).complete();
    await Future.wait([openingTransport, disposing]);
    expect(second.opened, isFalse);
    expect(transport.closed, [7]);
    expect(core.closed, [7]);
  });

  test('the presenter hook leaves ink to the texture only while it covers', () async {
    final texture = await opened();
    final hook = DirectVelloTiles(Frames())..texture = texture;
    final canvas = ui.Canvas(ui.PictureRecorder());
    final one = _ink(1);
    hook.update([one], 1);
    expect(hook.paint(canvas, one, 1), isFalse, reason: 'no fallback: the painter draws vectors');
    expect(hook.ready, 0);
    await pumpEventQueue();
    hook.update([tile(1)], 1);
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    expect(hook.usedInLastPaint, isTrue);
    expect(hook.skippedTiles, 1);
    expect(hook.ready, 1);
    hook.update([tile(1, scale: 3)], 1);
    expect(hook.usedInLastPaint, isFalse);
    expect(hook.paint(canvas, tile(1, scale: 3), 1), isFalse);
    hook.dispose();
    await pumpEventQueue();
    expect(hook.texture, isNull);
    expect(transport.closed, [7]);
  });

  test('constrained device limits bound both targets before allocating', () async {
    core = _Core(maxSide: 120, budgetBytes: 100 * 100 * 16 + 1024);
    transport = _Transport();
    final texture = VelloTexture(frames: Frames(), core: core, transport: transport)
      ..orderAllows = true
      ..viewport = const ui.Size(150, 100);
    await texture.open();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(core.renders, isEmpty, reason: 'exceeds device maxSide before rendering');
    expect(texture.covering, isFalse);

    texture.viewport = const ui.Size(100, 100);
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(core.of(0), hasLength(1), reason: 'main target fits in the budget');

    final floating = VelloFloating(
      [_ink(2, x: 40, y: 10)],
      box: const ui.Rect.fromLTWH(40, 10, 10, 10),
      at: const ui.Offset(45, 15),
      scale: 1,
      angle: 0,
    );
    texture.show([tile(1)], 1, floating: floating);
    await pumpEventQueue();
    expect(core.opens, 1, reason: 'floating target is not opened when main + floating would exceed budget');
    expect(texture.covering, isTrue);
    expect(texture.coversFloating, isFalse);
    await texture.dispose();
  });

  testWidgets('idle selection target is released after drag ends and reopens for a later drag', (tester) async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      floatingIdleDelay: const Duration(milliseconds: 200),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    final floating = VelloFloating(
      [_ink(2, x: 40, y: 10)],
      box: const ui.Rect.fromLTWH(40, 10, 10, 10),
      at: const ui.Offset(45, 15),
      scale: 1,
      angle: 0,
    );
    texture.show([_ink(1)], 1, floating: floating);
    await tester.pump();
    expect(core.opens, 2, reason: 'floating target opened for drag');

    texture.show([tile(1), tile(2, x: 40, y: 10)], 1);
    await tester.pump(const Duration(milliseconds: 100));
    expect(transport.closed, isEmpty, reason: 'still within idle grace window');
    await tester.pump(const Duration(milliseconds: 150));
    expect(transport.closed, [8], reason: 'idle floating target released');
    expect(core.closed, [8]);
    expect(texture.floatingFailure, isNull);

    texture.show([tile(1)], 1, floating: floating);
    await tester.pump();
    expect(core.opens, 3, reason: 'a later drag opens a fresh floating target');
    await texture.dispose();
  });

  testWidgets('direct-only memory pressure frees both targets, avoids allocation loops, preserves edits and recovers',
      (tester) async {
    final reported = <FlutterErrorDetails>[];
    final previous = FlutterError.onError;
    FlutterError.onError = reported.add;
    addTearDown(() => FlutterError.onError = previous);

    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      mode: DirectMode.force,
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 50),
      pressureCooldown: const Duration(milliseconds: 300),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    final hook = DirectVelloTiles(Frames())..texture = texture;
    final floating = VelloFloating(
      [_ink(2, x: 40, y: 10)],
      box: const ui.Rect.fromLTWH(40, 10, 10, 10),
      at: const ui.Offset(45, 15),
      scale: 1,
      angle: 0,
    );
    hook
      ..floating = floating
      ..update([_ink(1)], 1);
    await tester.pump();
    hook.update([tile(1)], 1);
    expect(core.opens, 2);
    expect(texture.covering, isTrue);

    hook.relieve();
    await tester.pump();
    expect(reported, isEmpty, reason: 'memory pressure is not a transport failure');
    expect(texture.failure, isNull);
    expect(texture.opened, isFalse);
    expect(texture.covering, isFalse);
    expect(texture.layer, isNull);
    expect(texture.floatingLayer, isNull);
    expect(transport.closed, containsAll([7, 8]));
    expect(core.closed, containsAll([7, 8]));

    final edited = _ink(1, color: 0xff334455);
    hook
      ..floating = null
      ..update([edited, tile(2, x: 40, y: 10)], 1);
    expect(hook.canPaint(edited, 1), isFalse, reason: 'direct-only falls back to painter vectors');

    await tester.pump(const Duration(milliseconds: 200));
    expect(core.opens, 2, reason: 'no immediate allocation loop during cooldown');

    hook.relieve();
    await tester.pump(const Duration(milliseconds: 350));
    expect(core.opens, 2, reason: 'repeated pressure backs off the cooldown');

    hook.update([tile(1), tile(2, x: 40, y: 10), tile(-1, mesh: square(0, 0, 4, 4))], 1);
    await tester.pump(const Duration(milliseconds: 400));
    expect(core.opens, 2, reason: 'recovery waits while writing');

    hook.update([tile(1), tile(2, x: 40, y: 10)], 1);
    await tester.pump(const Duration(milliseconds: 100));
    expect((core.opens, texture.opened), (3, true));
    hook.update([tile(1), tile(2, x: 40, y: 10)], 1);
    await tester.pump();
    expect(core.of(2).single.changed.first.runs.single.color, 0xff334455,
        reason: 'unsaved edits drawn during pressure reach the recovered target');
    hook.dispose();
    await tester.pump();
  });

  testWidgets('combined mode memory pressure relieves both direct texture and readback fallback', (tester) async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      pressureCooldown: const Duration(seconds: 5),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    final fallback = _Fallback();
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    hook.update([_ink(1)], 1);
    await tester.pump();
    hook.relieve();
    await tester.pump();
    expect(fallback.relieved, 1);
    expect(transport.closed, [7]);
    expect(texture.opened, isFalse);
    hook.dispose();
    await tester.pump();
  });

  test('floating target opening while main fails is closed and never leaked', () async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(seconds: 10),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    core.holdOpens = true;
    texture.prepareFloating();
    await pumpEventQueue();
    expect(core.pendingOpens, hasLength(1));

    transport.failed!(7, 'main lost while floating opened');
    core.holdOpens = false;
    core.pendingOpens.removeAt(0).complete();
    await pumpEventQueue();
    expect(core.closed, containsAll([7, 8]), reason: 'late floating target is closed immediately');
    expect(texture.opened, isFalse);
    await texture.dispose();
  });

  test('memory pressure during async open closes the late target without installing it', () async {
    core = _Core()..holdOpens = true;
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      pressureCooldown: const Duration(seconds: 10),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    final opening = texture.open();
    await pumpEventQueue();
    expect(core.pendingOpens, hasLength(1));

    texture.relieve();
    core.holdOpens = false;
    core.pendingOpens.removeAt(0).complete();
    await opening;
    await pumpEventQueue();
    expect(texture.opened, isFalse);
    expect(core.closed, [7], reason: 'target opened during pressure is closed immediately');
    await texture.dispose();
  });

  test('memory pressure mid-render drops the late frame and never presents it', () async {
    core = _Core()..answer = null;
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      pressureCooldown: const Duration(seconds: 10),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    texture.show([_ink(1)], 1);
    await pumpEventQueue();
    expect(core.renders, hasLength(1));

    texture.relieve();
    core.finish(core.renders.single);
    await pumpEventQueue();
    expect(transport.presented, isEmpty, reason: 'late frame after pressure is never presented');
    expect(transport.closed, [7]);
    expect(core.closed, [7]);
    expect(texture.covering, isFalse);
    await texture.dispose();
  });

  testWidgets('stale collector acknowledgement with pending 0 does not clear a newer close request', (tester) async {
    const channel = MethodChannel('canvelis/vello_texture_test_collector');
    final transport = ChannelInkTransport(channel);
    var nextSeq = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      if (call.method == 'close') {
        nextSeq += 3;
        return {'collector': 99, 'seq': nextSeq};
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    Future<void> deliverCollected(int pending, int seq) async {
      final data = const StandardMethodCodec().encodeMethodCall(
        MethodCall('collected', {'pending': pending, 'seq': seq}),
      );
      await tester.binding.defaultBinaryMessenger.handlePlatformMessage(channel.name, data, (_) {});
    }

    await transport.close(1);
    expect(transport.collectorTextureId.value, 99);

    await transport.close(2);
    expect(transport.collectorTextureId.value, 99);

    await deliverCollected(0, 3);
    expect(transport.collectorTextureId.value, 99, reason: 'stale pending=0 for seq 3 must not clear seq 6');

    expect(tester.binding.hasScheduledFrame, isTrue, reason: 'collecting goes on in the next frame');
    await tester.pump();
    await deliverCollected(1, 6);
    expect(transport.collectorTextureId.value, 99, reason: 'non-zero pending keeps collector active');
    expect(tester.binding.hasScheduledFrame, isTrue);
    await tester.pump();

    await deliverCollected(0, 6);
    expect(transport.collectorTextureId.value, isNull, reason: 'matching seq with pending=0 clears collector');
    expect(tester.binding.hasScheduledFrame, isFalse, reason: 'nothing is left to collect');

    await deliverCollected(0, 9);
    await transport.close(3);
    expect(transport.collectorTextureId.value, isNull, reason: 'already-collected seq does not re-arm collector');
  });

  test('dispose awaits in-flight close initiated by relieve', () async {
    final core = _Core();
    final transport = _Transport();
    final texture = VelloTexture(frames: Frames(), transport: transport, core: core);
    texture.open();
    await Future<void>.delayed(Duration.zero);
    expect(texture.opened, isTrue);

    final id = texture.targetId!;
    final gate = Completer<void>();
    core.closeGates[id] = gate;
    texture.relieve();
    await Future<void>.delayed(Duration.zero);
    expect(core.closed, [id]);

    var disposed = false;
    final disposeFuture = texture.dispose().then((_) => disposed = true);
    await Future<void>.delayed(Duration.zero);
    expect(disposed, isFalse);

    gate.complete();
    await disposeFuture;
    expect(disposed, isTrue);
  });

  test('dispose awaits floating idle close, delayed open, and concurrent dispose joins completion', () async {
    final core = _Core();
    final transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      transport: transport,
      core: core,
      floatingIdleDelay: const Duration(milliseconds: 10),
    );
    texture.open();
    await Future<void>.delayed(Duration.zero);
    final mainId = texture.targetId!;

    texture.prepareFloating();
    await Future<void>.delayed(Duration.zero);
    final floatId = mainId + 1;
    final floatGate = Completer<void>();
    core.closeGates[floatId] = floatGate;

    texture.show(const [], 1.0);
    await Future<void>.delayed(const Duration(milliseconds: 25));
    expect(core.closed, contains(floatId));

    var firstDone = false;
    var secondDone = false;
    final d1 = texture.dispose().then((_) => firstDone = true);
    final d2 = texture.dispose().then((_) => secondDone = true);
    await Future<void>.delayed(Duration.zero);
    expect(firstDone, isFalse);
    expect(secondDone, isFalse);

    floatGate.complete();
    await Future.wait([d1, d2]);
    expect(firstDone, isTrue);
    expect(secondDone, isTrue);
    expect(core.closed, containsAll([mainId, floatId]));
  });

  test('dispose awaits in-flight delayed core open and its late close before resolving', () async {
    final core = _Core()..holdOpens = true;
    final transport = _Transport();
    final texture = VelloTexture(frames: Frames(), transport: transport, core: core);

    final openFuture = texture.open();
    await Future<void>.delayed(Duration.zero);

    final closeGate = Completer<void>();
    core.closeGates[7] = closeGate;
    var disposed = false;
    final disposeFuture = texture.dispose().then((_) => disposed = true);
    await Future<void>.delayed(Duration.zero);
    expect(disposed, isFalse);

    core.pendingOpens.single.complete();
    await Future<void>.delayed(Duration.zero);
    expect(core.closed, [7]);
    expect(disposed, isFalse);

    closeGate.complete();
    await Future.wait([openFuture, disposeFuture]);
    expect(disposed, isTrue);
  });

  testWidgets('channel transport smoke: forwards physical size, retires, handles non-Linux close and platform refusals',
      (tester) async {
    const channel = MethodChannel('canvelis/vello_texture_test_cross_platform');
    final transport = ChannelInkTransport(channel);
    final calls = <MethodCall>[];
    String? refuseOpen;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      switch (call.method) {
        case 'open':
          if (refuseOpen case final why?) throw PlatformException(code: 'unsupported', message: why);
          final slots = (call.arguments as Map)['slots'] as int;
          return List<int>.filled(slots, 42);
        case 'present':
        case 'dropUnused':
        case 'close':
          return null;
        case 'stats':
          return {'presented': 1, 'acquired': 1, 'imported': 1, 'released': 1, 'discarded': 0, 'failure': ''};
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    Future<VelloTexture> openChannel({DirectMode mode = DirectMode.on}) async {
      final texture = VelloTexture(frames: Frames(), mode: mode, core: _Core(), transport: transport)
        ..viewport = const ui.Size(100, 80)
        ..orderAllows = true;
      await texture.open();
      return texture;
    }

    final texture = await openChannel();
    final t1 = _ink(1);
    texture.show([t1], 2);
    await tester.pump();
    final presentCall = calls.firstWhere((c) => c.method == 'present');
    final args = presentCall.arguments as Map;
    expect(args['width'], 200);
    expect(args['height'], 160);
    expect(args['slot'], 0);
    expect(args['generation'], 1);

    await texture.dispose();
    expect(transport.collectorTextureId.value, isNull, reason: 'non-Linux null close reply does not arm GL collector');

    for (final refusal in [
      'Android API 29+ is required for direct Vulkan SurfaceProducer textures',
      'Metal runs on a different GPU than Vello',
      'D3D11 runs on another GPU than the D3D12 renderer',
    ]) {
      refuseOpen = refusal;
      final auto = await openChannel(mode: DirectMode.on);
      expect(auto.opened, isFalse);
      expect(auto.failure, refusal);
      await auto.dispose();

      await expectLater(
        openChannel(mode: DirectMode.force),
        throwsA(isA<DirectUnavailable>().having((e) => e.reason, 'reason', refusal)),
      );
    }
  });

  test('DirectVelloTiles activePath tracks actual per-frame draws, mixed frames and populated-cache vector fallback',
      () async {
    final fallback = _CountingFallback();
    final texture = await opened(withCore: _Core(maxSide: 4096, budgetBytes: 64 << 20));
    final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
    final t1 = _ink(1);
    final t2 = _ink(2, x: 20);

      expect(hook.activePath, VelloPresentationPath.unavailable);

    hook.update([t1], 1);
    await pumpEventQueue();
    hook.update([tile(1)], 1);
    var recorder = ui.PictureRecorder();
    expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isTrue);
    expect(hook.activePath, VelloPresentationPath.gpuDirect);
    recorder.endRecording().dispose();

    hook.update([tile(1), tile(VelloTiles.liveId.toInt())], 1);
    fallback.paintDraws = false;
    recorder = ui.PictureRecorder();
    var canvas = ui.Canvas(recorder);
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    expect(hook.paint(canvas, tile(VelloTiles.liveId.toInt()), 1), isFalse);
    expect(hook.activePath, VelloPresentationPath.mixed);
    recorder.endRecording().dispose();

    transport.failed?.call(texture.targetId!, 'Android SurfaceProducer destroyed');
    hook.update([t1, t2], 1);
    fallback
      ..readyCount = 2
      ..gpuCount = 2
      ..paintDraws = false;
    recorder = ui.PictureRecorder();
    expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isFalse);
    expect(hook.activePath, VelloPresentationPath.unavailable,
        reason: 'populated cache must not report readback when vectors painted');
    recorder.endRecording().dispose();

    hook.update([tile(1)], 1);
    fallback
      ..paintDraws = true
      ..paintGpu = true;
    recorder = ui.PictureRecorder();
    expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isTrue);
    expect(hook.activePath, VelloPresentationPath.gpuReadback, reason: 'readback is never labeled gpuDirect');
    recorder.endRecording().dispose();

    hook.update([tile(1)], 1);
    fallback
      ..paintDraws = true
      ..paintGpu = false;
    recorder = ui.PictureRecorder();
    expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isTrue);
    expect(hook.activePath, VelloPresentationPath.cpuReadback);
    recorder.endRecording().dispose();

    hook.update([tile(1), tile(2)], 1);
    fallback
      ..paintDraws = true
      ..paintGpu = true;
    recorder = ui.PictureRecorder();
    canvas = ui.Canvas(recorder);
    expect(hook.paint(canvas, tile(1), 1), isTrue);
    fallback.paintDraws = false;
    expect(hook.paint(canvas, tile(2), 1), isFalse);
    expect(hook.activePath, VelloPresentationPath.mixed);
    recorder.endRecording().dispose();

    hook.dispose();
  });

  testWidgets('repeated poses, drops and per-slot texture ids cycle cleanly over channel transport', (tester) async {
    const channel = MethodChannel('canvelis/vello_texture_test_poses');
    final transport = ChannelInkTransport(channel);
    final presentedSlots = <int>[];
    final dropped = <(int, int)>[];
    final retired = <(int, int)>[];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
      final args = call.arguments as Map;
      switch (call.method) {
        case 'open':
          final slots = args['slots'] as int;
          return [for (var i = 0; i < slots; i++) 100 + i];
        case 'present':
          presentedSlots.add(args['slot'] as int);
          final drop = args['drop'] as Int64List;
          for (var i = 0; i + 1 < drop.length; i += 2) {
            dropped.add((drop[i], drop[i + 1]));
          }
          final retire = args['retire'] as Int64List;
          for (var i = 0; i + 1 < retire.length; i += 2) {
            retired.add((retire[i], retire[i + 1]));
          }
          return null;
        case 'dropUnused':
          dropped.add((args['slot'] as int, args['generation'] as int));
          return null;
        case 'close':
          return null;
      }
      return null;
    });
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

    final texture = VelloTexture(frames: Frames(), mode: DirectMode.on, core: _Core(), transport: transport)
      ..viewport = const ui.Size(100, 80)
      ..orderAllows = true;
    await texture.open();

    texture.show([_ink(1)], 1);
    await tester.pump();
    texture.show([tile(1)], 1);
    expect(texture.covering, isTrue);

    texture.update([tile(1, scale: 3)], 1);
    await tester.pump();
    texture.update([tile(1, scale: 9)], 1);
    await tester.pump();

    expect(presentedSlots, [0, 1, 2], reason: 'distinct slots cycle without overwriting an active texture id');
    expect(retired, contains((0, 1)), reason: 'used frame is retired');
    expect(dropped, contains((1, 2)), reason: 'unused intermediate pose is dropped');
    await texture.dispose();
  });

  test('permanent capability refusals stop direct without recovery retry loops', () async {
    for (final error in [
      'llvmpipe (LLVM 19.1.7, 256 bits) is a software adapter',
      'no Vulkan adapter: failed to find an appropriate adapter',
      'Adapter lacks VK_KHR_external_memory_fd',
      'no direct transport on the web',
    ]) {
      final permanentCore = _Core(fails: true, openError: error);
      final texture = await opened(withCore: permanentCore, recoveryDelay: Duration.zero);
      await pumpEventQueue(times: 20);
      expect(texture.opened, isFalse, reason: error);
      expect(texture.failure, contains(error));
      expect(texture.recoveries, 0, reason: '$error must not retry');
      expect(permanentCore.opens, 1, reason: '$error must open once');
      await texture.dispose();
    }
  });

  test('permanent GL interop failures stop direct without recovery retry loops', () async {
    for (final reason in [
      'OpenGL lacks GL_EXT_memory_object',
      'OpenGL runs on another GPU or driver than the Vulkan renderer',
    ]) {
      final texture = await opened(recoveryDelay: Duration.zero);
      transport.failed!(7, reason);
      await pumpEventQueue(times: 20);
      expect(texture.opened, isFalse, reason: reason);
      expect(texture.failure, reason);
      expect(texture.recoveries, 0, reason: '$reason must not retry');
      expect(core.opens, 1, reason: '$reason must not reopen');
      await texture.dispose();
    }
  });

  testWidgets('ChannelInkTransport converts MissingPluginException into permanent DirectUnavailable', (tester) async {
    const channel = MethodChannel('canvelis/vello_texture_missing_test');
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      channel,
      (_) async => throw MissingPluginException('No implementation found'),
    );
    addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
    final channelTransport = ChannelInkTransport(channel);
    final localCore = _Core();
    final texture = VelloTexture(
      frames: Frames(),
      mode: DirectMode.on,
      core: localCore,
      transport: channelTransport,
      recoveryDelay: const Duration(milliseconds: 10),
    );
    await texture.open();
    expect(texture.opened, isFalse);
    expect(texture.failure, isNotNull);
    expect(texture.recoveries, 0);
    await tester.pump(const Duration(milliseconds: 50));
    expect(localCore.opens, 1);
    expect(texture.recoveries, 0);
    await texture.dispose();
  });

  testWidgets('relieve during scheduled transient loss recovery still recovers and replays latest ink', (tester) async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 200),
      pressureCooldown: const Duration(milliseconds: 300),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    texture.show([_ink(1, color: 0xff112233)], 1);
    await tester.pump();
    expect(texture.opened, isTrue);

    transport.failed!(7, 'the Vulkan renderer is gone');
    await tester.pump();
    expect(texture.opened, isFalse);
    expect(texture.failure, 'the Vulkan renderer is gone');

    texture.relieve();
    texture.show([_ink(1, color: 0xff445566)], 1);
    await tester.pump(const Duration(milliseconds: 250));
    expect(texture.opened, isFalse);

    await tester.pump(const Duration(milliseconds: 100));
    expect((texture.opened, texture.failure, texture.recoveries), (true, null, 1));
    texture.show([tile(1)], 1);
    await tester.pump();
    expect(core.of(1).single.changed.single.runs.single.color, 0xff445566);
    await texture.dispose();
    await tester.pump();
  });

  testWidgets('pressure cooldown expiring during a delayed stale open retries once stale open resolves', (tester) async {
    core = _Core()..holdOpens = true;
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 50),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    final firstOpen = texture.open();
    await tester.pump();
    expect(core.pendingOpens, hasLength(1));

    texture.relieve();
    texture.show([_ink(1, color: 0xff778899)], 1);
    await tester.pump(const Duration(milliseconds: 150));
    expect(core.opens, 1);

    core.holdOpens = false;
    core.pendingOpens.removeAt(0).complete();
    await firstOpen;
    await tester.pump();
    expect(core.closed, [7]);
    expect((texture.opened, texture.failure, core.opens), (true, null, 2));

    texture.show([tile(1)], 1);
    await tester.pump();
    expect(core.of(1).single.changed.single.runs.single.color, 0xff778899);
    await texture.dispose();
    await tester.pump();
  });

  testWidgets('repeated relieve during overlapping pending opens backs off without storms and recovers once calm',
      (tester) async {
    core = _Core()..holdOpens = true;
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 50),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    final initial = texture.open();
    await tester.pump();

    texture.relieve();
    await tester.pump(const Duration(milliseconds: 120));
    texture.relieve();
    await tester.pump(const Duration(milliseconds: 150));
    expect(core.opens, 1);

    core.holdOpens = false;
    core.pendingOpens.removeAt(0).complete();
    await initial;
    await tester.pump();
    expect(core.opens, 1);

    await tester.pump(const Duration(milliseconds: 100));
    expect(core.closed, [7]);
    expect((texture.opened, core.opens), (true, 2));
    await texture.dispose();
    await tester.pump();
  });

  testWidgets('deferred pressure recovery after stale open still waits while writing', (tester) async {
    core = _Core()..holdOpens = true;
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 50),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    final initial = texture.open();
    await tester.pump();

    texture.relieve();
    await tester.pump(const Duration(milliseconds: 120));
    texture.writing = true;

    core.holdOpens = false;
    core.pendingOpens.removeAt(0).complete();
    await initial;
    await tester.pump(const Duration(milliseconds: 200));
    expect((texture.opened, core.opens), (false, 1));

    texture.writing = false;
    await tester.pump(const Duration(milliseconds: 60));
    expect((texture.opened, core.opens), (true, 2));
    await texture.dispose();
    await tester.pump();
  });

  testWidgets('dispose during pending stale open and deferred pressure recovery never resurrects target',
      (tester) async {
    core = _Core()..holdOpens = true;
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 50),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    final initial = texture.open();
    await tester.pump();

    texture.relieve();
    await tester.pump(const Duration(milliseconds: 120));
    final disposing = texture.dispose();
    core.holdOpens = false;
    core.pendingOpens.removeAt(0).complete();
    await initial;
    await disposing;
    await tester.pump(const Duration(milliseconds: 500));
    expect((texture.opened, core.opens), (false, 1));
    expect(core.closed, [7]);
  });

  testWidgets('relieve never retries permanent failure or exhausted transient recovery attempts', (tester) async {
    final permCore = _Core(fails: true, openError: 'llvmpipe is a software adapter');
    final permTransport = _Transport();
    final perm = VelloTexture(
      frames: Frames(),
      core: permCore,
      transport: permTransport,
      recoveryDelay: const Duration(milliseconds: 20),
      pressureCooldown: const Duration(milliseconds: 50),
    );
    await perm.open();
    expect(perm.failure, isNotNull);
    perm.relieve();
    await tester.pump(const Duration(milliseconds: 200));
    expect((perm.opened, perm.recoveries, permCore.opens), (false, 0, 1));
    await perm.dispose();

    final transientCore = _Core(fails: true, openError: 'device lost');
    final transientTransport = _Transport();
    final exhausted = VelloTexture(
      frames: Frames(),
      core: transientCore,
      transport: transientTransport,
      recoveryDelay: const Duration(milliseconds: 10),
      pressureCooldown: const Duration(milliseconds: 50),
    );
    await exhausted.open();
    await tester.pump(const Duration(milliseconds: 500));
    expect(exhausted.recoveries, VelloTexture.maxRecoveries);
    final opensAfterExhaustion = transientCore.opens;
    exhausted.relieve();
    await tester.pump(const Duration(milliseconds: 500));
    expect((exhausted.opened, exhausted.recoveries, transientCore.opens),
        (false, VelloTexture.maxRecoveries, opensAfterExhaustion));
    await exhausted.dispose();
    await tester.pump();
  });

  testWidgets('delayed transient error after second pressure preserves newer cooldown and recovers', (tester) async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 20),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    expect((texture.opened, core.opens), (true, 1));

    texture.relieve();
    core
      ..holdOpens = true
      ..fails = true
      ..openError = 'device lost';
    await tester.pump(const Duration(milliseconds: 100));
    expect((core.opens, core.pendingOpens.length), (2, 1));

    texture.relieve();
    core.pendingOpens.removeAt(0).complete();
    await tester.pump();
    expect((texture.opened, texture.failure, texture.recoveries), (false, null, 0));

    core
      ..holdOpens = false
      ..fails = false;
    await tester.pump(const Duration(milliseconds: 150));
    expect((texture.opened, core.opens), (false, 2));

    await tester.pump(const Duration(milliseconds: 60));
    expect((texture.opened, texture.failure, texture.recoveries, core.opens), (true, null, 0, 3));
    await texture.dispose();
    await tester.pump();
  });

  testWidgets('delayed permanent error after second pressure cleans up, preserves newer cooldown and recovers',
      (tester) async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 20),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    expect((texture.opened, core.opens), (true, 1));

    texture.relieve();
    transport
      ..holdOpens = true
      ..refuse = 'OpenGL lacks GL_EXT_memory_object';
    await tester.pump(const Duration(milliseconds: 100));
    expect((core.opens, transport.pendingOpens.length), (2, 1));

    texture.relieve();
    transport.pendingOpens.removeAt(0).complete();
    await tester.pump();
    expect((texture.opened, texture.failure, texture.recoveries), (false, null, 0));
    expect(core.closed, [7, 8]);

    transport
      ..holdOpens = false
      ..refuse = null;
    await tester.pump(const Duration(milliseconds: 150));
    expect((texture.opened, core.opens), (false, 2));

    await tester.pump(const Duration(milliseconds: 60));
    expect((texture.opened, texture.failure, texture.recoveries, core.opens), (true, null, 0, 3));
    await texture.dispose();
    await tester.pump();
  });

  testWidgets('delayed core permanent error after second pressure and disposal never resurrects target',
      (tester) async {
    core = _Core();
    transport = _Transport();
    final texture = VelloTexture(
      frames: Frames(),
      core: core,
      transport: transport,
      recoveryDelay: const Duration(milliseconds: 20),
      pressureCooldown: const Duration(milliseconds: 100),
    )
      ..orderAllows = true
      ..viewport = const ui.Size(100, 100);
    await texture.open();
    expect((texture.opened, core.opens), (true, 1));

    texture.relieve();
    core
      ..holdOpens = true
      ..fails = true
      ..openError = 'llvmpipe is a software adapter';
    await tester.pump(const Duration(milliseconds: 100));
    expect((core.opens, core.pendingOpens.length), (2, 1));

    texture.relieve();
    core.pendingOpens.removeAt(0).complete();
    await tester.pump();
    expect((texture.opened, texture.failure, texture.recoveries), (false, null, 0));

    core
      ..holdOpens = false
      ..fails = false;
    await texture.dispose();
    await tester.pump(const Duration(milliseconds: 500));
    expect((texture.opened, texture.failure, core.opens), (false, null, 2));
    expect(core.closed, [7]);
  });

  test('every view refusal reason is recorded without touching unrelated probes', () async {
    final unopened = VelloTexture(frames: Frames(), core: _Core(), transport: _Transport())
      ..orderAllows = true
      ..viewport = const ui.Size(100, 50);
    unopened.show([_ink(1)], 1);
    expect(unopened.lastRefuseReason, 'not_opened');
    expect(unopened.refuseReasons['not_opened'], 1);
    await unopened.dispose();

    final tiny = await opened(withCore: _Core(budgetBytes: 1024));
    tiny.show([_ink(1)], 1);
    expect(tiny.lastRefuseReason, 'over_budget');
    await tiny.dispose();

    final texture = await opened();
    addTearDown(texture.dispose);
    void expectReason(String reason, void Function() act) {
      texture.lastRefuseReason = null;
      act();
      expect(texture.lastRefuseReason, reason);
      expect(texture.refuseReasons[reason], greaterThan(0));
    }

    expectReason('order_not_allowed', () {
      texture.orderAllows = false;
      texture.show([_ink(1)], 1);
    });
    texture.orderAllows = true;
    expectReason('empty_size', () {
      texture.viewport = ui.Size.zero;
      texture.show([_ink(1)], 1);
    });
    expectReason('size_not_finite', () {
      texture.viewport = const ui.Size(double.infinity, 50);
      texture.show([_ink(1)], 1);
    });
    expectReason('size_not_whole', () {
      texture.viewport = const ui.Size(100.5, 50);
      texture.show([_ink(1)], 1);
    });
    expectReason('size_too_large', () {
      texture.viewport = const ui.Size(9000, 50);
      texture.show([_ink(1)], 1);
    });
    texture.viewport = const ui.Size(100, 50);
    expectReason('no_tiles', () => texture.show(const [], 1));
    expect(core.renders, isEmpty);
    texture.show([_ink(1)], 1);
    expectReason('extreme_zoom', () => texture.show([tile(1, scale: 1e6)], 1));
    expectReason('extreme_offset', () => texture.show([tile(1, x: 1e7)], 1));
    expect(core.renders, hasLength(1));
  });

  test('every tile refusal reason is recorded', () async {
    final texture = await opened();
    addTearDown(texture.dispose);
    StyleRun run({int color = 0xff000000, int start = 0, int count = 1, int points = 0, bool highlighter = false}) =>
        StyleRun(
          color: color,
          isHighlighter: highlighter,
          indexStart: 0,
          indexCount: 0,
          outlineStart: start,
          outlineCount: count,
          outlinePointStart: points,
          bounds: Float32List(4),
        );
    VisibleTile custom(int id, Mesh mesh, List<StyleRun>? styles, {BigInt? gen}) => VisibleTile(
          id: BigInt.from(id),
          transform: _at(0, 0),
          changedMesh: mesh,
          changedStyles: styles,
          bounds: Float32List(4),
          contentGeneration: gen,
        );
    void expectReason(String reason, List<VisibleTile> tiles) {
      texture.lastRefuseReason = null;
      texture.show(tiles, 1);
      expect(texture.lastRefuseReason, reason);
      expect(texture.refuseReasons[reason], greaterThan(0));
    }

    expectReason('no_styles', [custom(1, square(0, 0, 10, 10), const [])]);
    expectReason('translucent_color', [_ink(2, color: 0x80112233)]);
    final emptyMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List(0),
      outlineCounts: Uint32List(0),
    );
    expectReason('not_drawable', [custom(3, emptyMesh, [run()])]);
    expectReason('not_drawable', [
      custom(4, square(0, 0, 4, 4, copies: 1025), [
        for (var i = 0; i < 1025; i++) run(color: 0xfff5c518, highlighter: true, start: i, points: i * 8),
      ]),
    ]);
    final manyFloats = Float32List(400002);
    final manyMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: manyFloats,
      outlineCounts: Uint32List.fromList([200001]),
    );
    expectReason('not_drawable', [custom(5, manyMesh, [run()])]);
    final badMesh = Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([0, 0, double.infinity, 0, 4, 4, 0, 4]),
      outlineCounts: Uint32List.fromList([4]),
    );
    expectReason('bounds_not_finite', [custom(6, badMesh, [run()])]);
    texture.show([custom(7, square(0, 0, 10, 10), [run()], gen: BigInt.one)], 1);
    expectReason('old_content', [
      VisibleTile(
        id: BigInt.from(7),
        transform: _at(0, 0),
        bounds: Float32List(4),
        contentGeneration: BigInt.two,
      ),
    ]);
    expectReason('missing_ink', [tile(99)]);
  });

  test('too many tiles are refused before calling Rust and keep the GPU target open', () async {
    final texture = await opened();
    addTearDown(texture.dispose);
    final tiles = <VisibleTile>[
      _ink(1),
      for (var i = 2; i <= VelloTexture.maxTiles + 1; i++)
        VisibleTile(
          id: BigInt.from(i),
          transform: _at(0, 0),
          bounds: Float32List(4),
          clonedFrom: BigInt.one,
        ),
    ];
    texture.show(tiles, 1);
    await pumpEventQueue();
    expect(texture.lastRefuseReason, 'too_many_tiles');
    expect(core.renders, isEmpty);
    expect(texture.opened, isTrue);
    expect(texture.failure, isNull);

    texture.show([tile(1)], 1);
    await pumpEventQueue();
    expect(core.renders, hasLength(1));
  });
}

class _CountingFallback extends _Fallback {
  int readyCount = 0;
  int gpuCount = 0;
  bool paintDraws = true;
  bool paintGpu = true;
  int _gpuDraws = 0;
  int _cpuDraws = 0;

  @override
  int get ready => readyCount;

  @override
  int get gpuTiles => gpuCount;

  @override
  int get debugGpuDraws => _gpuDraws;

  @override
  int get debugCpuDraws => _cpuDraws;

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    if (!paintDraws) return false;
    if (paintGpu) {
      _gpuDraws++;
    } else {
      _cpuDraws++;
    }
    return true;
  }
}

class _Rasterizer implements VelloRasterizer {
  _Rasterizer(this._raster);

  final Future<VelloResult?> Function(VelloRequest) _raster;

  @override
  Future<VelloResult?> raster(VelloRequest request) => _raster(request);
}
