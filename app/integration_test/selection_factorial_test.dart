import 'dart:convert';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _cells = [(50000, 5172), (50000, 10419), (100000, 5172), (100000, 10419)];
const _orders = [
  [0, 1, 3, 2],
  [1, 2, 0, 3],
  [2, 3, 1, 0],
  [3, 0, 2, 1],
];
const _interval = 16667;
const _steps = 60;
const _transforms = ['move', 'resize', 'reshape', 'rotate'];
const _center = ui.Offset(720, 450);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('SELECTION_FACTORIAL');
  testWidgets('standalone CPU selection with independent scene and payload counts', (tester) async {
    final order = int.parse(const String.fromEnvironment('SELECTION_FACTORIAL_ORDER', defaultValue: '1'));
    expect(order, inInclusiveRange(1, _orders.length));
    await RustLib.init();
    final reference = <ui.Rect>[];
    for (final cell in _orders[order - 1]) {
      final (load, payload) = _cells[cell];
      await _seed(load, payload);
      final pictures = FlutterPresenter();
      try {
        await _trial(pictures, load, payload, order, reference);
      } finally {
        pictures.dispose();
      }
    }
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 15)));
}

Future<Uint8List> _save() => core.saveDocument(canvasId: Uint8List(16));

Future<void> _seed(int load, int payload) async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1440, height: 900, frameIntervalUs: BigInt.from(_interval));
  core.setTool(tool: core.Tool.draw);
  core.setPenKind(ballpoint: true, dashed: false);
  core.setPenStyle(color: 0xff172533, widthPx: 2);
  core.setSmoothing(strength: 0);
  final duration = BigInt.from(10000);
  void line(int quadrant, double dx, double dy) {
    final sx = quadrant.isEven ? 1.0 : -1.0;
    final sy = quadrant < 2 ? 1.0 : -1.0;
    final x = _center.dx + sx * dx;
    final y = _center.dy + sy * dy;
    core.pointerDown(id: BigInt.one, x: x, y: y, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: x + sx * 6, y: y + sy * 2, tUs: duration);
    core.pointerUp(id: BigInt.one, tUs: duration);
  }

  for (var quadrant = 0; quadrant < 4; quadrant++) {
    for (var slot = quadrant; slot < 10419; slot += 4) {
      final index = slot ~/ 4;
      if (index == 0) {
        line(quadrant, 88, 88);
      } else {
        final shift = slot < payload ? 0.0 : 136.0;
        final position = index * 997 % (53 * 50);
        line(quadrant, 8.0 + shift + (position % 53) * 1.5, 8.0 + (position ~/ 53) * 1.5);
      }
    }
  }
  for (var layer = 0; layer < load ~/ 50000; layer++) {
    final count = layer == 0 ? 50000 - 10419 : 50000;
    final columns = layer == 0 ? 80 : 100;
    final spacing = layer == 0 ? 1.875 : 1.5;
    for (var quadrant = 0; quadrant < 4; quadrant++) {
      for (var slot = quadrant; slot < count; slot += 4) {
        final index = slot ~/ 4;
        line(quadrant, 440.0 - (index % columns) * spacing, 346.0 - (index ~/ columns) * 2.5 - layer);
      }
    }
  }
  await core.openDocument(bytes: await _save());
  expect(core.canUndo(), isFalse);
  expect(core.zoomGauge().currentLog10, 0);
  expect(core.debugSessionStats().strokeCount, BigInt.from(load));
}

typedef _Sample = ({int input, int frame, int update, int paint, int total});

Future<void> _trial(FlutterPresenter pictures, int load, int payload, int order, List<ui.Rect> reference) async {
  final geometry = <ui.Rect>[];
  final interval = BigInt.from(_interval);
  final samples = <String, List<_Sample>>{};
  final clock = Stopwatch()..start();
  core.setTool(tool: core.Tool.select);
  core.setSelectMode(mode: core.SelectMode.rectangle);

  late core.FrameOut out;
  ui.Rect bounds() {
    final [left, top, right, bottom] = out.selection!.bounds;
    return ui.Rect.fromLTRB(left, top, right, bottom);
  }

  void step(String phase, void Function() input) {
    if (clock.elapsed >= const Duration(minutes: 2)) fail('Timed out at $load/$payload/$phase');
    final watch = Stopwatch()..start();
    input();
    final dispatch = watch.elapsedMicroseconds;
    out = core.frame(width: 1440, height: 900, frameIntervalUs: interval);
    final frame = watch.elapsedMicroseconds;
    pictures.update(out);
    final update = watch.elapsedMicroseconds;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..clipRect(const ui.Rect.fromLTWH(0, 0, 1440, 900));
    pictures.paint(canvas, out);
    recorder.endRecording().dispose();
    final total = watch.elapsedMicroseconds;
    expect(pictures.lastInkPathName, 'cpuReadback', reason: phase);
    if (out.selection?.hasInk == true) geometry.add(bounds());
    (samples[phase] ??= []).add((
      input: dispatch, frame: frame - dispatch, update: update - frame, paint: total - update, total: total,
    ));
  }

  step('initial', () {});
  step('box_down', () => core.pointerDown(id: BigInt.one, x: 594, y: 324, tUs: BigInt.zero));
  step('box_move', () => core.pointerMove(id: BigInt.one, x: 846, y: 576, tUs: BigInt.from(4000)));
  step('box', () => core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000)));
  final selected = core.selectionCount();
  expect(selected, payload);
  expect(bounds().center, _center);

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

  drag('move', _center, const ui.Offset(2, 1), (s) => expect(s.moved, orderedEquals([120, 60])));
  drag('resize', bounds().bottomLeft, const ui.Offset(-1, 1), (s) => expect(s.scale, greaterThan(1)),
      corner: core.Corner.size);
  drag('reshape', bounds().bottomRight, const ui.Offset(1, 2), (s) {
    expect(s.stretch!.x, greaterThan(1));
    expect(s.stretch!.y, greaterThan(s.stretch!.x));
  }, corner: core.Corner.shape);
  drag('rotate', rotateHandle(bounds()).center, const ui.Offset(3, 3), (s) => expect(s.angle, greaterThan(0)));

  final transformed = await _save();
  final history = core.debugSessionStats().undoLen;
  const red = 0xFFD93025;
  step('recolor', () => core.restyleSelection(highlighter: false, color: red, merge: false));
  expect(core.selectionCount(), selected);
  expect(core.debugSessionStats().undoLen, history + BigInt.one);
  final colored = await core.previewStrokes(bytes: await _save(), maxPoints: load * 2);
  expect(colored.ok, isTrue);
  expect(colored.strokes, hasLength(load));
  expect(colored.strokes.where((s) => s.color == red), hasLength(selected));
  step('undo', core.undo);
  expect(core.debugSessionStats().undoLen, history);
  expect(core.debugSessionStats().strokeCount, BigInt.from(load));
  expect(listEquals(await _save(), transformed), isTrue, reason: 'Undo must restore every byte');

  expect(core.zoomGauge().currentLog10, 0);
  expect(geometry.length, greaterThanOrEqualTo(1 + _transforms.length * (_steps + 2)));
  if (reference.isEmpty) {
    reference.addAll(geometry);
  } else {
    expect(geometry, orderedEquals(reference), reason: 'Selection bounds must match across all four cells');
  }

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
      'workload': 'selection_factorial_$payload',
      'experiment': 'cpu_grid_${load}_$payload',
      'backend': 'standalone_cpu',
      'measurement': 'input_to_picture_recording_wall_us',
      'load': load,
      'selected': selected,
      'repeat': order,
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
}
