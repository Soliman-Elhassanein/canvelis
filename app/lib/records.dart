import 'dart:collection';
import 'dart:convert';
import 'dart:math' as math;
import 'dart:ui';

import 'package:flutter/foundation.dart';

import 'ink_layer.dart';
import 'records_web.dart' if (dart.library.io) 'records_io.dart' as platform;

int nowUs() => platform.nowUs();

class RunRecords {
  RunRecords({int Function()? clock,
      void Function(void Function(int))? webHandoff, int? maxLines,
      this.onMatchedFrame, this.onAmbiguousFrame, this.recordFrameMemory = true})
      : nowUs = clock ?? platform.nowUs,
        _webHandoff = webHandoff ?? platform.frameHandoff,
        _recent = maxLines == null ? null : _RecentRows(maxLines);

  static RunRecords? unlessRelease({bool release = kReleaseMode}) => release
      ? null
      : RunRecords(maxLines: const bool.fromEnvironment('CANVELIS_FULL_RUN_RECORDS') ? null : 4096);

  final int Function() nowUs;
  final void Function(Map<String, Object?>)? onMatchedFrame;
  final void Function(Map<String, Object?>)? onAmbiguousFrame;
  final bool recordFrameMemory;
  final void Function(void Function(int))? _webHandoff;
  final _RecentRows? _recent;
  final List<Map<String, Object?>> _full = [];
  List<Map<String, Object?>> get lines => _recent ?? _full;
  final Map<int, Map<String, Object?>> _inputs = {};
  final Map<int, List<Map<String, Object?>>> _frames = {};
  int _nextFrame = 0;
  int _totalFrames = 0;
  int _matchedFrames = 0;
  int _ambiguousFrames = 0;
  int get totalFrames => _totalFrames;
  int get matchedFrames => _matchedFrames;
  int get ambiguousFrames => _ambiguousFrames;
  int? _lastEvictedPendingCutoff;
  int _nextInputId = 0;
  int nextInputId() => _nextInputId++;

  final _liveStrokes = <Object?, _RecordedStroke>{};
  final Map<int, _RecordedStroke> _frameStrokes = {};
  final Map<int, _RecordedStroke> _startingStrokes = {};
  final _pointerStrokes = <(Object?, int), _RecordedStroke>{};
  final Map<int, _StrokeSample> _recentStrokeSamples = {};
  final Map<String, Map<String, Object?>> _nativeInputs = {};
  final Map<String, Map<Object?, Object?>> _nativeTimings = {};

  Map<String, int> get retainedCounts => {
    'rows': lines.length,
    'pending_frames': _frames.length,
    'pending_inputs': _inputs.length,
    'pending_native_inputs': _nativeInputs.length,
    'pending_native_timings': _nativeTimings.length,
    'live_pointers': _pointerStrokes.length,
    if (_recent != null) 'stroke_samples': _recentStrokeSamples.length,
  };

  void _append(Map<String, Object?> row) {
    final recent = _recent;
    if (recent == null) {
      _full.add(row);
      return;
    }
    final expired = recent.append(row);
    if (expired == null) return;
    switch (expired['kind']) {
      case 'input':
        final id = expired['input_id'] as int;
        _inputs.remove(id);
        _startingStrokes.remove(id);
        if (_recentStrokeSamples.remove(id) case final sample?) {
          sample.stroke.truncated = true;
          sample.unlink();
          if (sample.stroke.samples.isEmpty) {
            final pointer = expired['pointer'] as int?;
            if (pointer != null) {
              final key = (sample.stroke.source, pointer);
              if (identical(_pointerStrokes[key], sample.stroke)) _pointerStrokes.remove(key);
            }
          }
        }
        if (expired['phase'] case final String phase) {
          final key = _nativeKey(expired['os_event_us'] as int, phase);
          if (identical(_nativeInputs[key], expired)) _nativeInputs.remove(key);
        }
      case 'frame':
        final id = expired['frame_id'] as int;
        if (_frames.remove(id) != null) {
          _lastEvictedPendingCutoff = expired['cutoff_us'] as int;
        }
        _frameStrokes.remove(id);
    }
  }

  String _nativeKey(int timeUs, String phase) => '$timeUs:$phase';

  void nativeSamples(List<Map<Object?, Object?>> samples) {
    for (final sample in samples) {
      final key = _nativeKey(sample['time_us'] as int, sample['phase'] as String);
      final input = _nativeInputs.remove(key);
      if (input == null) {
        final capacity = _recent?.capacity;
        if (capacity != null && _nativeTimings.length == capacity &&
            !_nativeTimings.containsKey(key)) {
          _nativeTimings.remove(_nativeTimings.keys.first);
        }
        _nativeTimings[key] = sample;
      } else {
        _applyNative(input, sample);
      }
    }
  }

  void _applyNative(Map<String, Object?> input, Map<Object?, Object?> sample) {
    final oldArrival = input['arrival_us'] as int;
    final arrival = sample['arrival_us'] as int;
    input['arrival_us'] = arrival;
    input['handoff_us'] = sample['commit_us'];
    if (input['wait_us'] case final int wait) {
      input['wait_us'] = wait + oldArrival - arrival;
    }
  }

  Map<String, Object?> metadata({required double refreshHz,
      required bool prediction, bool inkLayer = false}) => {
    'device': const String.fromEnvironment('DEVICE').isEmpty
        ? null : const String.fromEnvironment('DEVICE'),
    'os': const String.fromEnvironment('OS').isEmpty
        ? platform.operatingSystem() : const String.fromEnvironment('OS'),
    'refresh_hz': refreshHz > 0 ? refreshHz : null,
    'prediction': prediction,
    'predictor': prediction ? (inkLayer && InkLayer.supported
        ? (defaultTargetPlatform == TargetPlatform.iOS ? 'apple' : 'android')
        : 'core') : null,
    'ink_layer': InkLayer.supported ? (inkLayer
        ? (defaultTargetPlatform == TargetPlatform.iOS ? 'metal' : 'front_buffer')
        : 'off') : 'unsupported',
    'browser': kIsWeb && const String.fromEnvironment('BROWSER').isNotEmpty
        ? const String.fromEnvironment('BROWSER') : null,
    'build': kReleaseMode ? 'release' : (kProfileMode ? 'profile' : 'debug'),
  };

  void input({required Map<String, Object?> common, required int id,
      required String inputType, required int arrivalUs, required int osEventUs,
      int? commitUs, String? phase, int pointer = 0, double? x, double? y, Object? source}) {
    if (id >= _nextInputId) _nextInputId = id + 1;
    final line = <String, Object?>{
      ...common, 'kind': 'input', 'input_id': id, 'frame_id': null,
      'input_type': inputType, 'gesture': null, 'arrival_us': arrivalUs,
      'os_event_us': osEventUs, 'handoff_us': commitUs, 'wait_us': null,
      'pointer': pointer, 'phase': phase, 'x': x, 'y': y,
    };
    _append(line);
    _inputs[id] = line;
    final contact = (source, pointer);
    if (phase == 'down') {
      _pointerStrokes[contact] = _startingStrokes[id] = _RecordedStroke(line, source);
    }
    if (_pointerStrokes[contact] case final stroke?) {
      final sample = _StrokeSample(line, stroke);
      stroke.samples.add(sample);
      if (_recent != null) _recentStrokeSamples[id] = sample;
      if (phase == 'up' || phase == 'cancel') _pointerStrokes.remove(contact);
    }
    if (const ['front_buffer', 'metal'].contains(common['ink_layer']) && phase != null) {
      final key = _nativeKey(osEventUs, phase);
      final native = _nativeTimings.remove(key);
      if (native == null) {
        _nativeInputs[key] = line;
      } else {
        _applyNative(line, native);
      }
    }
  }

  void retirePointer(int pointer, {Object? source, int? throughInput}) {
    final contact = (source, pointer);
    final stroke = _pointerStrokes[contact];
    if (throughInput == null || stroke != null && (stroke.start['input_id'] as int) <= throughInput) {
      _pointerStrokes.remove(contact);
    }
    if (_liveStrokes[source]?.start['pointer'] == pointer) _liveStrokes.remove(source);
  }

  void retireSource(Object source) {
    _pointerStrokes.removeWhere((key, _) => identical(key.$1, source));
    _liveStrokes.remove(source);
  }

  void retireInput(int id, String gesture, {Object? source}) {
    final row = _inputs.remove(id);
    if (row == null) return;
    _startingStrokes.remove(id);
    row['gesture'] = gesture;
    if (row['phase'] case final String phase) {
      final key = _nativeKey(row['os_event_us'] as int, phase);
      if (identical(_nativeInputs[key], row)) _nativeInputs.remove(key);
    }
    retirePointer(row['pointer'] as int, source: source);
  }

  int frame({required Map<String, Object?> common, required int vsyncUs,
      required int cutoffUs, required Map<int, String> inputs, Map<int, int>? finished,
      required int inputUs, required int coreUs, required int drawUs,
      required int? memoryBytes, String? firstUse, String? inkPath, List<String>? reasons,
      int? pictureBytes, List<double>? activeTip, List<double>? activeLast, Object? source}) {
    final id = _nextFrame++;
    _totalFrames++;
    final joined = <Map<String, Object?>>[];
    for (final entry in inputs.entries) {
      if (finished?[entry.key] case final pointer?) {
        retirePointer(pointer, source: source, throughInput: entry.key);
      }
      final input = _inputs.remove(entry.key);
      final stroke = _startingStrokes.remove(entry.key);
      if (input == null) continue;
      input.addAll({'frame_id': id, 'gesture': entry.value,
        'wait_us': cutoffUs - (input['arrival_us'] as int)});
      if (entry.value == 'draw' && input['phase'] == 'down') {
        if (stroke != null) _liveStrokes[source] = stroke;
      }
      if ((_liveStrokes[source]?.start['pointer'] == input['pointer'] &&
          const ['up', 'cancel'].contains(input['phase'])) ||
          (entry.value == 'zoom' && _liveStrokes[source]?.start['input_type'] == 'finger')) {
        _liveStrokes.remove(source);
      }
      joined.add(input);
    }
    final line = <String, Object?>{
      ...common, 'kind': 'frame', 'frame_id': id, 'first_use': firstUse,
      'samples': inputs.length, 'vsync_us': vsyncUs, 'cutoff_us': cutoffUs,
      'build_start_us': null, 'build_finish_us': null,
      'timing_status': 'unmatched', 'cutoff_to_handoff_us': null,
      'raster_start_us': null, 'raster_finish_us': null,
      'build_us': null, 'input_us': inputUs, 'core_us': coreUs,
      'draw_us': drawUs, 'shell_us': null, 'queue_us': null,
      'raster_us': null, 'gpu_us': null, 'total_us': null,
      'memory_bytes': memoryBytes,
      'tip_x': activeTip?[0], 'tip_y': activeTip?[1],
      'last_x': activeLast?[0], 'last_y': activeLast?[1],
      'tip_lag_px': null, 'overshoot_px': null,
      'ink_path': ?inkPath,
      'reasons': ?reasons,
      'picture_bytes': ?pictureBytes,
    };
    _append(line);
    _frames[id] = [line, ...joined];
    if (_liveStrokes[source] case final stroke? when activeTip != null) {
      _frameStrokes[id] = stroke;
    }
    _webHandoff?.call((handoffUs) {
      final completed = _frames.remove(id);
      if (completed == null) return;
      _matchedFrames++;
      _tipLag(completed.first, handoffUs);
      for (final input in completed.skip(1)) {
        input['handoff_us'] = handoffUs;
      }
      onMatchedFrame?.call(completed.first);
    });
    return id;
  }

  void timings(List<FrameTiming> timings) {
    if (_webHandoff != null) return;
    final candidates = <int, List<FrameTiming>>{};
    final shared = <int>{};
    for (final timing in timings) {
      final buildStart = timing.timestampInMicroseconds(FramePhase.buildStart);
      final buildFinish = timing.timestampInMicroseconds(FramePhase.buildFinish);
      final ids = _frames.keys.where((id) {
        final cutoff = _frames[id]!.first['cutoff_us'] as int;
        return buildStart <= cutoff && cutoff <= buildFinish;
      }).toList();
      final evicted = _lastEvictedPendingCutoff;
      if (ids.length > 1 ||
          (evicted != null && buildStart <= evicted && evicted <= buildFinish)) {
        shared.addAll(ids);
      }
      for (final id in ids) {
        (candidates[id] ??= []).add(timing);
      }
    }
    for (final MapEntry(key: id, value: matches) in candidates.entries) {
      final joined = _frames.remove(id)!;
      final frame = joined.first;
      if (shared.contains(id) || matches.length != 1) {
        _ambiguousFrames++;
        for (final row in joined) {
          row['timing_status'] = 'ambiguous';
        }
        _frameStrokes.remove(id);
        onAmbiguousFrame?.call(frame);
        continue;
      }
      _matchedFrames++;
      final timing = matches.single;
      final buildStart = timing.timestampInMicroseconds(FramePhase.buildStart);
      final buildFinish = timing.timestampInMicroseconds(FramePhase.buildFinish);
      final rasterStart = timing.timestampInMicroseconds(FramePhase.rasterStart);
      final rasterFinish = timing.timestampInMicroseconds(FramePhase.rasterFinish);
      final build = buildFinish - buildStart;
      final raster = rasterFinish - rasterStart;
      frame.addAll({
        'timing_status': 'matched',
        'cutoff_to_handoff_us': rasterFinish - (frame['cutoff_us'] as int),
        'build_start_us': buildStart, 'build_finish_us': buildFinish,
        'raster_start_us': rasterStart, 'raster_finish_us': rasterFinish,
        'build_us': build, 'shell_us': build - (frame['input_us'] as int) -
          (frame['core_us'] as int) - (frame['draw_us'] as int),
        'queue_us': rasterStart - buildFinish, 'raster_us': raster,
        'total_us': build + raster,
      });
      _tipLag(frame, rasterFinish);
      for (final input in joined.skip(1)) {
        if (!const ['front_buffer', 'metal'].contains(input['ink_layer'])) {
          input['handoff_us'] = rasterFinish;
        }
      }
      onMatchedFrame?.call(frame);
    }
  }

  void _tipLag(Map<String, Object?> frame, int handoffUs) {
    final stroke = _frameStrokes.remove(frame['frame_id']);
    if (stroke == null || stroke.samples.isEmpty ||
        frame['tip_x'] == null || frame['tip_y'] == null ||
        const ['front_buffer', 'metal'].contains(frame['ink_layer'])) {
      return;
    }
    Map<String, Object?>? newest;
    Map<String, Object?>? previous;
    for (_StrokeSample? sample = stroke.samples.last;
        sample != null; sample = sample.previous) {
      final input = sample.row;
      if ((input['arrival_us'] as int) > handoffUs || input['phase'] == 'cancel' ||
          (input['gesture'] != null && input['gesture'] != 'draw') ||
          input['x'] == null || input['y'] == null) {
        continue;
      }
      if (newest == null) {
        newest = input;
      } else if (newest['x'] != input['x'] || newest['y'] != input['y']) {
        previous = input;
        break;
      }
    }
    if (newest == null) return;
    final dx = (frame['tip_x'] as double) - (newest['x'] as double);
    final dy = (frame['tip_y'] as double) - (newest['y'] as double);
    frame['tip_lag_px'] = math.sqrt(dx * dx + dy * dy);
    if (previous == null && stroke.truncated) return;
    var overshoot = 0.0;
    if (previous != null) {
      final vx = (newest['x'] as double) - (previous['x'] as double);
      final vy = (newest['y'] as double) - (previous['y'] as double);
      final length = math.sqrt(vx * vx + vy * vy);
      if (length > 0) overshoot = math.max(0.0, (dx * vx + dy * vy) / length);
    }
    frame['overshoot_px'] = overshoot;
  }

  void check({required Map<String, Object?> common, required String name,
      required String depth, double? errorPx, double? predictionErrorPx}) {
    _append({...common, 'kind': 'check', 'name': name, 'depth': depth,
      'error_px': errorPx != null && errorPx.isFinite ? errorPx : null,
      'prediction_error_px': predictionErrorPx,
      if (errorPx != null) 'result': errorPx.isFinite && errorPx <= 0.5 ? 'pass' : 'fail'});
  }

  String jsonLines({int? lineCount}) => _jsonLines(lines.take(lineCount ?? lines.length));

  String _jsonLines(Iterable<Map<String, Object?>> records) =>
      records.map(_jsonLine).join('\n') + (records.isEmpty ? '' : '\n');

  Future<String> _jsonLinesYielding(List<Map<String, Object?>> records) async {
    final out = StringBuffer();
    for (var i = 0; i < records.length; i++) {
      out..write(_jsonLine(records[i]))..write('\n');
      if (i % 2000 == 1999) await Future<void>.delayed(Duration.zero);
    }
    return out.toString();
  }

  String _jsonLine(Map<String, Object?> line) {
    final reasons = <String, String>{};
    for (final entry in line.entries) {
      if (entry.value != null) continue;
      reasons[entry.key] = switch (entry.key) {
        'tip_x' || 'tip_y' || 'last_x' || 'last_y' => 'no live stroke',
        'tip_lag_px' || 'overshoot_px' =>
          const ['front_buffer', 'metal'].contains(line['ink_layer'])
            ? 'native ink tip not measured' : 'no live stroke or matching draw input at handoff',
        'gpu_us' => 'not reported',
        'memory_bytes' => recordFrameMemory ? 'not reported on web' : 'per-frame RSS disabled',
        'first_use' => 'not first use',
        'predictor' => 'prediction off',
        'browser' => kIsWeb ? 'BROWSER not supplied' : 'not web',
        'device' => 'DEVICE not supplied',
        'os' => 'OS not supplied',
        'refresh_hz' => 'not reported',
        'handoff_us' when const ['front_buffer', 'metal'].contains(line['ink_layer']) =>
          'native commit not reported',
        'error_px' when line['result'] == 'fail' => 'non-finite error',
        'error_px' || 'prediction_error_px' => 'not measured',
        _ => line['frame_id'] == null ? 'no rendered cutoff' :
          _webHandoff != null ? 'not reported on web' :
            line['timing_status'] == 'ambiguous' ? 'ambiguous FrameTiming match' :
              'no FrameTiming contains the cutoff',
      };
    }
    return jsonEncode({...line, if (reasons.isNotEmpty) 'null_reason': reasons});
  }

  Future<void> drainTimings({Duration timeout = const Duration(seconds: 3),
      Future<void> Function(Duration)? pump}) async {
    final pending = _frames.keys.toSet();
    final watch = Stopwatch()..start();
    while (pending.any(_frames.containsKey) && watch.elapsed < timeout) {
      final remaining = timeout - watch.elapsed;
      if (remaining <= Duration.zero) break;
      const step = Duration(milliseconds: 50);
      final delay = remaining < step ? remaining : step;
      if (pump == null) {
        await Future<void>.delayed(delay);
      } else {
        await pump(delay);
      }
    }
  }

  Future<String?> export({Duration timeout = const Duration(seconds: 3),
      Future<void> Function(Duration)? pump}) async {
    final runLines = List<Map<String, Object?>>.of(lines);
    await drainTimings(timeout: timeout, pump: pump);
    return platform.writeRecords(await _jsonLinesYielding(runLines));
  }
}

class _RecordedStroke {
  _RecordedStroke(this.start, this.source);

  final Object? source;

  final Map<String, Object?> start;
  final samples = LinkedList<_StrokeSample>();
  bool truncated = false;
}

final class _StrokeSample extends LinkedListEntry<_StrokeSample> {
  _StrokeSample(this.row, this.stroke);

  final Map<String, Object?> row;
  final _RecordedStroke stroke;
}

class _RecentRows extends ListBase<Map<String, Object?>> {
  _RecentRows(this.capacity) {
    if (capacity < 1) throw ArgumentError.value(capacity, 'capacity');
  }

  final int capacity;
  final List<Map<String, Object?>> _rows = [];
  int _oldest = 0;

  Map<String, Object?>? append(Map<String, Object?> row) {
    if (_rows.length < capacity) {
      _rows.add(row);
      return null;
    }
    final expired = _rows[_oldest];
    _rows[_oldest] = row;
    _oldest = (_oldest + 1) % capacity;
    return expired;
  }

  @override
  int get length => _rows.length;

  @override
  set length(int value) => throw UnsupportedError('Read-only record window');

  @override
  Map<String, Object?> operator [](int index) {
    RangeError.checkValidIndex(index, this);
    return _rows[(_oldest + index) % capacity];
  }

  @override
  void operator []=(int index, Map<String, Object?> value) =>
      throw UnsupportedError('Read-only record window');
}

int? residentBytes() => platform.residentBytes();
