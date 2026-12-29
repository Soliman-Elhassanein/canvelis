import 'dart:convert';
import 'dart:io' show stdout;
import 'dart:typed_data' show Float32List, Float64List, TypedData, Uint8List, Uint16List, Uint32List;
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import 'vello_benchmark_metrics.dart' show summarizeMicros;

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  final bridge = _RasterProbe();
  setUpAll(() => RustLib.init(handler: bridge));

  testWidgets('standalone CPU motion reuses committed ink while moving 10419 selected strokes', (tester) async {
    final presenter = FlutterPresenter();
    addTearDown(presenter.dispose);
    final layers = FlutterPresenter(packAxisSelection: false)..embeds.memory.relieve(hidden: true);
    addTearDown(layers.dispose);
    final samples = _Samples();
    final interval = BigInt.from(16667);
    core.loadScene(seed: BigInt.zero, strokes: 100000);
    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);

    (core.FrameOut, _Recording) frame(String phase, void Function() input) {
      final accepted = presenter.axisSelections;
      final clock = Stopwatch()..start();
      input();
      final dispatch = clock.elapsedMicroseconds;
      final out = core.frame(width: 1440, height: 900, frameIntervalUs: interval);
      final issued = clock.elapsedMicroseconds;
      presenter.update(out);
      final updated = clock.elapsedMicroseconds;
      final full = bridge.record(presenter, out);
      final total = clock.elapsedMicroseconds;
      samples.add(phase, {
        'axis_accepted': presenter.axisSelections - accepted,
        'input_us': dispatch,
        'core_us': issued - dispatch,
        'update_us': updated - issued,
        'total_us': total,
        'changed_mesh_tiles': presenter.debugLastChangedMeshTiles,
        ...full.metrics,
      });
      expect(presenter.lastInkPathName, 'cpuReadback');
      layers.update(out);
      return (out, full);
    }

    frame('cold', () {});
    core.pointerDown(id: BigInt.one, x: 594, y: 324, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 846, y: 576, tUs: BigInt.from(4000));
    frame('box', () => core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000)));
    expect(core.selectionCount(), 10419);
    samples.printPhase('cold');
    samples.printPhase('box');

    Future<void> parity(String label, core.FrameOut out, List<Uint32List> expectedRuns) async {
      final reference = bridge.record(layers, out);
      _sameRuns(expectedRuns, reference.runs, 'uncached $label');
      final expected = await _pixels(layers, out);
      final actual = await _pixels(presenter, out);
      expect(listEquals(expected, actual), isTrue, reason: 'full $label pixels');
    }

    Future<void> committedFrame(String phase, void Function() input) async {
      final (out, full) = frame(phase, input);
      samples.printPhase(phase);
      expect(core.selectionCount(), 10419);
      expect(out.selection!.pivot, isEmpty);
      expect(full.runs, isNotEmpty);
      await parity(phase, out, full.runs);
    }

    Future<void> drag(String name, double x, double y, double dx, double dy, {core.Corner? corner}) async {
      final prefix = name == 'move' ? '' : '$name/';
      final packed = _PackedMotion();
      final positions = <(double, double)>{};
      List<Uint32List>? initial;
      if (corner == null) {
        core.pointerDown(id: BigInt.two, x: x, y: y, tUs: BigInt.zero);
      } else {
        core.startPull(id: BigInt.two, x: x, y: y, corner: corner);
      }
      for (var i = 1; i <= 60; i++) {
        final phase = i == 1 ? '${prefix}lift' : '${prefix}motion';
        final (out, full) = frame(phase, () {
          core.pointerMove(id: BigInt.two, x: x + dx * i, y: y + dy * i, tUs: BigInt.from(i * 16667));
        });
        final label = '$name frame $i';
        expect(out.spaceKind, core.SpaceKind.infinite);
        final selection = out.selection!;
        expect(selection.hasInk, isTrue);
        expect(selection.pivot, hasLength(2));
        if (name == 'move') expect(positions.add((selection.moved[0], selection.moved[1])), isTrue);
        if (name == 'resize' && i == 60) expect(selection.scale, greaterThan(1));
        if (name == 'reshape') expect(selection.stretch, isNotNull);
        if (name == 'rotate') expect(selection.angle, isNot(0));
        final committed = bridge.record(layers, _layer(out, floating: false));
        final floating = bridge.record(layers, _layer(out, floating: true));
        expect(committed.runs, isNotEmpty);
        expect(floating.runs, isNotEmpty);
        initial ??= committed.runs;
        _sameRuns(initial, committed.runs, 'committed $label');
        samples.add('$phase/committed', committed.withVertexReplay());
        samples.add('$phase/floating', floating.withVertexReplay());
        final batches = <Map<String, Uint8List>>[];
        final isolated = bridge.record(layers, _layer(out, floating: true), capture: batches);
        _sameRuns(floating.runs, isolated.runs, 'isolated floating $label');
        expect(batches, hasLength(floating.runs.length));
        final identicalInput = packed.add(batches);
        expect(batches, hasLength(1));
        final replaced = selection.mesh != null || selection.lifted != null;
        if (name == 'move' && identicalInput) expect(replaced, isFalse, reason: label);
        _sameRuns([
          if (i == 1) ...committed.runs,
          if (!identicalInput || replaced) ...floating.runs,
        ], full.runs, 'split $label');
        if (i == 1 || i == 60) {
          samples.printPhase(phase);
          await parity(label, out, [...committed.runs, ...floating.runs]);
        }
      }
      await committedFrame('${prefix}release', () => core.pointerUp(id: BigInt.two, tUs: BigInt.from(61 * 16667)));
      packed.report(name);
    }

    await drag('move', 720, 450, 2, 1);
    var bounds = core.frame(width: 1440, height: 900, frameIntervalUs: interval).selection!.bounds;
    await drag('resize', bounds[0], bounds[3], -1, 1, corner: core.Corner.size);
    bounds = core.frame(width: 1440, height: 900, frameIntervalUs: interval).selection!.bounds;
    await drag('reshape', bounds[2], bounds[3], 1, 2, corner: core.Corner.shape);
    bounds = core.frame(width: 1440, height: 900, frameIntervalUs: interval).selection!.bounds;
    await drag('rotate', (bounds[0] + bounds[2]) / 2, bounds[1] - selectionRotateHandle, 3, 3);
    await committedFrame('recolor', () {
      core.restyleSelection(highlighter: false, color: 0xFFD93025, merge: false);
    });
    samples.report();
    await stdout.flush();
  });
}

Future<Uint8List> _pixels(FlutterPresenter presenter, core.FrameOut out) async {
  final held = presenter.screenUpload.held!;
  expect(held.frame, same(out));
  final image = await held.picture.toImage(1440, 900);
  try {
    return Uint8List.sublistView((await image.toByteData())!);
  } finally {
    image.dispose();
  }
}

void _sameRuns(List<Uint32List> expected, List<Uint32List> actual, String reason) {
  expect(actual.length, expected.length, reason: reason);
  for (var i = 0; i < expected.length; i++) {
    expect(listEquals(expected[i], actual[i]), isTrue, reason: '$reason batch $i');
  }
}

core.FrameOut _layer(core.FrameOut out, {required bool floating}) => core.FrameOut(
  pinnedEmbeds: out.pinnedEmbeds,
  floatingEmbeds: out.floatingEmbeds,
  tiles: floating ? const [] : out.tiles,
  selection: floating ? out.selection : null,
  activeMesh: out.activeMesh,
  spaceKind: out.spaceKind,
  infinitePaper: out.infinitePaper,
  infinitePattern: out.infinitePattern,
  pages: out.pages,
  activePageIndex: out.activePageIndex,
  pageCount: out.pageCount,
);

class _PackedMotion {
  static const _inputs = ['width', 'height', 'words', 'values', 'points', 'counts'];
  final _mismatches = {for (final field in _inputs) field: 0};
  final _bytes = <String, int>{};
  List<Map<String, Uint8List>>? _previous;
  int _pairs = 0;
  int _hits = 0;
  int _equalRuns = 0;
  int _peakBytes = 0;

  bool add(List<Map<String, Uint8List>> batches) {
    var size = 0;
    for (final batch in batches) {
      for (final entry in batch.entries) {
        final bytes = entry.value.lengthInBytes;
        _bytes[entry.key] = (_bytes[entry.key] ?? 0) + bytes;
        size += bytes;
      }
    }
    if (size > _peakBytes) _peakBytes = size;
    final previous = _previous;
    _previous = batches;
    if (previous == null) return false;
    _pairs++;
    bool equal(String field) => previous.length == batches.length &&
        batches.indexed.every((pair) => listEquals(previous[pair.$1][field]!, pair.$2[field]!));
    var hit = true;
    for (final field in _inputs) {
      if (equal(field)) continue;
      _mismatches[field] = _mismatches[field]! + 1;
      hit = false;
    }
    final sameRuns = equal('runs');
    if (sameRuns) _equalRuns++;
    if (hit) {
      expect(sameRuns, isTrue, reason: 'identical raster inputs at adjacent pair $_pairs');
      _hits++;
    }
    return hit;
  }

  void report(String name) {
    expect(_pairs, 59);
    stdout.writeln('CPU selection $name floating pairs=$_pairs identical_inputs=$_hits '
        'equal_runs=$_equalRuns peak_bytes_with_runs=$_peakBytes');
    debugPrintSynchronously(jsonEncode({
      'gesture': name,
      'floating_packed_frames': _pairs + 1,
      'adjacent_pairs': _pairs,
      'exact_input_hits': _hits,
      'field_mismatches': _mismatches,
      'equal_runs': _equalRuns,
      'total_bytes_by_field': _bytes,
      'peak_frame_bytes_including_runs': _peakBytes,
    }));
  }
}

Uint8List _snapshot(TypedData data) => Uint8List.fromList(Uint8List.sublistView(data));

class _RasterProbe extends BaseHandler {
  _Recording? _current;

  _Recording record(FlutterPresenter presenter, core.FrameOut out, {List<Map<String, Uint8List>>? capture}) {
    final recording = _Recording(capture);
    _current = recording;
    try {
      recording.paintUs = _record((canvas) => presenter.paint(canvas, out));
      return recording;
    } finally {
      _current = null;
    }
  }

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    final recording = _current;
    if (recording == null || task.constMeta.debugName != 'vello_screen_runs') {
      return super.executeSync(task);
    }
    final capture = recording.capture;
    if (capture != null) {
      final [int width, int height, List<int> words, Float64List values, Float32List points, Uint32List counts] =
          task.argValues;
      capture.add({
        'width': Uint8List.sublistView(Uint16List.fromList([width])),
        'height': Uint8List.sublistView(Uint16List.fromList([height])),
        'words': _snapshot(words is Uint32List ? words : Uint32List.fromList(words)),
        'values': _snapshot(values),
        'points': _snapshot(points),
        'counts': _snapshot(counts),
      });
    }
    final clock = Stopwatch()..start();
    final result = super.executeSync(task);
    recording.bridgeUs += clock.elapsedMicroseconds;
    if (result is! Uint32List) throw StateError('CPU raster refused a selection batch');
    if (capture != null) capture.last['runs'] = _snapshot(result);
    recording.runs.add(result);
    return result;
  }
}

int _record(void Function(ui.Canvas) draw) {
  final watch = Stopwatch()..start();
  final recorder = ui.PictureRecorder();
  try {
    draw(ui.Canvas(recorder));
  } finally {
    recorder.endRecording().dispose();
  }
  return watch.elapsedMicroseconds;
}

class _Recording {
  _Recording(this.capture);

  final List<Map<String, Uint8List>>? capture;
  int paintUs = 0;
  int bridgeUs = 0;
  final runs = <Uint32List>[];

  Map<String, int> get metrics => {
    'paint_us': paintUs,
    'raster_bridge_us': bridgeUs,
    'paint_outside_bridge_us': paintUs - bridgeUs,
    'calls': runs.length,
    'runs': runs.fold<int>(0, (n, batch) => n + batch.length ~/ 4),
    'readback_bytes': runs.fold<int>(0, (n, batch) => n + batch.lengthInBytes),
  };

  Map<String, int> withVertexReplay() {
    final replay = _record((canvas) {
      for (final batch in runs) {
        ScreenInk.drawRuns(canvas, batch, 0, 0, ui.BlendMode.srcOver, 1);
      }
    });
    return {...metrics, 'vertex_replay_us': replay};
  }
}

class _Samples {
  final _groups = <String, Map<String, List<int>>>{};

  void add(String phase, Map<String, int> values) {
    final group = _groups.putIfAbsent(phase, () => {});
    for (final entry in values.entries) {
      group.putIfAbsent(entry.key, () => []).add(entry.value);
    }
  }

  void printPhase(String phase) {
    final group = _groups[phase]!;
    final times = summarizeMicros(group['total_us']!);
    Object? median(String key) => summarizeMicros(group[key]!)['p50_us'];
    int total(String key) => group[key]!.reduce((a, b) => a + b);
    stdout.writeln('CPU selection $phase n=${times['count']} total_p95_us=${times['p95_us']} '
        'p50_us total=${times['p50_us']} input=${median('input_us')} core=${median('core_us')} update=${median('update_us')} '
        'paint=${median('paint_us')} bridge=${median('raster_bridge_us')} outside=${median('paint_outside_bridge_us')} '
        'axis_accepted=${total('axis_accepted')} total_calls=${total('calls')} total_runs=${total('runs')} total_readback_bytes=${total('readback_bytes')}');
  }

  void report() {
    for (final group in _groups.entries) {
      final summary = <String, Object>{'cpu_picture_recording': group.key};
      for (final metric in group.value.entries) {
        final stats = summarizeMicros(metric.value);
        summary['count'] = metric.value.length;
        if (metric.key == 'axis_accepted') summary['axis_accepted_total'] = metric.value.reduce((a, b) => a + b);
        summary[metric.key] = {'p50': stats['p50_us'], 'p95': stats['p95_us']};
      }
      debugPrintSynchronously(jsonEncode(summary));
    }
  }
}
