import 'dart:convert';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _levels = [1000, 5000, 10000, 25000, 50000, 100000];
const _interval = 16667;
const _steps = 60;
const _transforms = ['move', 'resize', 'reshape', 'rotate'];

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('SELECTION_CAPACITY');
  testWidgets('standalone CPU selection capacity', (tester) async {
    const schedule = String.fromEnvironment('SELECTION_LOAD');
    final loads = const bool.hasEnvironment('SELECTION_LOAD')
        ? schedule.split(',').map((value) => int.parse(value, radix: 10)).toList()
        : _levels;
    final repeats = int.parse(const String.fromEnvironment('SELECTION_REPEATS', defaultValue: '1'));
    expect(loads.length, inInclusiveRange(1, _levels.length), reason: 'SELECTION_LOAD schedule length');
    expect(loads, everyElement(inInclusiveRange(1000, 100000)), reason: 'SELECTION_LOAD stroke counts');
    expect(loads.toSet(), hasLength(loads.length), reason: 'SELECTION_LOAD must contain unique counts');
    expect(repeats, inInclusiveRange(1, 5));
    await RustLib.init();
    for (final load in loads) {
      int? selected;
      for (var repeat = 1; repeat <= repeats; repeat++) {
        final pictures = FlutterPresenter();
        try {
          selected = await _trial(pictures, load, repeat, selected);
        } finally {
          pictures.dispose();
        }
      }
    }
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 15)));
}

typedef _Sample = ({int input, int frame, int update, int paint, int total});

Future<int> _trial(FlutterPresenter pictures, int load, int repeat, int? previous) async {
  const center = ui.Offset(720, 450);
  final interval = BigInt.from(_interval);
  final samples = <String, List<_Sample>>{};
  final clock = Stopwatch()..start();
  core.loadScene(seed: BigInt.zero, strokes: load);
  core.setTool(tool: core.Tool.select);
  core.setSelectMode(mode: core.SelectMode.rectangle);
  expect(core.debugSessionStats().strokeCount, BigInt.from(load));

  late core.FrameOut out;
  void step(String phase, void Function() input) {
    if (clock.elapsed >= const Duration(minutes: 2)) fail('Timed out at $load/$repeat/$phase');
    final watch = Stopwatch()..start();
    input();
    final dispatch = watch.elapsedMicroseconds;
    out = core.frame(width: 1440, height: 900, frameIntervalUs: interval);
    final frame = watch.elapsedMicroseconds;
    pictures.update(out);
    final update = watch.elapsedMicroseconds;
    final recorder = ui.PictureRecorder();
    pictures.paint(ui.Canvas(recorder), out);
    recorder.endRecording().dispose();
    final total = watch.elapsedMicroseconds;
    expect(pictures.lastInkPathName, 'cpuReadback', reason: phase);
    (samples[phase] ??= []).add((
      input: dispatch, frame: frame - dispatch, update: update - frame, paint: total - update, total: total,
    ));
  }

  step('initial', () {});
  step('box_down', () => core.pointerDown(id: BigInt.one, x: 594, y: 324, tUs: BigInt.zero));
  step('box_move', () => core.pointerMove(id: BigInt.one, x: 846, y: 576, tUs: BigInt.from(4000)));
  step('box', () => core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000)));
  final selected = core.selectionCount();
  expect(selected, inInclusiveRange(1, load - 1));
  if (load == 100000) expect(selected, 10419);
  if (previous != null) expect(selected, previous);

  ui.Rect bounds() {
    final [left, top, right, bottom] = out.selection!.bounds;
    return ui.Rect.fromLTRB(left, top, right, bottom);
  }

  void drag(String name, ui.Offset from, ui.Offset delta, void Function(core.SelectionOut) check,
      {core.Corner? corner}) {
    final before = bounds();
    step('${name}_grab', () {
      if (corner == null) {
        core.pointerDown(id: BigInt.two, x: from.dx, y: from.dy, tUs: BigInt.zero);
      } else {
        core.startPull(id: BigInt.two, x: from.dx, y: from.dy, corner: corner);
      }
    });
    for (var i = 1; i <= _steps; i++) {
      final target = from + delta * i.toDouble();
      final time = BigInt.from(i * _interval);
      step(i == 1 ? '${name}_first_move' : name, () {
        core.pointerMove(id: BigInt.two, x: target.dx, y: target.dy, tUs: time);
      });
      final held = out.selection!;
      expect(held.hasInk, isTrue, reason: '$name $i');
      expect(held.pivot, hasLength(2), reason: '$name $i');
      if (name == 'move') expect(held.moved, orderedEquals([2 * i, i]));
    }
    check(out.selection!);
    step('${name}_release', () => core.pointerUp(id: BigInt.two, tUs: BigInt.from((_steps + 1) * _interval)));
    expect(core.selectionCount(), selected, reason: name);
    expect(out.selection!.pivot, isEmpty, reason: name);
    expect(bounds(), isNot(before), reason: name);
  }

  drag('move', center, const ui.Offset(2, 1), (s) => expect(s.moved, orderedEquals([120, 60])));
  drag('resize', bounds().bottomLeft, const ui.Offset(-1, 1), (s) => expect(s.scale, greaterThan(1)),
      corner: core.Corner.size);
  drag('reshape', bounds().bottomRight, const ui.Offset(1, 2), (s) {
    expect(s.stretch!.x, greaterThan(1));
    expect(s.stretch!.y, greaterThan(s.stretch!.x));
  }, corner: core.Corner.shape);
  drag('rotate', rotateHandle(bounds()).center, const ui.Offset(3, 3), (s) => expect(s.angle, greaterThan(0)));

  Future<Uint8List> save() => core.saveDocument(canvasId: Uint8List(16));
  final transformed = await save();
  final history = core.debugSessionStats().undoLen;
  const red = 0xFFD93025;
  step('recolor', () => core.restyleSelection(highlighter: false, color: red, merge: false));
  expect(core.selectionCount(), selected);
  expect(core.debugSessionStats().undoLen, history + BigInt.one);
  final colored = await core.previewStrokes(bytes: await save(), maxPoints: load * 2);
  expect(colored.ok, isTrue);
  expect(colored.strokes, hasLength(load));
  expect(colored.strokes.where((s) => s.color == red), hasLength(selected));
  step('undo', core.undo);
  expect(core.debugSessionStats().undoLen, history);
  expect(core.debugSessionStats().strokeCount, BigInt.from(load));
  expect(listEquals(await save(), transformed), isTrue, reason: 'Undo must restore every byte');

  final phases = [
    'initial', 'box_down', 'box_move', 'box',
    for (final name in _transforms) ...['${name}_grab', '${name}_first_move', name, '${name}_release'],
    'recolor', 'undo',
  ];
  expect(samples.keys, orderedEquals(phases));
  for (final phase in phases) {
    final frames = samples[phase]!;
    expect(frames, hasLength(_transforms.contains(phase) ? _steps - 1 : 1), reason: phase);
    expect(frames.map((s) => s.total), everyElement(isPositive), reason: phase);
  }
  for (final MapEntry(:key, :value) in samples.entries) {
    final row = jsonEncode({
      'workload': 'selection',
      'backend': 'standalone_cpu',
      'measurement': 'input_to_picture_recording_wall_us',
      'load': load,
      'selected': selected,
      'repeat': repeat,
      'phase': key,
      'budget_us': switch (key) {
        'box' => 100000,
        'recolor' => 200000,
        _ => _interval,
      },
      'samples_us': [for (final s in value) s.total],
      'input_us': [for (final s in value) s.input],
      'core_frame_us': [for (final s in value) s.frame],
      'update_us': [for (final s in value) s.update],
      'paint_record_us': [for (final s in value) s.paint],
    });
    debugPrintSynchronously('CAPACITY $row');
  }
  return selected;
}
