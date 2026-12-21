import 'dart:io';

import 'package:canvelis/records.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vello_benchmark_metrics.dart';
import 'vello_mixed_benchmark.dart';
import 'vello_mixed_scene.dart';

Future<void> runPerfFocusSuite({
  required WidgetTester tester,
  required IntegrationTestWidgetsFlutterBinding binding,
  required String mode,
  required Map<String, Object?> report,
  required Map<String, Object?> workloads,
  required MixedBenchHost Function(RunRecords records) createHost,
  required Map<String, Object?> Function() readMemory,
  required void Function() writeReport,
}) async {
  final part = Platform.environment['CANVELIS_FOCUS_PART'] ?? 'all';
  final revisitRepeats = int.tryParse(Platform.environment['CANVELIS_REVISIT_REPEATS'] ?? '') ?? 20;

  if (part == 'cpu_zoom' || part == 'all') {
    final records = RunRecords();
    final window = createHost(records);
    try {
      await window.open();
      report['hardware'] ??= {
        'refresh_hz': window.refreshHz,
        'device_pixel_ratio': tester.view.devicePixelRatio,
        'logical_size': [window.size.width, window.size.height],
      };
      final primeInfo = await window.prime(1000000);
      final adapterName = window.adapter;
      if (adapterName != null) {
        (report['hardware']! as Map<String, Object?>)['adapter'] = adapterName;
      }
      final center = window.origin + window.clip.center;

      final panFrames = <Map<String, Object?>>[];
      final g = await tester.startGesture(
        center,
        kind: PointerDeviceKind.mouse,
        buttons: kMiddleMouseButton,
      );
      await tester.pump(window.cadence);
      for (var i = 0; i < 40; i++) {
        final dir = i < 20 ? 1.0 : -1.0;
        await window.measureStep(
          () => g.moveBy(Offset(dir * 4.0, dir * 2.0), timeStamp: window.cadence * (i + 1)),
          collected: panFrames,
        );
      }
      await g.up(timeStamp: window.cadence * 42);
      await tester.pump(window.cadence);

      final zoomFrames = <Map<String, Object?>>[];
      final perFrame = <Map<String, Object?>>[];
      final vello = window.pictures.vello;
      for (var i = 0; i < 40; i++) {
        final dy = i < 20 ? -0.5 : 0.5;
        final jobsBefore = vello?.debugJobs ?? 0;
        final evictBefore = vello?.debugEvictions ?? 0;
        final staleBefore = vello?.debugStale ?? 0;
        final stepFrames = <Map<String, Object?>>[];
        await window.measureStep(
          () async {
            tester.binding.handlePointerEventForSource(
              PointerScrollEvent(
                position: center,
                scrollDelta: Offset(0, dy),
                timeStamp: window.cadence * (i + 1),
                viewId: tester.view.viewId,
                kind: PointerDeviceKind.mouse,
              ),
              source: TestBindingEventSource.test,
            );
          },
          collected: stepFrames,
        );
        zoomFrames.addAll(stepFrames);
        final f = stepFrames.isNotEmpty ? stepFrames.first : null;
        perFrame.add({
          'step': i,
          'dy': dy,
          'frame': f,
          'vello_plan_us': vello?.debugLastPlanUs ?? 0,
          'vello_jobs_delta': (vello?.debugJobs ?? 0) - jobsBefore,
          'vello_evictions_delta': (vello?.debugEvictions ?? 0) - evictBefore,
          'vello_stale_delta': (vello?.debugStale ?? 0) - staleBefore,
          'vello_pending': vello?.debugPending ?? 0,
          'vello_bytes': vello?.debugBytes ?? 0,
          'vello_ready': vello?.ready ?? 0,
        });
      }
      await window.drain();

      final attributed = [
        for (final row in perFrame)
          {
            'step': row['step'],
            'dy': row['dy'],
            'e2e_us': (row['frame'] as Map<String, Object?>?)?['cutoff_to_handoff_us'],
            'core_us': (row['frame'] as Map<String, Object?>?)?['core_us'],
            'draw_us': (row['frame'] as Map<String, Object?>?)?['draw_us'],
            'build_us': (row['frame'] as Map<String, Object?>?)?['build_us'],
            'shell_us': (row['frame'] as Map<String, Object?>?)?['shell_us'],
            'queue_us': (row['frame'] as Map<String, Object?>?)?['queue_us'],
            'raster_us': (row['frame'] as Map<String, Object?>?)?['raster_us'],
            'actual_ink_path': (row['frame'] as Map<String, Object?>?)?['actual_ink_path'],
            'visible_tiles': (row['frame'] as Map<String, Object?>?)?['visible_tiles'],
            'vello_plan_us': row['vello_plan_us'],
            'vello_jobs_delta': row['vello_jobs_delta'],
            'vello_evictions_delta': row['vello_evictions_delta'],
            'vello_stale_delta': row['vello_stale_delta'],
            'vello_pending': row['vello_pending'],
            'vello_bytes': row['vello_bytes'],
            'vello_ready': row['vello_ready'],
          },
      ];
      final sortedSlow = List<Map<String, Object?>>.from(attributed)
        ..sort((a, b) => ((b['e2e_us'] as num?) ?? -1).compareTo((a['e2e_us'] as num?) ?? -1));

      workloads['cpu_zoom_focus'] = {
        'cold_prime': primeInfo,
        'pan': scoreVelloOperation(
          panFrames,
          rendererMode: mode,
          timingSource: 'FrameTiming',
          expectedActionFrames: 40,
          adapter: adapterName,
        ),
        'zoom': scoreVelloOperation(
          zoomFrames,
          rendererMode: mode,
          timingSource: 'FrameTiming',
          expectedActionFrames: 40,
          adapter: adapterName,
        ),
        'top_slow_frames': sortedSlow.take(10).toList(),
        'per_frame': attributed,
        'memory_end': readMemory(),
      };
      writeReport();
    } finally {
      await window.teardown();
    }
  }

  if (part == 'revisit' || part == 'all') {
    final records = RunRecords();
    final window = createHost(records);
    try {
      await window.open();
      report['hardware'] ??= {
        'refresh_hz': window.refreshHz,
        'device_pixel_ratio': tester.view.devicePixelRatio,
        'logical_size': [window.size.width, window.size.height],
      };
      final stats = buildSyntheticMixedScene(seed: 101, viewport: window.size);
      core.setZoomLog10(targetLog10: 3.0, keepHistory: false);
      window.rebuild();
      await tester.pump(window.cadence);
      await window.settleVello();
      final adapterName = window.adapter;
      if (adapterName != null) {
        (report['hardware']! as Map<String, Object?>)['adapter'] = adapterName;
      }

      Map<String, Object?> frameRow(
        Map<String, Object?>? f, {
        required int picDelta,
        required int stillHitDelta,
        required int velloReady,
      }) =>
          {
            'timing_status': f?['timing_status'],
            'e2e_us': f?['cutoff_to_handoff_us'],
            'build_us': f?['build_us'],
            'core_us': f?['core_us'],
            'draw_us': f?['draw_us'],
            'queue_us': f?['queue_us'],
            'raster_us': f?['raster_us'],
            'visible_tiles': f?['visible_tiles'],
            'changed_mesh_tiles': f?['changed_mesh_tiles'],
            'pictures_recorded_delta': picDelta,
            'still_cache_hit': stillHitDelta > 0,
            'vello_ready': velloReady,
            'actual_ink_path': f?['actual_ink_path'],
          };

      Future<Map<String, Object?>> jumpTo(double targetLog10) async {
        final picBefore = window.pictures.debugPicturesRecorded;
        final hitBefore = window.pictures.debugStillCacheHits;
        final firstFrames = <Map<String, Object?>>[];
        await window.measureStep(() async {
          core.setZoomLog10(targetLog10: targetLog10, keepHistory: false);
          window.rebuild();
        }, collected: firstFrames);
        final picDelta = window.pictures.debugPicturesRecorded - picBefore;
        final hitDelta = window.pictures.debugStillCacheHits - hitBefore;
        final velloReadyFirst = window.pictures.vello?.ready ?? 0;

        final picBefore2 = window.pictures.debugPicturesRecorded;
        final hitBefore2 = window.pictures.debugStillCacheHits;
        final nextFrames = <Map<String, Object?>>[];
        await window.measureStep(() async => window.rebuild(), collected: nextFrames);
        final picDelta2 = window.pictures.debugPicturesRecorded - picBefore2;
        final hitDelta2 = window.pictures.debugStillCacheHits - hitBefore2;
        final velloReadyNext = window.pictures.vello?.ready ?? 0;

        return {
          'first_frame': firstFrames.isNotEmpty ? firstFrames.first : null,
          'next_frame': nextFrames.isNotEmpty ? nextFrames.first : null,
          'first_meta': (picDelta, hitDelta, velloReadyFirst),
          'next_meta': (picDelta2, hitDelta2, velloReadyNext),
        };
      }

      final coldJump = await jumpTo(0.0);
      await window.settleVello();

      final from3First = <Map<String, Object?>>[];
      final from3Next = <Map<String, Object?>>[];
      final fromNeg2First = <Map<String, Object?>>[];
      final fromNeg2Next = <Map<String, Object?>>[];
      final from3Rows = <Map<String, Object?>>[];
      final fromNeg2Rows = <Map<String, Object?>>[];

      for (var i = 0; i < revisitRepeats; i++) {
        core.setZoomLog10(targetLog10: 3.0, keepHistory: false);
        window.rebuild();
        await tester.pump(window.cadence);
        await tester.pump(window.cadence);

        final j3 = await jumpTo(0.0);
        final f3 = j3['first_frame'] as Map<String, Object?>?;
        final n3 = j3['next_frame'] as Map<String, Object?>?;
        if (f3 != null) from3First.add(f3);
        if (n3 != null) from3Next.add(n3);
        from3Rows.add({
          'cycle': i,
          'first': f3,
          'next': n3,
          'first_meta': j3['first_meta'],
          'next_meta': j3['next_meta'],
        });

        core.setZoomLog10(targetLog10: -2.0, keepHistory: false);
        window.rebuild();
        await tester.pump(window.cadence);
        await tester.pump(window.cadence);

        final jN2 = await jumpTo(0.0);
        final fN2 = jN2['first_frame'] as Map<String, Object?>?;
        final nN2 = jN2['next_frame'] as Map<String, Object?>?;
        if (fN2 != null) fromNeg2First.add(fN2);
        if (nN2 != null) fromNeg2Next.add(nN2);
        fromNeg2Rows.add({
          'cycle': i,
          'first': fN2,
          'next': nN2,
          'first_meta': jN2['first_meta'],
          'next_meta': jN2['next_meta'],
        });
      }

      final c = window.origin + window.clip.center;
      core.setTool(tool: core.Tool.draw);
      final pen = await tester.startGesture(c.translate(-40, -10), kind: PointerDeviceKind.stylus);
      await tester.pump(window.cadence);
      await pen.moveBy(const Offset(80, 20), timeStamp: window.cadence);
      await tester.pump(window.cadence);
      await pen.up(timeStamp: window.cadence * 2);
      await tester.pump(window.cadence);
      core.setZoomLog10(targetLog10: 3.0, keepHistory: false);
      window.rebuild();
      await tester.pump(window.cadence);
      core.undo();
      await tester.pump(window.cadence);
      final changedJump = await jumpTo(0.0);
      await window.drain();

      final coldMeta1 = coldJump['first_meta']! as (int, int, int);
      final coldMeta2 = coldJump['next_meta']! as (int, int, int);
      final chgMeta1 = changedJump['first_meta']! as (int, int, int);
      final chgMeta2 = changedJump['next_meta']! as (int, int, int);

      workloads['mixed_revisit_focus'] = {
        'scene': stats.toJson(),
        'repeats': revisitRepeats,
        'cold_exposure_3_to_0': {
          'first': frameRow(
            coldJump['first_frame'] as Map<String, Object?>?,
            picDelta: coldMeta1.$1,
            stillHitDelta: coldMeta1.$2,
            velloReady: coldMeta1.$3,
          ),
          'next': frameRow(
            coldJump['next_frame'] as Map<String, Object?>?,
            picDelta: coldMeta2.$1,
            stillHitDelta: coldMeta2.$2,
            velloReady: coldMeta2.$3,
          ),
        },
        'revisit_3_to_0_first': scoreVelloOperation(
          from3First,
          rendererMode: mode,
          timingSource: 'FrameTiming',
          expectedActionFrames: revisitRepeats,
          requireDirectDraws: false,
          adapter: adapterName,
        ),
        'revisit_3_to_0_next': scoreVelloOperation(
          from3Next,
          rendererMode: mode,
          timingSource: 'FrameTiming',
          expectedActionFrames: revisitRepeats,
          requireDirectDraws: false,
          adapter: adapterName,
        ),
        'revisit_neg2_to_0_first': scoreVelloOperation(
          fromNeg2First,
          rendererMode: mode,
          timingSource: 'FrameTiming',
          expectedActionFrames: revisitRepeats,
          requireDirectDraws: false,
          adapter: adapterName,
        ),
        'revisit_neg2_to_0_next': scoreVelloOperation(
          fromNeg2Next,
          rendererMode: mode,
          timingSource: 'FrameTiming',
          expectedActionFrames: revisitRepeats,
          requireDirectDraws: false,
          adapter: adapterName,
        ),
        'changed_content_revisit_3_to_0': {
          'first': frameRow(
            changedJump['first_frame'] as Map<String, Object?>?,
            picDelta: chgMeta1.$1,
            stillHitDelta: chgMeta1.$2,
            velloReady: chgMeta1.$3,
          ),
          'next': frameRow(
            changedJump['next_frame'] as Map<String, Object?>?,
            picDelta: chgMeta2.$1,
            stillHitDelta: chgMeta2.$2,
            velloReady: chgMeta2.$3,
          ),
        },
        'sample_3_to_0_cycles': [
          for (final row in from3Rows)
            {
              'cycle': row['cycle'],
              'first': frameRow(
                row['first'] as Map<String, Object?>?,
                picDelta: (row['first_meta']! as (int, int, int)).$1,
                stillHitDelta: (row['first_meta']! as (int, int, int)).$2,
                velloReady: (row['first_meta']! as (int, int, int)).$3,
              ),
              'next': frameRow(
                row['next'] as Map<String, Object?>?,
                picDelta: (row['next_meta']! as (int, int, int)).$1,
                stillHitDelta: (row['next_meta']! as (int, int, int)).$2,
                velloReady: (row['next_meta']! as (int, int, int)).$3,
              ),
            },
        ],
        'sample_neg2_to_0_cycles': [
          for (final row in fromNeg2Rows)
            {
              'cycle': row['cycle'],
              'first': frameRow(
                row['first'] as Map<String, Object?>?,
                picDelta: (row['first_meta']! as (int, int, int)).$1,
                stillHitDelta: (row['first_meta']! as (int, int, int)).$2,
                velloReady: (row['first_meta']! as (int, int, int)).$3,
              ),
              'next': frameRow(
                row['next'] as Map<String, Object?>?,
                picDelta: (row['next_meta']! as (int, int, int)).$1,
                stillHitDelta: (row['next_meta']! as (int, int, int)).$2,
                velloReady: (row['next_meta']! as (int, int, int)).$3,
              ),
            },
        ],
        'memory_end': readMemory(),
        'still_image_bytes': window.pictures.debugImageBytes,
      };
      writeReport();
    } finally {
      await window.teardown();
    }
  }
}
