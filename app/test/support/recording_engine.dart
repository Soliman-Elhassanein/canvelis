import 'package:canvelis/canvas/app/ports.dart';
import 'package:flutter/rendering.dart' show RenderObject;
import 'package:flutter/scheduler.dart';

import 'controller_sequences.dart';
import 'noted_engine.dart';

/// Wraps the screen's engine and notes each call it makes into [sequence], with its answer.
///
/// Reads made while a frame builds are left out: they show state on screen, and how many frames a
/// test pumps decides how many there are. Commands made while building, such as queued pointer
/// input, are kept.
class RecordingEngine extends NotedEngine {
  RecordingEngine(this._inner, this.sequence);

  final CanvasEngine _inner;
  final Sequence sequence;
  final _pointers = <int, int>{};

  /// Calls made while any render object paints.
  final callsWhilePainting = <String>[];

  @override
  int pointerLabel(int pointer) => _pointers.putIfAbsent(pointer, () => _pointers.length + 1);

  @override
  T answer<T>(String call, T Function(CanvasEngine engine) run, {bool query = false}) {
    if (RenderObject.debugActivePaint != null) callsWhilePainting.add(call);
    final result = run(_inner);
    final building = SchedulerBinding.instance.schedulerPhase == SchedulerPhase.persistentCallbacks;
    if (!(query && building)) sequence.add(spellAnswer(call, result));
    return result;
  }
}
