import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_metrics.dart';

Map<String, Map<String, Object?>> _reports(Map manifest, Map<String, dynamic> Function(String) load) {
  final reports = <String, Map<String, Object?>>{};
  final sources = [manifest['measured'], manifest['control'], ...?(manifest['previous'] as List?)];
  final timestamps = <DateTime>{};
  DateTime? measuredAt, priorAt;
  final runs = <Map<String, HeavySoakRun>>[];
  Object? configuration;
  final missing = <String>[], problems = <String>[];
  for (final source in sources) {
    final spaces = <String, HeavySoakRun>{};
    runs.add(spaces);
    if (source case {
      'report': String path, 'device': String device, 'actual_renderer': String renderer, 'workload': String workload,
    }) {
      final report = load(path);
      final timestamp = DateTime.tryParse(report['timestamp_utc'] as String? ?? '');
      if (timestamp == null || !timestamp.isUtc || !timestamps.add(timestamp)) {
        missing.add('missing or repeated run timestamp');
        continue;
      } else if (runs.length == 1) {
        measuredAt = timestamp;
      } else if (runs.length > 2) {
        if (measuredAt == null || !timestamp.isBefore(measuredAt) || priorAt != null && !timestamp.isAfter(priorAt)) {
          missing.add('previous runs must be in chronological order before measurement');
          continue;
        }
        priorAt = timestamp;
      }
      if (report case {
        'suite': 'heavy', 'build_mode': String build, 'renderer_mode': String mode,
        'hardware': {'physical_size': [num width, num height], 'refresh_hz': num hz, 'device_pixel_ratio': num ratio},
        'workloads': {'heavy': {'completed': true, 'size': Map size, 'spaces': Map variants, 'problems': List issues}},
      } when size.isNotEmpty && width > 0 && height > 0 && hz > 0 && ratio > 0) {
        if (report['error'] != null || issues.isNotEmpty) problems.add('benchmark reported errors in $path');
        final settings = [device, renderer, workload, build, mode, report['hardware'], size];
        configuration ??= settings;
        if (!equals(configuration).matches(settings, {})) {
          missing.add('unmatched benchmark configuration');
          continue;
        }
        for (final space in ['endless', 'pages']) {
          if (variants[space] case {'all': Map<String, dynamic> result}) {
            spaces[space] = (device: device, renderer: renderer, workload: workload, space: space, result: result);
          }
        }
      } else {
        missing.add('full completed heavy report required for $path');
      }
    } else {
      missing.add('missing report or provenance for run ${runs.length}');
    }
  }
  for (final space in ['endless', 'pages']) {
    final absent = [...missing], failures = [...problems];
    final run = runs.first[space];
    final soak = run == null ? null : scoreHeavySoak(run, control: runs[1][space],
        previous: [for (final prior in runs.skip(2)) ?prior[space]]);
    if (runs.any((entry) => !entry.containsKey(space))) absent.add('missing $space result');
    Map<String, Object?>? playback;
    if (manifest['media'] case final Map media) {
      if (media[space] case final String path) {
        final data = load(path);
        if (data case {
          'space': String scene, 'timestamp_utc': String timestamp, 'due_us': List due, 'presented_us': List presented,
        } when scene == space && measuredAt != null && DateTime.tryParse(timestamp) == measuredAt) {
          playback = scoreHeavyPlayback(dueUs: due.cast<int>(), presentedUs: presented.cast<int>(),
              dropped: data['dropped'] as int?, lost: data['lost'] as int?);
          if (due.length < 2 || due.last - due.first < const Duration(minutes: 30).inMicroseconds) {
            absent.add('short video schedule');
          }
        }
      }
    }
    if (playback == null) absent.add('missing independent $space video schedule');
    for (final score in [soak, playback].nonNulls) {
      failures.addAll(score['problems']! as List<String>);
      absent.addAll(score['missing']! as List<String>);
    }
    reports[space] = {
      'status': failures.isNotEmpty ? 'fail' : absent.isNotEmpty ? 'inconclusive' : 'pass',
      'problems': failures, 'missing': absent, 'soak': ?soak, 'playback': ?playback,
    };
  }
  return reports;
}

HeavyFrame _frame(int start, int took) =>
    (startUs: start, buildEndUs: start + took ~/ 2, rasterStartUs: start + took ~/ 2, endUs: start + took);

HeavyLook _look(int at, {String? path, String? recorded, String? workedOut, bool noInk = false, int emptyEmbeds = 0}) =>
    (atUs: at, path: path, recorded: recorded, workedOut: workedOut, noInk: noInk, emptyEmbeds: emptyEmbeds);

void main() {
  final input = Platform.environment['CANVELIS_HEAVY_REPORTS'];
  if (input != null) {
    test('matched heavy benchmark reports', () {
      final file = File(input);
      final scores = _reports(jsonDecode(file.readAsStringSync()), (path) =>
          jsonDecode(File.fromUri(file.absolute.uri.resolve(path)).readAsStringSync()));
      stdout.writeln(jsonEncode(scores));
      for (final entry in scores.entries) {
        expect(entry.value['status'], 'pass', reason: entry.key);
      }
    });
  }

  HeavySoakRun run({
    String device = 'tablet', String renderer = 'direct', String space = 'pages',
    int seconds = 1800, int rss = 100, int retained = 10, int zoom = 100, int gpu = 100,
    bool omitWrite = false, bool sparse = false,
  }) => (
    device: device, renderer: renderer, space: space, workload: 'full',
    result: {
      'rss_us_bytes': [
        for (var i = 0; i <= seconds; i++)
          if (!sparse || i == 0 || i == seconds) [i * 1000000, rss],
      ],
      'post_close_rss_bytes': retained,
      'gpu': {
        'direct_reserved_bytes': gpu, 'post_close_reserved_bytes': 0,
        'post_close': {'activeTargets': 0, 'pendingImports': 0, 'retiredImports': 4, 'collectedImports': 4},
      },
      'actions': {
        for (final name in ['zoom', if (!omitWrite) 'write', 'pen_lift', 'undo', 'pan_slow', 'pan_fast',
            'drag_selection', 'drag_image', 'drag_pdf', 'erase'])
          name: {
            'seconds': seconds / 10,
            ...scoreHeavyAction(frames: [_frame(0, name == 'zoom' ? zoom : 100)],
                looks: [_look(1, path: 'gpuDirect')], refreshUs: 8333, memoryPeakBytes: rss),
          },
      },
    },
  );

  test('matched JSON reports isolate spaces and require distinct complete runs and scheduled media', () {
    final files = <String, Object?>{};
    Map<String, Object?> source(int id, {int zoom = 100}) {
      final timestamp = DateTime.utc(2026, 1, id).toIso8601String();
      files['run$id'] = {
        'suite': 'heavy', 'timestamp_utc': timestamp, 'renderer_mode': 'direct', 'build_mode': 'profile',
        'hardware': {'physical_size': [800, 600], 'device_pixel_ratio': 1, 'refresh_hz': 60},
        'workloads': {
          'heavy': {
            'completed': true, 'problems': <String>[], 'size': {'strokes': 1000},
            'spaces': {
              'endless': {'all': run().result},
              'pages': {'all': run(zoom: zoom).result},
            },
          },
        },
      };
      return {'report': 'run$id', 'device': 'tablet', 'actual_renderer': 'direct', 'workload': 'full'};
    }
    final first = source(1), second = source(2), control = source(3), measured = source(4);
    for (final space in ['endless', 'pages']) {
      files[space] = {
        'space': space, 'timestamp_utc': DateTime.utc(2026, 1, 4).toIso8601String(),
        'due_us': [for (var i = 0; i <= 1800; i++) i * 1000000],
        'presented_us': [for (var i = 0; i <= 1800; i++) i * 1000000],
        'dropped': 0, 'lost': 0,
      };
    }
    const media = {'endless': 'endless', 'pages': 'pages'};
    Map<String, dynamic> load(String name) => jsonDecode(jsonEncode(files[name]));
    Map<String, Object?> statuses({Map? baseline, List? previous, Map? playback}) => _reports({
      'measured': measured, 'control': baseline ?? control,
      'previous': previous ?? [first, second], 'media': playback ?? media,
    }, load).map((key, value) => MapEntry(key, value['status']));
    expect(statuses(), {'endless': 'pass', 'pages': 'pass'});
    files['copy'] = files['run4'];
    expect(statuses(baseline: {...control, 'report': 'copy'}).values, everyElement('inconclusive'));
    expect(statuses(previous: [first, first]).values, everyElement('inconclusive'));
    expect(statuses(previous: [second, first]).values, everyElement('inconclusive'));
    expect(statuses(previous: []).values, everyElement('inconclusive'));
    expect(statuses(baseline: {...control, 'actual_renderer': 'cpu'}).values, everyElement('inconclusive'));
    expect(statuses(baseline: {...control, 'workload': 'short'}).values, everyElement('inconclusive'));
    expect(statuses(baseline: {...control, 'device': null}).values, everyElement('inconclusive'));
    expect(statuses(playback: {}).values, everyElement('inconclusive'));
    expect(statuses(playback: {'endless': 'endless', 'pages': 'endless'}), {'endless': 'pass', 'pages': 'inconclusive'});
    (files['pages'] as Map)['lost'] = 1;
    expect(statuses(), {'endless': 'pass', 'pages': 'fail'});
    (files['pages'] as Map)['lost'] = 0;
    source(4, zoom: 106);
    expect(statuses(), {'endless': 'pass', 'pages': 'fail'});
    (files['run4'] as Map)['suite'] = 'heavy_check';
    expect(statuses().values, everyElement('inconclusive'));
  });

  test('soak comparisons require the same device, renderer, space and sustained coverage on both sides', () {
    final sample = run();
    expect(scoreHeavySoak(sample, previous: [run(), run()])['status'], 'inconclusive');
    expect(scoreHeavySoak(sample, control: sample, previous: [run(), run()])['status'], 'inconclusive');
    for (final other in [run(device: 'phone'), run(renderer: 'cpu'), run(space: 'endless'),
        run(seconds: 1799), run(omitWrite: true), run(sparse: true)]) {
      expect(scoreHeavySoak(sample, control: other, previous: [run(), run()])['status'], 'inconclusive');
      expect(scoreHeavySoak(other, control: sample, previous: [run(), run()])['status'], 'inconclusive');
    }
  });

  test('a single 5 percent allowance applies separately to memory and every action', () {
    final base = run();
    String status(HeavySoakRun current) =>
        scoreHeavySoak(current, control: base, previous: [run(), run()])['status']! as String;
    expect(status(run(zoom: 105, rss: 105, gpu: 105)), 'pass');
    expect(status(run(zoom: 106)), 'fail');
    expect(status(run(rss: 106)), 'fail');
    expect(status(run(gpu: 106)), 'fail');
  });

  test('retained growth requires repeated comparable teardowns', () {
    final sample = run(retained: 12);
    String status(List<HeavySoakRun> earlier) =>
        scoreHeavySoak(sample, control: run(), previous: earlier)['status']! as String;
    expect(status([run()]), 'inconclusive');
    expect(status([sample, sample]), 'inconclusive');
    expect(status([run(), run(device: 'phone', retained: 11)]), 'inconclusive');
    expect(status([run(), run(seconds: 30, retained: 11)]), 'inconclusive');
    expect(status([run(), run(retained: 11)]), 'fail');
    expect(status([run(), run(retained: 12)]), 'pass');
  });

  test('the smoke evaluator flags retained GPU resources and reported playback loss', () {
    final result = run().result;
    List<String> problems() => heavyTroubles({
      'problems': <String>[],
      'spaces': {'pages': {'all': result}},
    });
    expect(problems(), isEmpty);
    (result['gpu'] as Map)['post_close_reserved_bytes'] = 1;
    final actions = result['actions'] as Map;
    actions['write']['video_capture'] = {'browser_dropped': 1, 'gaps': []};
    expect(problems(), contains('pages all: GPU cleanup incomplete or missing'));
    expect(problems(), contains('pages all write: browser dropped frames'));
    expect(scoreHeavySoak((device: 'tablet', renderer: 'direct', space: 'pages', workload: 'full', result: result),
        control: run(), previous: [run(), run()])['status'], 'fail');
  });

  test('scheduled video has a strict one in a thousand limit, no streaks, freezes or loss', () {
    Map<String, Object?> playback(int count, Set<int> late, {int delay = 1, int drops = 0, int lost = 0}) =>
        scoreHeavyPlayback(
          dueUs: [for (var i = 0; i < count; i++) i * 100],
          presentedUs: [for (var i = 0; i < count; i++) i * 100 + (late.contains(i) ? delay : 0)],
          dropped: drops, lost: lost,
        );
    expect(playback(1000, {1})['status'], 'pass');
    expect(playback(999, {1})['status'], 'fail');
    expect(playback(2000, {1, 3})['status'], 'pass');
    expect(playback(2000, {1, 2})['longest_late'], 2);
    expect(playback(2000, {1, 2})['status'], 'fail');
    expect(playback(1000, {999}, delay: 101)['status'], 'fail');
    expect(playback(1000, {}, drops: 1)['status'], 'fail');
    expect(playback(1000, {}, lost: 1)['status'], 'fail');
    expect(playback(0, {})['status'], 'inconclusive');
    expect(scoreHeavyPlayback(dueUs: [0, 100], presentedUs: [0, 100], dropped: null, lost: 0)['status'], 'inconclusive');
    expect(scoreHeavyPlayback(dueUs: [0, 0], presentedUs: [0, 100], dropped: 0, lost: 0)['status'], 'inconclusive');
    expect(scoreHeavyPlayback(dueUs: [0, 100], presentedUs: [0], dropped: 0, lost: 0)['status'], 'inconclusive');
    expect(heavyCaptureIssues({'browser_dropped': 1, 'gaps': []}), contains('browser dropped frames'));
  });

  test('colourful chrome and a website cannot replace the ink at its projected position', () {
    final pixels = ByteData(80 * 40 * 4);
    for (var i = 0; i < 80 * 40; i++) {
      pixels.setUint32(i * 4, (i << 16) | 0xff);
    }
    bool visible(int y) => heavyInkVisible(pixels, width: 80, x: 40, y: y);
    expect(visible(20), isFalse);
    for (var x = 24; x <= 56; x++) {
      pixels.setUint32((20 * 80 + x) * 4, 0xff00ffff);
    }
    expect(visible(20), isTrue);
    expect(visible(30), isFalse);
    expect(visible(-1), isFalse);
  });

  test('each failed zoom counts once even when multiple checks fail', () {
    final score = HeavyZoomScore();
    expect(score.complete, isFalse);
    for (var i = 0; i < 997; i++) {
      score.record(changed: true, ink: true);
    }
    score.record(changed: false, ink: true);
    score.record(changed: true, ink: false);
    score.record(changed: false, ink: null);
    expect(score.toJson(), {
      'attempts': 1000, 'samples': 999, 'unchanged': 2, 'blank': 1, 'capture_failures': 1, 'failures': 3,
    });
    expect(score.complete, isFalse);
  });

  test('only exactly 1000 captured zooms with changed views and ink pass', () {
    final score = HeavyZoomScore();
    for (var i = 0; i < 999; i++) {
      score.record(changed: true, ink: true);
    }
    expect(score.complete, isFalse);
    score.record(changed: true, ink: true);
    expect(score.complete, isTrue);
    score.record(changed: true, ink: true);
    expect(score.complete, isFalse);
  });

  test('one blank, missed capture or unchanged zoom independently fails a full run', () {
    for (final (changed, ink) in [(true, false), (true, null), (false, true)]) {
      final score = HeavyZoomScore();
      for (var i = 0; i < 999; i++) {
        score.record(changed: true, ink: true);
      }
      score.record(changed: changed, ink: ink);
      expect(score.complete, isFalse);
      expect(score.toJson()['failures'], 1);
    }
  });

  test('a skipped callback, lost report and decoder drop have separate evidence', () {
    expect(heavyCaptureIssues({
      'gaps': [
        {'missing_callbacks': 1, 'missing_reports': 0, 'browser_dropped': 0},
      ],
    }), {'missing presentation callbacks'});
    expect(heavyCaptureIssues({
      'gaps': [
        {'missing_callbacks': 0, 'missing_reports': 1, 'browser_dropped': 2},
      ],
    }), {'missing capture reports', 'browser dropped frames'});
  });

  test('GPU cleanup requires complete counts and every import collected', () {
    const clean = {'activeTargets': 0, 'pendingImports': 0, 'retiredImports': 4, 'collectedImports': 4};
    expect(heavyGpuReleased(clean), isTrue);
    expect(heavyGpuReleased({}), isFalse);
    for (final key in clean.keys) {
      expect(heavyGpuReleased({...clean, key: 1}), isFalse);
      expect(heavyGpuReleased({...clean}..remove(key)), isFalse);
    }
  });

  test('video must advance on both sides of a successful save and in its control', () {
    final frames = <HeavyVideoFrame>[
      for (var i = 0; i <= 20; i++)
        (atUs: i * 100, shownUs: i * 100, mediaUs: i * 100 % 1000, sequence: i + 1),
    ];
    Map<String, Object?> score({
      List<HeavyVideoFrame>? saving,
      List<HeavyVideoFrame>? control,
      int saves = 1,
      int controlSaves = 0,
    }) => scoreHeavyVideo(
      saving: saving ?? frames,
      control: control ?? frames,
      startUs: 900,
      endUs: 1100,
      windowEndUs: 2000,
      saves: saves,
      controlSaves: controlSaves,
    );

    expect(score()['problems'], isEmpty);
    expect(score()['presentation_status'], 'inconclusive');
    final late = scoreHeavyVideo(
      saving: frames, control: frames, startUs: 900, endUs: 1100, windowEndUs: 2000, saves: 1, controlSaves: 0,
      playback: (dueUs: [0, 100, 200], presentedUs: [0, 101, 202], dropped: 0, lost: 0),
    );
    expect(late['presentation_status'], 'fail');
    expect(late['problems'], contains('consecutive late video frames'));
    expect(score()['added_delay_us'], 0);
    final lost = [...frames]..removeAt(10);
    expect(score(saving: lost)['problems'], contains('save: missing presentation callbacks'));
    expect(score(saving: lost)['added_delay_us'], isNull);
    final seam = score(saving: [...frames]..removeAt(2));
    expect(seam['problems'], contains('save: missing presentation callbacks'));
    expect(seam['added_delay_us'], isNull);
    expect(seam['matched_intervals'], isNotEmpty);
    expect((score(saving: lost)['save_gap']! as Map)['count'], 18);
    expect(score(saving: frames.take(17).toList())['problems'], contains('save: missing end callback'));
    expect(score(control: [])['problems'], contains('control: no video callbacks'));
    final shifted = <HeavyVideoFrame>[
      for (final f in frames)
        (atUs: f.atUs, shownUs: f.shownUs, mediaUs: f.mediaUs + 1, sequence: f.sequence),
    ];
    expect(score(control: shifted)['problems'], contains('no matching control phase'));
    expect(score(control: shifted)['added_delay_us'], isNull);
    expect(heavyControlStart(frames, saveStartUs: 150, idleStartUs: 800, marginUs: 100), 1050);
    expect(heavyControlStart(frames, saveStartUs: 150, idleStartUs: 1900, marginUs: 100), isNull);
    expect(heavyVideoAdvances(frames, 0, 2000), isTrue);
    expect(heavyVideoAdvances(frames, 0, 100), isFalse);
    expect(heavyVideoAdvances(frames.take(5), 0, 2000), isFalse);
    expect(heavyVideoAdvances(frames.take(14), 0, 2000), isFalse);
    expect(heavyVideoAdvances(frames.take(20), 0, 2000), isFalse);
    expect(heavyVideoAdvances(frames, 0, 1950), isTrue);
    final frozenEnd = <HeavyVideoFrame>[
      ...frames.take(20),
      (atUs: 2000, shownUs: 2000, mediaUs: frames[19].mediaUs, sequence: 21),
    ];
    expect(heavyVideoAdvances(frozenEnd, 0, 1950), isFalse);
    expect(score(control: frozenEnd)['problems'], isNotEmpty);
    expect(score(saving: frozenEnd)['problems'], isNotEmpty);
    expect(heavyVideoAdvances([...frames.take(14), frames.last], 0, 2000), isFalse);
    expect(heavyVideoAdvances(frames.skip(5), 0, 2000), isFalse);
    expect(heavyVideoAdvances(frames.skip(1), 0, 2000), isFalse);
    expect(heavyVideoAdvances(const [], 0, 2000), isFalse);
    expect(score(saving: frames.take(14).toList())['problems'], isNotEmpty);
    expect(score(control: frames.take(14).toList())['problems'], isNotEmpty);
    expect(score(saving: frames.skip(5).toList())['problems'], isNotEmpty);
    expect(score(saves: 0)['problems'], isNotEmpty);
    expect(score(controlSaves: 1)['problems'], isNotEmpty);
    expect(score(control: [])['problems'], isNotEmpty);
    expect(score(saving: frames.sublist(9))['problems'], isNotEmpty);
    expect(score(saving: frames.take(12).toList())['problems'], isNotEmpty);
    expect(score(saving: [...frames]..removeAt(10))['problems'], isNotEmpty);
    expect(score(control: [frames.first, frames.last])['problems'], isNotEmpty);
    final stalled = <HeavyVideoFrame>[
      for (final f in frames)
        (atUs: f.atUs, shownUs: f.shownUs + (f.atUs >= 1000 ? 50 : 0), mediaUs: f.mediaUs, sequence: f.sequence),
    ];
    expect(score(saving: stalled)['problems'], ['video stalled across save']);
    expect(score(saving: stalled)['added_delay_us'], 50);
    final unrelated = <HeavyVideoFrame>[
      for (final f in frames)
        (atUs: f.atUs, shownUs: f.shownUs + (f.atUs >= 300 ? 60 : 0), mediaUs: f.mediaUs, sequence: f.sequence),
    ];
    expect(score(saving: stalled, control: unrelated)['problems'], contains('video stalled across save'));
    for (final gap in [105, 106]) {
      final changed = <HeavyVideoFrame>[
        for (final f in frames)
          (atUs: f.atUs, shownUs: (f.sequence - 1) * gap, mediaUs: f.mediaUs, sequence: f.sequence),
      ];
      expect(score(saving: changed)['problems'], gap == 105 ? isEmpty : isNotEmpty);
    }
    final frozen = <HeavyVideoFrame>[
      for (final f in frames) (atUs: f.atUs, shownUs: f.shownUs, mediaUs: 0, sequence: f.sequence),
    ];
    expect(score(saving: frozen)['problems'], isNotEmpty);
    expect(score(saving: frozen)['problems'], contains('save: frozen media time'));
    expect(score(control: frozen)['problems'], isNotEmpty);
    expect(heavyVideoAdvances(frozen, 0, 2000), isFalse);
  });

  test('unmatched looks and missing moment timings fail moving actions but still can be idle', () {
    List<String> issues(String action, List<HeavyFrame> frames, List<HeavyLook> looks, List<int> moments) {
      final score = scoreHeavyAction(frames: frames, looks: looks, refreshUs: 8333, memoryPeakBytes: 1, moments: moments);
      return heavyTroubles({
        'problems': <String>[],
        'spaces': {
          'pages': {
            'all': {
              'actions': {action: score},
            },
          },
        },
      });
    }

    expect(issues('still', [], [], []), isEmpty);
    expect(issues('zoom', [], [], []), isNotEmpty);
    expect(issues('zoom', [_frame(0, 10)], [_look(1), _look(2)], []), isNotEmpty);
    expect(issues('undo', [_frame(0, 10)], [_look(1)], [0, 20]), isNotEmpty);
  });

  test('an action keeps its times, paths and reasons apart', () {
    final score = scoreHeavyAction(
      frames: [for (var i = 0; i < 100; i++) _frame(i * 10000, i < 95 ? 4000 : 9000 + i)],
      looks: [
        _look(1000, path: 'gpuDirect'),
        _look(11000, path: 'mixed', recorded: 'tile_version_mismatch'),
        _look(21000, path: 'mixed', workedOut: 'live_stroke'),
        _look(31000, noInk: true),
        _look(41000, path: 'gpuDirect', emptyEmbeds: 2),
        _look(43000, path: 'cpuReadback', recorded: 'no_shown'),
      ],
      refreshUs: 8333,
      memoryPeakBytes: 7,
    );
    final times = score['frame_time']! as Map;
    expect((times['p50_us'], times['p95_us'], times['p99_us'], times['max_us']), (4000, 4000, 9098, 9099));
    expect(score['late_frames'], 5);
    expect(score['ink_paths'], {'gpuDirect': 2, 'mixed': 2});
    expect(score['missing_samples'], 1);
    expect(score['blank_frames'], 2);
    expect(score['recorded_reasons'], {'tile_version_mismatch': 1});
    expect(score['worked_out_reasons'], {'live_stroke': 1});
    expect(score['memory_peak_bytes'], 7);
  });

  test('a pen lift counts the longest frame after it', () {
    final score = scoreHeavyAction(
      frames: [_frame(0, 50000), _frame(1000000, 3000), _frame(1020000, 90000), _frame(1200000, 2000), _frame(2000000, 60000)],
      looks: const [],
      refreshUs: 8333,
      memoryPeakBytes: null,
      moments: [1000500, 2000000],
    );
    final times = score['frame_time']! as Map;
    expect((times['count'], times['min_us'], times['max_us']), (2, 60000, 90000));
  });

  test('sitting still without a frame gives no times', () {
    final score = scoreHeavyAction(frames: const [], looks: const [], refreshUs: 8333, memoryPeakBytes: null);
    expect(score['frames'], 0);
    expect((score['frame_time']! as Map)['p95_us'], isNull);
  });
}
