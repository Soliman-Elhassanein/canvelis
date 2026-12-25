import 'dart:async';

import 'package:flutter/scheduler.dart';

import 'vello_scheduler.dart';

enum FrameReason {
  pointer,
  ink,
  selection,
  view,
  paper,
  image,
  pdfPage,
  website,
  text,
  texture,
  tools,
  history,
  window,
  measured,
  awake;

  bool get _changed => this != measured && this != awake;

  bool get leavesCanvas => this == tools || this == pointer || !_changed;
}

class FrameOwner {
  FrameOwner({required this._redraw, this._everyFrame, bool Function()? penDown}) : work = WorkOrder(penDown: penDown);

  static const awakeAfterPointer = Duration(seconds: 2);

  final VoidCallback _redraw;
  final VoidCallback? _everyFrame;
  final WorkOrder work;

  final counts = <FrameReason, int>{};
  Set<FrameReason> last = const {};
  int drawnFrames = 0;

  var _pending = <FrameReason>{};
  int? _callback;
  bool _shown = true;
  bool _pointed = false;
  bool _measure = false;
  Duration _awakeUntil = Duration.zero;
  Duration? _previous;
  int _intervalUs = 0;
  Completer<void>? _drawn;
  bool _closed = false;

  int get intervalUs => _intervalUs;

  void open() {
    _callback = SchedulerBinding.instance.scheduleFrameCallback(_started, scheduleNewFrame: false);
    _checkAfterFrame();
    changed(FrameReason.window);
  }

  set shown(bool shown) {
    _shown = shown;
    if (shown && _pending.isNotEmpty) _ask();
  }

  void changed(FrameReason reason) {
    if (_closed) return;
    _pending.add(reason);
    if (_shown) _ask();
  }

  void pointed() {
    if (_closed || !_shown) return;
    _pointed = true;
    changed(FrameReason.pointer);
  }

  void restarted() => _previous = null;

  Future<void> get drawn => _closed ? Future.value() : (_drawn ??= Completer()).future;

  Set<FrameReason> take() {
    final reasons = _pending.isEmpty ? {FrameReason.window} : _pending;
    _pending = {};
    drawnFrames++;
    last = reasons;
    for (final reason in reasons) {
      counts[reason] = (counts[reason] ?? 0) + 1;
    }
    _measure = reasons.any((reason) => reason._changed);
    if (_measure && _shown) SchedulerBinding.instance.scheduleFrame();
    if (_drawn case final drawn?) {
      _drawn = null;
      SchedulerBinding.instance.addPostFrameCallback((_) => drawn.complete());
    }
    work.start();
    return reasons;
  }

  void _ask() {
    switch (SchedulerBinding.instance.schedulerPhase) {
      case SchedulerPhase.transientCallbacks || SchedulerPhase.midFrameMicrotasks:
        _redraw();
      case _:
        SchedulerBinding.instance.scheduleFrame();
    }
  }

  void _checkAfterFrame() => SchedulerBinding.instance.addPostFrameCallback((_) {
    if (!_closed) _everyFrame?.call();
  });

  void _started(Duration time) {
    _callback = SchedulerBinding.instance.scheduleFrameCallback(_started, rescheduling: true, scheduleNewFrame: false);
    if (_pointed) _awakeUntil = time + awakeAfterPointer;
    _pointed = false;
    if (!_shown) return;
    _checkAfterFrame();
    final awake = time < _awakeUntil;
    if (_pending.isEmpty) {
      if (_measure) {
        _pending.add(FrameReason.measured);
      } else if (awake) {
        _pending.add(FrameReason.awake);
      }
    }
    _measure = false;
    if (_pending.isEmpty) {
      _previous = null;
      return;
    }
    if (_previous case final previous?) _intervalUs = (time - previous).inMicroseconds;
    _previous = awake || _pending.any((reason) => reason._changed) ? time : null;
    if (awake) SchedulerBinding.instance.scheduleFrame();
    _redraw();
  }

  void close() {
    _closed = true;
    _pending = {};
    if (_callback case final callback?) SchedulerBinding.instance.cancelFrameCallbackWithId(callback);
    _drawn?.complete();
    _drawn = null;
  }
}
