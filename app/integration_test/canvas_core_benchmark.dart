import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/stroke.dart';
import 'package:canvelis/src/rust/scene.dart';

const strokeCounts = [10000, 100000];
const fixtureSeed = 42;
const seedIndicesPerStroke = 60;
const minFrames = 1000;
const minActions = 30;

enum Operation { draw, pan, zoom }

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

/// The pan the canvas shows for scripted logical steps. The canvas moves by whole device
/// pixels: the requested total so far, rounded half up, so each frame moves by the change in that
/// rounded total and the total never drifts more than half a device pixel from the request.
class DevicePixelPanScript {
  DevicePixelPanScript(this.pixelRatio);

  final double pixelRatio;
  var _requested = Offset.zero;

  /// The total the canvas has applied so far, in logical pixels.
  var applied = Offset.zero;

  /// The logical translation the frame after a [delta] step must show.
  Offset step(Offset delta) {
    _requested += delta;
    double whole(double v) => (v * pixelRatio + 0.5).floorToDouble() / pixelRatio;
    final next = Offset(whole(_requested.dx), whole(_requested.dy));
    final move = next - applied;
    applied = next;
    return move;
  }
}

/// Where scripted strokes start: the clip inset by 12% of its short side, cut back past [chrome]
/// (a control drawn over the canvas, in canvas coordinates) on the side it sits, so a stroke never
/// starts on a control that takes the pointer instead of the canvas.
Rect replayBounds(Rect clip, Rect? chrome) {
  final bounds = clip.deflate(clip.shortestSide * 0.12);
  if (chrome == null || !chrome.overlaps(bounds)) return bounds;
  return chrome.center.dx < clip.center.dx
    ? Rect.fromLTRB(math.max(bounds.left, chrome.right), bounds.top, bounds.right, bounds.bottom)
    : Rect.fromLTRB(bounds.left, bounds.top, math.min(bounds.right, chrome.left), bounds.bottom);
}

/// Throws unless the frames one scripted sample produced are exactly one frame holding it.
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

Uint32List _vertexBits(Float32List vertices) =>
  Uint32List.view(vertices.buffer, vertices.offsetInBytes, vertices.length);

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
        !_sameWords(_vertexBits(reference.vertices), _vertexBits(actual.vertices)) ||
        !_sameWords(reference.indices, actual.indices)) {
      throw StateError('Timed replacement at position $i for tile $timedId '
        'differs from validated tile $expectedId');
    }
  }
}

int _mix(int hash, int value) => ((hash ^ value) * 16777619) & 0xffffffff;

class _MeshEvidence {
  _MeshEvidence(Mesh mesh)
      : vertices = mesh.vertices.length,
        indices = mesh.indices.length,
        signature = fingerprint(mesh, mesh.vertices.length, mesh.indices.length);

  final int vertices;
  final int indices;
  final int signature;

  static int fingerprint(Mesh mesh, int vertices, int indices) {
    final bits = Uint32List.view(mesh.vertices.buffer,
      mesh.vertices.offsetInBytes, vertices);
    var hash = bits.fold(2166136261, _mix);
    for (var i = 0; i < indices; i++) {
      hash = _mix(hash, mesh.indices[i]);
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
  for (var i = 0; i < mesh.vertices.length; i += 2) {
    lowX = math.min(lowX, mesh.vertices[i]);
    lowY = math.min(lowY, mesh.vertices[i + 1]);
    highX = math.max(highX, mesh.vertices[i]);
    highY = math.max(highY, mesh.vertices[i + 1]);
  }
  return Rect.fromLTRB(lowX, lowY, highX, highY);
}

class FixtureAudit {
  FixtureAudit(core.FrameOut first, this.clip, int seededStrokes) {
    var indices = 0;
    for (final tile in first.tiles) {
      final mesh = tile.changedMesh;
      if (mesh == null) {
        throw StateError('Seed tile ${tile.id} has no mesh in the fixture snapshot');
      }
      if (mesh.indices.isEmpty || mesh.indices.length % seedIndicesPerStroke != 0) {
        throw StateError('Seed tile ${tile.id} has ${mesh.indices.length} indices '
          'in the fixture snapshot');
      }
      _seed[tile.id] = _MeshEvidence(mesh);
      final transform = tile.transform;
      _primeTransforms[tile.id] =
        (transform.scale, transform.translateX, transform.translateY);
      indices += mesh.indices.length;
    }
    if (indices != seededStrokes * seedIndicesPerStroke) {
      throw StateError('Expected $seededStrokes seeded strokes, got '
        '${indices ~/ seedIndicesPerStroke}');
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

  int get committedIndices =>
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
        if (mesh.indices.isEmpty || (seed != null &&
            (mesh.vertices.length < seed.vertices ||
             mesh.indices.length < seed.indices ||
             (verifyGeometry && _MeshEvidence.fingerprint(
               mesh, seed.vertices, seed.indices) != seed.signature)))) {
          throw StateError('Seeded geometry dropped or changed in tile ${tile.id}');
        }
        _bounds[tile.id] = _meshBounds(mesh);
        _lengths[tile.id] = (mesh.vertices.length, mesh.indices.length);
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
      active?.translateY, frame.activeMesh.indices.length);
  }

  bool inside(Rect bounds, double scale, double x, double y) =>
    bounds.left * scale + x >= clip.left &&
    bounds.top * scale + y >= clip.top &&
    bounds.right * scale + x <= clip.right &&
    bounds.bottom * scale + y <= clip.bottom;
}

Map<String, Object?> scoreOperation(List<Map<String, Object?>> frames,
    {required int actions, String? coverageError}) {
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
    durations.length >= minFrames && actions >= minActions;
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

String scoreCount(Iterable<String?> verdicts) {
  final rows = verdicts.toList();
  if (rows.contains('fail')) return 'fail';
  return rows.length == Operation.values.length && rows.every((v) => v == 'pass')
      ? 'pass' : 'pending';
}
