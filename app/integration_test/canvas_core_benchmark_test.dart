import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart' show VelloGlCollector;
import 'package:canvelis/main.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Transform;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'canvas_core_benchmark.dart';
import 'raster_regions.dart';
import 'stroke_replay.dart';

const rasterMode = bool.fromEnvironment('CANVAS_RASTER');
final rasterBakesUs = <int>[];
var rasterCache = (regions: 0, bytes: 0);

class _ReplayTestBinding extends IntegrationTestWidgetsFlutterBinding {
  bool _controlsLifecycle = false;
  AppLifecycleState? _nativeLifecycle;

  @override
  void handleAppLifecycleStateChanged(AppLifecycleState state) {
    if (_controlsLifecycle) {
      _nativeLifecycle = state;
    } else {
      super.handleAppLifecycleStateChanged(state);
    }
  }

  void _simulateLifecycle(AppLifecycleState state) {
    super.handleAppLifecycleStateChanged(state);
  }

  Future<void> _withControlledLifecycle(Future<void> Function() run) async {
    _nativeLifecycle = lifecycleState;
    _controlsLifecycle = true;
    try {
      _simulateLifecycle(AppLifecycleState.resumed);
      await run();
    } finally {
      _controlsLifecycle = false;
      final native = _nativeLifecycle;
      if (native == null) {
        resetInternalState();
      } else {
        super.handleAppLifecycleStateChanged(native);
      }
    }
  }
}

class _Window with WidgetsBindingObserver {
  _Window(this.tester, this.records, {this.canvasSize});

  final WidgetTester tester;
  final RunRecords records;
  final Size? canvasSize;
  final canvas = find.byWidgetPredicate((widget) =>
    widget is CustomPaint && widget.painter is CanvasPainter);
  late ({Rect clip, Offset origin, Size size}) _geometry;
  Rect get clip => _geometry.clip;
  Offset get origin => _geometry.origin;
  Size get size => _geometry.size;
  late final double refresh;
  late final Duration cadence;
  int drawAction = 0;
  int drawSample = 0;
  int drawStart = 0;
  late VoidCallback _rebuildCanvas;
  AppLifecycleState? _interruption;
  RasterRegions? raster;
  core.FrameOut? firstFrame;

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _interruption ??= state;
  }

  core.FrameOut get frame =>
    (tester.widget<CustomPaint>(canvas).painter! as CanvasPainter).frame;

  Future<void> open() async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final screen = StatefulBuilder(
      builder: (context, setState) {
        _rebuildCanvas = () => setState(() {});
        return CanvasScreen(inkLayer: false, records: records,
          presenter: rasterMode ? (images) => raster = RasterRegions(embeds: images) : null);
      },
    );
    final pinned = canvasSize;
    await tester.pumpWidget(MaterialApp(
      builder: (_, child) => VelloGlCollector(child: child ?? const SizedBox.shrink()),
      home: pinned == null ? screen
          : Align(alignment: Alignment.topLeft, child: SizedBox.fromSize(size: pinned, child: screen)),
    ));
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 250)));
    await tester.pump();
    _geometry = _readGeometry();
    if (pinned != null && (size != pinned || tester.view.devicePixelRatio != 1)) {
      throw StateError('Canvas is ${size.width}×${size.height} at DPR '
        '${tester.view.devicePixelRatio}, not the ${pinned.width}×${pinned.height} DPR 1 fixture');
    }
    refresh = tester.view.display.refreshRate > 0
      ? tester.view.display.refreshRate
      : double.parse(const String.fromEnvironment('REFRESH_HZ', defaultValue: '60'));
    cadence = Duration(microseconds: (1000000 / refresh).round());
  }

  ({Rect clip, Offset origin, Size size}) _readGeometry() {
    final size = tester.getSize(canvas);
    final origin = tester.getTopLeft(canvas);
    final toolbar = find.descendant(
      of: find.byType(CanvasTopBar),
      matching: find.byType(Material),
    ).first;
    return (clip: Rect.fromLTRB(0, tester.getBottomLeft(toolbar).dy - origin.dy,
      size.width, size.height), origin: origin, size: size);
  }

  Future<FixtureAudit> prime(int count, {bool bake = true}) async {
    for (var attempt = 0; attempt < 4; attempt++) {
      _geometry = _readGeometry();
      core.loadScene(seed: BigInt.from(fixtureSeed), strokes: count);
      final center = size.center(Offset.zero);
      core.zoomAt(x: center.dx, y: center.dy,
        factor: math.min(clip.width / 1100, clip.height / 900));
      core.pan(dx: clip.center.dx - center.dx, dy: clip.center.dy - center.dy);
      final audit = captureFixture(count);
      _rebuildCanvas();
      await tester.pump();
      if (_readGeometry() != _geometry) continue;
      audit.verifyPrime(frame);
      if (raster case final raster? when bake) await _bake(raster, audit, count);
      return audit;
    }
    throw StateError('Canvas viewport kept changing during fixture setup');
  }

  Future<void> _bake(RasterRegions raster, FixtureAudit audit, int count) async {
    if (tester.view.devicePixelRatio != 1) {
      throw StateError('The raster prototype bakes at device pixel ratio 1 only');
    }
    if (audit.committedOutlines != count * seedOutlinesPerStroke) {
      throw StateError('Bake frame lacks seeded strokes');
    }
    final watch = Stopwatch()..start();
    raster.start(frame, audit.paintedBounds!);
    while (!raster.ready) {
      if (watch.elapsed > const Duration(seconds: 30)) {
        throw StateError('Raster cache was not ready after 30 s');
      }
      await tester.runAsync(() => Future<void>.delayed(cadence));
      coreChanged(tester);
      await tester.pump(cadence);
      verifyGeometry();
      audit.frame(frame, verifyGeometry: false);
    }
    rasterBakesUs.add(watch.elapsedMicroseconds);
    rasterCache = (regions: raster.regions.length, bytes: raster.bytes);
  }

  Future<ByteData> render() async {
    final recorder = ui.PictureRecorder();
    raster!.paint(ui.Canvas(recorder)..clipRect(Offset.zero & size), frame);
    final picture = recorder.endRecording();
    final bytes = (await tester.runAsync(() async {
      final image = await picture.toImage(size.width.ceil(), size.height.ceil());
      final data = await image.toByteData();
      image.dispose();
      return data;
    }))!;
    picture.dispose();
    return bytes;
  }

  Future<Map<String, Object?>> compareToVectors(Offset gridOrigin) async {
    raster!.requireVectors();
    raster!.useRaster = false;
    final exact = await render();
    raster!.useRaster = true;
    return compareRenders(exact, await render(), size.width.ceil(), gridOrigin);
  }

  Future<Map<String, Object?>> shiftedVectors(Offset origin) async {
    raster!.requireVectors();
    raster!.useRaster = false;
    final exact = await render();
    final recorder = ui.PictureRecorder();
    raster!.paint(ui.Canvas(recorder)..translate(-origin.dx, -origin.dy), frame);
    raster!.useRaster = true;
    final picture = recorder.endRecording();
    final width = size.width.ceil(), height = size.height.ceil();
    final shifted = (await tester.runAsync(() async {
      final image = await picture.toImage(width, height);
      final data = await image.toByteData();
      image.dispose();
      return data;
    }))!;
    picture.dispose();
    final dx = origin.dx.toInt(), dy = origin.dy.toInt();
    final cropWidth = width - dx, cropHeight = height - dy;
    ByteData crop(ByteData source, int left, int top) {
      final out = Uint8List(cropWidth * cropHeight * 4);
      for (var y = 0; y < cropHeight; y++) {
        final from = ((top + y) * width + left) * 4;
        out.setRange(y * cropWidth * 4, (y + 1) * cropWidth * 4,
          source.buffer.asUint8List(source.offsetInBytes + from, cropWidth * 4));
      }
      return out.buffer.asByteData();
    }
    return compareRenders(crop(exact, dx, dy), crop(shifted, 0, 0), cropWidth, Offset.zero);
  }

  void verifyGeometry() {
    final observed = _readGeometry();
    if (observed != _geometry) {
      throw StateError('Canvas geometry changed during the operation: '
        '${_geometry.size.width}×${_geometry.size.height} to '
        '${observed.size.width}×${observed.size.height}; '
        'clip ${formatRect(_geometry.clip)} to ${formatRect(observed.clip)}');
    }
  }

  FixtureAudit captureFixture(int count, {Rect? expectedClip}) {
    core.invalidateTiles();
    final snapshot = core.frame(width: size.width, height: size.height,
      frameIntervalUs: BigInt.from(cadence.inMicroseconds));
    core.invalidateTiles();
    return FixtureAudit(snapshot, expectedClip ?? clip, count);
  }

  Future<void> run(Operation operation, int actions, FixtureAudit audit,
      Future<void> Function(bool, ExpectedMotion?) pumpStep) async {
    final binding = tester.binding;
    _interruption = null;
    final initial = binding.lifecycleState;
    if (initial != null) didChangeAppLifecycleState(initial);
    binding.addObserver(this);
    try {
      _verifyLifecycle();
      await _replay(operation, actions, audit, (score, motion) async {
        try {
          await pumpStep(score, motion);
          verifyGeometry();
        } finally {
          _verifyLifecycle();
        }
      });
    } finally {
      binding.removeObserver(this);
    }
  }

  void _verifyLifecycle() {
    final interruption = _interruption;
    if (interruption != null) {
      throw StateError('Canvas replay interrupted by lifecycle state ${interruption.name}');
    }
  }

  Future<void> _replay(Operation operation, int actions, FixtureAudit audit,
      Future<void> Function(bool, ExpectedMotion?) step) async {
    final center = origin + clip.center;
    final palette = find.byKey(const ValueKey('floating-palette'));
    final bounds = replayBounds(clip,
      palette.evaluate().isEmpty ? null : tester.getRect(palette).shift(-origin));
    for (var action = 0; action < actions; action++) {
      switch (operation) {
        case Operation.draw:
          drawAction = action;
          final pacer = ReplayPacer();
          Future<void> drawStep(int sample, Future<void> Function() dispatch) async {
            await pacer.beforeSample(sample);
            drawSample = sample;
            drawStart = records.lines.length;
            await dispatch();
            await step(true, null);
          }

          final committedBefore = audit.committedPoints;
          final points = replayStroke(fixtureSeed, bounds, action);
          final start = origin + points.first;
          final hits = tester.hitTestOnBinding(start).path.map((entry) => entry.target).toList();
          if (!hits.contains(tester.renderObject(canvas))) {
            throw StateError('Draw action $action starts at $start on '
              '${hits.isEmpty ? 'nothing' : hits.first.runtimeType}, not on the canvas');
          }
          TestGesture? gesture;
          late final int activePoints;
          try {
            await drawStep(0, () async {
              gesture = await tester.startGesture(start, kind: PointerDeviceKind.stylus);
            });
            if (frame.activeMesh.outlinePoints.isEmpty) {
              throw StateError('Draw action did not start a visible stroke');
            }
            for (var i = 1; i < points.length; i++) {
              await drawStep(i, () => gesture!.moveTo(origin + points[i], timeStamp: replayTime(i)));
            }
            activePoints = frame.activeMesh.outlinePoints.length;
          } catch (_) {
            await gesture?.cancel();
            rethrow;
          }
          await drawStep(points.length, () => gesture!.up(timeStamp: replayTime(points.length)));
          final committed = audit.committedPoints - committedBefore;
          if (frame.activeLast != null || frame.activeMesh.indices.isNotEmpty || frame.activeMesh.outlinePoints.isNotEmpty ||
              activePoints == 0 || committed != activePoints) {
            throw StateError('Draw action did not commit all visible ink '
              '(expected $activePoints outline values, added $committed)');
          }
        case Operation.pan:
          final gesture = await tester.startGesture(center,
            kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
          await step(false, null);
          final start = frame;
          final script = DevicePixelPanScript(tester.view.devicePixelRatio);
          for (var i = 0; i < 34; i++) {
            final direction = i < 17 ? 1 : -1;
            final delta = Offset(direction * clip.width / 850,
              direction * clip.height / 850);
            await gesture.moveBy(delta, timeStamp: cadence * (i + 1));
            await step(true, ExpectedMotion.pan(script.step(delta)));
          }
          ExpectedMotion.pan(script.applied).verify(start, frame);
          await gesture.up(timeStamp: cadence * 35);
          await step(false, null);
        case Operation.zoom:
          for (var i = 0; i < 34; i++) {
            final dy = i < 17 ? -0.5 : 0.5;
            final timestamp = cadence * (action * 34 + i + 1);
            final before = frame;
            final start = records.lines.length;
            tester.binding.handlePointerEventForSource(PointerScrollEvent(
              position: center, scrollDelta: Offset(0, dy),
              timeStamp: timestamp, viewId: tester.view.viewId,
              kind: PointerDeviceKind.mouse),
              source: TestBindingEventSource.test);
            await step(true, null);
            final lines = records.lines.skip(start);
            final inputs = lines.where((row) => row['kind'] == 'input').toList();
            final frames = lines.where((row) => row['kind'] == 'frame').toList();
            if (inputs.length != 1 || frames.length != 1 ||
                frames.single['samples'] != 1 ||
                inputs.single['frame_id'] != frames.single['frame_id'] ||
                inputs.single['phase'] != 'wheel' ||
                inputs.single['gesture'] != 'zoom' ||
                inputs.single['input_type'] != 'mouse' ||
                inputs.single['os_event_us'] != timestamp.inMicroseconds) {
              throw StateError('Each zoom step must deliver one scripted mouse wheel input to one frame');
            }
            ExpectedMotion.zoom(clip.center, math.exp(-dy / 200)).verify(before, frame);
          }
      }
    }
  }
}

void main() {
  final binding = _ReplayTestBinding()
    ..framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
  final rows = <String, Object?>{};
  final raw = <String, String>{};
  binding.reportData = {'operations': rows, 'raw': raw,
    'counts': <String, String>{}};
  setUpAll(() => RustLib.init());

  void replayRegression(String name,
      Future<void> Function(_Window, FixtureAudit) check) {
    testWidgets(name, (tester) async {
      await binding._withControlledLifecycle(() async {
        final window = _Window(tester, RunRecords());
        try {
          await window.open();
          final audit = await window.prime(handwritingCount);
          await check(window, audit);
        } finally {
          await tester.pumpWidget(const SizedBox.shrink());
        }
      });
    });
  }

  replayRegression('wheel replay delivers one input and the expected motion per frame',
      (window, audit) async {
    var steps = 0;
    await window.run(Operation.zoom, 1, audit, (score, _) async {
      expect(score, isTrue);
      await window.tester.pump(window.cadence);
      steps++;
    });
    expect(steps, 34);
  });

  replayRegression('draw proves committed ink after the painter has a cache hit',
      (window, audit) async {
    await window.run(Operation.draw, 1, audit, (_, _) async {
      final isUp = window.records.lines.last['phase'] == 'up';
      await window.tester.pump(window.cadence);
      audit.frame(window.frame, verifyGeometry: true);
      if (isUp) {
        await window.tester.pump(window.cadence);
        expect(replacementMeshes(window.frame), isEmpty);
        audit.frame(window.frame, verifyGeometry: true);
      }
    });
  });

  replayRegression('lifecycle interruption invalidates a draw even if it commits ink',
      (window, audit) async {
    final committedBefore = audit.committedOutlines;
    var startedInk = false;
    StateError? interruption;
    try {
      await window.run(Operation.draw, 1, audit, (_, _) async {
        await window.tester.pump(window.cadence);
        startedInk = window.frame.activeMesh.outlinePoints.isNotEmpty;
        binding._simulateLifecycle(AppLifecycleState.inactive);
        binding._simulateLifecycle(AppLifecycleState.resumed);
        await window.tester.pump(window.cadence);
        audit.frame(window.frame, verifyGeometry: true);
      });
    } on StateError catch (error) {
      interruption = error;
    }
    expect(interruption?.message, 'Canvas replay interrupted by lifecycle state inactive');
    expect(startedInk, isTrue);
    expect(window.frame.activeMesh.outlinePoints, isEmpty);
    expect(window.frame.activeMesh.indices, isEmpty);
    expect(audit.committedOutlines, greaterThan(committedBefore));
    expect(window.records.lines.last['phase'], 'cancel');
  });

  testWidgets('prime supplies complete seed geometry even when the painter has cache hits',
      (tester) async {
    final window = _Window(tester, RunRecords());
    await window.open();
    const count = 10000;
    final audit = await window.prime(count);
    await tester.pump();
    final cached = window.frame;
    expect(cached.tiles, isNotEmpty);
    expect(cached.tiles.every((tile) => tile.changedMesh == null), isTrue);
    audit.frame(cached, verifyGeometry: true);
    final missingTile = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: cached.pinnedEmbeds,
      tiles: cached.tiles.skip(1).toList(),
      activeMesh: cached.activeMesh,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    expect(() => audit.frame(missingTile, verifyGeometry: true),
      throwsA(isA<StateError>().having((error) => error.message,
        'message', 'A seeded tile disappeared')));
    final reorderedTiles = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: cached.pinnedEmbeds,
      tiles: cached.tiles.reversed.toList(),
      activeMesh: cached.activeMesh,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    expect(() => audit.frame(reorderedTiles, verifyGeometry: true),
      throwsA(isA<StateError>().having((error) => error.message,
        'message', contains('Seeded tile order changed'))));
    expect(() => window.captureFixture(count, expectedClip:
      Rect.fromCenter(center: window.clip.center, width: 1, height: 1)),
      throwsA(isA<StateError>().having((error) => error.message,
        'message', contains('outside the canvas clip'))));

    await window.prime(count - 1);
    expect(() => window.captureFixture(count), throwsA(isA<StateError>().having(
      (error) => error.message, 'message', 'Expected 10000 seeded strokes, got 9999')));
    await tester.pumpWidget(const SizedBox.shrink());
  });

  test('scored pan and zoom reject no-op and reversed motion', () {
    const before = Transform(scale: 1, translateX: 100, translateY: 100);
    const panned = Transform(scale: 1, translateX: 102, translateY: 97);
    const reversed = Transform(scale: 1, translateX: 98, translateY: 103);
    const zoomed = Transform(scale: 1.01, translateX: 100.5, translateY: 100.5);
    const zoomedOut = Transform(scale: 0.99, translateX: 99.5, translateY: 99.5);
    final pan = ExpectedMotion.pan(const Offset(2, -3));
    final zoom = ExpectedMotion.zoom(const Offset(50, 50), 1.01);
    final zoomOut = ExpectedMotion.zoom(const Offset(50, 50), 0.99);
    expect(pan.matches(before, panned), isTrue);
    expect(pan.matches(before, before), isFalse);
    expect(pan.matches(before, reversed), isFalse);
    expect(zoom.matches(before, zoomed), isTrue);
    expect(zoom.matches(before, before), isFalse);
    expect(zoom.matches(before, zoomedOut), isFalse);
    expect(zoom.matches(before,
      const Transform(scale: 1.01, translateX: 100, translateY: 100)), isFalse);
    expect(zoomOut.matches(before, zoomedOut), isTrue);
  });

  test('scored pan expects whole device pixel steps and rejects raw, wrong and drifting motion', () {
    const clip = Rect.fromLTRB(0, 29, 1920, 1080);
    final raw = Offset(clip.width / 850, clip.height / 850);
    final script = DevicePixelPanScript(1);
    final steps = [for (var i = 0; i < 34; i++) script.step(i < 17 ? raw : -raw)];
    expect(steps.take(4), const [Offset(2, 1), Offset(3, 1), Offset(2, 2), Offset(2, 1)]);
    expect(steps.skip(17).take(2), const [Offset(-2, -1), Offset(-2, -1)]);
    var requested = 0.0, applied = 0.0;
    for (final (i, step) in steps.indexed) {
      requested += i < 17 ? raw.dx : -raw.dx;
      applied += step.dx;
      expect((requested - applied).abs(), lessThanOrEqualTo(0.5), reason: 'x drift at step $i');
    }
    expect(script.applied, Offset.zero, reason: 'the full reversal returns to the start');

    const before = Transform(scale: 1, translateX: 100, translateY: 100);
    const moved = Transform(scale: 1, translateX: 102, translateY: 101);
    expect(ExpectedMotion.pan(steps.first).matches(before, moved), isTrue);
    expect(ExpectedMotion.pan(raw).matches(before, moved), isFalse,
      reason: 'the old raw-fraction expectation cannot match a whole-pixel step');
    expect(ExpectedMotion.pan(steps.first).matches(before,
      const Transform(scale: 1, translateX: 103, translateY: 101)), isFalse);
    expect(ExpectedMotion.pan(steps.first).matches(before,
      const Transform(scale: 1, translateX: 98, translateY: 99)), isFalse);
    expect(ExpectedMotion.pan(steps.first).matches(before, before), isFalse);
    expect(ExpectedMotion.pan(Offset.zero).matches(before,
      const Transform(scale: 1, translateX: 101, translateY: 100)), isFalse,
      reason: 'a pan that ends one pixel off its start has drifted');

    for (final ratio in [1.25, 2.0, 2.625]) {
      final fine = DevicePixelPanScript(ratio);
      for (var i = 0; i < 34; i++) {
        final device = fine.step(i < 17 ? raw : -raw) * ratio;
        expect((device.dx - device.dx.roundToDouble()).abs(), lessThan(1e-9), reason: '$ratio step $i');
        expect((device.dy - device.dy.roundToDouble()).abs(), lessThan(1e-9), reason: '$ratio step $i');
      }
      expect(fine.applied, Offset.zero, reason: '$ratio');
    }
  });

  test('scripted strokes never start on the floating palette', () {
    for (final (clip, palette) in [
      (const Rect.fromLTRB(0, 29, 1920, 1080), const Rect.fromLTRB(72, 263.4, 226, 417.4)),
      (const Rect.fromLTRB(0, 29, 1280, 720), const Rect.fromLTRB(72, 177, 226, 331)),
    ]) {
      final old = clip.deflate(clip.shortestSide * 0.12);
      expect(palette.contains(replayStroke(fixtureSeed, old, 18).first), isTrue,
        reason: 'the uncut bounds put stroke 18 on the palette, so its pointer never reached the canvas');
      final bounds = replayBounds(clip, palette);
      expect(bounds.left, palette.right);
      expect((bounds.top, bounds.right, bounds.bottom), (old.top, old.right, old.bottom));
      for (var action = 0; action < minActions; action++) {
        final start = replayStroke(fixtureSeed, bounds, action).first;
        expect(palette.contains(start), isFalse, reason: '$clip stroke $action starts at $start');
        expect(clip.contains(start), isTrue, reason: '$clip stroke $action starts at $start');
      }
    }
    const clip = Rect.fromLTRB(0, 0, 1000, 800);
    expect(replayBounds(clip, null), clip.deflate(96));
    expect(replayBounds(clip, const Rect.fromLTRB(0, 0, 50, 50)), clip.deflate(96));
    expect(replayBounds(clip, const Rect.fromLTRB(850, 300, 990, 500)).right, 850);
  });

  test('a scripted sample must land in exactly one frame of its own', () {
    Map<String, Object?> frame(int samples) => {'kind': 'frame', 'samples': samples};
    expect(() => requireOneSampleFrame([frame(1)]), returnsNormally);
    for (final frames in [<Map<String, Object?>>[], [frame(0)], [frame(2)], [frame(1), frame(1)]]) {
      expect(() => requireOneSampleFrame(frames), throwsA(isA<StateError>().having(
        (error) => error.message, 'message', startsWith('Each scripted sample must reach exactly one frame'))),
        reason: '$frames');
    }
  });

  test('replacement proof rejects changed geometry and tile order with matching sizes', () {
    Mesh mesh(List<double> points) => Mesh(vertices: Float32List(0), indices: Uint32List(0),
      outlinePoints: Float32List.fromList(points), outlineCounts: Uint32List.fromList([3]));
    final one = BigInt.one;
    final two = BigInt.from(2);
    final original = mesh([0, 0, 1, 0, 0, 1]);
    final reordered = mesh([0, 0, 0, 1, 1, 0]);
    expect(() => verifyReplacements([(one, original), (two, original)],
      [(one, original), (two, original)]), returnsNormally);
    expect(() => verifyReplacements([(one, original)], [(one, reordered)]),
      throwsStateError);
    expect(() => verifyReplacements([(one, original), (two, original)],
      [(two, original), (one, original)]), throwsStateError);
  });

  test('10k passes only with three passing operations', () {
    expect(scoreCount(10000, ['pass', 'pass', 'pass']), 'pass');
    expect(scoreCount(10000, ['pass', 'pass', 'invalid']), 'pending');
    expect(scoreCount(10000, ['pass', 'fail']), 'fail');
  });

  test('nearest rank scores threshold, invalid timing, and budget miss', () {
    final frames = List.generate(minFrames, (i) => <String, Object?>{
      'timing_status': 'matched',
      'cutoff_to_handoff_us': i < 950 ? 4000 : (i < 990 ? 8000 : 9000),
    });
    expect(scoreOperation(frames, actions: minActions)['verdict'], 'pass');
    frames[989]['cutoff_to_handoff_us'] = 8001;
    expect(scoreOperation(frames, actions: minActions)['verdict'], 'fail');
    frames[989]['cutoff_to_handoff_us'] = null;
    expect(scoreOperation(frames, actions: minActions)['verdict'], 'invalid');
    expect(scoreOperation(frames, actions: minActions, coverageError: 'cropped')
      ['verdict'], 'invalid');
  });

  if (const bool.fromEnvironment('CANVAS_PRIME_ONLY')) return;

  if (rasterMode) {
    testWidgets('100000 raster parity', (tester) async {
      final window = _Window(tester, RunRecords());
      await window.open();
      try {
        const count = 100000;
        final audit = await window.prime(count);
        final raster = window.raster!;
        Future<Map<String, Object?>> compare(Offset gridOrigin) =>
          window.compareToVectors(gridOrigin);

        final swaps = <Map<String, Object?>>[];
        final gridOrigin = raster.regions.first.$1;
        raster.start(window.frame, audit.paintedBounds!);
        for (var frames = 0; ; frames++) {
          swaps.add({'pending': raster.pending.length, ...await compare(gridOrigin)});
          if (raster.ready) break;
          if (frames > 600) throw StateError('Raster cache was not ready during swap check');
          await tester.runAsync(() => Future<void>.delayed(window.cadence));
          coreChanged(tester);
          await tester.pump(window.cadence);
          audit.frame(window.frame, verifyGeometry: false);
        }

        final step = Offset(window.clip.width / 850, window.clip.height / 850);
        final poses = <Map<String, Object?>>[];
        var at = Offset.zero;
        for (final target in [Offset.zero, const Offset(0.3, -0.2),
            const Offset(0.49, 0.49), step, step * 5, step * 17]) {
          core.pan(dx: target.dx - at.dx, dy: target.dy - at.dy);
          at = target;
          coreChanged(tester);
          await tester.pump();
          audit.frame(window.frame, verifyGeometry: false);
          final shift = raster.shift(window.frame);
          if (shift == null) throw StateError('Raster cache was not used at pan $target');
          poses.add({
            'pan': [target.dx, target.dy],
            'image_shift': [shift.dx, shift.dy],
            ...await compare(gridOrigin + shift),
          });
        }
        rows['100000_raster_parity'] = {
          'seeded_strokes': count,
          'committed_outlines_at_bake': audit.committedOutlines,
          'seeded_screen_bounds': [audit.paintedBounds!.left, audit.paintedBounds!.top,
            audit.paintedBounds!.right, audit.paintedBounds!.bottom],
          'region_size_px': regionSize,
          'regions': raster.regions.length,
          'cache_bytes': raster.bytes,
          'cache_ready_us': rasterBakesUs.last,
          'swap_frames': swaps,
          'poses': poses,
        };
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  if (rasterMode) {
    testWidgets('100000 raster build during pan', (tester) async {
      expect(kProfileMode, isTrue, reason: 'Run native timing in profile mode');
      const count = 100000;
      final window = _Window(tester, RunRecords());
      await window.open();
      final building = <Map<String, Object?>>[];
      try {
        final audit = await window.prime(count, bake: false);
        final raster = window.raster!;
        final watch = Stopwatch()..start();
        int? readyUs;
        raster.start(window.frame, audit.paintedBounds!);
        for (var action = 0; !raster.ready; action++) {
          if (action == 10) throw StateError('Raster cache was not ready after 10 pan actions');
          await window.run(Operation.pan, 1, audit, (score, motion) async {
            await tester.runAsync(() => Future<void>.delayed(window.cadence));
            final before = window.frame;
            final from = window.records.lines.length;
            final wasReady = raster.ready;
            if (wasReady) readyUs ??= watch.elapsedMicroseconds;
            await tester.pump(window.cadence);
            window.verifyGeometry();
            audit.frame(window.frame, verifyGeometry: false);
            if (motion != null) motion.verify(before, window.frame);
            if (wasReady) return;
            for (final row in window.records.lines.skip(from)
                .where((row) => row['kind'] == 'frame')) {
              row['raster_pending'] = raster.pending.length;
              row['raster_in_flight'] = raster.inFlight;
              building.add(row);
            }
          });
        }
        readyUs ??= watch.elapsedMicroseconds;
        await window.records.drainTimings(pump: (delay) async {
          await tester.runAsync(() => Future<void>.delayed(delay));
          await tester.pump();
        });
        final timed = building.map((row) => row['cutoff_to_handoff_us'])
          .whereType<int>().toList()..sort();
        int? rank(int percent) => timed.isEmpty
          ? null : timed[(timed.length * percent + 99) ~/ 100 - 1];
        rows['100000_raster_build'] = {
          'cache_ready_us': readyUs,
          'tile_us': [...raster.tileUs],
          'regions': raster.regions.length,
          'cache_bytes': raster.bytes,
          'build_frames': building.length,
          'unmatched_build_frames': building.length - timed.length,
          'worst_us': timed.isEmpty ? null : timed.last,
          'p95_us': rank(95),
          'p99_us': rank(99),
          'frames': [for (final row in building) {
            for (final key in ['raster_pending', 'raster_in_flight',
                'cutoff_to_handoff_us', 'core_us', 'draw_us', 'queue_us', 'raster_us'])
              key: row[key],
          }],
        };
      } on StateError catch (error) {
        rows['100000_raster_build'] = {'verdict': 'invalid', 'coverage_error': error.message};
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  if (rasterMode) {
    testWidgets('100000 raster reopen', (tester) async {
      const reopenCanvas = Size(1235, 1343);
      const viewportBake = bool.fromEnvironment('CANVAS_VIEWPORT_BAKE');
      expect(kProfileMode, isTrue, reason: 'Run native timing in profile mode');
      const count = 100000;
      final timings = <ui.FrameTiming>[];
      binding.addTimingsCallback(timings.addAll);
      final root = await Directory.systemTemp.createTemp('canvas-raster-cache-');
      Directory folder(String name) => Directory('${root.path}/$name')..createSync();
      final saved = folder('saved'), edited = folder('edited'), damaged = folder('damaged');
      String key(int revision) => jsonEncode({'fixture_seed': fixtureSeed, 'strokes': count,
        'revision': revision, 'build': const String.fromEnvironment('REVISION'),
        'region_px': regionSize, 'dpr': tester.view.devicePixelRatio});

      Future<ui.FrameTiming> frameAfter(int mark) async {
        for (var wait = 0; wait < 300; wait++) {
          for (final timing in timings) {
            if (timing.timestampInMicroseconds(ui.FramePhase.buildStart) >= mark) return timing;
          }
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          await tester.pump();
        }
        throw StateError('No FrameTiming arrived for the frame after $mark');
      }

      Map<String, Object?> timed(ui.FrameTiming timing, int start) => {
        'build_us': timing.buildDuration.inMicroseconds,
        'raster_us': timing.rasterDuration.inMicroseconds,
        'since_open_us': timing.timestampInMicroseconds(ui.FramePhase.rasterFinish) - start,
      };

      Future<Map<String, Object?>> pan(_Window window, Offset delta, int start) async {
        final mark = developer.Timeline.now;
        core.pan(dx: delta.dx, dy: delta.dy);
        coreChanged(tester);
        await tester.pump();
        final fromCache = window.raster!.ready && window.raster!.shift(window.frame) != null;
        return {...timed(await frameAfter(mark), start), 'from_cache': fromCache};
      }

      Future<void> untilReady(RasterRegions raster, Duration cadence) async {
        for (var frames = 0; !raster.ready; frames++) {
          if (frames > 600) throw StateError('Raster cache was not ready');
          await tester.runAsync(() => Future<void>.delayed(cadence));
          coreChanged(tester);
          await tester.pump(cadence);
        }
      }

      Rect drawEdit(Rect box) {
        var bounds = Rect.fromCenter(center: box.center, width: 0, height: 0);
        for (var stroke = 0; stroke < 20; stroke++) {
          final id = BigInt.from(1000 + stroke);
          final points = replayStroke(fixtureSeed, box, stroke, rasterEdit: true);
          for (final (i, point) in points.indexed) {
            final tUs = BigInt.from(stroke * 1000000 + i * 1000);
            if (i == 0) {
              core.pointerDown(id: id, x: point.dx, y: point.dy, pressure: null, tUs: tUs);
            } else {
              core.pointerMove(id: id, x: point.dx, y: point.dy, pressure: null, tUs: tUs);
            }
            bounds = bounds.expandToInclude(Rect.fromCenter(center: point, width: 0, height: 0));
          }
          core.pointerUp(id: id, tUs: BigInt.from(stroke * 1000000 + 999999));
        }
        const penJoinAndAntialiasMarginPx = 8.0;
        return bounds.inflate(penJoinAndAntialiasMarginPx);
      }

      Rect? editBox;
      Future<(_Window, Map<String, Object?>)> open({Directory? cache, int revision = 0,
          bool edit = false, double zoom = 1,
          Future<Map<String, Object?>> Function(_Window)? atFirstFrame}) async {
        final window = _Window(tester, RunRecords(), canvasSize: reopenCanvas);
        await window.open();
        final raster = window.raster!;
        final start = developer.Timeline.now;
        core.loadScene(seed: BigInt.from(fixtureSeed), strokes: count);
        final center = window.size.center(Offset.zero);
        core.zoomAt(x: center.dx, y: center.dy, factor: zoom *
          math.min(window.clip.width / 1100, window.clip.height / 900));
        core.pan(dx: window.clip.center.dx - center.dx, dy: window.clip.center.dy - center.dy);
        if (edit) drawEdit(editBox!);
        final sceneUs = developer.Timeline.now - start;
        final load = cache == null ? null
          : await tester.runAsync(() => raster.load(cache, key(revision)));
        final cacheUs = developer.Timeline.now - start - sceneUs;
        final deferredAtLoad = raster.deferred.length;
        window._rebuildCanvas();
        final mark = developer.Timeline.now;
        await tester.pump();
        window.firstFrame = window.frame;
        final deferredAtFirstFrame = raster.deferred.length;
        final firstFrameCheck = await atFirstFrame?.call(window);
        return (window, {
          'at_first_frame': ?firstFrameCheck,
          'load': load,
          'scene_load_us': sceneUs,
          'cache_load_us': cacheUs,
          'regions_loaded': raster.regions.length,
          'pending_at_first_frame': raster.pending.length,
          'deferred_at_load': deferredAtLoad,
          'deferred_at_first_frame': deferredAtFirstFrame,
          'first_frame_from_cache': raster.shift(window.frame) != null,
          'first_ink': timed(await frameAfter(mark), start),
          'start_us': start,
        });
      }

      Future<void> close(_Window window) async {
        await tester.pumpWidget(const SizedBox.shrink());
        if (window.raster!.regions.isNotEmpty) throw StateError('Closed cache kept its images');
      }

      Map<String, Object?> noNewDifferences(Map<String, Object?> parity) {
        if ((parity['differing_pixels']! as int) > 8 || (parity['missing_ink_pixels']! as int) > 3 ||
            parity['seam_differing_pixels'] != 0) {
          throw StateError('Pixels differ beyond the known 8/3: $parity');
        }
        return parity;
      }

      Future<List<Map<String, Object?>>> timedRows(_Window window, int from, int start) async {
        final observedUs = developer.Timeline.now - start;
        await window.records.drainTimings(pump: (delay) async {
          await tester.runAsync(() => Future<void>.delayed(delay));
          await tester.pump();
        });
        return [
          for (final line in window.records.lines.skip(from))
            {for (final key in const ['kind', 'frame_id', 'phase', 'gesture', 'samples',
                'cutoff_to_handoff_us', 'build_us', 'queue_us', 'raster_us', 'core_us', 'draw_us'])
              if (line.containsKey(key)) key: line[key],
             if (line['raster_finish_us'] case final int finish) 'since_open_us': finish - start,
             if (line['arrival_us'] case final int arrival) 'arrival_since_open_us': arrival - start,
             if (line['handoff_us'] case final int handoff) 'arrival_to_handoff_us':
               handoff - (line['arrival_us']! as int),
             'harness_observed_since_open_us': observedUs},
        ];
      }

      ByteData? liftRender;

      Future<Map<String, Object?>> firstGesture(_Window window, {required bool draw}) async {
        final raster = window.raster!;
        final at = draw ? editBox!.center : window.clip.center;
        final move = draw ? const Offset(60, 24) : const Offset(12, 6);
        final deferredBefore = raster.deferred.length;
        final gesture = await tester.startGesture(window.origin + at,
          kind: draw ? PointerDeviceKind.stylus : PointerDeviceKind.mouse,
          buttons: draw ? kPrimaryButton : kMiddleMouseButton);
        final steps = draw ? 8 : 1;
        for (var step = 0; step < steps; step++) {
          await gesture.moveBy(move / steps.toDouble());
          await tester.pump();
        }
        final result = <String, Object?>{
          'deferred_before': deferredBefore,
          'deferred_after': raster.deferred.length,
          'from_cache': raster.shift(window.frame) != null,
          'active_ink_outline_values': window.frame.activeMesh.outlinePoints.length,
          'active_ink_indices': window.frame.activeMesh.indices.length,
        };
        if (draw) {
          const penJoinAndAntialiasMarginPx = 8.0;
          raster.edited(Rect.fromPoints(at, at + move).inflate(penJoinAndAntialiasMarginPx));
        }
        await gesture.up();
        await tester.pump();
        result['committed_mesh'] = window.frame.tiles.any((tile) => tile.changedMesh != null);
        result['active_ink_after_up'] = window.frame.activeMesh.outlinePoints.length + window.frame.activeMesh.indices.length;
        result['pending_after_up'] = raster.pending.length;
        result['patched_after_up'] = raster.patches.length;
        result['deferred_after_up'] = raster.deferred.length;
        if (draw) liftRender = await window.render();
        return result;
      }

      Offset gridOrigin(RasterRegions raster) => raster.regions.isNotEmpty
        ? raster.regions.first.$1 : raster.pending.first.topLeft;

      final row = <String, Object?>{};
      try {
        final (cold, coldOpen) = await open();
        final coldStart = coldOpen['start_us']! as int;
        final step = Offset(cold.clip.width / 850, cold.clip.height / 850);
        coldOpen['first_pan_vectors'] = await pan(cold, step, coldStart);
        await pan(cold, -step, coldStart);
        final auditWatch = Stopwatch()..start();
        final audit = FixtureAudit(cold.firstFrame!, cold.clip, count);
        auditWatch.stop();
        final bakeStart = developer.Timeline.now;
        if (viewportBake) {
          await tester.runAsync(() =>
            cold.raster!.bakeViewport(cold.frame, audit.paintedBounds!, cold.size));
        } else {
          cold.raster!.start(cold.frame, audit.paintedBounds!);
          await untilReady(cold.raster!, cold.cadence);
        }
        coldOpen['bake_us'] = developer.Timeline.now - bakeStart;
        coldOpen['bake_tile_us'] = [...cold.raster!.tileUs];
        coldOpen['test_audit_us_excluded'] = auditWatch.elapsedMicroseconds;
        final usable = await pan(cold, step, coldStart + auditWatch.elapsedMicroseconds);
        coldOpen['first_usable_pan'] = usable;
        await pan(cold, -step, coldStart);
        final gridTopLeft = cold.raster!.regions.map((region) => region.$1)
          .reduce((a, b) => Offset(math.min(a.dx, b.dx), math.min(a.dy, b.dy)));
        coldOpen['vector_shift_residue'] = await cold.shiftedVectors(gridTopLeft);
        final parity = await cold.compareToVectors(gridOrigin(cold.raster!));
        if (viewportBake && parity['differing_pixels'] != 0) {
          throw StateError('Viewport bake does not match exact vectors: $parity');
        }
        coldOpen['parity'] = noNewDifferences(parity);
        final beforeSave = await cold.render();
        final regionCount = cold.raster!.regions.length;
        final saveWatch = Stopwatch()..start();
        final savedBytes = await tester.runAsync(() => cold.raster!.save(saved, key(0)));
        coldOpen['save_us'] = saveWatch.elapsedMicroseconds;
        coldOpen['memory'] = processMemory();
        core.invalidateTiles();
        final meshWatch = Stopwatch()..start();
        final meshes = core.frame(width: cold.size.width, height: cold.size.height,
          frameIntervalUs: BigInt.from(cold.cadence.inMicroseconds));
        coldOpen['first_frame_rust_meshes_us'] = meshWatch.elapsedMicroseconds;
        meshWatch.reset();
        FlutterPresenter()..update(meshes)..dispose();
        coldOpen['first_frame_dart_mesh_update_us'] = meshWatch.elapsedMicroseconds;
        core.invalidateTiles();
        await close(cold);
        row['cold_rebuild'] = coldOpen;
        row['disk'] = {
          'bytes': savedBytes,
          'files': {for (final file in saved.listSync().whereType<File>())
            file.uri.pathSegments.last: file.lengthSync()},
        };

        final (reopened, reload) = await open(cache: saved);
        final reloadStart = reload['start_us']! as int;
        reload['first_usable_pan'] = await pan(reopened, step, reloadStart);
        await pan(reopened, -step, reloadStart);
        final raster = reopened.raster!;
        reload['bakes_after_reload'] = raster.tileUs.length;
        reload['parity'] = await reopened.compareToVectors(gridOrigin(raster));
        reload['vs_saved_render'] = compareRenders(beforeSave, await reopened.render(),
          reopened.size.width.ceil(), gridOrigin(raster));
        reload['memory'] = processMemory();
        noNewDifferences(reload['parity']! as Map<String, Object?>);
        if (reload['load'] != 'loaded' || raster.regions.length != regionCount ||
            reload['first_frame_from_cache'] != true || raster.tileUs.isNotEmpty ||
            reload['deferred_at_first_frame'] == 0) {
          throw StateError('Reopen did not draw the saved cache without baking: $reload');
        }
        row['reload'] = reload;

        final target = raster.regions.map((region) => region.$1 & Size(
            region.$2.width.toDouble(), region.$2.height.toDouble()))
          .firstWhere((rect) => rect.contains(reopened.clip.center));
        final box = editBox = Rect.fromCenter(center: target.center, width: 64, height: 64);
        final exactBefore = (reload['parity']! as Map)['exact_ink_pixels'] as int;
        final editStart = developer.Timeline.now;
        raster.edited(drawEdit(box));
        coreChanged(tester);
        await tester.pump();
        final touched = raster.patches.length;
        await untilReady(raster, reopened.cadence);
        final editRow = <String, Object?>{
          'edit_box': [box.left, box.top, box.right, box.bottom],
          'regions': regionCount,
          'touched_regions': touched,
          'rebuilt_regions': raster.tileUs.length,
          'rebuild_us': developer.Timeline.now - editStart,
          'rebuild_tile_us': [...raster.tileUs],
          'parity': await reopened.compareToVectors(gridOrigin(raster)),
        };
        final afterEdit = await reopened.render();
        editRow['saved_bytes'] = await tester.runAsync(() => raster.save(edited, key(1)));
        if (touched == 0 || touched >= regionCount || raster.tileUs.length != touched ||
            ((editRow['parity']! as Map)['exact_ink_pixels'] as int) <= exactBefore) {
          throw StateError('Edit did not rebuild only the touched regions: $editRow');
        }
        await close(reopened);

        final (afterReopen, editedReload) = await open(cache: edited, revision: 1, edit: true);
        final editedRaster = afterReopen.raster!;
        editedReload['bakes_after_reload'] = editedRaster.tileUs.length;
        editedReload['parity'] = await afterReopen.compareToVectors(gridOrigin(editedRaster));
        editedReload['vs_saved_render'] = compareRenders(afterEdit, await afterReopen.render(),
          afterReopen.size.width.ceil(), gridOrigin(editedRaster));
        await close(afterReopen);
        editRow['reload'] = editedReload;
        row['edit'] = editRow;
        final afterEditInk = (editRow['parity']! as Map)['exact_ink_pixels'] as int;

        final firstPanLines = <int>[];
        final (panned, panOpen) = await open(cache: saved, atFirstFrame: (window) async {
          firstPanLines.add(window.records.lines.length);
          return firstGesture(window, draw: false);
        });
        final panStart = panOpen['start_us']! as int;
        final warmFrom = panned.records.lines.length;
        var warmFrames = 0;
        while (panned.raster!.deferred.isNotEmpty) {
          if (++warmFrames > 600) throw StateError('Deferred meshes never warmed up');
          await tester.runAsync(() => Future<void>.delayed(panned.cadence));
          coreChanged(tester);
          await tester.pump(panned.cadence);
        }
        final panRows = await timedRows(panned, 0, panStart);
        final warmRows = panRows.skip(warmFrom).where((row) => row['kind'] == 'frame').toList();
        int total(Map<String, Object?> row) =>
          ((row['build_us'] as int?) ?? 0) + ((row['raster_us'] as int?) ?? 0);
        panOpen['first_gesture_rows'] = panRows.skip(firstPanLines.single).take(warmFrom - firstPanLines.single).toList();
        panOpen['warm_frames'] = warmFrames;
        panOpen['warm_rows'] = warmRows;
        panOpen['warm_worst_total_us'] = warmRows.map(total).fold<int>(0, math.max);
        panOpen['warm_worst_cutoff_to_handoff_us'] = warmRows
          .map((row) => (row['cutoff_to_handoff_us'] as int?) ?? 0).fold<int>(0, math.max);
        panOpen['bakes_after_reload'] = panned.raster!.tileUs.length;
        await pan(panned, -const Offset(12, 6), panStart);
        panOpen['vs_saved_render'] = compareRenders(beforeSave, await panned.render(),
          panned.size.width.ceil(), gridOrigin(panned.raster!));
        panOpen['parity'] = noNewDifferences(await panned.compareToVectors(gridOrigin(panned.raster!)));
        panOpen['memory'] = processMemory();
        await close(panned);
        final gesture = panOpen['at_first_frame']! as Map<String, Object?>;
        if (gesture['from_cache'] != true || panOpen['bakes_after_reload'] != 0 ||
            (panOpen['vs_saved_render']! as Map)['differing_pixels'] != 0) {
          throw StateError('First pan did not draw from the saved cache: $panOpen');
        }
        row['first_pan'] = panOpen;

        final firstDrawLines = <int>[];
        final (drawn, drawOpen) = await open(cache: saved, atFirstFrame: (window) async {
          firstDrawLines.add(window.records.lines.length);
          return firstGesture(window, draw: true);
        });
        final drawStart = drawOpen['start_us']! as int;
        final afterGesture = drawn.records.lines.length;
        await untilReady(drawn.raster!, drawn.cadence);
        final drawRows = await timedRows(drawn, 0, drawStart);
        drawOpen['first_gesture_rows'] = drawRows
          .skip(firstDrawLines.single).take(afterGesture - firstDrawLines.single).toList();
        final refreshRows = drawRows.skip(afterGesture).where((row) => row['kind'] == 'frame').toList();
        drawOpen['refresh_frames'] = refreshRows.length;
        drawOpen['refresh_worst_total_us'] = refreshRows.map(total).fold<int>(0, math.max);
        drawOpen['refresh_worst_cutoff_to_handoff_us'] = refreshRows
          .map((row) => (row['cutoff_to_handoff_us'] as int?) ?? 0).fold<int>(0, math.max);
        drawOpen['rebuilt_regions'] = drawn.raster!.tileUs.length;
        final drawnRaster = drawn.raster!;
        final afterSwap = await drawn.render();
        drawnRaster.requireVectors();
        drawnRaster.useRaster = false;
        final exactAfterDraw = await drawn.render();
        drawnRaster.useRaster = true;
        final width = drawn.size.width.ceil();
        drawOpen['parity_at_lift'] = noNewDifferences(
          compareRenders(exactAfterDraw, liftRender!, width, gridOrigin(drawnRaster)));
        drawOpen['parity_after_swap'] = noNewDifferences(
          compareRenders(exactAfterDraw, afterSwap, width, gridOrigin(drawnRaster)));
        drawOpen['memory'] = processMemory();
        await close(drawn);
        final drawGesture = drawOpen['at_first_frame']! as Map<String, Object?>;
        final drawnInk = (drawOpen['parity_after_swap']! as Map)['exact_ink_pixels'] as int;
        if (drawGesture['from_cache'] != true || drawGesture['active_ink_outline_values'] == 0 ||
            drawGesture['pending_after_up'] != 0 || drawGesture['patched_after_up'] == 0 ||
            drawOpen['rebuilt_regions'] != drawGesture['patched_after_up'] || drawnInk <= exactBefore ||
            drawGesture['committed_mesh'] != true || drawGesture['active_ink_after_up'] != 0) {
          throw StateError('First draw did not keep new ink and refresh only patched regions: $drawOpen');
        }
        row['first_draw'] = drawOpen;

        final (closing, closeOpen) = await open(cache: saved,
          atFirstFrame: (window) => firstGesture(window, draw: true));
        for (var frames = 0; !closing.raster!.inFlight; frames++) {
          if (frames > 600) throw StateError('Patched region refresh never started');
          await tester.runAsync(() => Future<void>.delayed(closing.cadence));
          coreChanged(tester);
          await tester.pump(closing.cadence);
        }
        closeOpen['refresh_in_flight_at_close'] = closing.raster!.inFlight;
        closeOpen['patched_at_close'] = closing.raster!.patches.length;
        await close(closing);
        await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 200)));
        if (closing.raster!.regions.isNotEmpty || closing.raster!.patches.isNotEmpty) {
          throw StateError('A late refresh survived close: $closeOpen');
        }
        row['close_before_refresh'] = closeOpen;

        final (zoomed, zoomOpen) = await open(cache: saved,
          atFirstFrame: (window) => firstGesture(window, draw: true));
        final center = zoomed.clip.center;
        core.zoomAt(x: center.dx, y: center.dy, factor: 1.01);
        coreChanged(tester);
        await tester.pump();
        zoomOpen['from_cache_after_zoom'] = zoomed.raster!.shift(zoomed.frame) != null;
        zoomOpen['deferred_after_zoom'] = zoomed.raster!.deferred.length;
        final zoomedShown = await zoomed.render();
        zoomOpen['ink_after_zoom'] =
          compareRenders(zoomedShown, zoomedShown, zoomed.size.width.ceil(), Offset.zero)['exact_ink_pixels'];
        await close(zoomed);
        if (zoomOpen['from_cache_after_zoom'] != false || zoomOpen['deferred_after_zoom'] != 0 ||
            (zoomOpen['ink_after_zoom']! as int) <= exactBefore) {
          throw StateError('Zoom before refresh did not fall back to exact vectors: $zoomOpen');
        }
        row['zoom_before_refresh'] = zoomOpen;

        final files = saved.listSync().whereType<File>().toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        for (final file in files) {
          file.copySync('${damaged.path}/${file.uri.pathSegments.last}');
        }
        final regionFiles = damaged.listSync().whereType<File>()
          .where((file) => file.path.endsWith('.rgba')).toList()
          ..sort((a, b) => a.path.compareTo(b.path));
        final truncated = regionFiles[0].readAsBytesSync();
        regionFiles[0].writeAsBytesSync(truncated.sublist(0, truncated.length ~/ 2));
        final flipped = regionFiles[1].readAsBytesSync();
        flipped[flipped.length ~/ 2] ^= 0xff;
        regionFiles[1].writeAsBytesSync(flipped);
        regionFiles[2].deleteSync();
        final (broken, brokenOpen) = await open(cache: damaged, atFirstFrame: (window) async {
          final pending = window.raster!.pending.length;
          final parity = await window.compareToVectors(gridOrigin(window.raster!));
          return {'pending_before': pending, 'pending_after': window.raster!.pending.length,
            ...parity};
        });
        await untilReady(broken.raster!, broken.cadence);
        brokenOpen['rebuilt_regions'] = broken.raster!.tileUs.length;
        brokenOpen['parity_after_rebuild'] =
          await broken.compareToVectors(gridOrigin(broken.raster!));
        await close(broken);
        row['damaged_three_regions'] = brokenOpen;

        Directory alteredManifest(String name, void Function(Map<String, Object?>) change) {
          final dir = folder(name);
          for (final file in saved.listSync().whereType<File>()) {
            file.copySync('${dir.path}/${file.uri.pathSegments.last}');
          }
          final manifest = File('${dir.path}/manifest.json');
          final json = jsonDecode(manifest.readAsStringSync()) as Map<String, Object?>;
          change(json);
          manifest.writeAsStringSync(jsonEncode(json));
          return dir;
        }
        final overlapping = alteredManifest('overlapping', (json) {
          final regions = json['regions']! as List<Object?>;
          final first = Map<String, Object?>.of(regions.first! as Map<String, Object?>);
          final rect = [...first['rect']! as List<Object?>];
          rect[0] = (rect[0]! as num) + 1;
          regions.add({...first, 'rect': rect});
        });
        final inkMoved = alteredManifest('ink_moved', (json) {
          final tile = (json['tiles']! as List<Object?>).first! as List<Object?>;
          tile[4] = (tile[4]! as num) - 5;
        });
        final rejections = <String, Object?>{};
        for (final (name, cache, revision, edit, zoom) in [
          ('stale_revision', saved, 1, true, 1.0),
          ('missing_manifest', folder('empty'), 0, false, 1.0),
          ('scale_changed', saved, 0, false, 1.01),
          ('overlapping_regions', overlapping, 0, false, 1.0),
          ('tile_ink_moved', inkMoved, 0, false, 1.0),
        ]) {
          final (window, rejected) = await open(cache: cache, revision: revision,
            edit: edit, zoom: zoom, atFirstFrame: (window) async {
              final shown = await window.render();
              return compareRenders(shown, shown, window.size.width.ceil(), Offset.zero);
            });
          rejected['regions_after_first_frame'] = window.raster!.regions.length;
          await close(window);
          final ink = (rejected['at_first_frame']! as Map)['exact_ink_pixels'];
          final expectedInk = edit ? afterEditInk : exactBefore;
          if (rejected['first_frame_from_cache'] != false || rejected['deferred_at_first_frame'] != 0 ||
              (zoom == 1.0 && ink != expectedInk)) {
            throw StateError('$name cache was used: $rejected');
          }
          rejections[name] = rejected;
        }
        row['rejections'] = rejections;
      } on StateError catch (error) {
        row['verdict'] = 'invalid';
        row['error'] = error.message;
      } finally {
        binding.removeTimingsCallback(timings.addAll);
        await tester.pumpWidget(const SizedBox.shrink());
        await root.delete(recursive: true);
        rows['100000_raster_reopen'] = row;
      }
    }, timeout: const Timeout(Duration(minutes: 10)));
  }

  const selectedCount = int.fromEnvironment('CANVAS_COUNT');
  const selectedOperation = String.fromEnvironment('CANVAS_OPERATION');
  for (final entry in benchmarkCases(selectedCount, selectedOperation).entries) {
    final count = entry.key;
    for (final operation in entry.value) {
      testWidgets('$count ${operation.name}', (tester) async {
        expect(kProfileMode, isTrue, reason: 'Run native timing in profile mode');
        final poses = <int>[];
        final validatedReplacements = <int, Replacements>{};
        final timedReplacements = <int, Replacements>{};
        final scoredAtStep = <int, Map<String, Object?>>{};
        int? signature;
        Rect? fixtureBounds;
        var matchedSteps = 0;
        var completedActions = 0;
        String? coverageError;
        final key = '${count}_${operation.name}';
        final records = RunRecords();
        final scored = <Map<String, Object?>>[];
        late _Window window;
        for (final validation in [true, false]) {
          window = _Window(tester, validation ? RunRecords() : records);
          try {
            await window.open();
            final interval = operation == Operation.draw ? null : window.cadence;
            final auditBeforeWarmup = await window.prime(count);
            final warmActions = operation == Operation.draw ? 3 : 2;
            await window.run(operation, warmActions, auditBeforeWarmup, (_, _) async {
              await tester.pump(interval);
              auditBeforeWarmup.frame(window.frame, verifyGeometry: false);
            });
            final audit = await window.prime(count);
            if (auditBeforeWarmup.signature != audit.signature) {
              throw StateError('Fixture signature changed after warm-up');
            }
            signature ??= audit.signature;
            fixtureBounds ??= audit.paintedBounds;
            if (signature != audit.signature) throw StateError('Fixture replay changed');
            await window.run(operation, minActions, audit, (score, motion) async {
              if (!validation && interval != null) {
                await tester.runAsync(() => Future<void>.delayed(interval));
              }
              final before = motion == null ? null : window.frame;
              final start = operation == Operation.draw ? window.drawStart : window.records.lines.length;
              await tester.pump(interval);
              Map<String, Object?>? scoredRow;
              if (score) {
                final stepFrames = window.records.lines.skip(start)
                  .where((row) => row['kind'] == 'frame').toList();
                if (!validation) {
                  for (final row in stepFrames) {
                    row['scored_operation'] = operation.name;
                    if (operation == Operation.draw) {
                      recordPenEvidence(row, window.records.lines.skip(start), window.frame);
                      row['stroke_index'] = window.drawAction;
                      row['sample_index'] = window.drawSample;
                      row['duration'] = replayDuration(window.drawAction);
                    }
                    scored.add(row);
                  }
                }
                requireOneSampleFrame(stepFrames);
                if (!validation) scoredRow = stepFrames.single;
              }
              window.verifyGeometry();
              final painted = window.frame;
              final pose = audit.frame(painted, verifyGeometry: validation);
              if (motion != null && before != null) motion.verify(before, painted);
              final replacements = replacementMeshes(painted);
              if (validation) {
                final step = poses.length;
                poses.add(pose);
                if (replacements.isNotEmpty) validatedReplacements[step] = replacements;
              } else {
                final step = matchedSteps;
                if (step >= poses.length || poses[step] != pose) {
                  throw StateError('Scored frame does not match validated replay');
                }
                if (replacements.length != (validatedReplacements[step]?.length ?? 0)) {
                  throw StateError('Unexpected mesh replacement count at step $step');
                }
                if (replacements.isNotEmpty) timedReplacements[step] = replacements;
                if (scoredRow != null) scoredAtStep[step] = scoredRow;
                matchedSteps++;
              }
            });
            if (!validation) {
              completedActions = minActions;
              if (matchedSteps != poses.length) {
                throw StateError('Incomplete scored replay');
              }
            }
          } on StateError catch (error) {
            coverageError = error.message;
          } finally {
            final runRecords = window.records;
            final rawLineCount = runRecords.lines.length;
            try {
              await runRecords.drainTimings(pump: (delay) async {
                await tester.runAsync(() => Future<void>.delayed(delay));
                await tester.pump();
              });
              if (!validation) {
                try {
                  for (var step = 0; step < matchedSteps; step++) {
                    verifyReplacements(validatedReplacements[step] ?? const [],
                      timedReplacements[step] ?? const []);
                    final row = scoredAtStep[step];
                    if (row != null) row['seeded_strokes_in_view'] = count;
                  }
                } on StateError catch (error) {
                  coverageError ??= error.message;
                }
              }
              if (!validation || coverageError != null) {
                raw[key] = runRecords.jsonLines(lineCount: rawLineCount);
              }
            } finally {
              await tester.pumpWidget(const SizedBox.shrink());
            }
          }
          if (coverageError != null) break;
        }
        final verdict = scoreOperation(scored, actions: completedActions,
          coverageError: coverageError, handwriting: operation == Operation.draw);
        rows[key] = {
          ...records.metadata(refreshHz: window.refresh, prediction: false),
          'operation': operation.name,
          'input_mode': 'scripted',
          'input_source': operation == Operation.draw ? 'stylus replay' : 'mouse replay',
          'seeded_strokes': count,
          'added_strokes': operation == Operation.draw ? completedActions : 0,
          'seeded_points': count * 2,
          'fixture_signature': signature?.toRadixString(16),
          'seeded_screen_bounds': fixtureBounds == null ? null : [
            fixtureBounds.left, fixtureBounds.top,
            fixtureBounds.right, fixtureBounds.bottom,
          ],
          'revision': const String.fromEnvironment('REVISION'),
          'renderer': const String.fromEnvironment('RENDERER'),
          'width': window.size.width,
          'height': window.size.height,
          'device_pixel_ratio': tester.view.devicePixelRatio,
          'cadence_us': (operation == Operation.draw ? replayInterval : window.cadence).inMicroseconds,
          'warmup_actions': operation == Operation.draw ? 3 : 2,
          'renderer_mode': rasterMode ? 'raster_regions' : RendererPolicy.fromEnvironment().modeName,
          if (rasterMode) ...{
            'raster_region_size_px': regionSize,
            'raster_regions': rasterCache.regions,
            'raster_cache_bytes': rasterCache.bytes,
            'raster_bakes_us': rasterBakesUs,
          },
          'max_frame_rss_bytes': scored.map((row) => row['memory_bytes'])
            .whereType<int>().fold<int?>(null, (high, rss) => math.max(high ?? rss, rss)),
          'process_memory': Platform.isLinux ? processMemory() : null,
          ...verdict,
        };
        final counts = binding.reportData!['counts']! as Map<String, String>;
        counts['$count'] = scoreCount(count, benchmarkOperations[count]!.map((op) =>
          (rows['${count}_${op.name}'] as Map<String, Object?>?)?['verdict'] as String?));
      }, timeout: const Timeout(Duration(hours: 2)));
    }
  }
}
