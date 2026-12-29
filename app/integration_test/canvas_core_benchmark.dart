import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/stroke.dart';
import 'package:canvelis/src/rust/scene.dart';

import 'stroke_replay.dart';

const handwritingCount = 10000;
const fixtureSeed = 42;
const seedOutlinesPerStroke = 1;
const minFrames = 1000;
const minActions = replayActions;

enum Operation { draw, pan, zoom }

const benchmarkOperations = {
  handwritingCount: Operation.values,
  100000: [Operation.pan, Operation.zoom],
};

List<String> inkLatencyPhases(int? seeded, {bool dragSelection = true}) {
  final write = seeded == null || seeded == handwritingCount;
  return [
    'no-input redraw',
    if (write) 'pen',
    if (dragSelection) 'drag',
    if (write) 'pen after clone',
  ];
}

Map<int, List<Operation>> benchmarkCases(int count, String operation) {
  if (count != 0 && !benchmarkOperations.containsKey(count)) {
    throw ArgumentError.value(count, 'CANVAS_COUNT');
  }
  final cases = <int, List<Operation>>{};
  for (final entry in benchmarkOperations.entries) {
    if (count != 0 && count != entry.key) continue;
    final selected = entry.value.where((op) => operation.isEmpty || op.name == operation).toList();
    if (selected.isNotEmpty) cases[entry.key] = selected;
  }
  if (cases.isEmpty) throw ArgumentError.value(operation, 'CANVAS_OPERATION', 'Unsupported for CANVAS_COUNT=$count');
  return cases;
}

class ExpectedMotion {
  const ExpectedMotion.pan(Offset delta)
      : factor = 1, translation = delta;

  ExpectedMotion.zoom(Offset anchor, this.factor)
      : translation = anchor * (1 - factor);

  final double factor;
  final Offset translation;

  bool matches(Transform before, Transform after) {
    bool matchesAxis(double start, double end, double expected, double tolerance) {
      final wanted = expected - start;
      final actual = end - start;
      return (end - expected).abs() <= tolerance &&
        (wanted.abs() <= tolerance || actual.sign == wanted.sign);
    }

    return before.scale > 0 && after.scale > 0 &&
      matchesAxis(before.scale, after.scale, before.scale * factor,
        before.scale.abs() * 1e-6) &&
      matchesAxis(before.translateX, after.translateX,
        before.translateX * factor + translation.dx, 0.01) &&
      matchesAxis(before.translateY, after.translateY,
        before.translateY * factor + translation.dy, 0.01);
  }

  void verify(core.FrameOut before, core.FrameOut after) {
    if (before.tiles.isEmpty || before.tiles.length != after.tiles.length) {
      throw StateError('Camera step changed the visible tile set');
    }
    for (var i = 0; i < before.tiles.length; i++) {
      final start = before.tiles[i];
      final end = after.tiles[i];
      if (start.id != end.id || !matches(start.transform, end.transform)) {
        throw StateError('Tile ${start.id} did not move as scripted '
          '(scale factor $factor, translation [${translation.dx}, ${translation.dy}])');
      }
    }
  }
}

class DevicePixelPanScript {
  DevicePixelPanScript(this.pixelRatio);

  final double pixelRatio;
  var _requested = Offset.zero;

  var applied = Offset.zero;

  Offset step(Offset delta) {
    _requested += delta;
    double whole(double v) => (v * pixelRatio + 0.5).floorToDouble() / pixelRatio;
    final next = Offset(whole(_requested.dx), whole(_requested.dy));
    final move = next - applied;
    applied = next;
    return move;
  }
}

Rect replayBounds(Rect clip, Rect? chrome) {
  final bounds = clip.deflate(clip.shortestSide * 0.12);
  if (chrome == null || !chrome.overlaps(bounds)) return bounds;
  return chrome.center.dx < clip.center.dx
    ? Rect.fromLTRB(math.max(bounds.left, chrome.right), bounds.top, bounds.right, bounds.bottom)
    : Rect.fromLTRB(bounds.left, bounds.top, math.min(bounds.right, chrome.left), bounds.bottom);
}

void requireOneSampleFrame(List<Map<String, Object?>> stepFrames) {
  if (stepFrames.length != 1 || stepFrames.single['samples'] != 1) {
    throw StateError('Each scripted sample must reach exactly one frame '
      '(got ${stepFrames.length} frames with samples '
      '${stepFrames.map((frame) => frame['samples']).toList()})');
  }
}

typedef Replacements = List<(BigInt, Mesh)>;

Replacements replacementMeshes(core.FrameOut frame) => [
  for (final tile in frame.tiles)
    if (tile.changedMesh case final mesh?) (tile.id, mesh),
];

Uint32List _pointBits(Float32List points) =>
  Uint32List.view(points.buffer, points.offsetInBytes, points.length);

bool _sameWords(Uint32List a, Uint32List b) {
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

void verifyReplacements(Replacements expected, Replacements timed) {
  if (expected.length != timed.length) {
    throw StateError('Timed replacement count differs from the validated replay');
  }
  for (var i = 0; i < expected.length; i++) {
    final (expectedId, reference) = expected[i];
    final (timedId, actual) = timed[i];
    if (expectedId != timedId ||
        !_sameWords(_pointBits(reference.outlinePoints), _pointBits(actual.outlinePoints)) ||
        !_sameWords(reference.outlineCounts, actual.outlineCounts)) {
      throw StateError('Timed replacement at position $i for tile $timedId '
        'differs from validated tile $expectedId');
    }
  }
}

int _mix(int hash, int value) => ((hash ^ value) * 16777619) & 0xffffffff;

class _MeshEvidence {
  _MeshEvidence(Mesh mesh)
      : points = mesh.outlinePoints.length,
        outlines = mesh.outlineCounts.length,
        signature = fingerprint(mesh, mesh.outlinePoints.length, mesh.outlineCounts.length);

  final int points;
  final int outlines;
  final int signature;

  static int fingerprint(Mesh mesh, int points, int outlines) {
    final bits = Uint32List.view(mesh.outlinePoints.buffer,
      mesh.outlinePoints.offsetInBytes, points);
    var hash = bits.fold(2166136261, _mix);
    for (var i = 0; i < outlines; i++) {
      hash = _mix(hash, mesh.outlineCounts[i]);
    }
    return hash;
  }
}

String formatRect(Rect rect) =>
  '[${rect.left}, ${rect.top}, ${rect.right}, ${rect.bottom}]';

Rect _meshBounds(Mesh mesh) {
  var lowX = double.infinity;
  var lowY = double.infinity;
  var highX = double.negativeInfinity;
  var highY = double.negativeInfinity;
  for (var i = 0; i < mesh.outlinePoints.length; i += 2) {
    lowX = math.min(lowX, mesh.outlinePoints[i]);
    lowY = math.min(lowY, mesh.outlinePoints[i + 1]);
    highX = math.max(highX, mesh.outlinePoints[i]);
    highY = math.max(highY, mesh.outlinePoints[i + 1]);
  }
  return Rect.fromLTRB(lowX, lowY, highX, highY);
}

class FixtureAudit {
  FixtureAudit(core.FrameOut first, this.clip, int seededStrokes) {
    var outlines = 0;
    for (final tile in first.tiles) {
      final mesh = tile.changedMesh;
      if (mesh == null) {
        throw StateError('Seed tile ${tile.id} has no mesh in the fixture snapshot');
      }
      if (mesh.outlineCounts.isEmpty || mesh.outlineCounts.length % seedOutlinesPerStroke != 0) {
        throw StateError('Seed tile ${tile.id} has ${mesh.outlineCounts.length} outlines '
          'in the fixture snapshot');
      }
      _seed[tile.id] = _MeshEvidence(mesh);
      final transform = tile.transform;
      _primeTransforms[tile.id] =
        (transform.scale, transform.translateX, transform.translateY);
      outlines += mesh.outlineCounts.length;
    }
    if (outlines != seededStrokes * seedOutlinesPerStroke) {
      throw StateError('Expected $seededStrokes seeded strokes, got '
        '${outlines ~/ seedOutlinesPerStroke}');
    }
    _primePose = frame(first, verifyGeometry: false);
  }

  final Rect clip;
  late final int _primePose;
  late final List<BigInt> _seedOrder = _seed.keys.toList();
  final _seed = <BigInt, _MeshEvidence>{};
  final _primeTransforms = <BigInt, (double, double, double)>{};
  final _bounds = <BigInt, Rect>{};
  final _lengths = <BigInt, (int, int)>{};
  Rect? paintedBounds;

  int get signature => _seed.values.fold(2166136261,
    (hash, item) => _mix(hash, item.signature));

  int get committedPoints =>
      _lengths.values.fold(0, (total, length) => total + length.$1);

  int get committedOutlines =>
      _lengths.values.fold(0, (total, length) => total + length.$2);

  void verifyPrime(core.FrameOut painted) {
    if (frame(painted, verifyGeometry: true) != _primePose) {
      throw StateError('Painter frame differs from the fixture snapshot at prime');
    }
  }

  int frame(core.FrameOut frame, {required bool verifyGeometry}) {
    final visible = frame.tiles.map((tile) => tile.id).toSet();
    if (!_seed.keys.every(visible.contains)) {
      throw StateError('A seeded tile disappeared');
    }
    _bounds.removeWhere((id, _) => !visible.contains(id));
    _lengths.removeWhere((id, _) => !visible.contains(id));
    var seedIndex = 0;
    var pose = 0;
    Rect? painted;
    for (final tile in frame.tiles) {
      final mesh = tile.changedMesh;
      final seed = _seed[tile.id];
      if (seed != null && (seedIndex >= _seedOrder.length || _seedOrder[seedIndex++] != tile.id)) {
        throw StateError('Seeded tile order changed at tile ${tile.id}');
      }
      if (mesh != null) {
        if (mesh.outlineCounts.isEmpty || (seed != null &&
            (mesh.outlinePoints.length < seed.points ||
             mesh.outlineCounts.length < seed.outlines ||
             (verifyGeometry && _MeshEvidence.fingerprint(
               mesh, seed.points, seed.outlines) != seed.signature)))) {
          throw StateError('Seeded geometry dropped or changed in tile ${tile.id}');
        }
        _bounds[tile.id] = _meshBounds(mesh);
        _lengths[tile.id] = (mesh.outlinePoints.length, mesh.outlineCounts.length);
      }
      final bounds = _bounds[tile.id];
      final t = tile.transform;
      if (bounds == null) {
        throw StateError('Tile ${tile.id} has no known geometry');
      }
      final screen = Rect.fromLTRB(
        bounds.left * t.scale + t.translateX, bounds.top * t.scale + t.translateY,
        bounds.right * t.scale + t.translateX, bounds.bottom * t.scale + t.translateY);
      if (!inside(bounds, t.scale, t.translateX, t.translateY)) {
        throw StateError('Tile ${tile.id} bounds ${formatRect(screen)} are outside the canvas clip '
          '${formatRect(clip)}, local bounds ${formatRect(bounds)}, '
          'transform [${t.scale}, ${t.translateX}, ${t.translateY}], '
          'snapshot transform ${_primeTransforms[tile.id]}');
      }
      painted = painted?.expandToInclude(screen) ?? screen;
      pose = Object.hash(pose, tile.id, t.scale, t.translateX, t.translateY,
        _lengths[tile.id]);
    }
    final active = frame.activeTransform;
    if (active != null && !inside(_meshBounds(frame.activeMesh),
        active.scale, active.translateX, active.translateY)) {
      throw StateError('Active ink is outside the canvas clip');
    }
    paintedBounds = painted;
    return Object.hash(pose, active?.scale, active?.translateX,
      active?.translateY, frame.activeMesh.outlinePoints.length);
  }

  bool inside(Rect bounds, double scale, double x, double y) =>
    bounds.left * scale + x >= clip.left &&
    bounds.top * scale + y >= clip.top &&
    bounds.right * scale + x <= clip.right &&
    bounds.bottom * scale + y <= clip.bottom;
}

void recordPenEvidence(ReplayFrame row, Iterable<ReplayFrame> lines, core.FrameOut frame) {
  final input = lines.where((line) => line['kind'] == 'input' && line['frame_id'] == row['frame_id']).singleOrNull;
  if (input == null || input['input_type'] != 'pen' || input['gesture'] != 'draw') return;
  row['pen_phase'] = input['phase'];
  row['pen_arrival_us'] = input['arrival_us'];
  if (frame.activeTransform != null && (frame.activeMesh.outlinePoints.isNotEmpty || frame.activeMesh.indices.isNotEmpty)) {
    row['ink_state'] = 'active';
  } else if (frame.activeTransform == null && frame.activeLast == null &&
      frame.activeMesh.outlinePoints.isEmpty && frame.activeMesh.indices.isEmpty) {
    row['ink_state'] = 'released';
  }
}

Map<String, Object?> scoreOperation(List<ReplayFrame> frames,
    {required int actions, String? coverageError, bool handwriting = false}) {
  if (!handwriting) return _score(frames, actions, minFrames, minActions, coverageError);
  final error = coverageError ?? (actions == replayActions ? null : 'Incomplete handwriting replay');
  final result = scoreReplay(frames, fixtureSeed, (rows, strokes, expected) =>
    _score(rows, strokes, expected, strokes, error));
  result['actions'] = actions;
  return result;
}

Map<String, Object?> _score(List<ReplayFrame> frames, int actions, int requiredFrames,
    int requiredActions, String? coverageError) {
  final durations = <int>[];
  var ambiguous = 0;
  var unmatched = 0;
  for (final frame in frames) {
    final elapsed = frame['cutoff_to_handoff_us'];
    if (frame['timing_status'] == 'ambiguous') {
      ambiguous++;
    } else if (elapsed is int && elapsed >= 0) {
      durations.add(elapsed);
    } else {
      unmatched++;
    }
  }
  durations.sort();
  final valid = coverageError == null && unmatched == 0 && ambiguous == 0 &&
    durations.length >= requiredFrames && actions >= requiredActions;
  int percentile(int percent) => durations[(durations.length * percent + 99) ~/ 100 - 1];
  final p95 = valid ? percentile(95) : null;
  final p99 = valid ? percentile(99) : null;
  return {
    'verdict': p95 == null || p99 == null
      ? 'invalid' : (p95 <= 4000 && p99 <= 8000 ? 'pass' : 'fail'),
    'frames': frames.length,
    'matched_frames': durations.length,
    'unmatched_frames': unmatched,
    'ambiguous_frames': ambiguous,
    'actions': actions,
    'p95_us': p95,
    'p99_us': p99,
    'coverage_error': coverageError,
  };
}

String scoreCount(int count, Iterable<String?> verdicts) {
  final rows = verdicts.toList();
  if (rows.contains('fail')) return 'fail';
  return rows.length == benchmarkOperations[count]!.length && rows.every((v) => v == 'pass')
      ? 'pass' : 'pending';
}
