import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas_screen/canvas_host.dart';
import 'package:canvelis/canvas_screen/laser.dart';
import 'package:canvelis/canvas_screen/recorder.dart';
import 'package:canvelis/embeds/recorder_box.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedFrame, FrameOut, ReplayGroup;
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/frames.dart';

class _Engine extends RustEngine {
  bool red = false;
  final reads = <(BigInt, BigInt)>[];
  @override
  void clearReplay() {}

  @override
  List<(int, BigInt, double, double)> laserReplay(BigInt key, BigInt at) {
    reads.add((key, at));
    if (red) return [(8, BigInt.zero, 30.0, 40.0), (10, BigInt.zero, 0.0, 0.0)];
    return [(0, BigInt.zero, 30.0, 40.0), (2, BigInt.zero, 0.0, 0.0)];
  }
}

class _Host extends Fake implements CanvasHost {
  @override
  final _Engine engine = _Engine();
  @override
  final frames = Frames();
  @override
  bool Function() get mounted => () => true;
}

class _Embed extends Fake implements EmbedFrame {
  @override
  final id = 1;
  @override
  final sound = (BigInt.from(42), BigInt.from(48000));
}

class _Frame extends Fake implements FrameOut {
  @override
  List<ReplayGroup>? replay = [];
}

void main() {
  final samples = [
    (0, BigInt.zero, 30.0, 40.0),
    (1, BigInt.from(4800), 34.0, 40.0),
    (2, BigInt.from(14400), 0.0, 0.0),
  ];

  testWidgets('a paused recorder cue needs a valid key and clears on stop', (tester) async {
    final host = _Host();
    final recorder = CanvasRecorder(host, () => null);
    addTearDown(recorder.dispose);
    final frame = _Frame();
    final box = recorder.box(_Embed()) as RecorderBox;
    box.onSeek(BigInt.from(7680));
    recorder.prepare();
    recorder.recordLaser(0, Offset.zero);
    await tester.pumpWidget(recorder.laserLayer(frame, LaserOverlay.replay)!);
    expect(find.byType(CustomPaint), paints..circle(color: const Color(0x22FF1639)));
    frame.replay = null;
    expect(recorder.laserLayer(frame, LaserOverlay.replay), isNull);
    frame.replay = [];
    await recorder.stop();
    recorder.prepare();
    expect(recorder.laserLayer(frame, LaserOverlay.replay), isNull);
    expect(host.engine.reads, [(BigInt.from(42), BigInt.from(7680))]);
  });

  testWidgets('stopping a paused red fade removes the painted overlay', (tester) async {
    final host = _Host();
    host.engine.red = true;
    final recorder = CanvasRecorder(host, () => null);
    addTearDown(recorder.dispose);
    final frame = _Frame();
    Future<void> render() async {
      recorder.prepare();
      await tester.pumpWidget(recorder.laserLayer(frame, LaserOverlay.replay) ?? const SizedBox());
    }

    (recorder.box(_Embed()) as RecorderBox).onSeek(BigInt.from(31200));
    await render();
    expect(find.byType(CustomPaint), paints..circle(x: 30, color: const Color(0x80FF1639)));
    await recorder.stop();
    await render();
    expect(find.byType(CustomPaint), findsNothing);
  });

  testWidgets('paused laser seeks rebuild the tail and release from the audio clock', (tester) async {
    Future<void> seek(int at) => tester.pumpWidget(
      LaserOverlay.replay(samples, BigInt.from(at)) ?? const SizedBox(),
    );

    final paint = find.byType(CustomPaint);
    await seek(22080);
    expect(paint, paints..circle(x: 34, y: 40, color: const Color(0x22FF1639)));
    await tester.pump(const Duration(seconds: 3));
    expect(paint, paints..circle(x: 34, y: 40, color: const Color(0x22FF1639)));
    expect(tester.binding.hasScheduledFrame, isFalse);
    await seek(29760);
    expect(paint, findsNothing);
    await seek(20159);
    expect(paint, paints..something((method, args) {
      if (method != #drawPath) return false;
      final paint = args[1] as Paint;
      final metric = (args.first as Path).computeMetrics().single;
      return paint.strokeCap == StrokeCap.round && paint.strokeJoin == StrokeJoin.round &&
          metric.getTangentForOffset(0)!.position == const Offset(30, 40);
    }));
    await seek(20160);
    expect(paint, paints..circle(x: 34, y: 40));
    await seek(4799);
    expect(paint, paints..circle(x: 30, y: 40, color: const Color(0x44FF1639)));
    await tester.pumpWidget(const SizedBox());
    expect(paint, findsNothing);
  });

  test('clear cancels a held or fading laser even at the same sample', () {
    for (final count in [2, 3]) {
      final at = samples[count - 1].$2;
      expect(LaserOverlay.replay([...samples.take(count), (3, at, 0.0, 0.0)], at), isNull);
    }
    expect(LaserOverlay.replay([], BigInt.zero), isNull);
  });

  testWidgets('live input emits accepted gestures and explicit cancellation only', (tester) async {
    final events = <(int, Offset)>[];
    final trail = LaserTrail(onSample: (phase, at) => events.add((phase, at)));
    addTearDown(trail.dispose);
    await tester.pumpWidget(LaserOverlay(trail: trail));
    const start = Offset(30, 40);
    const end = Offset(34, 40);
    trail
      ..start(start)
      ..move(end)
      ..move(end)
      ..clear()
      ..release()
      ..start(end)
      ..release();
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 320));
    expect(events, [(0, start), (1, end), (3, Offset.zero), (0, end), (2, Offset.zero)]);
  });

  testWidgets('red replay freezes on pause and seeks across a hold and two fades', (tester) async {
    final events = [
      (8, BigInt.zero, 30.0, 40.0),
      (9, BigInt.from(4800), 34.0, 40.0),
      (10, BigInt.from(96000), 0.0, 0.0),
      (8, BigInt.from(110000), 80.0, 40.0),
      (10, BigInt.from(115200), 0.0, 0.0),
    ];
    Future<void> seek(int at) => tester.pumpWidget(LaserOverlay.replay(events, BigInt.from(at)) ?? const SizedBox());
    final paint = find.byType(CustomPaint);
    await seek(127200);
    expect(paint, paints..path(color: const Color(0x80FF1639))..circle(x: 80, color: const Color(0xFFFF1639)));
    await tester.pump(const Duration(seconds: 3));
    expect(paint, paints..path(color: const Color(0x80FF1639)));
    await seek(144000);
    expect(paint, paints..circle(x: 80));
    await seek(163200);
    expect(paint, findsNothing);
    await seek(95999);
    expect(paint, paints..path(color: const Color(0xFFFF1639)));
    await seek(4799);
    expect(paint, paints..circle(x: 30));
  });
}
