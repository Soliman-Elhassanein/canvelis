import 'dart:developer' as developer;
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart' show CanvasPainter, FlutterPresenter;
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (!const bool.fromEnvironment('CANVELIS_ACTIVE_GEOMETRY')) return;
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  setUpAll(() => RustLib.init());
  for (final space in [core.SpaceKind.infinite, core.SpaceKind.pages]) {
    for (final dashed in [false, true]) {
      testWidgets('active geometry $space dashed=$dashed', (tester) async {
        core.newConfiguredCanvas(config: CanvasSetupDefaults(spaceKind: space,
          infiniteZoom: space == core.SpaceKind.infinite).toNewCanvasConfig());
        await tester.pumpWidget(const MaterialApp(home: CanvasScreen(
          inkLayer: false, settings: DeviceSettings(penPopupShown: true))));
        await tester.pump();
        final canvas = find.byWidgetPredicate((w) => w is CustomPaint && w.painter is CanvasPainter);
        final center = tester.getSize(canvas).center(Offset.zero);
        core.setPenKind(ballpoint: false, dashed: dashed);
        core.setTool(tool: core.Tool.draw);
        final finishes = <int, int>{};
        void record(List<ui.FrameTiming> frames) {
          for (final frame in frames) {
            finishes[frame.frameNumber] = frame.timestampInMicroseconds(ui.FramePhase.rasterFinish);
          }
        }
        binding.addTimingsCallback(record);
        addTearDown(() => binding.removeTimingsCallback(record));
        final paths = <String, int>{};
        var retries = 0;
        var indices = 0;
        var values = 0;
        final inputs = <int, int>{};
        Future<void> paint(int input, {required bool held}) async {
          coreChanged(tester);
          late CanvasPainter painter;
          late int id;
          for (var attempt = 0; ; attempt++) {
            binding.addPostFrameCallback((_) => id = binding.platformDispatcher.frameData.frameNumber);
            await tester.pump();
            painter = tester.widget<CustomPaint>(canvas).painter! as CanvasPainter;
            if (identical(painter.presentedFrame, painter.frame)) break;
            if (attempt >= 60) fail('The renderer never presented the requested frame');
            retries++;
          }
          expect(inputs.containsKey(id), isFalse);
          inputs[id] = input;
          final frame = painter.frame;
          if (!held) {
            expect([...frame.tiles, for (final page in frame.pages) ...page.tiles], isNotEmpty);
          }
          paths.update((painter.presenter as FlutterPresenter).lastInkPathName, (n) => n + 1, ifAbsent: () => 1);
          final meshes = [frame.activeMesh, for (final page in frame.pages) page.activeMesh];
          final active = meshes.where((mesh) => mesh.outlinePoints.isNotEmpty);
          expect(active, hasLength(held ? 1 : 0));
          indices = held ? active.single.indices.length : 0;
          values = held ? active.single.outlinePoints.length : 0;
        }
        Future<void> report(String phase, int count) async {
          expect(inputs, hasLength(count));
          for (var i = 0; i < 100 && !inputs.keys.every(finishes.containsKey); i++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(finishes.keys, containsAll(inputs.keys));
          final delays = [for (final event in inputs.entries) finishes[event.key]! - event.value];
          if (count == 1) {
            debugPrint('LIVE_LIFT space=${space.name} dashed=$dashed us=${delays.single} retries=$retries');
            expect(delays.single, isPositive);
            return;
          }
          final first = delays.removeAt(0);
          expect(first, isPositive);
          delays.sort();
          expect(delays.first, isPositive);
          debugPrint('LIVE_MESH space=${space.name} dashed=$dashed phase=$phase first_us=$first n=${delays.length} retries=$retries '
            'p50_us=${delays[(delays.length - 1) ~/ 2]} p95_us=${delays[(delays.length * 0.95).ceil() - 1]}');
          debugPrint('LIVE_SOURCE paths=$paths indices=$indices outline_values=$values');
          retries = 0;
          paths.clear();
          inputs.clear();
        }
        core.pointerDown(id: BigInt.one, x: center.dx, y: center.dy, pressure: 0.5, tUs: BigInt.zero);
        var i = 1;
        for (final target in [1000, 10000, 100000]) {
          while (i < target) {
            final t = i * 0.025;
            final measured = target - i <= 21;
            final input = measured ? developer.Timeline.now : 0;
            core.pointerMove(id: BigInt.one, x: center.dx + 120 * math.sin(t),
              y: center.dy + 100 * math.sin(1.5 * t), pressure: 0.5 + 0.3 * math.cos(t),
              tUs: BigInt.from(i * 4000));
            i++;
            if (measured) await paint(input, held: true);
          }
          await report('move$target', 21);
        }
        final input = developer.Timeline.now;
        core.pointerUp(id: BigInt.one, tUs: BigInt.from(i * 4000));
        await paint(input, held: false);
        await report('lift', 1);
        await tester.pumpWidget(const SizedBox.shrink());
      });
    }
  }
}
