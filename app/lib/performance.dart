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
  });

  final Set<InputDevice> devices;
  final int samples;
  final double? median, p95, worst, processing, draw, queue, raster, fps, hz;
  final int? dropped;
  final InkRenderer renderer;

  String get description => [
    sampleLine(devices, samples),
    'Input to raster finish (ms) · median ${reading(median)} · P95 ${reading(p95)} · worst ${reading(worst)}',
    'Mean (ms) · processing ${reading(processing)} · draw ${reading(draw)} · queue ${reading(queue)} · raster ${reading(raster)}',
    'FPS ${reading(fps)} · estimated drops ${dropped ?? "unavailable"} · ${reading(hz, " Hz")} · ${renderer.name}',
  ].join('\n');
}

typedef _Event = ({int sequence, int arrival, int processing, InputDevice device});
typedef _Frame = ({int vsync, int build, int? draw, int raster, int queue});

class InkMeter {
  final _versions = Expando<int>();
  final _events = Queue<_Event>();
  final _pending = <int, ({List<_Event> events, int? draw})>{};
  final window = InkWindow();

  InkSummary summary(double refresh, InkRenderer renderer, {bool reset = false}) =>
      window.summary(refresh, renderer, reset: reset);

  void discardUnpainted() => _events.clear();

  int _sequence = 0;
  int _submitted = 0;
  int _waiting = 0;
  int _stroke = 0;

  void beginStroke() => _stroke = _sequence;

  void cancelStroke() {
    while (_events.isNotEmpty && _events.last.sequence > _stroke) {
      _events.removeLast();
    }
  }

  bool get pending => _pending.isNotEmpty;
  bool get measured => window.measured;

  void input(InputDevice device, int arrival, int processing) {
    if (_events.length == 2048) _events.removeFirst();
    _events.add((sequence: ++_sequence, arrival: arrival, processing: processing, device: device));
  }

  void submitted(Object picture, {bool? containsInk}) {
    if (_events.isEmpty) return;
    if (containsInk ?? (_sequence > _submitted)) _versions[picture] = _sequence;
    _submitted = _sequence;
  }

  void discardSubmitted() {
    while (_events.isNotEmpty && _events.first.sequence <= _submitted) {
      _events.removeFirst();
    }
  }

  void painted(Object picture, int number, {int? drawUs}) {
    if (number < 0) return;
    final through = _versions[picture] ?? 0;
    final batch = _pending.putIfAbsent(number, () => (events: <_Event>[], draw: drawUs));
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
      if (batch == null) continue;
      _waiting -= batch.events.length;
      final stamp = timing.timestampInMicroseconds;
      final end = stamp(FramePhase.rasterFinish);
      final start = stamp(FramePhase.vsyncStart);
      final build = stamp(FramePhase.buildFinish) - stamp(FramePhase.buildStart);
      final raster = end - stamp(FramePhase.rasterStart);
      final queue = stamp(FramePhase.rasterStart) - stamp(FramePhase.buildFinish);
      if (end <= start || build < 0 || raster < 0 || queue < 0) continue;
      changed = true;
      final frame = (vsync: start, build: build, draw: batch.draw, raster: raster, queue: queue);
      window._frame(frame);
      display?._frame(frame);
      for (final event in batch.events) {
        if (event.arrival > stamp(FramePhase.buildFinish)) continue;
        final sample = (device: event.device, latency: end - event.arrival, processing: event.processing);
        window._sample(sample);
        display?._sample(sample);
      }
    }
    return changed;
  }
}

typedef _Sample = ({InputDevice device, int latency, int processing});

class InkWindow {
  final _frames = Queue<_Frame>();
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
    final starts = [for (final frame in _frames) frame.vsync]..sort();
    final hz = refresh.isFinite && refresh > 0 ? refresh : null;
    final report = InkSummary(
      devices: {for (final sample in _samples) sample.device},
      samples: values.length, median: percentile(.5), p95: percentile(.95), worst: percentile(1),
      processing: mean(_samples.map((s) => s.processing)),
      draw: mean(_frames.map((f) => f.draw).nonNulls),
      queue: mean(_frames.map((f) => f.queue)), raster: mean(_frames.map((f) => f.raster)),
      fps: starts.length < 2 || starts.last == starts.first ? null :
          (starts.length - 1) * 1000000 / (starts.last - starts.first),
      dropped: hz == null || _frames.isEmpty ? null :
          _frames.where((f) => f.build * hz > 1000000 || f.raster * hz > 1000000).length,
      hz: hz, renderer: renderer,
    );
    if (reset) {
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
