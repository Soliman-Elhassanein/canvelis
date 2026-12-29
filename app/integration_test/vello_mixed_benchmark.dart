import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'stroke_replay.dart';
import 'vello_benchmark_metrics.dart';
import 'vello_mixed_scene.dart';

abstract interface class MixedBenchHost {
  Size get size;
  Offset get origin;
  Rect get clip;
  Duration get cadence;
  double get refreshHz;
  String? get adapter;
  String get actualInkPath;
  String get actualCompositionPath;
  FlutterPresenter get pictures;
  CanvasPainter get painter;
  Future<void> open();
  Future<Map<String, Object?>> prime(int strokes, {bool settle = true});
  Future<void> settleVello();
  void rebuild();
  Future<Map<String, Object?>> measureStep(
    Future<void> Function() action, {
    required List<Map<String, Object?>> collected,
    bool realDelay = true,
    bool handwriting = false,
  });
  Future<void> drain();
  Future<void> teardown();
}

Future<List<ReplayFrame>> measureHandwriting(WidgetTester tester, MixedBenchHost window,
    Rect bounds, int seed, {int contacts = replayActions}) async {
  final frames = <ReplayFrame>[];
  core.setTool(tool: core.Tool.draw);
  for (var stroke = 0; stroke < contacts; stroke++) {
    final points = replayStroke(seed, bounds, stroke);
    final before = core.debugSessionStats().strokeCount;
    final pacer = ReplayPacer();
    late final TestGesture gesture;
    for (var i = 0; i <= points.length; i++) {
      await pacer.beforeSample(i);
      final start = frames.length;
      await window.measureStep(() async {
        if (i == 0) {
          gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.stylus);
        } else if (i == points.length) {
          await gesture.up(timeStamp: replayTime(i));
        } else {
          await gesture.moveTo(points[i], timeStamp: replayTime(i));
        }
      }, collected: frames, realDelay: false, handwriting: true);
      final committed = i != points.length || core.debugSessionStats().strokeCount == before + BigInt.one;
      for (final row in frames.skip(start)) {
        row['stroke_valid'] = committed;
        row['stroke_index'] = stroke;
        row['sample_index'] = i;
        row['duration'] = replayDuration(stroke);
      }
    }
  }
  return frames;
}

Map<String, Object?> scoreHandwriting(List<ReplayFrame> frames, int seed, String mode,
    String? adapter, {required bool requireDirectDraws, int contacts = replayActions}) =>
    scoreReplay(frames, seed, (rows, strokes, expected) => scoreVelloOperation(
      rows,
      rendererMode: mode,
      timingSource: 'FrameTiming',
      expectedActionFrames: expected,
      requireDirectDraws: requireDirectDraws,
      adapter: adapter,
    ), contacts: contacts);

Future<void> runMixedBenchmarkSuite({
  required bool check,
  required WidgetTester tester,
  required IntegrationTestWidgetsFlutterBinding binding,
  required String mode,
  required Map<String, Object?> report,
  required Map<String, Object?> workloads,
  required MixedBenchHost Function(RunRecords records) createHost,
  required Map<String, Object?> Function() readMemory,
  required void Function() writeReport,
}) async {
  Future<Map<String, Object?>> runMixedSeed(int seed) async {
    final records = RunRecords();
    final window = createHost(records);
    final result = <String, Object?>{};
    try {
      await window.open();
      report['hardware'] ??= {
        'refresh_hz': window.refreshHz,
        'device_pixel_ratio': tester.view.devicePixelRatio,
        'logical_size': [window.size.width, window.size.height],
        'physical_size': [
          (window.size.width * tester.view.devicePixelRatio).round(),
          (window.size.height * tester.view.devicePixelRatio).round(),
        ],
      };
      final stats = buildSyntheticMixedScene(seed: seed, viewport: window.size);
      window.rebuild();
      await tester.pump();
      await window.settleVello();
      final adapterName = window.adapter;
      if (adapterName != null) {
        (report['hardware']! as Map<String, Object?>)['adapter'] = adapterName;
        (report['hardware']! as Map<String, Object?>)['software_adapter'] =
            isSoftwareAdapter(adapterName);
      }

      result['scene'] = stats.toJson();
      result['adapter'] = adapterName;
      result['memory_after_build'] = readMemory();

      final scaleResults = <String, Object?>{};
      final c = window.origin + window.clip.center;

      for (final z in const [-2, 0, 3]) {
        core.clearSelection();
        core.setZoomLog10(targetLog10: z.toDouble(), keepHistory: false);
        window.rebuild();
        await tester.pump(window.cadence);
        await window.settleVello();

        final contacts = mixedReplayContacts(z, check: check);
        final writeFrames = await measureHandwriting(tester, window,
          Rect.fromCenter(center: c, width: 160, height: 60), seed, contacts: contacts);

        core.setTool(tool: core.Tool.select);
        core.setSelectMode(mode: z == 0 ? core.SelectMode.lasso : core.SelectMode.rectangle);
        final selG = await tester.startGesture(c.translate(-120, -90), kind: PointerDeviceKind.mouse);
        await tester.pump(window.cadence);
        if (z == 0) {
          await selG.moveTo(c.translate(120, -90), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await selG.moveTo(c.translate(120, 90), timeStamp: window.cadence * 2);
          await tester.pump(window.cadence);
          await selG.moveTo(c.translate(-120, 90), timeStamp: window.cadence * 3);
          await tester.pump(window.cadence);
          await selG.moveTo(c.translate(-120, -90), timeStamp: window.cadence * 4);
          await tester.pump(window.cadence);
          await selG.up(timeStamp: window.cadence * 5);
        } else {
          await selG.moveTo(c.translate(120, 90), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await selG.up(timeStamp: window.cadence * 2);
        }
        await tester.pump(window.cadence);
        final selectedCount = core.selectionCount();
        expect(selectedCount, greaterThan(0));

        final cloneFrames = <Map<String, Object?>>[];
        final cloneDispatchUs = records.nowUs();
        core.cloneSelection();
        await window.measureStep(() async => window.rebuild(), collected: cloneFrames, realDelay: false);

        final dragFrames = <Map<String, Object?>>[];
        final dropFrames = <Map<String, Object?>>[];
        final drag = await tester.startGesture(c, kind: PointerDeviceKind.mouse);
        await window.measureStep(() async {}, collected: dragFrames);
        for (var i = 1; i <= 8; i++) {
          await window.measureStep(
            () => drag.moveBy(const Offset(5.0, 2.5), timeStamp: window.cadence * i),
            collected: dragFrames,
          );
        }
        final dropDispatchUs = records.nowUs();
        await window.measureStep(
          () => drag.up(timeStamp: window.cadence * 9),
          collected: dropFrames,
          realDelay: false,
        );
        await window.measureStep(() async {}, collected: dropFrames);

        core.resizeSelectionStep(px: 16);
        await tester.pump(window.cadence);
        core.undo();
        core.undo();
        core.undo();
        core.clearSelection();
        await tester.pump(window.cadence);
        await window.drain();

        final cloneFirst = cloneFrames.isNotEmpty ? cloneFrames.first : null;
        final dropFirst = dropFrames.isNotEmpty ? dropFrames.first : null;
        scaleResults['log10_$z'] = {
          'achieved_log10': core.zoomGauge().currentLog10,
          'visible_tiles': window.painter.frame.tiles.length,
          'selected_strokes': selectedCount,
          'actual_ink_path': window.actualInkPath,
          'composition_path': window.actualCompositionPath,
          'write': scoreHandwriting(writeFrames, seed, mode, adapterName,
              requireDirectDraws: false, contacts: contacts),
          'drag': scoreVelloOperation(
            dragFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 9,
            requireDirectDraws: false,
            adapter: adapterName,
          ),
          'drop': scoreVelloOperation(
            dropFrames,
            rendererMode: mode,
            timingSource: 'FrameTiming',
            expectedActionFrames: 2,
            requireDirectDraws: false,
            adapter: adapterName,
          ),
          'clone_a2c_us': matchedActionToCutoffUs(cloneFirst, cloneDispatchUs),
          'clone_a2r_us': matchedActionToRasterUs(cloneFirst, cloneDispatchUs),
          'drop_a2c_us': matchedActionToCutoffUs(dropFirst, dropDispatchUs),
          'drop_a2r_us': matchedActionToRasterUs(dropFirst, dropDispatchUs),
          'drop_queue_us': dropFirst?['queue_us'],
          'memory': readMemory(),
        };
      }

      final revisitFrames = <Map<String, Object?>>[];
      final revisitSteps = <Map<String, Object?>>[];
      var prevLog10 = core.zoomGauge().currentLog10.round();
      for (final z in const [0, 3, -2, 0]) {
        final stepFrames = <Map<String, Object?>>[];
        await window.measureStep(() async {
          core.setZoomLog10(targetLog10: z.toDouble(), keepHistory: false);
          window.rebuild();
        }, collected: stepFrames);
        revisitFrames.addAll(stepFrames);
        final first = stepFrames.isNotEmpty ? stepFrames.first : null;
        revisitSteps.add({
          'from_log10': prevLog10,
          'to_log10': z,
          'frame': first,
        });
        prevLog10 = z;
      }
      await window.drain();

      result['scales'] = scaleResults;
      result['revisit_steps'] = [
        for (final s in revisitSteps)
          {
            'from_log10': s['from_log10'],
            'to_log10': s['to_log10'],
            'timing_status': (s['frame'] as Map<String, Object?>?)?['timing_status'],
            'e2e_us': (s['frame'] as Map<String, Object?>?)?['cutoff_to_handoff_us'],
            'build_us': (s['frame'] as Map<String, Object?>?)?['build_us'],
            'core_us': (s['frame'] as Map<String, Object?>?)?['core_us'],
            'draw_us': (s['frame'] as Map<String, Object?>?)?['draw_us'],
            'queue_us': (s['frame'] as Map<String, Object?>?)?['queue_us'],
            'raster_us': (s['frame'] as Map<String, Object?>?)?['raster_us'],
            'visible_tiles': (s['frame'] as Map<String, Object?>?)?['visible_tiles'],
            'actual_ink_path': (s['frame'] as Map<String, Object?>?)?['actual_ink_path'],
          },
      ];
      result['revisit'] = scoreVelloOperation(
        revisitFrames,
        rendererMode: mode,
        timingSource: 'FrameTiming',
        expectedActionFrames: 4,
        requireDirectDraws: false,
        adapter: adapterName,
      );
      result['memory_end'] = readMemory();
    } finally {
      await window.teardown();
    }
    return result;
  }

  Future<Map<String, Object?>> runControl({
    required bool fullyLive,
    required String kind,
    bool continuousDragLive = false,
    int repeats = 5,
  }) async {
    final records = RunRecords();
    final window = createHost(records);
    final a2c = <int>[];
    final a2r = <int>[];
    final queue = <int>[];
    final build = <int>[];
    final coreStage = <int>[];
    final drawStage = <int>[];
    final raster = <int>[];
    final e2e = <int>[];
    final precedingE2e = <int>[];
    final followingE2e = <int>[];
    final priorCutoffOffsetUs = <int>[];
    final cycles = <Map<String, Object?>>[];
    final ineligibleReasons = <String>[];
    var ineligible = 0;
    var changedMeshTiles = 0;
    var liftedReused = 0;
    var meshUpdatesTotal = 0;
    var linkedInputFrames = 0;

    final uses100k = kind != 'noop_empty';
    final isRelease = kind == 'release_100k';
    final isDragContinue = kind == 'drag_continue_100k';
    final isClone = kind == 'clone_100k' || kind == 'whole_clone_100k';
    final isWholeClone = kind == 'whole_clone_100k';
    final expectedPhase = isDragContinue ? 'move' : 'up';

    Map<String, Object?>? findFrameById(int frameId) {
      for (var i = records.lines.length - 1; i >= 0; i--) {
        final row = records.lines[i];
        if (row['kind'] == 'frame' && row['frame_id'] == frameId) return row;
      }
      return null;
    }

    Map<String, Object?>? findPriorFrameAtOrBefore(int cutoffLimitUs, int beforeIndex) {
      for (var i = beforeIndex - 1; i >= 0; i--) {
        final row = records.lines[i];
        if (row['kind'] != 'frame') continue;
        final cut = row['cutoff_us'] as int?;
        if (cut != null && cut <= cutoffLimitUs) return row;
      }
      return null;
    }

    try {
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
      await window.open();
      await window.prime(uses100k ? 100000 : 0);
      final c = window.origin + window.clip.center;
      if (isRelease || isDragContinue || isClone) {
        core.setTool(tool: core.Tool.select);
        core.setSelectMode(mode: core.SelectMode.rectangle);
        final selG = await tester.startGesture(c.translate(-120, -120), kind: PointerDeviceKind.mouse);
        await tester.pump(window.cadence);
        await selG.moveTo(c.translate(120, 120), timeStamp: window.cadence);
        await tester.pump(window.cadence);
        await selG.up(timeStamp: window.cadence * 2);
        await tester.pump(window.cadence);
      } else {
        core.setTool(tool: core.Tool.select);
        core.clearSelection();
        await tester.pump(window.cadence);
      }

      for (var rep = 0; rep < repeats; rep++) {
        binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
        if (isClone) {
          if (isWholeClone) {
            core.cloneSelection();
            window.rebuild();
            await tester.pump(window.cadence);
            await window.settleVello();
          }
          final picturesRef = window.pictures;
          if (fullyLive) {
            binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
            await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: 10 + (rep % 17))));
          } else {
            await tester.runAsync(() => Future<void>.delayed(window.cadence));
          }
          final updatesBefore = picturesRef.debugMeshUpdates;
          final clonedReusedBefore = picturesRef.debugClonedReused;
          final startRow = records.lines.length;
          Map<String, Object?>? capturedFrame;
          int? capturedFrameId;
          String? capturedInkPath;
          bool? capturedDirectCovering;
          var capturedChangedMeshes = 0;
          var capturedUpdatesDelta = 0;
          var capturedClonedReusedDelta = 0;

          void watchClone(Duration _) {
            if (capturedFrame != null) return;
            for (final row in records.lines.skip(startRow)) {
              if (row['kind'] != 'frame') continue;
              capturedFrame = row;
              capturedFrameId = row['frame_id'] as int?;
              capturedInkPath = picturesRef.lastInkPath.name;
              capturedDirectCovering = picturesRef.vello?.leftToTexture ?? false;
              capturedUpdatesDelta =
                  picturesRef.debugMeshUpdates - updatesBefore;
              capturedClonedReusedDelta = picturesRef.debugClonedReused - clonedReusedBefore;
              capturedChangedMeshes = picturesRef.debugLastChangedMeshTiles;
              return;
            }
            SchedulerBinding.instance.addPostFrameCallback(watchClone);
          }

          SchedulerBinding.instance.addPostFrameCallback(watchClone);
          final dispatchUs = records.nowUs();
          final priorFrame = findPriorFrameAtOrBefore(dispatchUs, startRow);
          final priorCutoffUs = priorFrame?['cutoff_us'] as int?;
          final cloneOpStart = records.nowUs();
          core.cloneSelection();
          final cloneOpUs = records.nowUs() - cloneOpStart;
          window.rebuild();
          if (fullyLive) {
            final deadline = DateTime.now().add(const Duration(milliseconds: 400));
            while (capturedFrame == null && DateTime.now().isBefore(deadline)) {
              await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
            }
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
            binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
          } else {
            await tester.pump(window.cadence);
          }
          await window.drain();

          final target = capturedFrame;
          final nextFrame = capturedFrameId != null ? findFrameById(capturedFrameId! + 1) : null;
          final nextE2e = nextFrame?['cutoff_to_handoff_us'] as int?;
          final r = matchedActionToRasterUs(target, dispatchUs);
          final cut = matchedActionToCutoffUs(target, dispatchUs);
          final offsetFromPrior = priorCutoffUs != null ? dispatchUs - priorCutoffUs : null;
          final eligible = target != null && r != null && cut != null && capturedInkPath != null;
          cycles.add({
            'cycle': rep,
            'eligible': eligible,
            'frame_id': capturedFrameId,
            'prior_frame_id': priorFrame?['frame_id'],
            'dispatch_offset_from_prior_cutoff_us': offsetFromPrior,
            'clone_op_us': cloneOpUs,
            'a2c_us': cut,
            'a2r_us': r,
            'build_us': target?['build_us'],
            'core_us': target?['core_us'],
            'draw_us': target?['draw_us'],
            'queue_us': target?['queue_us'],
            'raster_us': target?['raster_us'],
            'e2e_us': target?['cutoff_to_handoff_us'],
            'following_e2e_us': nextE2e,
            'actual_ink_path': capturedInkPath,
            'direct_left_to_texture': capturedDirectCovering,
            'changed_meshes': capturedChangedMeshes,
            'cloned_reused_delta': capturedClonedReusedDelta,
            'mesh_updates_delta': capturedUpdatesDelta,
          });
          if (eligible) {
            linkedInputFrames++;
            changedMeshTiles += capturedChangedMeshes;
            meshUpdatesTotal += capturedUpdatesDelta;
            a2r.add(r);
            a2c.add(cut);
            if (offsetFromPrior != null) priorCutoffOffsetUs.add(offsetFromPrior);
            if (nextE2e != null && nextE2e >= 0) followingE2e.add(nextE2e);
            if (target['queue_us'] case final int q when q >= 0) queue.add(q);
            if (target['build_us'] case final int b when b >= 0) build.add(b);
            if (target['core_us'] case final int co when co >= 0) coreStage.add(co);
            if (target['draw_us'] case final int dr when dr >= 0) drawStage.add(dr);
            if (target['raster_us'] case final int ra when ra >= 0) raster.add(ra);
            if (target['cutoff_to_handoff_us'] case final int e when e >= 0) e2e.add(e);
          } else {
            ineligible++;
            ineligibleReasons.add('rep=$rep status=${target?['timing_status']} r=$r cut=$cut');
          }

          core.undo();
          if (isWholeClone) core.undo();
          await tester.pump(window.cadence);
          core.setTool(tool: core.Tool.select);
          core.setSelectMode(mode: core.SelectMode.rectangle);
          final reSel = await tester.startGesture(c.translate(-120, -120), kind: PointerDeviceKind.mouse);
          await tester.pump(window.cadence);
          await reSel.moveTo(c.translate(120, 120), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await reSel.up(timeStamp: window.cadence * 2);
          await tester.pump(window.cadence);
          continue;
        }
        if (isRelease || isDragContinue) {
          core.cloneSelection();
          window.rebuild();
          await tester.pump(window.cadence);
          await window.settleVello();
        }
        if (continuousDragLive && fullyLive) {
          binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
          final drag = await tester.startGesture(c, kind: PointerDeviceKind.mouse);
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 24)));
          for (var i = 1; i <= 5; i++) {
            await drag.moveBy(const Offset(2.0, 1.0), timeStamp: window.cadence * i);
            final pauseMs = i == 5 ? 10 + (rep % 17) : 18;
            await tester.runAsync(() => Future<void>.delayed(Duration(milliseconds: pauseMs)));
          }
          final picturesRef = window.pictures;
          final reusedBefore = picturesRef.debugLiftedReused;
          final updatesBefore = picturesRef.debugMeshUpdates;
          final startRow = records.lines.length;
          Map<String, Object?>? capturedFrame;
          int? capturedInputId;
          int? capturedFrameId;
          int? capturedInputWaitUs;
          String? capturedInkPath;
          bool? capturedDirectCovering;
          var capturedChangedMeshes = 0;
          var capturedReusedDelta = 0;
          var capturedUpdatesDelta = 0;
          var capturedSelectionDropped = false;

          void watchContinuous(Duration _) {
            if (capturedFrame != null) return;
            for (final row in records.lines.skip(startRow)) {
              if (row['kind'] != 'input' || row['phase'] != expectedPhase) continue;
              final fid = row['frame_id'] as int?;
              if (fid == null) continue;
              final frame = findFrameById(fid);
              if (frame == null) continue;
              capturedInputId = row['input_id'] as int?;
              capturedFrameId = fid;
              capturedInputWaitUs = row['wait_us'] as int?;
              capturedFrame = frame;
              capturedInkPath = picturesRef.lastInkPath.name;
              capturedDirectCovering = picturesRef.vello?.leftToTexture ?? false;
              capturedReusedDelta = picturesRef.debugLiftedReused - reusedBefore;
              capturedUpdatesDelta =
                  picturesRef.debugMeshUpdates - updatesBefore;
              capturedChangedMeshes = picturesRef.debugLastChangedMeshTiles;
              capturedSelectionDropped = picturesRef.debugLastSelectionDropped;
              return;
            }
            SchedulerBinding.instance.addPostFrameCallback(watchContinuous);
          }

          SchedulerBinding.instance.addPostFrameCallback(watchContinuous);
          final mainCoveringBeforeUp = picturesRef.vello?.leftToTexture ?? false;
          final dispatchUs = records.nowUs();
          final priorFrame = findPriorFrameAtOrBefore(dispatchUs, startRow);
          final priorCutoffUs = priorFrame?['cutoff_us'] as int?;
          await drag.up(timeStamp: window.cadence * 6);
          final deadline = DateTime.now().add(const Duration(milliseconds: 250));
          while (capturedFrame == null && DateTime.now().isBefore(deadline)) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          }
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
          binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
          await window.drain();

          final target = capturedFrame;
          final prevFrame = capturedFrameId != null ? findFrameById(capturedFrameId! - 1) : null;
          final nextFrame = capturedFrameId != null ? findFrameById(capturedFrameId! + 1) : null;
          final offsetFromPrior = priorCutoffUs != null ? dispatchUs - priorCutoffUs : null;
          final prevE2e = prevFrame?['cutoff_to_handoff_us'] as int?;
          final nextE2e = nextFrame?['cutoff_to_handoff_us'] as int?;
          final releaseLinked = capturedInputId != null &&
              capturedFrameId != null &&
              capturedInkPath != null &&
              (!isRelease || (capturedSelectionDropped && capturedReusedDelta > 0));
          final r = matchedActionToRasterUs(target, dispatchUs);
          final cut = matchedActionToCutoffUs(target, dispatchUs);
          final eligible = target != null && releaseLinked && r != null && cut != null;
          cycles.add({
            'cycle': rep,
            'eligible': eligible,
            'up_input_id': capturedInputId,
            'frame_id': capturedFrameId,
            'prior_frame_id': priorFrame?['frame_id'],
            'dispatch_offset_from_prior_cutoff_us': offsetFromPrior,
            'input_wait_us': capturedInputWaitUs,
            'a2c_us': cut,
            'a2r_us': r,
            'build_us': target?['build_us'],
            'core_us': target?['core_us'],
            'draw_us': target?['draw_us'],
            'queue_us': target?['queue_us'],
            'raster_us': target?['raster_us'],
            'e2e_us': target?['cutoff_to_handoff_us'],
            'preceding_e2e_us': prevE2e,
            'following_e2e_us': nextE2e,
            'actual_ink_path': capturedInkPath,
            'direct_left_to_texture': capturedDirectCovering,
            'direct_left_to_texture_before_up': mainCoveringBeforeUp,
            'reused_delta': capturedReusedDelta,
            'changed_meshes': capturedChangedMeshes,
            'mesh_updates_delta': capturedUpdatesDelta,
          });
          if (eligible) {
            linkedInputFrames++;
            changedMeshTiles += capturedChangedMeshes;
            liftedReused += capturedReusedDelta;
            meshUpdatesTotal += capturedUpdatesDelta;
            a2r.add(r);
            a2c.add(cut);
            if (offsetFromPrior != null) priorCutoffOffsetUs.add(offsetFromPrior);
            if (prevE2e != null && prevE2e >= 0) precedingE2e.add(prevE2e);
            if (nextE2e != null && nextE2e >= 0) followingE2e.add(nextE2e);
            if (target['queue_us'] case final int q when q >= 0) queue.add(q);
            if (target['build_us'] case final int b when b >= 0) build.add(b);
            if (target['core_us'] case final int co when co >= 0) coreStage.add(co);
            if (target['draw_us'] case final int dr when dr >= 0) drawStage.add(dr);
            if (target['raster_us'] case final int ra when ra >= 0) raster.add(ra);
            if (target['cutoff_to_handoff_us'] case final int e when e >= 0) e2e.add(e);
          } else {
            ineligible++;
            ineligibleReasons.add('rep=$rep status=${target?['timing_status']} r=$r cut=$cut');
          }

          core.undo();
          core.undo();
          if (isWholeClone) core.undo();
          await tester.pump(window.cadence);
          core.setTool(tool: core.Tool.select);
          core.setSelectMode(mode: core.SelectMode.rectangle);
          final reSel = await tester.startGesture(c.translate(-120, -120), kind: PointerDeviceKind.mouse);
          await tester.pump(window.cadence);
          await reSel.moveTo(c.translate(120, 120), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await reSel.up(timeStamp: window.cadence * 2);
          await tester.pump(window.cadence);
          continue;
        }
        final drag = await tester.startGesture(c, kind: PointerDeviceKind.mouse);
        await tester.runAsync(() => Future<void>.delayed(window.cadence));
        await tester.pump(window.cadence);
        for (var i = 1; i <= 5; i++) {
          await tester.runAsync(() => Future<void>.delayed(window.cadence));
          await drag.moveBy(const Offset(2.0, 1.0), timeStamp: window.cadence * i);
          await tester.pump(window.cadence);
        }
        await tester.runAsync(() => Future<void>.delayed(window.cadence));

        final picturesRef = window.pictures;
        final reusedBefore = picturesRef.debugLiftedReused;
        final updatesBefore = picturesRef.debugMeshUpdates;
        final startRow = records.lines.length;
        Map<String, Object?>? capturedFrame;
        int? capturedInputId;
        int? capturedFrameId;
        String? capturedInkPath;
        var capturedChangedMeshes = 0;
        var capturedReusedDelta = 0;
        var capturedUpdatesDelta = 0;
        var capturedSelectionDropped = false;

        void watchFrame(Duration _) {
          if (capturedFrame != null) return;
          for (final row in records.lines.skip(startRow)) {
            if (row['kind'] != 'input' || row['phase'] != expectedPhase) continue;
            final fid = row['frame_id'] as int?;
            if (fid == null) continue;
            final frame = findFrameById(fid);
            if (frame == null) continue;
            capturedInputId = row['input_id'] as int?;
            capturedFrameId = fid;
            capturedFrame = frame;
            capturedInkPath = picturesRef.lastInkPath.name;
            capturedReusedDelta = picturesRef.debugLiftedReused - reusedBefore;
            capturedUpdatesDelta =
                picturesRef.debugMeshUpdates - updatesBefore;
            capturedChangedMeshes = picturesRef.debugLastChangedMeshTiles;
            capturedSelectionDropped = picturesRef.debugLastSelectionDropped;
            return;
          }
          SchedulerBinding.instance.addPostFrameCallback(watchFrame);
        }

        SchedulerBinding.instance.addPostFrameCallback(watchFrame);
        final dispatchUs = records.nowUs();
        if (fullyLive) {
          binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
          if (isDragContinue) {
            await drag.moveBy(const Offset(2.0, 1.0), timeStamp: window.cadence * 6);
          } else {
            await drag.up(timeStamp: window.cadence * 6);
          }
          final deadline = DateTime.now().add(const Duration(milliseconds: 250));
          while (capturedFrame == null && DateTime.now().isBefore(deadline)) {
            await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 10)));
          }
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 40)));
          binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
        } else {
          if (isDragContinue) {
            await drag.moveBy(const Offset(2.0, 1.0), timeStamp: window.cadence * 6);
          } else {
            await drag.up(timeStamp: window.cadence * 6);
          }
          await tester.pump(window.cadence);
        }

        if (isDragContinue) {
          await drag.up(timeStamp: window.cadence * 7);
          await tester.pump(window.cadence);
        }
        await window.drain();

        final target = capturedFrame;
        final releaseLinked = capturedInputId != null &&
            capturedFrameId != null &&
            capturedInkPath != null &&
            (!isRelease || (capturedSelectionDropped && capturedReusedDelta > 0));
        final r = matchedActionToRasterUs(target, dispatchUs);
        final cut = matchedActionToCutoffUs(target, dispatchUs);
        if (target != null && releaseLinked && r != null && cut != null) {
          linkedInputFrames++;
          changedMeshTiles += capturedChangedMeshes;
          liftedReused += capturedReusedDelta;
          meshUpdatesTotal += capturedUpdatesDelta;
          a2r.add(r);
          a2c.add(cut);
          if (target['queue_us'] case final int q when q >= 0) queue.add(q);
          if (target['build_us'] case final int b when b >= 0) build.add(b);
          if (target['core_us'] case final int co when co >= 0) coreStage.add(co);
          if (target['draw_us'] case final int dr when dr >= 0) drawStage.add(dr);
          if (target['raster_us'] case final int ra when ra >= 0) raster.add(ra);
          if (target['cutoff_to_handoff_us'] case final int e when e >= 0) e2e.add(e);
        } else {
          ineligible++;
          ineligibleReasons.add('rep=$rep status=${target?['timing_status']} r=$r cut=$cut');
        }

        if (isRelease || isDragContinue) {
          core.undo();
          core.undo();
          if (isWholeClone) core.undo();
          await tester.pump(window.cadence);
          core.setTool(tool: core.Tool.select);
          core.setSelectMode(mode: core.SelectMode.rectangle);
          final reSel = await tester.startGesture(c.translate(-120, -120), kind: PointerDeviceKind.mouse);
          await tester.pump(window.cadence);
          await reSel.moveTo(c.translate(120, 120), timeStamp: window.cadence);
          await tester.pump(window.cadence);
          await reSel.up(timeStamp: window.cadence * 2);
          await tester.pump(window.cadence);
        }
      }
    } finally {
      binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.onlyPumps;
      await window.teardown();
    }

    return {
      'frame_policy': fullyLive ? 'fullyLive' : 'onlyPumps',
      'workload': kind,
      'repeats': repeats,
      'linked_input_frames': linkedInputFrames,
      'ineligible_cycles': ineligible,
      if (ineligibleReasons.isNotEmpty) 'ineligible_reasons': ineligibleReasons,
      'changed_mesh_tiles_total': changedMeshTiles,
      'lifted_reused_total': liftedReused,
      'mesh_updates_total': meshUpdatesTotal,
      'action_to_cutoff': summarizeMicros(a2c),
      'action_to_raster': summarizeMicros(a2r),
      'queue': summarizeMicros(queue),
      'build': summarizeMicros(build),
      'core': summarizeMicros(coreStage),
      'draw': summarizeMicros(drawStage),
      'raster': summarizeMicros(raster),
      'e2e': summarizeMicros(e2e),
      if (continuousDragLive || isClone) 'dispatch_offset_from_prior_cutoff': summarizeMicros(priorCutoffOffsetUs),
      if (continuousDragLive) 'preceding_e2e': summarizeMicros(precedingE2e),
      if (continuousDragLive || isClone) 'following_e2e': summarizeMicros(followingE2e),
      if (continuousDragLive || isClone) 'per_cycle': cycles,
    };
  }

  workloads['mixed_scene_seed_101'] = await runMixedSeed(101);
  workloads['mixed_scene_seed_202'] = await runMixedSeed(202);
  workloads['release_latency_control'] = {
    'onlyPumps_noop_empty': await runControl(fullyLive: false, kind: 'noop_empty'),
    'onlyPumps_noop_100k': await runControl(fullyLive: false, kind: 'noop_100k'),
    'onlyPumps_drag_continue_100k': await runControl(fullyLive: false, kind: 'drag_continue_100k'),
    'onlyPumps_release_100k': await runControl(fullyLive: false, kind: 'release_100k'),
    'onlyPumps_clone_100k': await runControl(fullyLive: false, kind: 'clone_100k'),
    'fullyLive_noop_empty': await runControl(fullyLive: true, kind: 'noop_empty'),
    'fullyLive_noop_100k': await runControl(fullyLive: true, kind: 'noop_100k'),
    'fullyLive_drag_continue_100k': await runControl(fullyLive: true, kind: 'drag_continue_100k'),
    'fullyLive_release_100k': await runControl(fullyLive: true, kind: 'release_100k'),
    'fullyLive_clone_100k': await runControl(fullyLive: true, kind: 'clone_100k', repeats: 10),
    'fullyLive_whole_clone_100k': await runControl(fullyLive: true, kind: 'whole_clone_100k', repeats: 10),
    'continuous_fullyLive_release_100k': await runControl(
      fullyLive: true,
      kind: 'release_100k',
      continuousDragLive: true,
      repeats: 20,
    ),
  };
  writeReport();
  debugPrint('VELLO_MIXED_BENCH_DONE mode=$mode adapter=${(report['hardware'] as Map?)?['adapter']}');
}
