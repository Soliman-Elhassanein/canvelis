import 'dart:async';

import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart' show InkMark;
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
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
