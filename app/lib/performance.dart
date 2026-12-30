import 'dart:collection';
import 'dart:ui';

import 'input.dart';

enum PerformanceMetric { fps, latency, rendering, dropped }

class PerformanceOptions {
  const PerformanceOptions({
    this.collect = false,
    this.overlay = false,
    this._metrics = const {...PerformanceMetric.values},
  });

  final bool collect;
  final bool overlay;
  final Set<PerformanceMetric> _metrics;
  Set<PerformanceMetric> get metrics => _metrics.isEmpty ? const {PerformanceMetric.fps} : _metrics;

  PerformanceOptions copyWith({bool? collect, bool? overlay, Set<PerformanceMetric>? metrics}) => PerformanceOptions(
    collect: collect ?? this.collect,
    overlay: overlay ?? this.overlay,
    metrics: metrics ?? this.metrics,
  );

  Map<String, Object> toJson() => {
    'collect': collect, 'overlay': overlay, 'metrics': [for (final metric in metrics) metric.name],
  };

  factory PerformanceOptions.fromJson(Object? data) {
    if (data is! Map) return const PerformanceOptions();
    final selected = data['metrics'];
    final metrics = PerformanceMetric.values.where((m) => selected is! List || selected.contains(m.name)).toSet();
    return PerformanceOptions(
      collect: data['collect'] == true,
      overlay: data['overlay'] == true,
      metrics: Set.unmodifiable(metrics),
    );
  }
}

enum InkRenderer {
  flutter, gpuDirect, gpuReadback, cpuReadback, mixed, velloPreview, unavailable;

  static final byPath = values.asNameMap();
}

String reading(num? value, [String unit = '']) => value == null ? 'unavailable' : '${value.toStringAsFixed(1)}$unit';

String sampleLine(Iterable<InputDevice> devices, int samples) =>
    '${devices.isEmpty ? "unavailable" : devices.map((d) => d.name).join("+")} · $samples samples';

class InkSummary {
  const InkSummary({
    required this.devices, required this.samples, required this.median, required this.p95, required this.worst,
    required this.processing, required this.draw, required this.queue, required this.raster, required this.fps,
    required this.dropped, required this.hz, required this.renderer,
    this.engineFps, this.inputWait, this.activeFrames = 0, this.intervals = 0,
  });

  final Set<InputDevice> devices;
  final int samples;
  final double? median, p95, worst, processing, draw, queue, raster, fps, hz;
  final int? dropped;
  final double? engineFps, inputWait;
  final int activeFrames, intervals;
  final InkRenderer renderer;

  String get description => [
    sampleLine(devices, samples),
    'Enqueue to Flutter raster finish (ms) · median ${reading(median)} · P95 ${reading(p95)} · worst ${reading(worst)}',
    'Mean (ms) · input wait ${reading(inputWait)} · processing ${reading(processing)} · '
    'draw ${reading(draw)} · raster wait ${reading(queue)} · raster ${reading(raster)}',
    'Active ink FPS ${reading(fps)} · Flutter FPS ${reading(engineFps)} · $activeFrames ink frames · $intervals active intervals · '
    'estimated missed ink slots ${dropped ?? "unavailable"} · ${reading(hz, " Hz")} · ${renderer.name}',
  ].join('\n');
}

typedef _Event = ({int sequence, int arrival, int processing, int? started, int stroke, InputDevice device});
typedef _Submission = ({int through, int? draw, double? refresh, InkRenderer? renderer});
typedef _Frame = ({
  int vsync, int built, int arrival, int firstStroke, int lastStroke, int firstSequence, int lastSequence,
  int raster, int queue, _Submission submission,
});

class InkMeter {
  final _versions = Expando<_Submission>();
  final _events = Queue<_Event>();
  final _pending = <int, ({List<_Event> events, _Submission submission, int session})>{};
  final window = InkWindow();

  InkSummary summary(double refresh, InkRenderer renderer, {bool reset = false}) =>
      window.summary(refresh, renderer, reset: reset);

  void discardUnpainted() => _events.clear();

  int _sequence = 0;
  int _submitted = 0;
  int _waiting = 0;
  int _stroke = 0;
  int _displaySession = 0;

  InkWindow openDisplay() {
    _displaySession++;
    return InkWindow();
  }

  void beginStroke() => _stroke = _sequence;

  void cancelStroke() {
    while (_events.isNotEmpty && _events.last.sequence > _stroke) {
      _events.removeLast();
    }
  }

  bool get pending => _pending.isNotEmpty;
  bool get measured => window.measured;

  void input(InputDevice device, int arrival, int processing, {int? started}) {
    if (_events.length == 2048) _events.removeFirst();
    _events.add((sequence: ++_sequence, arrival: arrival, processing: processing, started: started, stroke: _stroke, device: device));
  }

  void submitted(Object picture, {bool? containsInk, int? drawUs, double? refresh, InkRenderer? renderer}) {
    if (_events.isEmpty) return;
    if (containsInk ?? (_sequence > _submitted)) {
      _versions[picture] = (through: _sequence, draw: drawUs, refresh: refresh, renderer: renderer);
    }
    _submitted = _sequence;
  }

  void discardSubmitted() {
    while (_events.isNotEmpty && _events.first.sequence <= _submitted) {
      _events.removeFirst();
    }
  }

  void painted(Object picture, int number, {int? drawUs}) {
    if (number < 0 || _events.isEmpty) return;
    final version = _versions[picture];
    if (version == null || _events.first.sequence > version.through) return;
    final through = version.through;
    final batch = _pending.putIfAbsent(number, () => (
      events: <_Event>[],
      session: _displaySession,
      submission: (through: through, draw: drawUs ?? version.draw, refresh: version.refresh, renderer: version.renderer),
    ));
    while (_events.isNotEmpty && _events.first.sequence <= through) {
      batch.events.add(_events.removeFirst());
      _waiting++;
    }
    while (_pending.length > 240 || _waiting > 4096) {
      _waiting -= _pending.remove(_pending.keys.first)!.events.length;
    }
  }

  bool timings(List<FrameTiming> timings, {InkWindow? display}) {
    var changed = false;
    for (final timing in timings) {
      final batch = _pending.remove(timing.frameNumber);
      final stamp = timing.timestampInMicroseconds;
      final start = stamp(FramePhase.vsyncStart);
      final built = stamp(FramePhase.buildFinish);
      final end = stamp(FramePhase.rasterFinish);
      final raster = end - stamp(FramePhase.rasterStart);
      final queue = stamp(FramePhase.rasterStart) - built;
      if (batch != null) _waiting -= batch.events.length;
      if (start < 0 || end <= start || stamp(FramePhase.buildStart) < start ||
          built < stamp(FramePhase.buildStart) || raster < 0 || queue < 0) {
        continue;
      }
      window._engine(start);
      final visible = batch == null || batch.session == _displaySession ? display : null;
      visible?._engine(start);
      if (batch == null) continue;
      changed = true;
      _Event? first;
      _Event? last;
      for (final event in batch.events) {
        final started = event.started ?? event.arrival;
        if (event.arrival < 0 || started < event.arrival || event.processing < 0 || started + event.processing > built) continue;
        first ??= event;
        last = event;
        final sample = (
          device: event.device, latency: end - event.arrival, processing: event.processing,
          wait: event.started == null ? null : started - event.arrival,
        );
        window._sample(sample);
        visible?._sample(sample);
      }
      if (first == null || last == null) continue;
      final frame = (
        vsync: start, built: built, arrival: first.arrival, firstStroke: first.stroke, lastStroke: last.stroke,
        firstSequence: first.sequence, lastSequence: last.sequence,
        submission: batch.submission, raster: raster, queue: queue,
      );
      window._frame(frame);
      visible?._frame(frame);
    }
    return changed;
  }
}

typedef _Sample = ({InputDevice device, int latency, int processing, int? wait});

class InkWindow {
  final _frames = Queue<_Frame>();
  final _starts = Queue<int>();
  _Frame? _previous;

  void _engine(int start) {
    if (_starts.length == 2400) _starts.removeFirst();
    _starts.add(start);
  }

  final _samples = Queue<_Sample>();

  bool get measured => _frames.isNotEmpty;

  void _frame(_Frame frame) {
    if (_frames.length == 600) _frames.removeFirst();
    _frames.add(frame);
  }

  void _sample(_Sample sample) {
    if (_samples.length == 4096) _samples.removeFirst();
    _samples.add(sample);
  }

  InkSummary summary(double refresh, InkRenderer renderer, {bool reset = false}) {
    final values = [for (final sample in _samples) sample.latency]..sort();
    double? percentile(double p) => values.isEmpty ? null : values[(values.length * p).ceil() - 1] / 1000;
    double? mean(Iterable<int> items) => items.isEmpty ? null : items.reduce((a, b) => a + b) / items.length / 1000;
    final frames = _frames.toList()..sort((a, b) => a.vsync.compareTo(b.vsync));
    final rates = {for (final frame in frames) frame.submission.refresh ?? refresh};
    final paths = {for (final frame in frames) frame.submission.renderer ?? renderer};
    final rate = rates.length == 1 ? rates.single : 0.0;
    final hz = rate.isFinite && rate > 0 && rate < 100000 ? rate : null;
    final starts = _starts.toSet().toList()..sort();
    var previous = _previous;
    var elapsed = 0;
    var intervals = 0;
    var engineIntervals = 0;
    var missed = 0;
    var cursor = 0;
    var complete = true;
    var stable = hz != null;
    for (final frame in frames) {
      final prior = previous;
      if (prior != null && frame.vsync <= prior.vsync) continue;
      previous = frame;
      if (prior == null || frame.firstStroke != prior.lastStroke || frame.firstSequence != prior.lastSequence + 1) continue;
      final budget = 1000000 / (prior.submission.refresh ?? refresh);
      final idle = frame.arrival > prior.built + (budget.isFinite && budget > 0 ? budget : 16667);
      if (renderer != InkRenderer.velloPreview && idle) continue;
      final gap = frame.vsync - prior.vsync;
      elapsed += gap;
      intervals++;
      if (hz != null && (prior.submission.refresh ?? refresh) == hz) {
        final slots = (gap * hz / 1000000).round();
        if (slots > 1) missed += slots - 1;
      } else {
        stable = false;
      }
      while (cursor < starts.length && starts[cursor] < prior.vsync) {
        cursor++;
      }
      if (cursor == starts.length || starts[cursor] != prior.vsync) complete = false;
      while (cursor < starts.length && starts[cursor] < frame.vsync) {
        engineIntervals++;
        cursor++;
      }
      if (cursor == starts.length || starts[cursor] != frame.vsync) complete = false;
    }
    final report = InkSummary(
      devices: {for (final sample in _samples) sample.device},
      samples: values.length, median: percentile(.5), p95: percentile(.95), worst: percentile(1),
      processing: mean(_samples.map((s) => s.processing)),
      inputWait: mean(_samples.map((s) => s.wait).nonNulls),
      draw: mean(frames.map((f) => f.submission.draw).nonNulls),
      queue: mean(frames.map((f) => f.queue)), raster: mean(frames.map((f) => f.raster)),
      activeFrames: frames.length, intervals: intervals,
      fps: elapsed == 0 ? null : intervals * 1000000 / elapsed,
      engineFps: elapsed == 0 || !complete ? null : engineIntervals * 1000000 / elapsed,
      dropped: !stable || intervals == 0 ? null : missed,
      hz: hz, renderer: paths.isEmpty ? renderer : paths.length == 1 ? paths.single : InkRenderer.mixed,
    );
    if (reset) {
      _previous = previous;
      final boundary = previous?.vsync;
      if (boundary != null) _starts.removeWhere((start) => start < boundary);
      _samples.clear();
      _frames.clear();
    }
    return report;
  }
}

const benchmarkSamples = 62;

enum Workload {
  mouseEmpty(InputDevice.mouse, false),
  mouseDense(InputDevice.mouse, true),
  stylusEmpty(InputDevice.pen, false),
  stylusDense(InputDevice.pen, true);

  const Workload(this.device, this.dense);

  final InputDevice device;
  final bool dense;

  String get label => 'Simulated ${device == InputDevice.pen ? "stylus" : "mouse"} · ${dense ? "dense" : "empty"}';
}
