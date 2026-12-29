import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart'
    show CanvasPainter, FlutterPresenter, InkPresentationPath, RecordingPainter, ScreenExport;
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/api.dart'
    show VelloDirectFrame, VelloDirectStatus, VelloDirectTarget, VelloInkTile, VelloPicture, VelloTint;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart' show coreChanged;

const _viewport = Size(1920, 1080);
const _westonSize = Size(1440, 1000);
const _inkArea = Rect.fromLTRB(320, 200, 1640, 940);
const _lassoArea = Rect.fromLTRB(240, 140, 1720, 1010);
const _sampleArea = Rect.fromLTRB(320, 200, 1280, 880);
const _greenPen = 0xff2e7d32;
const _yellowHighlighter = 0xfff5c518;

Offset _dragStep(Offset by, double t) => Offset(by.dx * t, by.dy * t + math.sin(t * 12) * 20);

Offset _dragEnd(Offset by) => _dragStep(by, 1);

Offset? _shared(List<VisibleTile> before, List<VisibleTile> after) {
  final was = {for (final tile in before) tile.id: tile.bounds};
  Offset? shift;
  for (final tile in after) {
    final old = was[tile.id];
    if (old == null) continue;
    final moved = Offset(tile.bounds[0] - old[0], tile.bounds[1] - old[1]);
    if (shift != null && (moved - shift).distance > 0.01) return null;
    shift = moved;
  }
  return shift;
}

class _SlotState {
  String kind = 'free';
  int generation = 0;
  VelloPicture? picture;
  Map<BigInt, VelloInkTile>? tiles;
}

class _Ring {
  _Ring(int slots) : states = [for (var i = 0; i < slots; i++) _SlotState()];

  final List<_SlotState> states;
  int newestTaken = 0;

  int? begin() {
    final pick = states.indexWhere((s) => s.kind == 'free');
    if (pick < 0) return null;
    states[pick].kind = 'rendering';
    return pick;
  }

  void finish(int slot, int generation, VelloPicture picture, Map<BigInt, VelloInkTile> snapshot) {
    states[slot]
      ..kind = 'ready'
      ..generation = generation
      ..picture = picture
      ..tiles = snapshot;
  }

  VelloDirectStatus acquire(int slot, int generation) {
    if (slot < 0 || slot >= states.length) return VelloDirectStatus.invalid;
    final state = states[slot];
    if (state.kind == 'ready' && state.generation == generation && generation > newestTaken) {
      state.kind = 'held';
      newestTaken = generation;
      return VelloDirectStatus.ready;
    }
    return VelloDirectStatus.stale;
  }

  VelloDirectStatus release(int slot, int generation) {
    if (slot < 0 || slot >= states.length) return VelloDirectStatus.invalid;
    final state = states[slot];
    if (state.kind == 'held' && state.generation == generation) {
      state
        ..kind = 'free'
        ..generation = 0
        ..picture = null
        ..tiles = null;
      return VelloDirectStatus.ready;
    }
    return VelloDirectStatus.stale;
  }

  VelloDirectStatus discard(int slot, int generation) {
    if (slot < 0 || slot >= states.length) return VelloDirectStatus.invalid;
    final state = states[slot];
    if (state.kind == 'ready' && state.generation == generation) {
      state
        ..kind = 'free'
        ..generation = 0
        ..picture = null
        ..tiles = null;
      return VelloDirectStatus.ready;
    }
    return VelloDirectStatus.stale;
  }
}

class _CoreTarget {
  _CoreTarget(this.id, this.slots) : ring = _Ring(slots);

  final int id;
  final int slots;
  final _Ring ring;
  final tiles = <BigInt, VelloInkTile>{};
  bool closed = false;
}

class _PendingRender {
  _PendingRender(this.remainingPumps, this.run);

  int remainingPumps;
  final void Function() run;
}

class _SimCore implements DirectCore {
  _SimCore({required this.renderPumps});

  final int renderPumps;
  final targets = <int, _CoreTarget>{};
  final statusCounts = <String, int>{};
  final invalidReasons = <String>[];
  final pending = <_PendingRender>[];
  int nextTargetId = 1;

  void _count(VelloDirectStatus status) {
    statusCounts[status.name] = (statusCounts[status.name] ?? 0) + 1;
  }

  void tick() {
    if (pending.isEmpty) return;
    final ready = <_PendingRender>[];
    pending.removeWhere((item) {
      if (--item.remainingPumps <= 0) {
        ready.add(item);
        return true;
      }
      return false;
    });
    for (final item in ready) {
      item.run();
    }
  }

  void flushAll() {
    final ready = List<_PendingRender>.of(pending);
    pending.clear();
    for (final item in ready) {
      item.run();
    }
  }

  @override
  Future<VelloDirectTarget> open() async {
    final id = nextTargetId++;
    targets[id] = _CoreTarget(id, 3);
    return VelloDirectTarget(
      id: id,
      slots: 3,
      adapter: 'sim-vk',
      deviceUuid: Uint8List(16),
      driverUuid: Uint8List(16),
      entry: 1,
      maxSide: 8192,
      budgetBytes: BigInt.from(1 << 30),
    );
  }

  VelloDirectFrame _execute(
    int targetId,
    int generation,
    List<VelloInkTile> changed,
    List<BigInt> keep,
    VelloPicture picture,
  ) {
    VelloDirectFrame refuse(VelloDirectStatus status, [String? reason]) {
      _count(status);
      if (reason != null) invalidReasons.add('t$targetId g$generation: $reason');
      return VelloDirectFrame(
        status: status,
        slot: 0,
        generation: generation,
        width: picture.width,
        height: picture.height,
      );
    }

    final target = targets[targetId];
    if (target == null || target.closed) return refuse(VelloDirectStatus.gone);
    if (generation <= 0) return refuse(VelloDirectStatus.invalid, 'bad generation');

    final keepSet = keep.toSet();
    target.tiles.removeWhere((id, _) => !keepSet.contains(id));
    for (final tile in changed) {
      if (tile.points.length > 400000) return refuse(VelloDirectStatus.invalid, 'points=${tile.points.length}');
      if (tile.runs.isEmpty || tile.runs.length > 1024) {
        return refuse(VelloDirectStatus.invalid, 'runs=${tile.runs.length}');
      }
      var at = 0;
      for (final n in tile.counts) {
        at += n * 2;
      }
      if (at != tile.points.length) return refuse(VelloDirectStatus.invalid, 'count mismatch');
      target.tiles[tile.id] = tile;
    }

    if (picture.width <= 0 || picture.height <= 0 || picture.width > 8192 || picture.height > 8192) {
      return refuse(VelloDirectStatus.invalid, 'bad size ${picture.width}x${picture.height}');
    }
    for (final placement in picture.placements) {
      if (!target.tiles.containsKey(placement.tile)) {
        return refuse(VelloDirectStatus.invalid, 'missing tile ${placement.tile}');
      }
    }

    final slot = target.ring.begin();
    if (slot == null) return refuse(VelloDirectStatus.busy);
    final snapshot = {
      for (final placement in picture.placements) placement.tile: target.tiles[placement.tile]!,
    };
    target.ring.finish(slot, generation, picture, snapshot);
    _count(VelloDirectStatus.ready);
    return VelloDirectFrame(
      status: VelloDirectStatus.ready,
      slot: slot,
      generation: generation,
      width: picture.width,
      height: picture.height,
    );
  }

  @override
  Future<VelloDirectFrame> render(
    int target,
    int generation,
    List<VelloInkTile> changed,
    List<BigInt> keep,
    VelloPicture picture,
  ) {
    if (renderPumps <= 0) {
      return Future.value(_execute(target, generation, changed, keep, picture));
    }
    final completer = Completer<VelloDirectFrame>();
    pending.add(_PendingRender(renderPumps, () {
      completer.complete(_execute(target, generation, changed, keep, picture));
    }));
    return completer.future;
  }

  @override
  VelloDirectStatus discard(int targetId, int slot, int generation) {
    final target = targets[targetId];
    if (target == null || target.closed) return VelloDirectStatus.gone;
    return target.ring.discard(slot, generation);
  }

  VelloDirectStatus acquire(int targetId, int slot, int generation) {
    final target = targets[targetId];
    if (target == null || target.closed) return VelloDirectStatus.gone;
    return target.ring.acquire(slot, generation);
  }

  VelloDirectStatus release(int targetId, int slot, int generation) {
    final target = targets[targetId];
    if (target == null || target.closed) return VelloDirectStatus.gone;
    return target.ring.release(slot, generation);
  }

  @override
  Future<void> close(int targetId) async {
    final target = targets.remove(targetId);
    if (target != null) target.closed = true;
  }
}

class _Binding {
  int generation = 0;
  bool acquired = false;
}

class _Retire {
  _Retire(this.slot, this.generation, this.after);

  final int slot;
  final int generation;
  final int after;
}

class _TransportTarget {
  _TransportTarget(this.id, this.slots, this.textureIds)
      : bindings = [for (var i = 0; i < slots; i++) _Binding()];

  final int id;
  final int slots;
  final List<int> textureIds;
  final List<_Binding> bindings;
  final retiring = <_Retire>[];
  String failure = '';
  bool closed = false;
  int presented = 0;
  int acquired = 0;
  int released = 0;
  int discarded = 0;
}

class _SimTransport implements InkTextureTransport {
  _SimTransport(this.simCore);

  final _SimCore simCore;
  final targets = <int, _TransportTarget>{};
  final byTextureId = <int, (int targetId, int slot)>{};
  final failureCallbacks = <int, void Function(int, String)>{};
  final errors = <String>[];
  void Function(int target, String reason)? _pendingCallback;
  int nextTextureId = 100;

  @override
  set onFailed(void Function(int target, String reason)? callback) => _pendingCallback = callback;

  void fail(int targetId, String reason) {
    final target = targets[targetId];
    if (target == null || target.failure.isNotEmpty) return;
    target.failure = reason;
    failureCallbacks[targetId]?.call(targetId, reason);
  }

  void _failInternal(_TransportTarget target, String reason) {
    if (target.failure.isNotEmpty) return;
    target.failure = reason;
    errors.add('t${target.id}: $reason');
    failureCallbacks[target.id]?.call(target.id, reason);
  }

  (VelloPicture, Map<BigInt, VelloInkTile>)? pictureForTexture(int textureId) {
    final mapped = byTextureId[textureId];
    if (mapped == null) return null;
    final (targetId, slot) = mapped;
    final target = targets[targetId];
    if (target == null || target.closed || target.failure.isNotEmpty) return null;
    final coreTarget = simCore.targets[targetId];
    if (coreTarget == null || slot < 0 || slot >= coreTarget.ring.states.length) return null;
    final binding = target.bindings[slot];
    final state = coreTarget.ring.states[slot];
    if (!binding.acquired || state.kind != 'held' || binding.generation != state.generation) return null;
    if (state.picture == null || state.tiles == null) return null;
    return (state.picture!, state.tiles!);
  }

  @override
  Future<List<int>> open(VelloDirectTarget target) async {
    final id = target.id.toInt();
    final cb = _pendingCallback;
    _pendingCallback = null;
    if (cb != null) failureCallbacks[id] = cb;
    final ids = [for (var i = 0; i < target.slots; i++) nextTextureId++];
    targets[id] = _TransportTarget(id, target.slots, ids);
    for (var s = 0; s < ids.length; s++) {
      byTextureId[ids[s]] = (id, s);
    }
    return ids;
  }

  @override
  Future<void> present(
    int targetId,
    int slot,
    int generation, {
    required List<(int, int)> retire,
    required List<(int, int)> drop,
    int? width,
    int? height,
  }) async {
    final target = targets[targetId];
    if (target == null || target.closed) {
      errors.add('present closed t$targetId');
      throw const DirectUnavailable('target closed');
    }
    if (target.failure.isNotEmpty) throw DirectUnavailable(target.failure);
    for (final (s, g) in drop) {
      final binding = target.bindings[s];
      if (binding.generation != g || binding.acquired) continue;
      if (simCore.discard(targetId, s, g) == VelloDirectStatus.ready) target.discarded++;
      target.bindings[s] = _Binding();
    }
    if (target.bindings[slot].generation != 0) {
      final msg = 'slot is not free t$targetId s$slot';
      errors.add(msg);
      throw const DirectUnavailable('slot is not free');
    }
    target.bindings[slot] = _Binding()
      ..generation = generation
      ..acquired = false;
    for (final (s, g) in retire) {
      target.retiring.add(_Retire(s, g, generation));
    }
    target.presented++;
  }

  void populate(int textureId) {
    final mapped = byTextureId[textureId];
    if (mapped == null) return;
    final (targetId, slot) = mapped;
    final target = targets[targetId];
    if (target == null || target.closed || target.failure.isNotEmpty) return;
    final binding = target.bindings[slot];
    if (binding.generation == 0 || binding.acquired) return;
    final acq = simCore.acquire(targetId, slot, binding.generation);
    if (acq == VelloDirectStatus.lost || acq == VelloDirectStatus.gone) {
      _failInternal(target, 'the Vulkan renderer is gone');
      return;
    }
    if (acq != VelloDirectStatus.ready) {
      _failInternal(target, 'refused acquire ${acq.name}');
      return;
    }
    binding.acquired = true;
    target.acquired++;
    final later = <_Retire>[];
    final released = <_Retire>[];
    for (final r in target.retiring) {
      if (r.after > binding.generation) {
        later.add(r);
        continue;
      }
      final rb = target.bindings[r.slot];
      if (rb.generation != r.generation) continue;
      if (rb.acquired) {
        released.add(r);
      } else {
        if (simCore.discard(targetId, r.slot, r.generation) != VelloDirectStatus.ready) {
          _failInternal(target, 'discard failed');
          return;
        }
        target.discarded++;
      }
      target.bindings[r.slot] = _Binding();
    }
    target.retiring
      ..clear()
      ..addAll(later);
    for (final r in released) {
      if (simCore.release(targetId, r.slot, r.generation) != VelloDirectStatus.ready) {
        _failInternal(target, 'release failed');
        return;
      }
      target.released++;
    }
  }

  @override
  Future<void> dropUnused(int targetId, int slot, int generation) async {
    final target = targets[targetId];
    if (target == null || target.closed) return;
    final binding = target.bindings[slot];
    if (binding.generation != generation ||
        binding.acquired ||
        simCore.discard(targetId, slot, generation) != VelloDirectStatus.ready) {
      errors.add('dropUnused fail t$targetId s$slot g$generation');
      throw const DirectUnavailable('the image could not be dropped unused');
    }
    target.bindings[slot] = _Binding();
    target.discarded++;
  }

  @override
  Future<void> close(int targetId) async {
    failureCallbacks.remove(targetId);
    final target = targets.remove(targetId);
    if (target == null) return;
    target.closed = true;
    for (var s = 0; s < target.bindings.length; s++) {
      final b = target.bindings[s];
      if (b.generation != 0 && !b.acquired) simCore.discard(targetId, s, b.generation);
    }
    for (final id in target.textureIds) {
      byTextureId.remove(id);
    }
  }

  @override
  Future<Map<String, Object?>> stats(int targetId) async {
    final target = targets[targetId];
    if (target == null) return const {};
    return {
      'presented': target.presented,
      'acquired': target.acquired,
      'released': target.released,
      'discarded': target.discarded,
      'failure': target.failure,
    };
  }
}

class _SimFrames extends FrameOwner {
  _SimFrames(this.wake) : super(redraw: wake);

  final VoidCallback wake;
  bool active = true;
  bool _queued = false;

  @override
  void changed(FrameReason reason) {
    super.changed(reason);
    if (!active || _queued) return;
    if (SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks) {
      _queued = true;
      SchedulerBinding.instance.addPostFrameCallback((_) {
        _queued = false;
        if (active) wake();
      });
    } else {
      wake();
    }
  }
}

Future<void> _seedStrokes(int count, double zoom) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.setTool(tool: core.Tool.draw);
  core.setPenStyle(color: 0xff000000, widthPx: 3);
  core.frame(width: _viewport.width, height: _viewport.height, frameIntervalUs: BigInt.from(8333));
  if (zoom != 1) core.zoomAt(x: _viewport.width / 2, y: _viewport.height / 2, factor: zoom);
  final random = math.Random(42);
  final rows = math.sqrt(count * _inkArea.height / _inkArea.width).ceil();
  final perRow = (count / rows).ceil();
  for (var i = 0; i < count; i++) {
    final x = _inkArea.left + (i % perRow + random.nextDouble()) * _inkArea.width / perRow;
    final y = _inkArea.top + (i ~/ perRow + random.nextDouble()) * _inkArea.height / rows;
    final id = BigInt.from(i + 1);
    core.pointerDown(id: id, x: x, y: y, tUs: BigInt.zero);
    core.pointerMove(
      id: id,
      x: x + 4 + random.nextDouble() * 6,
      y: y + random.nextDouble() * 6 - 3,
      tUs: BigInt.from(8000),
    );
    core.pointerMove(
      id: id,
      x: x + 8 + random.nextDouble() * 8,
      y: y + random.nextDouble() * 8 - 4,
      tUs: BigInt.from(16000),
    );
    core.pointerUp(id: id, tUs: BigInt.from(24000));
  }
}

class _Harness {
  _Harness({
    required this.simCore,
    required this.simTransport,
    required this.frames,
    required this.texture,
    required this.direct,
    required this.presenter,
  });

  final _SimCore simCore;
  final _SimTransport simTransport;
  final _SimFrames frames;
  final VelloTexture texture;
  final DirectVelloTiles direct;
  final FlutterPresenter presenter;

  final surface = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);

  CanvasPainter painter(WidgetTester tester) =>
      tester.widget<CustomPaint>(surface).painter! as CanvasPainter;

  Future<void> tick(
    WidgetTester tester, {
    required bool populate,
    Duration step = const Duration(milliseconds: 16),
  }) async {
    simCore.tick();
    await tester.pump(step);
    if (populate) {
      final ids = [for (final t in tester.widgetList<Texture>(find.byType(Texture))) t.textureId];
      for (final id in ids) {
        simTransport.populate(id);
      }
    }
  }

  Future<void> close(WidgetTester tester) async {
    frames.active = false;
    simCore.flushAll();
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
    await texture.flushCloses();
    frames.close();
  }
}

Future<_Harness> _mount(
  WidgetTester tester, {
  required double zoom,
  required int strokes,
  required int renderPumps,
  bool populate = true,
}) async {
  tester.view.devicePixelRatio = 1.0;
  tester.view.physicalSize = _westonSize;
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(tester.view.resetPhysicalSize);
  await _seedStrokes(strokes, zoom);

  final simCore = _SimCore(renderPumps: renderPumps);
  final simTransport = _SimTransport(simCore);
  late _SimFrames frames;
  late VelloTexture texture;
  late DirectVelloTiles direct;
  late FlutterPresenter presenter;

  final records = RunRecords();
  var settings = const DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left);
  await tester.pumpWidget(
    OverflowBox(
      alignment: Alignment.topLeft,
      minWidth: 0,
      maxWidth: _viewport.width,
      minHeight: 0,
      maxHeight: _viewport.height,
      child: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(size: _viewport),
          child: SizedBox.fromSize(
            size: _viewport,
            child: VelloGlCollector(
              child: MaterialApp(
                home: CanvasScreen(
                  inkLayer: false,
                  records: records,
                  settings: settings,
                  onUpdateSettings: (next) async => settings = next,
                  presenter: (images) {
                    frames = _SimFrames(() => coreChanged(tester));
                    final fallback = VelloTiles(frames, preferGpu: false, memory: images.memory);
                    texture = VelloTexture(
                      frames: frames,
                      mode: DirectMode.on,
                      core: simCore,
                      transport: simTransport,
                      memory: images.memory,
                    );
                    direct = DirectVelloTiles(frames, fallback: fallback)..texture = texture;
                    presenter = FlutterPresenter(
                      embeds: images,
                      vello: direct,
                      onRetainedAcks: (acks) => core.acknowledgeRetainedTiles(acks: acks),
                    );
                    return presenter;
                  },
                ),
              ),
            ),
          ),
        ),
      ),
    ),
  );
  final harness = _Harness(
    simCore: simCore,
    simTransport: simTransport,
    frames: frames,
    texture: texture,
    direct: direct,
    presenter: presenter,
  );
  await harness.tick(tester, populate: populate);
  await harness.tick(tester, populate: populate);
  expect(tester.view.physicalSize, _westonSize);
  expect(tester.getSize(harness.surface), _viewport);
  return harness;
}

Future<int> _lassoAndClone(
  WidgetTester tester,
  _Harness harness, {
  required int expectedStrokes,
  required int pumpsAfterClone,
  required bool populate,
  Duration step = const Duration(milliseconds: 16),
}) async {
  await tester.tap(find.byTooltip('Select'));
  await harness.tick(tester, populate: populate, step: step);
  final ring = [
    _lassoArea.topLeft,
    _lassoArea.topRight,
    _lassoArea.bottomRight,
    _lassoArea.bottomLeft,
    _lassoArea.topLeft.translate(0, 1),
  ];
  final lasso = await tester.startGesture(ring.first, kind: PointerDeviceKind.mouse);
  await harness.tick(tester, populate: populate, step: step);
  for (var i = 1; i < ring.length; i++) {
    for (var s = 1; s <= 8; s++) {
      await lasso.moveTo(Offset.lerp(ring[i - 1], ring[i], s / 8)!);
      await harness.tick(tester, populate: populate, step: step);
    }
  }
  await lasso.up();
  await harness.tick(tester, populate: populate, step: step);
  final selected = core.selectionCount();
  expect(selected, inInclusiveRange(expectedStrokes, expectedStrokes + 1));

  await tester.tap(find.byTooltip('Clone (Ctrl+D)'));
  for (var i = 0; i < pumpsAfterClone; i++) {
    await harness.tick(tester, populate: populate, step: step);
  }
  expect(core.selectionCount(), selected);
  return selected;
}

ui.Path _runPath(VelloInkTile tile, core.VelloInkRun run) {
  final path = ui.Path();
  var point = run.outlinePointStart;
  for (var c = 0; c < run.outlineCount; c++) {
    final count = tile.counts[run.outlineStart + c];
    final points = <ui.Offset>[];
    for (var i = 0; i < count; i++) {
      points.add(ui.Offset(tile.points[point], tile.points[point + 1]));
      point += 2;
    }
    if (points.isNotEmpty) path.addPolygon(points, true);
  }
  return path;
}

ui.BlendMode _blendFor(VelloTint? tint) => switch (tint) {
  VelloTint.darken => ui.BlendMode.darken,
  VelloTint.multiply => ui.BlendMode.multiply,
  _ => ui.BlendMode.srcOver,
};

void _paintVelloPicture(ui.Canvas canvas, VelloPicture picture, Map<BigInt, VelloInkTile> tiles) {
  final shown = <({ui.Path path, ui.Rect bounds, int color, VelloTint? tint, Matrix4 at})>[];
  for (final placement in picture.placements) {
    final tile = tiles[placement.tile];
    if (tile == null) continue;
    final cos = placement.angle == 0 ? 1.0 : math.cos(placement.angle);
    final sin = placement.angle == 0 ? 0.0 : math.sin(placement.angle);
    final a = placement.scale * cos;
    final b = placement.scale * sin;
    final matrix = Matrix4(a, b, 0, 0, -b, a, 0, 0, 0, 0, 1, 0, placement.dx, placement.dy, 0, 1);
    for (final run in tile.runs) {
      final path = _runPath(tile, run);
      final bounds = MatrixUtils.transformRect(matrix, path.getBounds());
      shown.add((path: path, bounds: bounds, color: run.color, tint: run.tint, at: matrix));
    }
  }
  final tints = <int>[];
  final pens = <int>[];
  for (var i = 0; i < shown.length; i++) {
    if (shown[i].tint != null) {
      tints.add(i);
    } else {
      pens.add(i);
    }
  }
  for (final penIndex in pens) {
    final pen = shown[penIndex];
    final above = [
      for (final tintIndex in tints)
        if (tintIndex > penIndex && shown[tintIndex].bounds.overlaps(pen.bounds)) shown[tintIndex],
    ];
    if (above.isEmpty) {
      canvas
        ..save()
        ..transform(pen.at.storage)
        ..drawPath(pen.path, ui.Paint()..color = ui.Color(pen.color))
        ..restore();
      continue;
    }
    final bounds = pen.bounds.inflate(2);
    canvas
      ..save()
      ..clipPath(pen.path.transform(pen.at.storage))
      ..saveLayer(bounds, ui.Paint())
      ..drawRect(bounds, ui.Paint()..color = ui.Color(pen.color));
    for (final tint in above) {
      canvas
        ..save()
        ..transform(tint.at.storage)
        ..drawPath(
          tint.path,
          ui.Paint()
            ..color = ui.Color(tint.color)
            ..blendMode = _blendFor(tint.tint),
        )
        ..restore();
    }
    canvas
      ..restore()
      ..restore();
  }
}

Future<ByteData> _pictureBytes(WidgetTester tester, ui.Picture picture) async {
  final image = picture.toImageSync(_viewport.width.round(), _viewport.height.round());
  picture.dispose();
  try {
    return (await tester.runAsync(image.toByteData))!;
  } finally {
    image.dispose();
  }
}

Future<ByteData> _renderShownFrame(WidgetTester tester, _Harness harness) async {
  final painter = harness.painter(tester);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final presenter = harness.presenter;
  presenter.paintScreen(canvas, painter.frame, pixelRatio: 1.0, deviceAligned: true, selectionChrome: false);
  if (harness.direct.usedInLastPaint) {
    final textures = tester.widgetList<Texture>(find.byType(Texture)).toList();
    if (textures.isNotEmpty) {
      final mainLayer = harness.simTransport.pictureForTexture(textures.first.textureId);
      if (mainLayer != null) {
        canvas.save();
        if (harness.texture.kept case final kept?) canvas.clipRect(kept, doAntiAlias: false);
        if (harness.texture.patch case final patch?) {
          canvas.clipPath(
            ui.Path()
              ..fillType = ui.PathFillType.evenOdd
              ..addRect(ui.Offset.zero & _viewport)
              ..addRect(patch),
          );
        }
        if (harness.texture.moved case final moved?) canvas.transform(moved.storage);
        _paintVelloPicture(canvas, mainLayer.$1, mainLayer.$2);
        canvas.restore();
      }
    }
    if (presenter.leftBetween) presenter.paintBetween(canvas);
    if (harness.texture.showsFloating && textures.length > 1) {
      final floatLayer = harness.simTransport.pictureForTexture(textures[1].textureId);
      if (floatLayer != null) {
        _paintVelloPicture(canvas, floatLayer.$1, floatLayer.$2);
      }
    }
    if (presenter.leftAbove) presenter.paintAbove(canvas);
  }
  return _pictureBytes(tester, recorder.endRecording());
}

Future<ByteData> _renderReferenceFrame(WidgetTester tester, _Harness harness) async {
  final presenter = harness.presenter;
  final reference = presenter.createExportPresenter(decoded: presenter.embeds);
  try {
    final recorder = ui.PictureRecorder();
    reference.paintExportScreen(ui.Canvas(recorder), harness.painter(tester).frame, pixelRatio: 1.0);
    return await _pictureBytes(tester, recorder.endRecording());
  } finally {
    reference.dispose();
  }
}

int _channelGap(int a, int b) {
  var most = 0;
  for (var shift = 8; shift < 32; shift += 8) {
    most = math.max(most, (((a >> shift) & 0xff) - ((b >> shift) & 0xff)).abs());
  }
  return most;
}

typedef _SampleDiff = ({
  int ink,
  int far,
  int stray,
  int greenInk,
  int greenMissing,
  int highlighterInk,
  int highlighterMissing,
  String highlighterDetails,
});

void _expectColors(_SampleDiff diff, {required bool highlight}) {
  expect(diff.greenInk - diff.greenMissing, greaterThan(100), reason: 'shown green pen');
  expect(diff.greenMissing / diff.greenInk, lessThan(0.01), reason: 'missing green pen');
  if (highlight) {
    expect(
      diff.highlighterInk - diff.highlighterMissing,
      greaterThan(100),
      reason: 'shown highlighter ${diff.highlighterDetails}',
    );
    expect(
      diff.highlighterMissing / diff.highlighterInk,
      lessThan(0.01),
      reason: 'missing highlighter ${diff.highlighterDetails}',
    );
  }
}

bool _green(int rgba) {
  final g = (rgba >> 16) & 0xff;
  return g > (rgba >> 24) + 40 && g > ((rgba >> 8) & 0xff) + 40;
}

bool _highlight(int rgba) {
  final r = rgba >> 24;
  final g = (rgba >> 16) & 0xff;
  final b = (rgba >> 8) & 0xff;
  return r > 200 && g > 190 && b < 200 && r - b > 40;
}

_SampleDiff _compareSample(
  ByteData shown,
  ByteData reference, {
  Rect area = _sampleArea,
}) {
  final width = _viewport.width.round();
  final paper = reference.getUint32(0);
  var ink = 0;
  var far = 0;
  var stray = 0;
  var greenInk = 0;
  var greenMissing = 0;
  var highlighterInk = 0;
  var highlighterMissing = 0;
  var contourMisses = 0;
  var thresholdCrossings = 0;
  final worst = <String, int>{};
  final examples = <String, String>{};
  String rgb(int rgba) => (rgba >> 8).toRadixString(16).padLeft(6, '0');
  bool inMask(int i) {
    final pixel = reference.getUint32(i);
    return _highlight(pixel) && _channelGap(pixel, paper) > 64;
  }

  for (var y = area.top.round(); y < area.bottom.round(); y++) {
    for (var x = area.left.round(); x < area.right.round(); x++) {
      final i = (y * width + x) * 4;
      final ref = reference.getUint32(i);
      final actual = shown.getUint32(i);
      final gap = _channelGap(actual, ref);
      if (_channelGap(ref, paper) > 64) {
        ink++;
        if (gap > 64) far++;
        if (_green(ref)) {
          greenInk++;
          if (!_green(actual) || gap > 64) greenMissing++;
        }
        if (_highlight(ref)) {
          highlighterInk++;
          if (!_highlight(actual) || gap > 64) {
            highlighterMissing++;
            if (gap <= 64) thresholdCrossings++;
            final contour = x == area.left.round() || x + 1 == area.right.round() ||
                y == area.top.round() || y + 1 == area.bottom.round() ||
                !inMask(i - 4) || !inMask(i + 4) || !inMask(i - width * 4) || !inMask(i + width * 4);
            if (contour) contourMisses++;
            final region = contour ? 'contour' : 'core';
            if (gap > (worst[region] ?? 0)) {
              worst[region] = gap;
              examples[region] = '($x,$y) gap=$gap ref=#${rgb(ref)} shown=#${rgb(actual)}';
            }
          }
        }
      } else if (gap > 64) {
        stray++;
      }
    }
  }
  return (
    ink: ink,
    far: far,
    stray: stray,
    greenInk: greenInk,
    greenMissing: greenMissing,
    highlighterInk: highlighterInk,
    highlighterMissing: highlighterMissing,
    highlighterDetails: '$highlighterMissing/$highlighterInk contour=$contourMisses '
        'core=${highlighterMissing - contourMisses} thresholdOnly=$thresholdCrossings worst=$examples',
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  test('only the acquired generation is visible through a texture', () async {
    final renderer = _SimCore(renderPumps: 0);
    final transport = _SimTransport(renderer);
    final target = await renderer.open();
    final id = target.id.toInt();
    final textures = await transport.open(target);
    const picture = VelloPicture(width: 1, height: 1, pages: [], placements: []);
    final frame = await renderer.render(id, 1, [], [], picture);
    final texture = textures[frame.slot];
    await transport.present(id, frame.slot, 1, retire: [], drop: []);
    expect(transport.pictureForTexture(texture), isNull);
    transport.populate(texture);
    expect(transport.pictureForTexture(texture)?.$1, same(picture));
    expect(renderer.release(id, frame.slot, 1), VelloDirectStatus.ready);
    final reused = await renderer.render(id, 2, [], [], picture);
    expect(reused.slot, frame.slot);
    expect(renderer.acquire(id, reused.slot, 2), VelloDirectStatus.ready);
    expect(transport.pictureForTexture(texture), isNull);
  });

  testWidgets('a texture tints only the pen outline inside its bounds', (tester) async {
    final tile = VelloInkTile(
      id: BigInt.one,
      points: Float32List.fromList([0, 0, 16, 0, 0, 16, 0, 0, 16, 0, 16, 8, 0, 8]),
      counts: Uint32List.fromList([3, 4]),
      runs: const [
        core.VelloInkRun(color: 0xff409020, outlineStart: 0, outlineCount: 1, outlinePointStart: 0),
        core.VelloInkRun(
          color: 0xff80ff10,
          tint: VelloTint.darken,
          outlineStart: 1,
          outlineCount: 1,
          outlinePointStart: 6,
        ),
      ],
    );
    final picture = VelloPicture(
      width: 32,
      height: 32,
      pages: const [],
      placements: [core.VelloPlacement(tile: tile.id, scale: 1, angle: 0, dx: 4, dy: 4)],
    );
    final recorder = ui.PictureRecorder();
    _paintVelloPicture(ui.Canvas(recorder), picture, {tile.id: tile});
    final bytes = await _pictureBytes(tester, recorder.endRecording());
    int pixel(int x, int y) => bytes.getUint32((y * _viewport.width.round() + x) * 4);
    expect(pixel(7, 7), 0x409010ff, reason: 'tinted pen');
    expect(pixel(6, 14), 0x409020ff, reason: 'untinted pen');
    expect(pixel(18, 10), 0, reason: 'transparent outside the triangle');
  });

  test('a missing colored segment fails even below one percent global error', () {
    final reference = ByteData(1024 * 4)..setUint32(0, 0xffffffff);
    for (var x = 1; x < 1024; x++) {
      reference.setUint32(x * 4, x <= 200 ? 0x2e7d32ff : x <= 400 ? 0xfbe79eff : 0x000000ff);
    }
    for (final start in [50, 250]) {
      final shown = ByteData.sublistView(Uint8List.fromList(reference.buffer.asUint8List()));
      for (var x = start; x < start + 8; x++) {
        shown.setUint32(x * 4, 0xffffffff);
      }
      final diff = _compareSample(shown, reference, area: const Rect.fromLTWH(1, 0, 1023, 1));
      expect(diff.far / diff.ink, lessThan(0.01));
      expect(diff.greenMissing, start == 50 ? 8 : 0);
      expect(diff.highlighterMissing, start == 250 ? 8 : 0);
      expect(() => _expectColors(diff, highlight: true), throwsA(isA<TestFailure>()));
    }
  });

  group('clone-to-pen slot retirement', () {
    testWidgets('reproduces busy stall when GL populate never runs', (tester) async {
      const step = Duration(milliseconds: 16);
      Future<int> runStall(
        _Harness harness, {
        required int pumpsAfterClone,
        required void Function() onPenStep,
      }) async {
        final firstPen = await tester.startGesture(
          const Offset(900, 520),
          kind: PointerDeviceKind.stylus,
          buttons: kPrimaryButton,
        );
        await harness.tick(tester, populate: false, step: step);
        for (var i = 1; i <= 20; i++) {
          await firstPen.moveTo(const Offset(900, 520) + _dragStep(const Offset(260, 90), i / 20));
          await harness.tick(tester, populate: false, step: step);
        }
        await firstPen.up();
        await harness.tick(tester, populate: false, step: step);

        await _lassoAndClone(
          tester,
          harness,
          expectedStrokes: 2001,
          pumpsAfterClone: pumpsAfterClone,
          populate: false,
          step: step,
        );
        final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
        final box = tester.getRect(moveHandle);
        final moving = await tester.startGesture(box.center, kind: PointerDeviceKind.mouse, buttons: kPrimaryButton);
        await harness.tick(tester, populate: false, step: step);
        for (var i = 1; i <= 60; i++) {
          await moving.moveTo(box.center + _dragStep(const Offset(-120, 70), i / 60));
          await harness.tick(tester, populate: false, step: step);
        }
        await moving.up();
        for (var i = 0; i < 10; i++) {
          await harness.tick(tester, populate: false, step: step);
        }
        core.clearSelection();
        await harness.tick(tester, populate: false, step: step);
        await tester.tap(find.byTooltip('Pen'));
        await harness.tick(tester, populate: false, step: step);
        final pen = await tester.startGesture(
          const Offset(700, 400),
          kind: PointerDeviceKind.stylus,
          buttons: kPrimaryButton,
        );
        var cpuFrames = 0;
        await harness.tick(tester, populate: false, step: step);
        for (var i = 1; i <= 90; i++) {
          await pen.moveTo(const Offset(700, 400) + _dragStep(const Offset(300, 200), i / 90));
          await harness.tick(tester, populate: false, step: step);
          if (harness.presenter.lastInkPath == InkPresentationPath.cpuReadback) cpuFrames++;
          onPenStep();
        }
        await pen.up();
        await harness.tick(tester, populate: false, step: step);
        return cpuFrames;
      }

      final slow = await _mount(tester, zoom: 0.45158, strokes: 2000, renderPumps: 2, populate: false);
      try {
        var blockedWhileWriting = false;
        final cpuFrames = await runStall(
          slow,
          pumpsAfterClone: 20,
          onPenStep: () {
            if (slow.texture.failure != null && slow.texture.writing) blockedWhileWriting = true;
          },
        );
        expect(slow.simCore.statusCounts['busy'] ?? 0, greaterThan(0));
        expect(slow.texture.failure, 'the compositor did not retire shared images');
        expect(blockedWhileWriting, isTrue);
        expect(cpuFrames, greaterThan(20));
      } finally {
        await slow.close(tester);
      }

      final immediate = await _mount(tester, zoom: 0.45158, strokes: 2000, renderPumps: 2, populate: false);
      try {
        final cpuFrames = await runStall(
          immediate,
          pumpsAfterClone: 1,
          onPenStep: () {},
        );
        expect(immediate.texture.lateFrames, greaterThanOrEqualTo(1));
        expect(immediate.texture.failure, isNull);
        expect(cpuFrames, 0);
      } finally {
        await immediate.close(tester);
      }
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    for (final zoom in [0.45158, 1.0]) {
      for (final (label, pumpsAfterClone, dragSelection) in [
        ('drag after settle', 20, true),
        ('immediate drag', 1, true),
        ('first stroke without drag', 20, false),
      ]) {
        testWidgets('$label at ${zoom}x retires slots without CPU fallback', (tester) async {
          final harness = await _mount(tester, zoom: zoom, strokes: 200, renderPumps: 2);
          try {
            await _lassoAndClone(
              tester,
              harness,
              expectedStrokes: 200,
              pumpsAfterClone: pumpsAfterClone,
              populate: true,
            );
            if (dragSelection) {
              final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
              final box = tester.getRect(moveHandle);
              const dragBy = Offset(-120, 70);
              final moving = await tester.startGesture(box.center, kind: PointerDeviceKind.mouse, buttons: kPrimaryButton);
              await harness.tick(tester, populate: true);
              for (var i = 1; i <= 40; i++) {
                await moving.moveTo(box.center + _dragStep(dragBy, i / 40));
                await harness.tick(tester, populate: true);
              }
              await moving.up();
              for (var i = 0; i < 10; i++) {
                await harness.tick(tester, populate: true);
              }
              final dragged = tester.getRect(moveHandle).center - box.center;
              expect((dragged - _dragEnd(dragBy)).distance, lessThan(1.5));
            }
            core.clearSelection();
            await harness.tick(tester, populate: true);
            expect(core.selectionCount(), 0);
            await tester.tap(find.byTooltip('Pen'));
            await harness.tick(tester, populate: true);
            final beforePen = await harness.texture.platformStats();
            expect(beforePen['acquired'], greaterThan(0));
            final pen = await tester.startGesture(
              const Offset(700, 400),
              kind: PointerDeviceKind.stylus,
              buttons: kPrimaryButton,
            );
            await harness.tick(tester, populate: true);
            expect(harness.direct.usedInLastPaint, isTrue);
            expect(harness.presenter.lastInkPath, isNot(InkPresentationPath.cpuReadback));
            for (var i = 1; i <= 40; i++) {
              await pen.moveTo(const Offset(700, 400) + _dragStep(const Offset(300, 200), i / 40));
              await harness.tick(tester, populate: true);
              expect(harness.direct.usedInLastPaint, isTrue);
              expect(harness.presenter.lastInkPath, isNot(InkPresentationPath.cpuReadback));
            }
            await pen.up();
            await harness.tick(tester, populate: true);

            if (dragSelection && pumpsAfterClone == 20) {
              final unpanned = core.visibleTiles();
              const panBy = Offset(-200, -120);
              final pan = await tester.startGesture(
                const Offset(960, 540),
                kind: PointerDeviceKind.mouse,
                buttons: kMiddleMouseButton,
              );
              await harness.tick(tester, populate: true);
              for (var i = 1; i <= 30; i++) {
                await pan.moveTo(const Offset(960, 540) + _dragStep(panBy, i / 30));
                await harness.tick(tester, populate: true);
              }
              await pan.up();
              await harness.tick(tester, populate: true);
              final panned = _shared(unpanned, core.visibleTiles());
              expect(panned, isNotNull);
              expect((panned! - _dragEnd(panBy)).distance, lessThan(1.5));

              final zoomedFrom = core.zoomGauge().currentLog10;
              var zoomedTo = zoomedFrom;
              final wheel = TestPointer(9, PointerDeviceKind.mouse);
              await tester.sendEventToBinding(wheel.hover(const Offset(960, 540)));
              for (var i = 0; i < 30; i++) {
                await tester.sendEventToBinding(wheel.scroll(Offset(0, i < 15 ? -20 : 20)));
                await harness.tick(tester, populate: true);
                zoomedTo = math.max(zoomedTo, core.zoomGauge().currentLog10);
              }
              expect(zoomedTo, greaterThan(zoomedFrom + 0.3));
            }

            for (var i = 0; i < 30 && !harness.texture.exactCovering; i++) {
              await harness.tick(tester, populate: true);
            }
            expect(harness.texture.exactCovering, isTrue);
            final stats = await harness.texture.platformStats();
            final presented = stats['presented']! as int;
            final acquired = stats['acquired']! as int;
            final released = stats['released']! as int;
            final discarded = stats['discarded']! as int;
            expect(harness.texture.viewport, _viewport);
            expect(harness.texture.failure, isNull);
            expect(harness.texture.recoveries, 0);
            expect(harness.simTransport.errors, isEmpty);
            expect(harness.simCore.invalidReasons, isEmpty);
            expect(acquired, greaterThan(beforePen['acquired']! as int));
            expect(released, greaterThan(beforePen['released']! as int));
            expect(acquired + discarded, presented);
            expect(released, acquired - 1);
          } finally {
            await harness.close(tester);
          }
        });
      }
    }
  });

  group('first and settled pixels after clone', () {
    for (final zoom in [0.45158, 1.0]) {
      for (final dragSelection in [false, true]) {
        testWidgets(
          'direct texture matches vectors at ${zoom}x (drag=$dragSelection)',
          (tester) async {
            final harness = await _mount(tester, zoom: zoom, strokes: 200, renderPumps: 2);
            try {
              await _lassoAndClone(
                tester,
                harness,
                expectedStrokes: 200,
                pumpsAfterClone: 20,
                populate: true,
              );
              if (dragSelection) {
                final moveHandle = find.bySemanticsLabel(RegExp('^Move selection'));
                final box = tester.getRect(moveHandle);
                final moving = await tester.startGesture(
                  box.center,
                  kind: PointerDeviceKind.mouse,
                  buttons: kPrimaryButton,
                );
                await harness.tick(tester, populate: true);
                for (var i = 1; i <= 20; i++) {
                  await moving.moveTo(box.center + _dragStep(const Offset(-120, 70), i / 20));
                  await harness.tick(tester, populate: true);
                }
                await moving.up();
                for (var i = 0; i < 6; i++) {
                  await harness.tick(tester, populate: true);
                }
              }
              core.clearSelection();
              await harness.tick(tester, populate: true);
              await tester.tap(find.byTooltip('Pen'));
              await harness.tick(tester, populate: true);
              core.setPenStyle(color: _greenPen, widthPx: 6);
              final pen = await tester.startGesture(
                const Offset(520, 320),
                kind: PointerDeviceKind.stylus,
                buttons: kPrimaryButton,
              );
              await harness.tick(tester, populate: true);
              for (var i = 1; i <= 20; i++) {
                await pen.moveTo(Offset.lerp(const Offset(520, 320), const Offset(820, 520), i / 20)!);
                await harness.tick(tester, populate: true);
              }
              await pen.up();
              await harness.tick(tester, populate: true);

              final firstPenShown = await _renderShownFrame(tester, harness);
              final firstPenRef = await _renderReferenceFrame(tester, harness);
              final firstPenDiff = _compareSample(firstPenShown, firstPenRef);
              expect(firstPenDiff.ink, greaterThan(1000));
              _expectColors(firstPenDiff, highlight: false);
              expect(firstPenDiff.far / firstPenDiff.ink, lessThan(0.01));
              expect(firstPenDiff.stray, lessThan(firstPenDiff.ink ~/ 100));

              for (var i = 0; i < 40 && !harness.texture.exactCovering; i++) {
                await harness.tick(tester, populate: true);
              }
              expect(harness.direct.usedInLastPaint, isTrue);
              expect(harness.texture.exactCovering, isTrue);
              expect(harness.direct.addedInk, isEmpty);
              expect(
                find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RecordingPainter),
                findsNothing,
              );
              final settledPenShown = await _renderShownFrame(tester, harness);
              final settledPenRef = await _renderReferenceFrame(tester, harness);
              final settledPenDiff = _compareSample(settledPenShown, settledPenRef);
              _expectColors(settledPenDiff, highlight: false);
              expect(settledPenDiff.far / settledPenDiff.ink, lessThan(0.01));
              expect(settledPenDiff.stray, lessThan(settledPenDiff.ink ~/ 100));
              final penTransition = _compareSample(firstPenShown, settledPenShown);
              _expectColors(penTransition, highlight: false);
              expect(penTransition.far / penTransition.ink, lessThan(0.01));

              core.setTool(tool: core.Tool.highlight);
              core.setHighlighterStyle(color: _yellowHighlighter, widthPx: 24);
              final hi = await tester.startGesture(
                const Offset(520, 480),
                kind: PointerDeviceKind.stylus,
                buttons: kPrimaryButton,
              );
              await harness.tick(tester, populate: true);
              for (var i = 1; i <= 20; i++) {
                await hi.moveTo(Offset.lerp(const Offset(520, 480), const Offset(820, 340), i / 20)!);
                await harness.tick(tester, populate: true);
              }
              await hi.up();
              await harness.tick(tester, populate: true);

              final firstHiShown = await _renderShownFrame(tester, harness);
              final firstHiRef = await _renderReferenceFrame(tester, harness);
              final firstHiDiff = _compareSample(firstHiShown, firstHiRef);
              expect(firstHiDiff.ink, greaterThan(1000));
              _expectColors(firstHiDiff, highlight: true);
              expect(firstHiDiff.far / firstHiDiff.ink, lessThan(0.01));
              expect(firstHiDiff.stray, lessThan(firstHiDiff.ink ~/ 100));

              for (var i = 0; i < 40 && !harness.texture.exactCovering; i++) {
                await harness.tick(tester, populate: true);
              }
              expect(harness.direct.usedInLastPaint, isTrue);
              expect(harness.texture.exactCovering, isTrue);
              expect(harness.direct.addedInk, isEmpty);
              expect(
                find.byWidgetPredicate((w) => w is CustomPaint && w.painter is RecordingPainter),
                findsNothing,
              );
              final settledHiShown = await _renderShownFrame(tester, harness);
              final settledHiRef = await _renderReferenceFrame(tester, harness);
              final settledHiDiff = _compareSample(settledHiShown, settledHiRef);
              _expectColors(settledHiDiff, highlight: true);
              expect(settledHiDiff.far / settledHiDiff.ink, lessThan(0.01));
              expect(settledHiDiff.stray, lessThan(settledHiDiff.ink ~/ 100));
              final hiTransition = _compareSample(firstHiShown, settledHiShown);
              _expectColors(hiTransition, highlight: true);
              expect(hiTransition.far / hiTransition.ink, lessThan(0.01));
            } finally {
              await harness.close(tester);
            }
          },
          variant: TargetPlatformVariant.only(TargetPlatform.linux),
        );
      }

      testWidgets('fallback after texture loss keeps clone and new ink intact at ${zoom}x', (tester) async {
        final harness = await _mount(tester, zoom: zoom, strokes: 200, renderPumps: 2);
        try {
          await _lassoAndClone(
            tester,
            harness,
            expectedStrokes: 200,
            pumpsAfterClone: 20,
            populate: true,
          );
          final targetId = harness.texture.targetId!;
          const loss = 'no Vulkan adapter';
          harness.simTransport.fail(targetId, loss);
          await harness.tick(tester, populate: true);
          core.clearSelection();
          await harness.tick(tester, populate: true);
          await tester.tap(find.byTooltip('Pen'));
          await harness.tick(tester, populate: true);
          core.setPenStyle(color: _greenPen, widthPx: 6);
          final pen = await tester.startGesture(
            const Offset(520, 320),
            kind: PointerDeviceKind.stylus,
            buttons: kPrimaryButton,
          );
          await harness.tick(tester, populate: true);
          for (var i = 1; i <= 15; i++) {
            await pen.moveTo(Offset.lerp(const Offset(520, 320), const Offset(820, 520), i / 15)!);
            await harness.tick(tester, populate: true);
          }
          await pen.up();
          await harness.tick(tester, populate: true);
          expect(harness.texture.failure, loss);
          expect(harness.direct.usedInLastPaint, isFalse);

          core.setTool(tool: core.Tool.highlight);
          core.setHighlighterStyle(color: _yellowHighlighter, widthPx: 24);
          final hi = await tester.startGesture(
            const Offset(520, 480),
            kind: PointerDeviceKind.stylus,
            buttons: kPrimaryButton,
          );
          await harness.tick(tester, populate: true);
          for (var i = 1; i <= 15; i++) {
            await hi.moveTo(Offset.lerp(const Offset(520, 480), const Offset(820, 340), i / 15)!);
            await harness.tick(tester, populate: true);
          }
          await hi.up();
          for (var i = 0; i < 10; i++) {
            await harness.tick(tester, populate: true);
          }

          expect(harness.texture.failure, loss);
          expect(harness.texture.recoveries, 0);
          expect(harness.direct.usedInLastPaint, isFalse);
          final shown = await _renderShownFrame(tester, harness);
          expect(harness.direct.usedInLastPaint, isFalse);
          final reference = await _renderReferenceFrame(tester, harness);
          final diff = _compareSample(shown, reference);
          expect(diff.ink, greaterThan(1000));
          _expectColors(diff, highlight: true);
          expect(diff.far / diff.ink, lessThan(0.01));
          expect(diff.stray, lessThan(diff.ink ~/ 100));

          await tester.tap(find.byTooltip('Select'));
          await harness.tick(tester, populate: true);
          final ring = [
            _lassoArea.topLeft,
            _lassoArea.topRight,
            _lassoArea.bottomRight,
            _lassoArea.bottomLeft,
            _lassoArea.topLeft.translate(0, 1),
          ];
          final reselect = await tester.startGesture(ring.first, kind: PointerDeviceKind.mouse);
          await harness.tick(tester, populate: true);
          for (var i = 1; i < ring.length; i++) {
            await reselect.moveTo(ring[i]);
            await harness.tick(tester, populate: true);
          }
          await reselect.up();
          await harness.tick(tester, populate: true);
          expect(core.selectionCount(), greaterThanOrEqualTo(400));
        } finally {
          await harness.close(tester);
        }
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
    }
  });
}
