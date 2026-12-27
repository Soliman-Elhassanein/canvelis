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

import '../../support/frames.dart';
import '../../support/render_frames.dart' show infinite, page, paged, pinned, selected, spread, square, styled, tile, triangles, white, wide;

part 'vello_texture/presentation.dart';
part 'vello_texture/edits.dart';
part 'vello_texture/pages.dart';
part 'vello_texture/selection.dart';
part 'vello_texture/recovery.dart';
part 'vello_texture/transport_cases.dart';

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
  _TextureCases()
    ..registerPresentation()
    ..registerEdits()
    ..registerPages()
    ..registerSelection()
    ..registerRecovery()
    ..registerTransport();
}

class _TextureCases {
  final scales = const [1.0, 3.0, 9.0, 27.0];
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
