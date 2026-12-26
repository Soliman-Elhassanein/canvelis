import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter/scheduler.dart';

class Frames implements FrameOwner {
  Frames([this._onChange]);

  final void Function()? _onChange;
  final asked = <FrameReason>[];

  @override
  final work = WorkOrder();

  @override
  Future<void> get drawn {
    final frame = Completer<void>();
    SchedulerBinding.instance.addPostFrameCallback((_) => frame.complete());
    return frame.future;
  }

  @override
  void changed(FrameReason reason) {
    asked.add(reason);
    _onChange?.call();
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

InkMark markOf(List<VisibleTile> tiles) => switch (tiles) {
  [final first, ...] => mark(first.transform.scale, first.transform.translateX, first.transform.translateY),
  _ => mark(1, 0, 0),
};

InkMark mark(double scale, double x, double y, {int canvas = 1}) =>
    InkMark(id: BigInt.from(canvas), scale: scale, x: x, y: y);

extension MarkedTexture on VelloTexture {
  void show(List<VisibleTile> visible, double ratio,
          {VelloFloating? floating, InkPose? rested, int? view, InkMark? mark, InkPages pages = noPages, VelloStyle style = const VelloStyle()}) =>
      update(visible, ratio, floating: floating, rested: rested, view: view, mark: mark ?? markOf(visible), pages: pages,
          style: style);
}

const unmoved = Transform(scale: 1, translateX: 0, translateY: 0);

PaperSpecOut _blankPaper(int color, int lineColor) => PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: color,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 20,
  lineColor: lineColor,
  imageAssetId: null,
  imageCoverFit: false,
);

final lightPaper = _blankPaper(0xffffffff, 0xffd0d0d0);
final darkPaper = _blankPaper(0xff111111, 0xff333333);

Mesh emptyMesh() => Mesh(
  vertices: Float32List(0),
  indices: Uint32List(0),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

Mesh rectMesh(double left, double top, double right, double bottom) => Mesh(
  vertices: Float32List(0),
  indices: Uint32List(0),
  outlinePoints: Float32List.fromList([left, top, right, top, right, bottom, left, bottom]),
  outlineCounts: Uint32List.fromList([4]),
);

StyleRun outlineRun(int color, {bool highlighter = false, List<double> bounds = const []}) => StyleRun(
  color: color,
  isHighlighter: highlighter,
  indexStart: 0,
  indexCount: 0,
  outlineStart: 0,
  outlineCount: 1,
  outlinePointStart: 0,
  bounds: Float32List.fromList(bounds),
);

FrameOut infiniteFrame(List<VisibleTile> tiles, {SelectionOut? selection, PaperSpecOut? paper, bool marked = true}) =>
    FrameOut(
      mark: marked ? markOf(tiles) : null,
      floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: tiles,
      activeMesh: emptyMesh(),
      selection: selection,
      infinitePaper: paper ?? lightPaper,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

Future<int> pixelAt(FlutterPresenter presenter, FrameOut frame, int x, int y,
    {double ratio = 1, ui.Size size = const ui.Size(120, 120)}) async {
  final recorder = ui.PictureRecorder();
  presenter.paint(ui.Canvas(recorder)..scale(ratio), frame, selectionChrome: false, pixelRatio: ratio);
  final picture = recorder.endRecording();
  final image = await picture.toImage((size.width * ratio).round(), (size.height * ratio).round());
  final rgba = (await image.toByteData())!.getUint32(((y * ratio).round() * image.width + (x * ratio).round()) * 4);
  image.dispose();
  picture.dispose();
  return (rgba & 0xff) << 24 | rgba >> 8;
}

class FakeDirectCore implements DirectCore {
  FakeDirectCore({this.adapter = 'Test GPU', this.newTargets = false});

  final String adapter;
  final bool newTargets;
  var _opened = 0;

  @override
  Future<VelloDirectTarget> open() async => VelloDirectTarget(
    id: newTargets ? ++_opened : 1,
    slots: 2,
    adapter: adapter,
    deviceUuid: Uint8List(16),
    driverUuid: Uint8List(16),
    entry: 0,
    maxSide: 4096,
    budgetBytes: BigInt.from(64 << 20),
  );

  @override
  Future<VelloDirectFrame> render(int target, int generation, List<VelloInkTile> changed, List<BigInt> keep,
          VelloPicture picture) async =>
      VelloDirectFrame(status: VelloDirectStatus.ready, slot: 0, generation: generation, width: picture.width, height: picture.height);

  @override
  VelloDirectStatus discard(int target, int slot, int generation) => VelloDirectStatus.ready;

  @override
  Future<void> close(int target) async {}
}

class FakeInkTransport implements InkTextureTransport {
  final closed = <int>[];

  @override
  set onFailed(void Function(int target, String reason)? callback) {}

  @override
  Future<List<int>> open(VelloDirectTarget target) async => [1, 2];

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {}

  @override
  Future<void> dropUnused(int target, int slot, int generation) async {}

  @override
  Future<void> close(int target) async => closed.add(target);

  @override
  Future<Map<String, Object?>> stats(int target) async => const {};
}
