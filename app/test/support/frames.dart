import 'dart:async';

import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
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
