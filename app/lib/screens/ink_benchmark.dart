import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' show PlatformDispatcher;

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/performance_history.dart';
import '../canvas/render/preview_ink.dart';
import '../input.dart';
import '../performance.dart';
import '../records.dart' show nowUs;
import '../settings.dart' show HighlighterOverlap;

Offset dragStep(Offset by, double t) => Offset(by.dx * t, by.dy * t + math.sin(t * 12) * 20);

const timingNote = 'Latency runs from app enqueue to Flutter raster finish for the matched paint. '
    'Input wait ends at processing start. Raster wait runs from build finish to raster start. '
    'Ink FPS counts paints with new input. Flutter FPS counts reported engine frames over the same active intervals. '
    'Live intervals require new input on the same stroke by one refresh period after build finish. '
    'Missed ink slots estimate gaps against reported Hz. Physical input, native previews and display presentation are unmeasured.';

Future<void> showBenchmark(BuildContext context, {required bool run}) async {
  String? result;
  var saved = true;
  var incomplete = false;
  if (run) {
    result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const _Benchmark(),
    );
    if (result == null) return;
    incomplete = !completeBenchmark(result);
    if (!incomplete) saved = await storeBenchmark(result);
  } else {
    result = await lastBenchmark();
  }
  if (!context.mounted) return;
  final lines = result?.split('\n');
  await showDialog<void>(context: context, builder: (context) => AlertDialog(
    title: const Text('Benchmark results'),
    scrollable: true,
    content: SizedBox(width: 460, child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      if (lines == null)
        const Text('No saved benchmark results.')
      else ...[
        if (incomplete)
          const Text('Incomplete timing data. Previous results are unchanged.'),
        if (!saved) const Text('Couldn’t save these results.'),
        Text(lines.first.replaceFirst('Benchmark ', '').replaceFirst(' [redacted-v2]', '')),
        for (final line in lines.skip(1))
          if (line.startsWith('Simulated '))
            Padding(padding: const EdgeInsets.only(top: 16, bottom: 4), child: Text(line, style: Theme.of(context).textTheme.titleSmall))
          else if (line.endsWith(' samples'))
            Text('${line.substring(0, line.length - 8)} of $benchmarkSamples samples timed')
          else
            Text(line),
        const SizedBox(height: 16),
        if (lines.any((line) => line.contains('estimated drops')))
          const Text('Older results include idle gaps in FPS and count over-budget build or raster stages as drops.')
        else
          const Text('Simulated input advances once per Flutter frame on a temporary Vello preview canvas. $timingNote'),
      ],
    ])),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: const Text('Close'))],
  ));
}

class _Benchmark extends StatefulWidget {
  const _Benchmark();

  @override
  State<_Benchmark> createState() => _BenchmarkState();
}

class _BenchmarkState extends State<_Benchmark> {
  final _results = <Workload, InkSummary>{};
  InkMeter _meter = InkMeter();
  _Strokes _strokes = _Strokes();
  Workload _workload = Workload.mouseEmpty;
  bool _failed = false;

  @override
  void initState() {
    super.initState();
    SchedulerBinding.instance.addTimingsCallback(_timings);
    WidgetsBinding.instance.addPostFrameCallback((_) => _run());
  }

  void _timings(List<FrameTiming> timings) => _meter.timings(timings);

  @override
  void dispose() {
    SchedulerBinding.instance.removeTimingsCallback(_timings);
    super.dispose();
  }

  Future<void> _run() async {
    final binding = SchedulerBinding.instance;
    await Future<void>.delayed(const Duration(milliseconds: 300));
    for (final workload in Workload.values) {
      if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
      final strokes = _Strokes();
      if (workload.dense) strokes.seed();
      final input = CanvasInput(strokes);
      final meter = InkMeter();
      final view = View.of(context);
      _meter = meter;
      for (var i = 0; i < benchmarkSamples; i++) {
        if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
        final point = const Offset(24, 90) + dragStep(const Offset(202, -30), i / (benchmarkSamples - 1));
        final arrival = nowUs();
        final sample = InputSample(
          id: i, pointer: 1, device: workload.device,
          kind: i == 0 ? InputKind.down : i == benchmarkSamples - 1 ? InputKind.up : InputKind.move,
          timeUs: arrival, x: point.dx, y: point.dy,
          pressure: workload.device == InputDevice.pen ? .5 + .3 * math.sin(i / 6) : null,
        );
        final start = nowUs();
        input.consume(sample);
        meter.input(workload.device, arrival, nowUs() - start, started: start);
        meter.submitted(strokes, refresh: view.display.refreshRate);
        setState(() {
          _workload = workload;
          _strokes = strokes;
        });
        final painted = Completer<void>();
        binding.addPostFrameCallback((_) => painted.complete());
        await painted.future;
        if (!mounted) return;
        if (strokes.failed) {
          setState(() => _failed = true);
          return;
        }
      }
      for (var wait = 0; mounted && meter.pending && wait < 80; wait++) {
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
      _results[workload] = meter.summary(view.display.refreshRate, InkRenderer.velloPreview);
    }
    if (mounted && ModalRoute.of(context)?.isCurrent == true) Navigator.pop(context, benchmarkReport(_results));
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    title: const Text('Ink benchmark'),
    scrollable: true,
    content: _failed ? const Text('The ink renderer couldn’t complete the benchmark.') : Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Text(_workload.label),
        const SizedBox(height: 12),
        SizedBox(width: 250, height: 150, child: RepaintBoundary(child: ColoredBox(
          color: Colors.white,
          child: CustomPaint(painter: _InkPainter(_strokes, _meter, MediaQuery.devicePixelRatioOf(context))),
        ))),
      ],
    ),
    actions: [TextButton(onPressed: () => Navigator.pop(context), child: Text(_failed ? 'Close' : 'Cancel'))],
  );
}

class _Strokes implements InputSink {
  final lines = <PreviewLine>[];
  bool failed = false;
  Offset? _last;

  void _line(Offset from, Offset to, double width) {
    lines.add((
      points: Float32List.fromList([from.dx / 250, from.dy / 150, to.dx / 250, to.dy / 150]),
      width: width, color: 0xff273449, highlighter: false, fill: false, group: 0,
    ));
  }

  void seed() {
    final random = math.Random(42);
    for (var i = 0; i < 1000; i++) {
      final at = Offset(random.nextDouble() * 240, random.nextDouble() * 145);
      _line(at, at.translate(4 + random.nextDouble() * 6, 5 * random.nextDouble()), .6);
    }
  }

  @override
  void down(InputSample sample) => move(sample);

  @override
  void move(InputSample sample) {
    final point = Offset(sample.x, sample.y);
    _line(_last ?? point.translate(-.5, 0), point, 1 + 3 * (sample.pressure ?? .5));
    _last = point;
  }

  @override
  void up(InputSample sample) => finish();

  @override
  void finish() => _last = null;

  @override
  void cancel() => finish();

  @override
  void pan(double dx, double dy) {}

  @override
  void zoom(double x, double y, double factor) {}
}

class _InkPainter extends CustomPainter {
  _InkPainter(this.strokes, this.meter, this.ratio);

  final _Strokes strokes;
  final InkMeter meter;
  final double ratio;

  @override
  void paint(Canvas canvas, Size size) {
    if (strokes.lines.isEmpty || strokes.failed) return;
    try {
      final start = nowUs();
      paintPreviewInk(canvas, size, strokes.lines, ratio: ratio, overlap: HighlighterOverlap.blend, darkPaper: (_, _) => false);
      meter.painted(strokes, PlatformDispatcher.instance.frameData.frameNumber, drawUs: nowUs() - start);
    } catch (_) {
      strokes.failed = true;
    }
  }

  @override
  bool shouldRepaint(_InkPainter oldDelegate) => true;
}
