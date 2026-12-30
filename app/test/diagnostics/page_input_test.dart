import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/values.dart' show PointerSample;
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas_feed.dart';
import 'package:canvelis/ink_layer.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/live_performance.dart';
import 'package:canvelis/performance.dart';
import 'package:canvelis/records.dart' show nowUs;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/frames.dart';

class _Drawing implements InputSink {
  _Drawing(this.controller, this.monitor);

  final CanvasController controller;
  final LivePerformance monitor;

  PointerSample point(InputSample event) =>
      PointerSample(pointer: event.pointer, x: event.x, y: event.y, timeUs: event.timeUs);

  @override
  void down(InputSample sample) {
    monitor.meter.beginStroke();
    controller.pointerDown(point(sample));
    monitor.applied = true;
  }

  @override
  void move(InputSample sample) {
    controller.pointerMove(point(sample));
    monitor.applied = true;
  }

  @override
  void up(InputSample sample) => controller.pointerUp(sample.pointer, sample.timeUs);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  setUpAll(() => RustLib.init());

  for (final seeded in [false, true]) {
    testWidgets('desk taps cannot borrow latency from page ink (seeded: $seeded)', (tester) async {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
      core.setTool(tool: core.Tool.draw);
      final engine = RustEngine();
      final controller = CanvasController(engine);
      final monitor = LivePerformance(false);
      final pictures = FlutterPresenter();
      final feed = CanvasFeed(
        memory: PictureMemory(), frames: Frames(), controller: controller, input: CanvasInput(_Drawing(controller, monitor)),
        records: null, ink: InkLayer((_) {}), presenter: pictures, frameOf: engine.frame, onStrokeStart: () {},
      )..performance = monitor;
      addTearDown(pictures.dispose);
      addTearDown(feed.ink.dispose);
      addTearDown(feed.dispose);
      core.FrameOut read() => engine.frame(1440, 900, 16667);
      final rect = read().pages.first.rectScreen;
      final page = ui.Offset((rect[0] + rect[2]) / 2, (rect[1] + rect[3]) / 2);
      final desk = ui.Offset(rect[0] - 20, page.dy);

      final latencies = <double>[];
      Future<void> contact(int number, ui.Offset position, {bool draw = false}) async {
        final start = nowUs();
        const mouse = ui.PointerDeviceKind.mouse;
        void send(PointerEvent event, InputKind kind) =>
            feed.enqueue(event, kind, start, refreshHz: 60, prediction: false, hand: false);
        send(PointerDownEvent(pointer: 1, kind: mouse, position: position), InputKind.down);
        final end = draw ? position.translate(30, 0) : position;
        if (draw) send(PointerMoveEvent(pointer: 1, kind: mouse, position: end), InputKind.move);
        send(PointerUpEvent(pointer: 1, kind: mouse, position: end), InputKind.up);
        tester.binding.scheduleFrameCallback((_) {
          final taken = feed.takeInput(const ui.Size(1440, 900), refreshRate: 60, pixelRatio: 1);
          final frame = read();
          feed.lastFrame = frame;
          feed.record(frame, taken, reasons: {FrameReason.ink}, refreshHz: 60, prediction: false);
          final built = nowUs();
          if (draw) latencies.add((built + 4000 - start) / 1000);
          monitor.meter
            ..painted(frame, number)
            ..timings([ui.FrameTiming(
              frameNumber: number, vsyncStart: start, buildStart: start, buildFinish: built,
              rasterStart: built + 1000, rasterFinish: built + 4000, rasterFinishWallTime: built + 4000,
            )]);
        });
        await tester.pump();
      }

      InkSummary summary() => monitor.meter.summary(60, InkRenderer.flutter);
      if (seeded) await contact(1, page.translate(0, -50), draw: true);
      await contact(2, desk);
      expect(core.debugSessionStats().strokeCount.toInt(), seeded ? 1 : 0);
      expect(summary().samples, seeded ? 3 : 0);
      await contact(3, page, draw: true);
      expect(summary().samples, seeded ? 6 : 3);
      expect(summary().worst, latencies.reduce((a, b) => a > b ? a : b));
    });
  }
}
