import 'dart:convert';
import 'dart:typed_data' show Uint32List;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

const _counts = {1000: 105, 5000: 513, 10000: 1050, 25000: 2642, 50000: 5172, 100000: 10419};
const _interval = 16667;
const _steps = 60;
const _red = 0xffd93025;
const _load = int.fromEnvironment('SELECTION_LOAD', defaultValue: 100000);

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  const enabled = bool.fromEnvironment('SELECTION_RECOLOR_BREAKDOWN');
  testWidgets('direct texture recolor after selection transforms', (tester) async {
    expect(_counts, contains(_load));
    final probe = _Probe();
    await RustLib.init(handler: probe);
    for (final trial in ['cold', 'visual', 'first_paint']) {
      await _trial(tester, probe, trial: trial);
      await tester.pumpWidget(const SizedBox.shrink());
    }
  }, skip: !enabled, timeout: const Timeout(Duration(minutes: 5)));
}

Future<void> _trial(WidgetTester tester, _Probe probe, {required String trial}) async {
  final visual = trial != 'cold';
  const size = Size(1440, 900);
  final clock = Stopwatch()..start();
  core.loadScene(seed: BigInt.zero, strokes: _load);
  await tester.pumpWidget(appAt(size));
  final pictures = canvasPainter(tester).presenter as FlutterPresenter;
  await tester.pump();
  await tapDockTool(tester, 'Select');
  await tester.pump();
  core.setSelectMode(mode: core.SelectMode.rectangle);
  await settle(tester);
  await pumpUntil(tester, () => pictures.settled(canvasPainter(tester).frame), waitingFor: 'warm selection scene');
  final canvas = tester.getRect(canvasFinder);
  expect(canvas.size, size);
  final texture = (pictures.vello as DirectVelloTiles).texture!;
  final rows = <Map<String, Object?>>[];
  var rejects = Map.of(texture.motionRejectReasons);
  var refused = Map.of(texture.refuseReasons);

  Map<String, int> delta(Map<String, int> now, Map<String, int> before) => {
    for (final entry in now.entries)
      if (entry.value != before[entry.key]) entry.key: entry.value - (before[entry.key] ?? 0),
  };

  void capture(String phase, {int? start, int? dispatched, int? end}) {
    final frame = canvasPainter(tester).frame;
    final patch = texture.patch;
    final rest = frame.rested;
    final changed = frame.changed;
    rows.add({
      'phase': phase,
      'trial': trial,
      'load': _load,
      'requested': RendererPolicy.fromEnvironment().modeName,
      'at_us': end ?? clock.elapsedMicroseconds,
      if (start != null && dispatched != null && end != null) ...{
        'start_us': start,
        'input_us': dispatched - start,
        'pump_us': end - dispatched,
        'total_us': end - start,
        ...probe.summary(),
      },
      'ink': pictures.lastInkPath.name,
      'composition': pictures.lastCompositionPath.name,
      'current_frame': identical(pictures.screenFrame, frame),
      'direct_used': (pictures.vello as DirectVelloTiles).usedInLastPaint,
      'failure': texture.failure,
      'floating_failure': texture.floatingFailure,
      'motion_reject_delta': delta(texture.motionRejectReasons, rejects),
      'refuse_delta': delta(texture.refuseReasons, refused),
      'rested': rest == null ? null : [rest.x, rest.y, rest.xx, rest.xy, rest.yx, rest.yy],
      'changed': changed == null ? null : [changed.left, changed.top, changed.right, changed.bottom, changed.onlyAdded],
      'changed_mesh_tiles': pictures.debugLastChangedMeshTiles,
      'covers': texture.covering,
      'exact': texture.exactCovering,
      'covers_floating': texture.coversFloating,
      'shows_floating': texture.showsFloating,
      'held': texture.holdsScreen,
      'outdated': texture.outdated,
      'patch': patch == null ? null : [patch.left, patch.top, patch.right, patch.bottom],
      ...texture.debugSelectionMotion,
    });
    rejects = Map.of(texture.motionRejectReasons);
    refused = Map.of(texture.refuseReasons);
  }

  capture('warm');
  Future<void> step(String phase, Future<void> Function() input) async {
    final trace = phase.endsWith('_release') || phase == 'box';
    if (trace) {
      capture('before_$phase');
      probe.begin(clock);
    }
    final start = clock.elapsedMicroseconds;
    await input();
    final dispatched = clock.elapsedMicroseconds;
    await tester.pump();
    if (trace) capture(phase, start: start, dispatched: dispatched, end: clock.elapsedMicroseconds);
  }

  Future<TestGesture> start(String phase, Offset at) async {
    late TestGesture gesture;
    await step(phase, () async {
      gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
    });
    return gesture;
  }

  final center = canvas.center;
  final box = await start('box_down', center.translate(-126, -126));
  await step('box_move', () => box.moveTo(center.translate(126, 126)));
  await step('box', box.up);
  final selected = core.selectionCount();
  expect(selected, _counts[_load]);

  core.SelectionOut selection() => canvasPainter(tester).frame.selection!;
  Rect bounds() {
    final [left, top, right, bottom] = selection().bounds;
    return Rect.fromLTRB(left, top, right, bottom).shift(canvas.topLeft);
  }

  Offset corner(String name) => tester.getCenter(find.byKey(ValueKey('selection-$name')));
  Future<Uint8List> save() => core.saveDocument(canvasId: Uint8List(16));
  Future<void> drag(String name, Offset from, Offset delta, void Function(core.SelectionOut) check) async {
    final before = bounds();
    final gesture = await start('${name}_grab', from);
    for (var i = 1; i <= _steps; i++) {
      final target = from + delta * i.toDouble();
      final time = Duration(microseconds: i * _interval);
      await step(i == 1 ? '${name}_first_move' : name, () => gesture.moveTo(target, timeStamp: time));
      final held = selection();
      expect(held.hasInk, isTrue, reason: '$name $i');
      expect(held.pivot, hasLength(2), reason: '$name $i');
      if (name == 'move') expect(held.moved, orderedEquals([2 * i, i]));
    }
    check(selection());
    await step('${name}_release', () => gesture.up(timeStamp: const Duration(microseconds: (_steps + 1) * _interval)));
    expect(core.selectionCount(), selected, reason: name);
    expect(selection().pivot, isEmpty, reason: name);
    expect(bounds(), isNot(before), reason: name);
  }

  await drag('move', center, const Offset(2, 1), (s) => expect(s.moved, orderedEquals([120, 60])));
  await drag('resize', corner('lowerLeft'), const Offset(-1, 1), (s) => expect(s.scale, greaterThan(1)));
  await drag('reshape', corner('lowerRight'), const Offset(1, 2), (s) {
    expect(s.stretch!.x, greaterThan(1));
    expect(s.stretch!.y, greaterThan(s.stretch!.x));
  });
  await drag('rotate', rotateHandle(bounds()).center, const Offset(3, 3), (s) => expect(s.angle, greaterThan(0)));

  Future<int> tap(String phase, String label, String call) async {
    final point = tester.getCenter(find.byTooltip(label));
    final previous = canvasPainter(tester).frame;
    capture('before_$phase');
    probe.begin(clock);
    final start = clock.elapsedMicroseconds;
    await tester.tapAt(point);
    final dispatched = clock.elapsedMicroseconds;
    await tester.pump();
    capture(phase, start: start, dispatched: dispatched, end: clock.elapsedMicroseconds);
    expect(probe._calls[call], 1);
    expect(probe._calls['frame'], isPositive);
    expect(identical(previous, canvasPainter(tester).frame), isFalse);
    expect(rows.last['current_frame'], isTrue);
    expect(rows.last['ink'], isNot('unknown'));
    if (rows.last['ink'] == 'gpuDirect') expect(rows.last['direct_used'], isTrue);
    return start;
  }

  ByteData? firstPaint;
  Rect? repair;
  Future<int> countRed(Rect area, {bool remember = false}) async {
    final ratio = tester.view.devicePixelRatio;
    final pixels = await screenPixels(ratio);
    final prior = firstPaint;
    firstPaint = remember ? pixels : null;
    final width = (size.width * ratio).ceil();
    var red = 0, changed = 0, outside = 0, largest = 0, one = 0, missing = 0;
    if (prior != null) {
      for (var i = 0; i < pixels.lengthInBytes; i += 4) {
        final a = prior.getUint32(i), b = pixels.getUint32(i);
        if (a == b) continue;
        final x = (i ~/ 4) % width, y = (i ~/ 4) ~/ width;
        final at = Offset((x + 0.5) / ratio, (y + 0.5) / ratio);
        if (repair != null && !repair.contains(at)) outside++;
        if (!area.contains(at)) continue;
        changed++;
        final gap = channelGap(a, b);
        if (gap > largest) largest = gap;
        if (gap == 1) one++;
        if (a != 0xd93025ff && b == 0xd93025ff) missing++;
      }
      rows.last.addAll({
        'changed_inside_selection': changed,
        if (repair != null) 'changed_outside_repair': outside,
        'one_level': one,
        'largest_gap': largest,
        'new_exact_red': missing,
      });
    }
    for (var y = (area.top * ratio).ceil(); y < (area.bottom * ratio).floor(); y++) {
      for (var x = (area.left * ratio).ceil(); x < (area.right * ratio).floor(); x++) {
        if (pixels.getUint32(4 * (y * width + x)) == 0xd93025ff) red++;
      }
    }
    return red;
  }

  Future<int> redPixels(String phase, Rect area, int start) async {
    bool current() => texture.exactCovering && !texture.outdated;
    final deadline = clock.elapsed + const Duration(seconds: 20);
    var pumps = 0;
    while (!current() && clock.elapsed < deadline) {
      await tester.pump();
      pumps++;
    }
    expect(current(), isTrue, reason: 'exact direct texture after $phase');
    final exact = clock.elapsedMicroseconds;
    capture('${phase}_exact', end: exact);
    rows.last['to_exact_us'] = exact - start;
    rows.last['extra_pumps'] = pumps;
    final red = await countRed(area);
    rows.last['to_readback_us'] = clock.elapsedMicroseconds - start;
    rows.last['red_pixels'] = red;
    return red;
  }

  try {
    final transformed = await save();
    final history = core.debugSessionStats().undoLen;
    final area = bounds().intersect(canvas).shift(-canvas.topLeft).deflate(16);
    await tapDockTool(tester, 'Pen');
    await tester.pump();
    expect(find.text('Selected pen strokes'), findsOneWidget);
    final recolorStart = await tap('recolor', 'Red', 'restyle_selection');
    if (trial == 'first_paint') {
      repair = texture.patch;
      final first = await countRed(area, remember: true);
      rows.last['first_red_pixels'] = first;
      if (rows.last['patch'] != null) expect(first, isPositive);
    }
    final red = visual ? await redPixels('recolor', area, recolorStart) : null;
    expect(core.selectionCount(), selected);
    expect(core.debugSessionStats().undoLen, history + BigInt.one);
    final colored = await core.previewStrokes(bytes: await save(), maxPoints: _load * 2);
    expect(colored.ok, isTrue);
    expect(colored.strokes, hasLength(_load));
    expect(colored.strokes.where((s) => s.color == _red), hasLength(selected));
    await tapDockTool(tester, 'Pen');
    await tester.pump();
    if (visual) {
      await settle(tester);
      capture('recolor_uncovered');
      final uncovered = await countRed(area);
      rows.last['red_pixels'] = uncovered;
      expect(uncovered, isPositive);
    }
    final undoStart = await tap('undo', 'Undo', 'undo');
    final restored = visual ? await redPixels('undo', area, undoStart) : null;
    expect(core.debugSessionStats().undoLen, history);
    expect(core.debugSessionStats().strokeCount, BigInt.from(_load));
    expect(listEquals(await save(), transformed), isTrue, reason: 'Undo must restore every byte');
    if (red != null) {
      expect(red, isPositive);
      expect(restored, 0);
    }
  } finally {
    for (final row in rows) {
      debugPrintSynchronously('SELECTION_RECOLOR ${jsonEncode(row)}');
    }
  }
}

class _Probe extends BaseHandler {
  final _calls = <String, int>{};
  final _micros = <String, int>{};
  int _bytes = 0;
  Stopwatch? _trialClock;
  final _events = <Map<String, Object>>[];

  @override
  S executeSync<S, E extends Object, W>(SyncTask<S, E, W> task) {
    final name = task.constMeta.debugName;
    final clock = _trialClock;
    if (clock == null || !const {'restyle_selection', 'undo', 'frame', 'vello_screen_runs'}.contains(name)) {
      return super.executeSync(task);
    }
    final start = clock.elapsedMicroseconds;
    final result = super.executeSync(task);
    final elapsed = clock.elapsedMicroseconds - start;
    _events.add({'call': name, 'at_us': start, 'duration_us': elapsed});
    _calls[name] = (_calls[name] ?? 0) + 1;
    _micros[name] = (_micros[name] ?? 0) + elapsed;
    if (result is Uint32List) _bytes += result.lengthInBytes;
    return result;
  }

  void begin(Stopwatch clock) {
    _events.clear();
    _calls.clear();
    _micros.clear();
    _bytes = 0;
    _trialClock = clock;
  }

  Map<String, Object> summary() {
    _trialClock = null;
    return {
      'events': List.of(_events),
      'sync_calls': Map.of(_calls),
      'sync_us': Map.of(_micros),
      'screen_run_bytes': _bytes,
    };
  }
}
