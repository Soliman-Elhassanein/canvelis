import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../integration_test/vello_benchmark_metrics.dart';
import 'support/frames.dart';

class _FakeSurface implements VelloSurface {
  _FakeSurface({required this.gpu});

  @override
  final bool gpu;

  @override
  int get width => 16;

  @override
  int get height => 16;

  @override
  void draw(ui.Canvas canvas, ui.Rect source, ui.Rect destination, {ui.BlendMode blend = ui.BlendMode.srcOver}) {}

  @override
  void dispose() {}
}

class _FakeRasterizer implements VelloRasterizer {
  _FakeRasterizer({required this.gpu});
  final bool gpu;

  @override
  Future<VelloResult?> raster(VelloRequest request) async =>
      VelloResult(_FakeSurface(gpu: gpu), 0, 0);
}

class _AdapterCore implements DirectCore {
  _AdapterCore(this.adapterName);
  final String adapterName;

  @override
  Future<VelloDirectTarget> open() async => VelloDirectTarget(
        id: 1,
        slots: 2,
        adapter: adapterName,
        deviceUuid: Uint8List(16),
        driverUuid: Uint8List(16),
        entry: 0,
        maxSide: 4096,
        budgetBytes: BigInt.from(64 << 20),
      );

  @override
  Future<VelloDirectFrame> render(int target, int generation, int width, int height,
          List<VelloInkTile> changed, List<BigInt> keep, List<VelloPlacement> placements) async =>
      VelloDirectFrame(status: VelloDirectStatus.ready, slot: 0, generation: generation, width: width, height: height);

  @override
  VelloDirectStatus discard(int target, int slot, int generation) => VelloDirectStatus.ready;

  @override
  Future<void> close(int target) async {}
}

class _FakeTransport implements InkTextureTransport {
  @override
  set onFailed(void Function(int target, String reason)? callback) {}

  @override
  Future<List<int>> open(VelloDirectTarget target) async => [10, 11];

  @override
  Future<void> present(int target, int slot, int generation,
      {required List<(int, int)> retire, required List<(int, int)> drop, int? width, int? height}) async {}

  @override
  Future<void> dropUnused(int target, int slot, int generation) async {}

  @override
  Future<void> close(int target) async {}

  @override
  Future<Map<String, Object?>> stats(int target) async => const {};
}

VisibleTile _squareTile(int id) => VisibleTile(
      id: BigInt.from(id),
      transform: const Transform(scale: 1, translateX: 0, translateY: 0),
      bounds: Float32List.fromList([0, 0, 10, 10]),
      changedMesh: Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List.fromList([0, 0, 10, 0, 10, 10, 0, 10]),
        outlineCounts: Uint32List.fromList([4]),
      ),
      changedStyles: [
        StyleRun(
          color: 0xff000000,
          isHighlighter: false,
          indexStart: 0,
          indexCount: 0,
          outlineStart: 0,
          outlineCount: 1,
          outlinePointStart: 0,
          bounds: Float32List.fromList([0, 0, 10, 10]),
        ),
      ],
    );

void main() {
  test('isSoftwareAdapter flags software renderers and accepts real GPUs', () {
    expect(isSoftwareAdapter('llvmpipe (LLVM 19.1.0, 256 bits)'), isTrue);
    expect(isSoftwareAdapter('SwiftShader Device (Subzero)'), isTrue);
    expect(isSoftwareAdapter('Lavapipe'), isTrue);
    expect(isSoftwareAdapter('Intel(R) Graphics (ARL)'), isFalse);
    expect(isSoftwareAdapter('NVIDIA GeForce RTX 5070 Ti'), isFalse);
    expect(isSoftwareAdapter(null), isFalse);
  });

  test('scoreVelloOperation separates timing verdict from GPU eligibility and tracks ink + composition', () {
    List<Map<String, Object?>> frames(List<int> us,
            {String ink = 'gpuDirect', String comp = 'velloComposed', bool directUsed = true}) =>
        [
          for (final t in us)
            {
              'timing_status': 'matched',
              'cutoff_to_handoff_us': t,
              'build_us': t ~/ 2,
              'raster_us': t - t ~/ 2,
              'total_us': t,
              'actual_ink_path': ink,
              'composition_path': comp,
              'direct_used': directUsed,
            },
        ];

    final pass = scoreVelloOperation(
      frames(List.filled(100, 4200)),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      expectedActionFrames: 100,
      adapter: 'Intel(R) Graphics (ARL)',
    );
    expect(pass['verdict'], 'pass');
    expect(pass['timing_verdict'], 'pass');
    expect(pass['gpu_eligibility'], 'eligible');
    expect(pass['direct_frames'], 100);
    expect(pass['eligibility_errors'], isEmpty);
    expect((pass['composition_paths']! as Map)['velloComposed'], 100);

    final mixedWithDirect = scoreVelloOperation(
      frames(List.filled(10, 3000), ink: 'mixed', directUsed: true),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      adapter: 'Intel(R) Graphics (ARL)',
    );
    expect(mixedWithDirect['verdict'], 'pass');
    expect(mixedWithDirect['gpu_eligibility'], 'eligible');
    expect(mixedWithDirect['direct_frames'], 10);

    final mixedWithoutDirect = scoreVelloOperation(
      frames(List.filled(10, 3000), ink: 'mixed', directUsed: false),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      adapter: 'Intel(R) Graphics (ARL)',
    );
    expect(mixedWithoutDirect['timing_verdict'], 'pass');
    expect(mixedWithoutDirect['gpu_eligibility'], 'ineligible');
    expect(mixedWithoutDirect['direct_frames'], 0);
    expect(mixedWithoutDirect['eligibility_errors'], contains('no_direct_draws'));

    final failTiming = scoreVelloOperation(
      frames([...List.filled(94, 4000), ...List.filled(6, 9500)]),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      adapter: 'Intel(R) Graphics (ARL)',
    );
    expect(failTiming['verdict'], 'fail');
    expect(failTiming['timing_verdict'], 'fail');
    expect(failTiming['gpu_eligibility'], 'eligible');

    final sw = scoreVelloOperation(
      frames(List.filled(20, 2000)),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      adapter: 'llvmpipe (LLVM 19.1)',
    );
    expect(sw['timing_verdict'], 'pass');
    expect(sw['gpu_eligibility'], 'ineligible');
    expect(sw['verdict'], 'ineligible');
    expect(sw['eligibility_errors'], contains('software_adapter'));

    final missingAdapter = scoreVelloOperation(
      frames(List.filled(20, 2000)),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      adapter: null,
    );
    expect(missingAdapter['gpu_eligibility'], 'ineligible');
    expect(missingAdapter['eligibility_errors'], contains('missing_adapter'));

    final noDirectDraws = scoreVelloOperation(
      frames(List.filled(20, 2000), ink: 'cpuReadback', directUsed: false),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      adapter: 'Intel(R) Graphics (ARL)',
    );
    expect(noDirectDraws['timing_verdict'], 'pass');
    expect(noDirectDraws['gpu_eligibility'], 'ineligible');
    expect(noDirectDraws['verdict'], 'ineligible');
    expect(noDirectDraws['cpu_readback_frames'], 20);
    expect(noDirectDraws['eligibility_errors'], contains('no_direct_draws'));

    final missingAction = scoreVelloOperation(
      frames(List.filled(10, 2000)),
      rendererMode: 'vello_direct',
      timingSource: 'FrameTiming',
      expectedActionFrames: 20,
      adapter: 'NVIDIA GeForce RTX 5070 Ti',
    );
    expect(missingAction['timing_verdict'], 'invalid');
    expect(missingAction['gpu_eligibility'], 'ineligible');
    expect(missingAction['eligibility_errors'], contains('missing_action_frames'));
  });

  group('drawing paths', () {
    Map<String, Object?> frame(Map<String, Object?> path, {String timing = 'matched'}) =>
        {'timing_status': timing, 'cutoff_to_handoff_us': timing == 'matched' ? 4000 : null, ...path};

    Map<String, Object?> score(List<Map<String, Object?>> frames) =>
        scoreVelloOperation(frames, rendererMode: 'native_default', timingSource: 'FrameTiming');

    test('names each path the app can take today', () {
      final result = score([
        for (final path in ['gpuDirect', 'gpuReadback', 'gpuReadback', 'cpuReadback', 'mixed', 'unknown', 'unavailable'])
          frame({'actual_ink_path': path, 'direct_used': path == 'gpuDirect'}),
      ]);
      expect(result['actual_ink_paths'], {'gpuDirect': 1, 'gpuReadback': 2, 'cpuReadback': 1, 'mixed': 1, 'unavailable': 2});
      expect(result['direct_frames'], 1);
      expect(result['gpu_readback_frames'], 2);
      expect(result['cpu_readback_frames'], 1);
      expect(result['mixed_frames'], 1);
      expect(result['unavailable_frames'], 2);
      expect(result['vector_fallback_frames'], 0);
    });

    test('reads the names older logs used', () {
      final result = score([
        frame({'actual_renderer': 'vectorFallback'}),
        frame({'ink_path': 'cpuReadback'}),
      ]);
      expect(result['actual_ink_paths'], {'vectorFallback': 1, 'cpuReadback': 1});
      expect(result['vector_fallback_frames'], 1);
      expect(result['unavailable_frames'], 0);
    });

    test('never counts a missing sample as a path', () {
      final result = score([
        frame({'actual_ink_path': 'gpuDirect', 'composition_path': 'flutterPaper', 'direct_used': true}),
        frame({}),
        frame({'actual_ink_path': 'gpuDirect', 'composition_path': 'flutterPaper', 'direct_used': true}, timing: 'unmatched'),
        frame({'actual_ink_path': 'mixed'}, timing: 'ambiguous'),
      ]);
      expect(result['actual_ink_paths'], {'gpuDirect': 1});
      expect(result['composition_paths'], {'flutterPaper': 1});
      expect(result['direct_frames'], 1);
      expect(result['unavailable_frames'], 0);
      expect(result['frames_without_path'], 1);
      expect(result['missing_samples'], 2);
    });
  });

  test('fnv1a64Hex produces deterministic digests', () {
    expect(fnv1a64Hex([1, 2, 3, 4]), fnv1a64Hex([1, 2, 3, 4]));
    expect(fnv1a64Hex([1, 2, 3, 4]), isNot(fnv1a64Hex([1, 2, 3, 5])));
  });

  test('summarizeMemorySoak computes peak, delta and post-warmup slope', () {
    final summary = summarizeMemorySoak([
      (0.0, 100 << 20),
      (60.0, 120 << 20),
      (120.0, 120 << 20),
      (180.0, 122 << 20),
      (240.0, 122 << 20),
    ]);
    expect(summary['start_bytes'], 100 << 20);
    expect(summary['peak_bytes'], 122 << 20);
    expect(summary['end_bytes'], 122 << 20);
    expect(summary['delta_bytes'], 22 << 20);
    expect(summary['slope_bytes_per_min'], isNotNull);
  });

  test('VelloTiles.activePath tracks cpuReadback, mixed, and unavailable accurately', () async {
    final tiles = VelloTiles(Frames(), preferGpu: false, rasterizer: _FakeRasterizer(gpu: false));
    tiles.viewport = const ui.Size(200, 200);
    final t1 = _squareTile(1);
    final t2 = _squareTile(2);
    tiles.update([t1, t2], 1.0);
    final rec = ui.PictureRecorder();
    final canvas = ui.Canvas(rec);
    expect(tiles.paint(canvas, t1, 1.0), isFalse);
    expect(tiles.activePath, VelloPresentationPath.unavailable);
    rec.endRecording().dispose();

    await Future<void>.delayed(const Duration(milliseconds: 20));
    tiles.update([
      VisibleTile(id: t1.id, transform: t1.transform, bounds: t1.bounds),
      VisibleTile(id: t2.id, transform: t2.transform, bounds: t2.bounds),
    ], 1.0);
    final rec2 = ui.PictureRecorder();
    final canvas2 = ui.Canvas(rec2);
    expect(tiles.paint(canvas2, t1, 1.0), isTrue);
    expect(tiles.activePath, VelloPresentationPath.cpuReadback);
    expect(tiles.paint(canvas2, _squareTile(99), 1.0), isFalse);
    expect(tiles.activePath, VelloPresentationPath.mixed);
    rec2.endRecording().dispose();
    tiles.dispose();
  });

  test('VelloTexture records adapter name from DirectCore.open', () async {
    final texture = VelloTexture(
      frames: Frames(),
      core: _AdapterCore('Intel(R) Graphics (ARL)'),
      transport: _FakeTransport(),
    );
    await texture.open();
    expect(texture.adapter, 'Intel(R) Graphics (ARL)');
    await texture.dispose();
  });

  test('matchedActionToRasterUs and matchedActionToCutoffUs enforce action <= cutoff <= raster_finish', () {
    expect(matchedActionToRasterUs(null, 1000), isNull);
    expect(matchedActionToCutoffUs(null, 1000), isNull);
    expect(matchedActionToRasterUs({'timing_status': 'unmatched', 'cutoff_us': 1200, 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToRasterUs({'timing_status': 'ambiguous', 'cutoff_us': 1200, 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToRasterUs({'timing_status': 'matched', 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToRasterUs({'timing_status': 'matched', 'cutoff_us': 999, 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToRasterUs({'timing_status': 'matched', 'cutoff_us': 2500, 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToCutoffUs({'timing_status': 'matched', 'cutoff_us': 999, 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToCutoffUs({'timing_status': 'matched', 'cutoff_us': 2500, 'raster_finish_us': 2000}, 1000), isNull);
    expect(matchedActionToRasterUs({'timing_status': 'matched', 'cutoff_us': 1400, 'raster_finish_us': 5500}, 1000), 4500);
    expect(matchedActionToCutoffUs({'timing_status': 'matched', 'cutoff_us': 1400, 'raster_finish_us': 5500}, 1000), 400);
  });
}
