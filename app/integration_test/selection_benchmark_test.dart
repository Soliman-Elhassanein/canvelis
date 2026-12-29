import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/retained_ink.dart' show SelectionPlacement, selectionDark;
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart' show VelloInk;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';
import 'vello_parity.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  testWidgets('selecting 10000 of 100000 strokes stays within budget', (tester) async {
    const w = 1440.0, h = 900.0;
    final interval = BigInt.from(16_667);
    final pictures = FlutterPresenter();
    addTearDown(pictures.dispose);
    core.loadScene(seed: BigInt.zero, strokes: 100000);
    core.setTool(tool: core.Tool.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);
    void frame() {
      final out = core.frame(width: w, height: h, frameIntervalUs: interval);
      pictures.update(out);
      final recorder = ui.PictureRecorder();
      pictures.paint(ui.Canvas(recorder), out);
      recorder.endRecording().dispose();
    }

    int us(String name, void Function() run, [_Samples? samples]) {
      final watch = Stopwatch()..start();
      run();
      final input = watch.elapsedMicroseconds;
      frame();
      final total = watch.elapsedMicroseconds;
      final times = samples ?? _Samples();
      times.add(input, total, pictures);
      if (samples == null) times.report('standalone CPU $name');
      return total;
    }

    frame();
    const l = w / 2 - 126, t = h / 2 - 126, r = w / 2 + 126, b = h / 2 + 126;
    core.pointerDown(id: BigInt.one, x: l, y: t, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: r, y: b, tUs: BigInt.from(4000));
    final box = us('box', () {
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000));
    });
    final count = core.selectionCount();
    expect(count, inInclusiveRange(8000, 12000));
    expect(count, 10419);

    List<int> drag(String name, double x0, double y0, double Function(int) dx, double Function(int) dy, {core.Corner? corner}) {
      final times = <int>[];
      final samples = _Samples();
      corner == null
          ? core.pointerDown(id: BigInt.two, x: x0, y: y0, tUs: BigInt.zero)
          : core.startPull(id: BigInt.two, x: x0, y: y0, corner: corner);
      for (var i = 1; i <= 60; i++) {
        times.add(us(name, () {
          core.pointerMove(id: BigInt.two, x: x0 + dx(i), y: y0 + dy(i), tUs: BigInt.from(i * 16_667));
        }, samples));
      }
      times.add(us('$name drop', () {
        core.pointerUp(id: BigInt.two, tUs: BigInt.from(61 * 16_667));
      }));
      samples.report('standalone CPU $name');
      expect(core.selectionCount(), count);
      return times;
    }

    final move = drag('move', w / 2, h / 2, (i) => i * 2.0, (i) => i.toDouble());
    var bounds = core.frame(width: w, height: h, frameIntervalUs: interval).selection!.bounds;
    final resize = drag('resize', bounds[0], bounds[3], (i) => -i * 1.0, (i) => i * 1.0, corner: core.Corner.size);
    bounds = core.frame(width: w, height: h, frameIntervalUs: interval).selection!.bounds;
    final reshape = drag('reshape', bounds[2], bounds[3], (i) => i * 1.0, (i) => i * 2.0, corner: core.Corner.shape);
    bounds = core.frame(width: w, height: h, frameIntervalUs: interval).selection!.bounds;
    final rotate = drag('rotate', (bounds[0] + bounds[2]) / 2, bounds[1] - selectionRotateHandle,
      (i) => i * 3.0, (i) => i * 3.0);
    final recolor = us('recolor', () {
      core.restyleSelection(highlighter: false, color: 0xFFD93025, merge: false);
    });
    int median(List<int> v) => (v.toList()..sort())[v.length ~/ 2];
    int worst(List<int> v) => v.reduce((a, b) => a > b ? a : b);
    debugPrint('Selection benchmark selected=$count box=${box ~/ 1000} ms '
      'move median=${median(move) ~/ 1000} ms worst=${worst(move) ~/ 1000} ms '
      'resize median=${median(resize) ~/ 1000} ms worst=${worst(resize) ~/ 1000} ms '
      'reshape median=${median(reshape) ~/ 1000} ms worst=${worst(reshape) ~/ 1000} ms '
      'rotate median=${median(rotate) ~/ 1000} ms worst=${worst(rotate) ~/ 1000} ms '
      'recolor=${recolor ~/ 1000} ms; first/last frame move ${move.first ~/ 1000}/${move.last ~/ 1000} '
      'resize ${resize.first ~/ 1000}/${resize.last ~/ 1000} rotate ${rotate.first ~/ 1000}/${rotate.last ~/ 1000} ms');
    expect(box, lessThan(100000));
    expect(median(move), lessThan(16667));
    expect(median(resize), lessThan(16667));
    expect(median(rotate), lessThan(16667));
    expect(recolor, lessThan(200000));
  });

  testWidgets('application selects 10419 of 100000 strokes within budget', (tester) async {
    const size = Size(1440, 900);
    core.loadScene(seed: BigInt.zero, strokes: 100000);
    await tester.pumpWidget(appAt(size));
    await tester.pump();
    await tapDockTool(tester, 'Select');
    await tester.pump();
    core.setSelectMode(mode: core.SelectMode.rectangle);
    await settle(tester);
    final pictures = canvasPainter(tester).presenter as FlutterPresenter;
    await pumpUntil(tester, () => pictures.settled(canvasPainter(tester).frame), waitingFor: 'warm selection scene');
    final canvas = tester.getRect(canvasFinder);
    final surface = ui.PlatformDispatcher.instance.view(id: tester.view.viewId)!.physicalSize;
    expect(tester.view.physicalSize, surface, reason: 'Keep the Flutter view at the native compositor size');
    expect(canvas.size, size, reason: 'Keep the selection fixture at its logical size');
    final center = canvas.center;
    expect(core.debugSessionStats().strokeCount, BigInt.from(100000));
    debugPrint('Selection application warm path=${_path(pictures)} center=$center '
        'physical=${surface.width}x${surface.height} dpr=${tester.view.devicePixelRatio} '
        'canvas=${canvas.width}x${canvas.height}');
    final trace = _SelectionTrace();
    addTearDown(trace.report);
    trace.capture('warm', 0, pictures, canvasPainter(tester).frame);

    Future<int> step(String name, Future<void> Function() input, {_Samples? samples}) async {
      final watch = Stopwatch()..start();
      await input();
      final dispatch = watch.elapsedMicroseconds;
      await tester.pump();
      final total = watch.elapsedMicroseconds;
      final times = samples ?? _Samples();
      times.add(dispatch, total, pictures);
      trace.capture(name, times._total.length, pictures, canvasPainter(tester).frame);
      if (samples == null) times.report('application $name');
      return total;
    }

    Future<TestGesture> start(String name, Offset at) async {
      late TestGesture gesture;
      await step('$name down', () async {
        gesture = await tester.startGesture(at, kind: PointerDeviceKind.mouse);
      });
      return gesture;
    }

    final boxGesture = await start('box', center.translate(-126, -126));
    await step('box move', () => boxGesture.moveTo(center.translate(126, 126)));
    final box = await step('box up', boxGesture.up);
    debugPrint('Selection application selected=${core.selectionCount()}');
    expect(core.selectionCount(), 10419);
    core.SelectionOut selection() => canvasPainter(tester).frame.selection!;
    Rect bounds() {
      final [left, top, right, bottom] = selection().bounds;
      return Rect.fromLTRB(left, top, right, bottom).shift(canvas.topLeft);
    }

    Offset corner(String name) => tester.getCenter(find.byKey(ValueKey('selection-$name')));
    final medians = <String, num>{};
    Future<void> drag(String name, Offset from, Offset delta, void Function(core.SelectionOut) check) async {
      final before = bounds();
      final gesture = await start(name, from);
      final samples = _Samples();
      for (var i = 1; i <= 60; i++) {
        final target = from + delta * i.toDouble();
        await step(name, () => gesture.moveTo(target, timeStamp: Duration(microseconds: i * 16667)), samples: samples);
      }
      medians[name] = samples.report('application $name');
      final held = selection();
      expect(held.pivot, hasLength(2), reason: name);
      check(held);
      await step('$name drop', () => gesture.up(timeStamp: const Duration(microseconds: 61 * 16667)));
      expect(core.selectionCount(), 10419, reason: name);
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

    Future<Uint8List> save() => core.saveDocument(canvasId: Uint8List(16));
    final transformed = await save();
    final history = core.debugSessionStats().undoLen;
    final beforeCancel = bounds();
    final cancel = await start('cancel', beforeCancel.center);
    await step('cancel move', () => cancel.moveBy(const Offset(20, 10)));
    expect(selection().moved, orderedEquals([20, 10]));
    await step('cancel', cancel.cancel);
    expect(selection().pivot, isEmpty);
    expect(core.selectionCount(), 10419);
    final afterCancel = bounds();
    final afterCancelHistory = core.debugSessionStats().undoLen;
    final beforeRecolor = await save();

    await tapDockTool(tester, 'Pen');
    await tester.pump();
    expect(find.text('Selected pen strokes'), findsOneWidget);
    final red = tester.getCenter(find.byTooltip('Red'));
    final recolor = await step('recolor', () => tester.tapAt(red));
    expect(core.selectionCount(), 10419);
    final colored = await core.previewStrokes(bytes: await save(), maxPoints: 200000);
    expect(colored.strokes.where((s) => s.color == 0xFFD93025), hasLength(10419));
    await tapDockTool(tester, 'Pen');
    await tester.pump();
    final undo = tester.getCenter(find.byTooltip('Undo'));
    await step('undo', () => tester.tapAt(undo));
    expect(core.debugSessionStats().undoLen, afterCancelHistory);
    expect(await save(), beforeRecolor);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(afterCancel, beforeCancel, reason: 'cancel restores the selection');
    expect(afterCancelHistory, history, reason: 'cancel leaves undo history unchanged');
    expect(beforeRecolor, transformed, reason: 'cancel leaves ink unchanged');
    expect(box, lessThanOrEqualTo(105000));
    for (final entry in medians.entries) {
      expect(entry.value, lessThanOrEqualTo(17500.35), reason: entry.key);
    }
    expect(recolor, lessThanOrEqualTo(210000));
  });
}

String _path(FlutterPresenter pictures) =>
    '${pictures.lastInkPath.name}/${pictures.lastCompositionPath.name}';

class _SelectionTrace {
  final _lines = <int, String>{};
  int? _busyTarget;
  final _stats = <Future<String>>[];
  final _refusals = <String, int>{};
  final _motion = <String, int>{};
  var _index = 0;
  String? _previous;
  Record? _state;
  void Function()? _inspectMesh;

  Map<String, int> _changes(Map<String, int> counts, Map<String, int> previous) {
    final changes = <String, int>{};
    for (final MapEntry(:key, :value) in counts.entries) {
      final delta = value - (previous[key] ?? 0);
      if (delta != 0) changes[key] = delta;
      previous[key] = value;
    }
    return changes;
  }

  void capture(String name, int step, FlutterPresenter pictures, core.FrameOut frame) {
    final tiles = pictures.vello;
    final texture = tiles is DirectVelloTiles ? tiles.texture : null;
    if (texture == null) {
      if (_index == 0 || _state != null) {
        _lines[_index++] = '$name step=$step path=${_path(pictures)} no direct texture';
        _state = null;
        _previous = null;
        _refusals.clear();
        _motion.clear();
      }
      return;
    }
    final lane = texture.debugFloating;
    if (lane.busy == 0) _busyTarget = null;
    if (lane.target case final target? when lane.busy > 0 && lane.used == true && _busyTarget != target) {
      _busyTarget = target;
      _stats.add(texture.floatingStats().then(
        (stats) => '$name step=$step target=$target bound=${lane.bound} native=$stats',
        onError: (Object error) => '$name step=$step target=$target stats failed $error',
      ));
    }
    final refused = _changes(texture.refuseReasons, _refusals);
    final motion = _changes(texture.motionRejectReasons, _motion);
    var coordinate = '';
    if (refused.containsKey('extreme_zoom') || refused.containsKey('extreme_offset')) {
      for (final tile in frame.tiles) {
        final scale = tile.transform.scale * pictures.pixelRatio;
        final dx = tile.transform.translateX * pictures.pixelRatio;
        final dy = tile.transform.translateY * pictures.pixelRatio;
        if (scale > 0 && scale < 1e6 && dx.abs() < 1e7 && dy.abs() < 1e7) continue;
        coordinate = ' tile=${tile.id} deviceScale=$scale deviceOffset=$dx,$dy';
        break;
      }
    }
    final view = (Offset.zero & texture.viewport).deflate(2);
    final s = frame.selection;
    if (!texture.eligible && _inspectMesh == null && s != null && s.mesh != null) {
      final mesh = s.mesh!;
      final styles = s.styles;
      final dark = selectionDark(frame);
      final overlap = pictures.overlap;
      _inspectMesh = () {
        final pieces = VelloInk.split(mesh, styles);
        for (final (index, (piece, runs)) in pieces.indexed) {
          if (runs == null || runs.isEmpty) {
            debugPrintSynchronously('Selection direct replay $name step=$step piece=$index reason=no_styles');
            return;
          }
          final ink = VelloInk.of(piece, runs, overlap: overlap, darkPaper: dark, frame: true);
          final String reason;
          if (ink == null) {
            reason = 'not_drawable';
          } else if (runs.any((run) => run.color >>> 24 != 0xff)) {
            reason = 'translucent_color';
          } else if (ink.points.length > VelloInk.maxFloats || ink.layers.length > 1024) {
            reason = 'not_drawable';
          } else if (ink.colors.length > 1024) {
            reason = 'too_many_runs';
          } else {
            continue;
          }
          debugPrintSynchronously('Selection direct replay $name step=$step piece=$index/${pieces.length} '
              'reason=$reason floats=${ink?.points.length} layers=${ink?.layers.length} runs=${ink?.colors.length}');
          return;
        }
        debugPrintSynchronously('Selection direct replay $name step=$step pieces=${pieces.length} passed style and size checks');
      };
    }
    Rect? box;
    if (s != null && s.bounds.length == 4 && s.pivot.length == 2 && s.moved.length == 2) {
      final (x, y, xx, xy, yx, yy) = s.geometryPose;
      final [left, top, right, bottom] = s.bounds;
      final local = Rect.fromLTRB((left - x) / s.scale, (top - y) / s.scale,
          (right - x) / s.scale, (bottom - y) / s.scale);
      box = MatrixUtils.transformRect(Matrix4(xx, yx, 0, 0, xy, yy, 0, 0, 0, 0, 1, 0, x, y, 0, 1), local);
    }
    final fits = box == null ? null : !box.isEmpty && box.width <= view.width && box.height <= view.height;
    final inside = box == null ? null : box.left >= view.left && box.right <= view.right &&
        box.top >= view.top && box.bottom <= view.bottom;
    final sx = (s?.scale ?? 1.0) * (s?.stretch?.x ?? 1.0);
    final sy = (s?.scale ?? 1.0) * (s?.stretch?.y ?? 1.0);
    final withinGrabScale = sx > 0.8 && sx < 1.25 && sy > 0.8 && sy < 1.25;
    final path = _path(pictures);
    final state = (name, path, texture.opened, texture.orderAllows, texture.eligible, texture.covering,
        texture.coversFloating, texture.showsFloating, texture.failure, texture.floatingFailure,
        lane.target, lane.bound, lane.used, lane.busy > 0, lane.regrabbed,
        fits, inside, withinGrabScale, refused.keys.join(','), motion.keys.join(','));
    final line = '$name step=$step path=$path open=${texture.opened} order=${texture.orderAllows} '
        'eligible=${texture.eligible} main=${texture.covering} float=${texture.coversFloating} '
        'shownFloat=${texture.showsFloating} exactFloat=${texture.floatingExact} '
        'renders=${texture.rendered}/${texture.floatingRendered} late=${texture.lateFrames} '
        'target=${lane.target} generation=${lane.generation} bound=${lane.bound} used=${lane.used} '
        'busy=${lane.busy} regrabbed=${lane.regrabbed} '
        'failure=${texture.failure}/${texture.floatingFailure} refuseDelta=$refused motionDelta=$motion '
        'view=${frame.viewRevision} tiles=${frame.tiles.length} changed=${pictures.debugLastChangedMeshTiles} '
        'lifted=${s?.lifted?.length} floats=${s?.mesh?.outlinePoints.length} contours=${s?.mesh?.outlineCounts.length} '
        'bounds=${s?.bounds} pivot=${s?.pivot} moved=${s?.moved} angle=${s?.angle} scale=${s?.scale} '
        'stretch=${s?.stretch?.x}/${s?.stretch?.y} grabScaleInRange=$withinGrabScale '
        'box=${box?.left},${box?.top},${box?.width},${box?.height} fits=$fits inside=$inside '
        'limit=${view.width}x${view.height} ratio=${pictures.pixelRatio}$coordinate';
    if (state != _state || step == 60) {
      if (_previous case final previous?) _lines[_index - 1] = previous;
      _lines[_index] = line;
    }
    _previous = line;
    _state = state;
    _index++;
  }

  Future<void> report() async {
    debugPrintSynchronously('Selection direct limits tiles<=${VelloTexture.maxTiles} floating floats per piece<=${VelloInk.maxFloats} '
        'floating runs per piece<=1024 0<deviceScale<1e6 abs(deviceOffset)<1e7 finite angle '
        'device size rounding tolerance=1e-6 floating margin=2 '
        'placement relative to shown texture requires both scales in (0.8,1.25) '
        'grabScaleInRange uses gesture start as reference');
    for (final line in _lines.values) {
      debugPrintSynchronously('Selection direct $line');
    }
    for (final stats in await Future.wait(_stats)) {
      debugPrintSynchronously('Selection direct $stats');
    }
    _inspectMesh?.call();
  }
}

class _Samples {
  final _total = <int>[];
  final _input = <int>[];
  final _frame = <int>[];
  final _paths = <String, int>{};

  void add(int input, int total, FlutterPresenter pictures) {
    _input.add(input);
    _frame.add(total - input);
    _total.add(total);
    _paths.update(_path(pictures), (n) => n + 1, ifAbsent: () => 1);
  }

  num report(String name) {
    num median(List<int> times) {
      final sorted = times.toList()..sort();
      final mid = sorted.length ~/ 2;
      return sorted.length.isOdd ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2;
    }

    String summary(List<int> times) => times.length == 1 ? '${times.single}' :
        '${times.first}/${times.last}/${median(times)}/${times.reduce((a, b) => a > b ? a : b)}';
    final columns = _total.length == 1 ? 'us' : 'first/last/median/worst us';
    debugPrint('Selection $name paths=$_paths $columns total=${summary(_total)} '
        'input=${summary(_input)} frame=${summary(_frame)}');
    return median(_total);
  }
}
