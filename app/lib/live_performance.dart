import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

import 'canvas/adapters/failure_log.dart';
import 'performance.dart';

class LivePerformance {
  LivePerformance(this.collect) {
    SchedulerBinding.instance.addTimingsCallback(_timings);
    if (collect) {
      flushPerformance = flush;
      _history = Timer.periodic(const Duration(seconds: 3), (_) => flush());
    }
  }

  final bool collect;
  final meter = InkMeter();
  final arrivals = Expando<int>();
  bool applied = false;
  int? inkPointer;
  final display = ValueNotifier<InkSummary?>(null);
  Timer? _history;
  Timer? _overlay;
  InkWindow? _visible;
  bool _closed = false;

  void show(bool enabled) {
    if (!enabled) {
      _overlay?.cancel();
      _overlay = null;
      _visible = null;
      return;
    }
    if (_overlay != null) return;
    display.value = null;
    final visible = collect ? meter.openDisplay() : meter.window;
    _visible = visible;
    var quietTicks = 0;
    _overlay = Timer.periodic(const Duration(milliseconds: 250), (_) {
      if (visible.measured) {
        quietTicks = 0;
        display.value = visible.summary(0, InkRenderer.unavailable, reset: true);
      } else if (++quietTicks == 6) {
        display.value = null;
      }
    });
  }

  void painted(Object picture) {
    if (!_closed) meter.painted(picture, PlatformDispatcher.instance.frameData.frameNumber);
  }

  void _timings(List<FrameTiming> timings) {
    if (!meter.timings(timings, display: collect ? _visible : null)) return;
    if (_closed) {
      flush();
      if (!meter.pending) _detach();
    }
  }

  void flush() {
    if (collect && meter.measured) {
      final report = meter.summary(0, InkRenderer.unavailable, reset: true);
      logPerformance(report);
    }
  }

  void _detach() {
    _history?.cancel();
    SchedulerBinding.instance.removeTimingsCallback(_timings);
  }

  void dispose({bool drain = false}) {
    _closed = true;
    if (flushPerformance == flush) flushPerformance = null;
    _history?.cancel();
    _overlay?.cancel();
    _visible = null;
    flush();
    display.dispose();
    if (drain && collect && meter.pending) {
      _history = Timer(const Duration(seconds: 2), _detach);
    } else {
      _detach();
    }
  }
}
