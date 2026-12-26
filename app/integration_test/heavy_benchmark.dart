import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/file_store.dart';
import 'package:canvelis/canvas/adapters/local_store_io.dart' show useAppDirectories;
import 'package:canvelis/canvas/render/embed_images.dart' show PinnedPicture;
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:canvelis/keyboard_shortcuts.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart' show mapEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Transform;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/scheduler.dart';
import 'package:flutter_test/flutter_test.dart';

import 'heavy_metrics.dart';
import 'heavy_scene.dart';
import 'heavy_site.dart';
import 'vello_benchmark_metrics.dart' show summarizeMicros;

class HeavyAmounts {
  const HeavyAmounts({
    required this.strokes,
    required this.lifts,
    required this.panFrames,
    required this.zooms,
    required this.drags,
    required this.undos,
    required this.erases,
    required this.still,
  });

  static const all = HeavyAmounts(strokes: 50, lifts: 20, panFrames: 600, zooms: 1000, drags: 10, undos: 20, erases: 20, still: Duration(seconds: 30));
  static const compared =
      HeavyAmounts(strokes: 12, lifts: 6, panFrames: 220, zooms: 100, drags: 4, undos: 6, erases: 6, still: Duration(seconds: 3));
  static const check = HeavyAmounts(strokes: 6, lifts: 2, panFrames: 60, zooms: 20, drags: 2, undos: 2, erases: 2, still: Duration(seconds: 1));

  final int strokes;
  final int lifts;
  final int panFrames;
  final int zooms;
  final int drags;
  final int undos;
  final int erases;
  final Duration still;
}

const _tickUs = 16667;

const _fullScenesOnly = bool.fromEnvironment('CANVELIS_HEAVY_FULL_SCENES');

class HeavyBenchmark {
  HeavyBenchmark(this.tester, {required this.size, required this.folder, this.log, this.watchPixels = false});

  final WidgetTester tester;
  final HeavySize size;
  final Directory folder;
  final IOSink? log;
  final bool watchPixels;

  final problems = <String>[];
  final hardware = <String, Object?>{};
  final _inks = <(HeavySpace, bool, bool), Uint8List>{};
  final _nowUs = RunRecords().nowUs;
  late final HeavySite _site;

  Future<Map<String, Object?>> run({
    required HeavyAmounts whole,
    HeavyAmounts? leftOut,
    void Function(Map<String, Object?> soFar)? onProgress,
  }) async {
    if (_fullScenesOnly || Platform.environment['CANVELIS_HEAVY_FULL_SCENES'] == 'true') leftOut = null;
    final spaces = <String, Map<String, Object?>>{};
    final report = {'size': size.toJson(), 'spaces': spaces, 'problems': problems};
    useAppDirectories(data: '${folder.path}/data', cache: '${folder.path}/cache');
    Directory('${folder.path}/cache').createSync(recursive: true);
    _site = await HeavySite.start();
    final view = tester.view;
    await _windowAtRest();
    final hz = view.display.refreshRate;
    hardware.addAll({
      'refresh_hz': hz,
      'device_pixel_ratio': view.devicePixelRatio,
      'physical_size': [view.physicalSize.width.round(), view.physicalSize.height.round()],
    });
    try {
      for (final space in HeavySpace.values) {
        final variants = spaces[space.name] = {};
        for (final (name, without, amounts) in [
          ('all', null, whole),
          if (leftOut != null) ('all_short', null, leftOut),
          if (leftOut != null)
            for (final part in HeavyPart.values) ('no_${part.name}', part, leftOut),
        ]) {
          final canvas = _HeavyCanvas(this, space, name, {?without}, hz > 0 ? (1000000 / hz).round() : 16667);
          try {
            variants[name] = await canvas.run(amounts);
          } finally {
            await canvas.close();
          }
          onProgress?.call(report);
        }
      }
    } finally {
      await _site.close();
    }
    return report;
  }

  Future<void> _windowAtRest() async {
    var size = tester.view.physicalSize;
    for (var calm = 0; calm < 30; calm++) {
      await Future<void>.delayed(const Duration(milliseconds: 100));
      if (tester.view.physicalSize == size) continue;
      size = tester.view.physicalSize;
      calm = 0;
    }
  }

  Future<Uint8List> _ink(HeavySpace space, Set<HeavyPart> without) async {
    final ink = !without.contains(HeavyPart.ink), highlighters = !without.contains(HeavyPart.highlighters);
    return _inks[(space, ink, highlighters)] ??=
        await buildInk(space, size, tester.view.physicalSize / tester.view.devicePixelRatio, ink: ink, highlighters: highlighters);
  }
}

class _HeavyCanvas {
  _HeavyCanvas(this._bench, this._space, this._name, this._without, this._refreshUs);

  final HeavyBenchmark _bench;
  final HeavySpace _space;
  final String _name;
  final Set<HeavyPart> _without;
  final int _refreshUs;

  WidgetTester get _tester => _bench.tester;
  final _picture = GlobalKey();
  final _canvas = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is CanvasPainter);
  late final ui.Size _viewport;
  late final HeavyEmbeds _embeds;
  late final FileStore _store;
  late VoidCallback _rebuild;
  late ui.Rect _home;
  var _saves = 0;
  var _pointer = 100;
  var _due = 0;

  final _frames = <HeavyFrame>[];
  final _looks = <HeavyLook>[];
  final _changes = <int>[];
  final _shownAt = <int>[];
  bool _watching = false;
  bool _open = false;
  CanvasPainter? _seen;
  Map<String, int> _rejects = const {};

  CanvasPainter get _painter => _tester.widget<CustomPaint>(_canvas).painter! as CanvasPainter;
  FlutterPresenter get _pictures => _painter.presenter as FlutterPresenter;
  VelloTexture? get _texture => switch (_pictures.vello) {
    final DirectVelloTiles direct => direct.texture,
    _ => null,
  };
  core.FrameOut get _frame => _painter.frame;

  Future<Map<String, Object?>> run(HeavyAmounts amounts) async {
    final opening = Stopwatch()..start();
    await _openCanvas();
    final result = <String, Object?>{'open_ms': opening.elapsedMilliseconds, 'strokes': _strokes};
    final actions = result['actions'] = <String, Object?>{};
    Future<void> measure(String name, Future<List<int>?> Function() act) async =>
        actions[name] = await _measure(name, act);

    await _press(AppShortcuts.pen);
    await measure('write', () => _write(amounts.strokes));
    await measure('pen_lift', () => _lift(amounts.lifts));
    await measure('undo', () => _undo(amounts.undos));
    final middle = _viewport.center(ui.Offset.zero);
    core.zoomAt(x: middle.dx, y: middle.dy, factor: 1.5);
    await measure('pan_slow', () => _pan(amounts.panFrames, 2));
    await measure('pan_fast', () => _pan(amounts.panFrames, 40));
    await measure('zoom', () => _zoom(amounts.zooms));
    await _goHome();
    await _press(AppShortcuts.select);
    core.setSelectMode(mode: core.SelectMode.rectangle);
    if (!_without.contains(HeavyPart.ink)) {
      final area = partOf(partOf(_home, inkOnly), const ui.Rect.fromLTRB(0.05, 0.1, 0.45, 0.9));
      await _drag(area.topLeft, area.bottomRight);
      await measure('drag_selection', () => _dragSelected(amounts.drags));
      core.clearSelection();
    }
    for (final (name, ids) in [('drag_image', _embeds.images), ('drag_pdf', _embeds.pdfs)]) {
      if (ids.isEmpty) continue;
      core.selectEmbeds(ids: [ids.last]);
      await measure(name, () => _dragSelected(amounts.drags));
      core.clearSelection();
    }
    await _press(AppShortcuts.pen);
    await Future<void>.delayed(const Duration(seconds: 3));
    await measure('still', () async {
      await Future<void>.delayed(amounts.still);
      return null;
    });
    if (!_without.contains(HeavyPart.ink)) {
      await _press(AppShortcuts.eraser);
      await measure('erase', () => _erase(amounts.erases));
    }
    final texture = _texture;
    result['texture'] = {
      'opened': texture?.opened,
      'failure': texture?.failure,
      'recoveries': texture?.recoveries,
      'motion_reject_reasons': {...?texture?.motionRejectReasons},
    };
    if (texture?.adapter case final adapter?) _bench.hardware['adapter'] = adapter;
    return result;
  }

  Future<void> _openCanvas() async {
    _viewport = _tester.view.physicalSize / _tester.view.devicePixelRatio;
    final ink = await _bench._ink(_space, _without);
    final id = await core.openDocument(bytes: ink);
    _bench._site.forget();
    _embeds = await addEmbeds(_space, _bench.size, _viewport,
        folder: _bench.folder.path, site: _bench._site.address, without: _without);
    final file = File('${_bench.folder.path}/heavy.cnvl')..writeAsBytesSync(await core.saveDocument(canvasId: id));
    _store = FileStore(journalDirectory: '${_bench.folder.path}/journal', onSaveOutcome: (status) {
      if (status == core.SaveStatus.saved) _saves++;
      if (status != core.SaveStatus.saved) _problem('saving gave ${status.name}');
    });
    if (await _store.openPath(file.path) != CanvasOpenResult.opened) throw StateError('the heavy canvas did not open');
    final screen = StatefulBuilder(builder: (context, setState) {
      _rebuild = () => setState(() {});
      return CanvasScreen(
        inkLayer: false,
        autosave: _store.autosave,
        canvasPath: file.path,
        canvasIdHex: 'heavy',
        settings: DeviceSettings(canvasFolder: _bench.folder.path, penPopupShown: true,
            seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
        onUpdateSettings: (next) async => next,
      );
    });
    await _tester.pumpWidget(MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: CanvelisTheme.light(),
      home: RepaintBoundary(key: _picture, child: screen),
    ));
    _open = true;
    SchedulerBinding.instance.addTimingsCallback(_timed);
    await _nextFrame();
    await _goHome();
    await _settle('opening');
    if (_embeds.website case final id?) await _playSite(id);
  }

  Future<void> _goHome() async {
    core.home();
    _rebuild();
    await _pause(const Duration(milliseconds: 200));
    _home = homeIn(_space, _viewport, _frame);
  }

  Future<void> close() async {
    if (!_open) return;
    SchedulerBinding.instance.removeTimingsCallback(_timed);
    await _store.flush();
    await _texture?.dispose();
    await _tester.pumpWidget(const SizedBox.shrink());
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }

  void _problem(String what) => _bench.problems.add('${_space.name} $_name: $what');

  void _timed(List<ui.FrameTiming> timings) {
    if (!_watching) return;
    for (final timing in timings) {
      _frames.add((
        startUs: timing.timestampInMicroseconds(ui.FramePhase.buildStart),
        buildEndUs: timing.timestampInMicroseconds(ui.FramePhase.buildFinish),
        rasterStartUs: timing.timestampInMicroseconds(ui.FramePhase.rasterStart),
        endUs: timing.timestampInMicroseconds(ui.FramePhase.rasterFinish),
      ));
    }
  }

  Future<Map<String, Object?>> _measure(String name, Future<List<int>?> Function() act) async {
    _rebuild();
    await _store.flush();
    await _settle(name);
    debugPrint('heavy: ${_space.name} $_name $name');
    final saves = _saves;
    final memory = _MemoryPeak();
    _frames.clear();
    _looks.clear();
    _changes.clear();
    _shownAt.clear();
    _seen = _painter;
    _rejects = {...?_texture?.motionRejectReasons};
    _watching = true;
    SchedulerBinding.instance.addPostFrameCallback(_look);
    final start = _due = _bench._nowUs();
    final moments = await act();
    final end = _bench._nowUs();
    final peak = memory.stop();
    await Future<void>.delayed(const Duration(milliseconds: 1200));
    _watching = false;
    final frames = _frames.where((frame) => frame.buildEndUs >= start && frame.startUs <= end).toList();
    final looks = _looks.where((look) => look.atUs >= start && look.atUs <= end).toList();
    _bench.log?.writeln(jsonEncode({
      'space': _space.name,
      'variant': _name,
      'action': name,
      'start_us': start,
      'end_us': end,
      'moments_us': ?moments,
      'frames_us': [for (final frame in frames) [frame.startUs, frame.buildEndUs, frame.rasterStartUs, frame.endUs]],
      'looks': [
        for (final look in looks) [look.atUs, look.path, look.recorded ?? look.workedOut, look.noInk, look.emptyEmbeds],
      ],
    }));
    return {
      'seconds': (end - start) / 1000000,
      ...scoreHeavyAction(
        frames: frames,
        looks: looks,
        refreshUs: _refreshUs,
        memoryPeakBytes: peak,
        moments: moments ?? const [],
      ),
      'saves': _saves - saves,
      if (_changes.isNotEmpty) 'change_shown': summarizeMicros(_untilShown(frames)),
    };
  }

  void _look(Duration _) {
    if (!_watching) return;
    SchedulerBinding.instance.addPostFrameCallback(_look);
    if (_canvas.evaluate().isEmpty) return;
    final painter = _painter;
    if (identical(painter, _seen)) return;
    _seen = painter;
    final pictures = _pictures;
    if (identical(pictures.screenFrame, painter.frame) && (_texture?.covering != true || _texture!.exactCovering || _texture!.patch != null)) {
      _shownAt.add(_bench._nowUs());
    }
    final frame = pictures.screenFrame ?? painter.frame;
    final hasInk = frame.tiles.isNotEmpty || frame.pages.any((page) => page.tiles.isNotEmpty);
    final path = pictures.lastInkPath;
    final (recorded, workedOut) = path == InkPresentationPath.gpuDirect || !hasInk ? (null, null) : _reason(frame);
    _rejects = {...?_texture?.motionRejectReasons};
    _looks.add((
      atUs: _bench._nowUs(),
      path: hasInk && path != InkPresentationPath.unknown ? path.name : null,
      recorded: recorded,
      workedOut: workedOut,
      noInk: hasInk && path == InkPresentationPath.unknown,
      emptyEmbeds: _emptyEmbeds(frame).length,
    ));
  }

  List<int> _untilShown(List<HeavyFrame> frames) {
    final waits = <int>[];
    for (final change in _changes) {
      final look = _shownAt.where((at) => at >= change).firstOrNull;
      final frame = look == null ? null : frames.where((frame) => frame.startUs <= look).lastOrNull;
      if (frame == null || frame.endUs < change) {
        _problem('a change never reached the screen');
        continue;
      }
      waits.add(frame.endUs - change);
    }
    return waits;
  }

  Iterable<core.EmbedFrame> _emptyEmbeds(core.FrameOut frame) => frame.pinned.where((embed) =>
      (embed.kind == core.EmbedKind.image || embed.pdf) &&
      (ui.Offset.zero & _viewport).overlaps(embed.pictureRect) &&
      !_pictures.embeds.has(embed.picture));

  (String?, String?) _reason(core.FrameOut frame) {
    final texture = _texture;
    if (texture == null) return (null, 'direct_off');
    if (texture.failure case final failure?) return (failure, null);
    if (!texture.opened) return (null, 'texture_not_open');
    if (!texture.covering && !mapEquals(texture.motionRejectReasons, _rejects)) return (texture.lastMotionRejectReason, null);
    if (texture.covering && (frame.activeTransform != null || frame.pages.any((page) => page.activeTransform != null))) return (null, 'live_stroke');
    if (texture.kept != null) return (null, 'new_edge');
    if (frame.selection?.pivot.isNotEmpty ?? false) return (null, 'dragged_ink');
    return (null, texture.eligible ? 'picture_not_ready' : 'not_eligible');
  }

  Future<void> _nextFrame() => SchedulerBinding.instance.endOfFrame.timeout(const Duration(seconds: 5),
      onTimeout: () => throw StateError('no frame came for 5 s, so the window is not being drawn'));

  Future<void> _settle(String before) async {
    await _nextFrame();
    final waited = Stopwatch()..start(), calm = Stopwatch()..start();
    Object? last;
    while (calm.elapsedMilliseconds < 600) {
      if (waited.elapsed > const Duration(seconds: 30)) {
        _problem('the canvas was not at rest before $before');
        return;
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      final pictures = _pictures;
      final now = (pictures.lastInkPath, pictures.composer?.jobs, _texture?.rendered, _texture?.exactCovering);
      final resting = now == last && (pictures.vello?.debugPending ?? 0) == 0 && _emptyEmbeds(_frame).isEmpty;
      last = now;
      if (!resting) calm.reset();
    }
  }

  Duration get _time => Duration(microseconds: _due);

  Future<void> _tick() async {
    _due += _tickUs;
    while (_bench._nowUs() < _due - _tickUs ~/ 2) {
      await _nextFrame();
    }
  }

  Future<void> _pause(Duration time) async {
    await Future<void>.delayed(time);
    await _nextFrame();
    _due = _bench._nowUs();
  }

  void _send(PointerEvent event) => _tester.binding.handlePointerEventForSource(event, source: TestBindingEventSource.test);

  Future<void> _press(KeyboardShortcut shortcut) async {
    final activator = shortcut.keys.first;
    _tester.widgetList<CallbackShortcuts>(find.byType(CallbackShortcuts))
        .firstWhere((widget) => widget.bindings.containsKey(activator)).bindings[activator]!();
    await _nextFrame();
  }

  Future<void> _stroke(List<ui.Offset> points, {required PointerDeviceKind kind, int buttons = kPrimaryButton}) async {
    final pointer = _pointer++;
    final viewId = _tester.view.viewId;
    _send(PointerDownEvent(viewId: viewId, timeStamp: _time, pointer: pointer, kind: kind, position: points.first, buttons: buttons));
    await _tick();
    for (var i = 1; i < points.length; i++) {
      _send(PointerMoveEvent(viewId: viewId, timeStamp: _time, pointer: pointer, kind: kind, position: points[i],
          delta: points[i] - points[i - 1], buttons: buttons));
      await _tick();
    }
    _send(PointerUpEvent(viewId: viewId, timeStamp: _time, pointer: pointer, kind: kind, position: points.last));
  }

  List<ui.Offset> _word(int index, int count) {
    final area = partOf(_home, inkOnly).deflate(20);
    final start = area.topLeft + ui.Offset(index % 8 / 8 * area.width, (index ~/ 8 % 6) / 6 * area.height);
    return [for (var i = 0; i < count; i++) start + ui.Offset(i * area.width / 8 / count, 14.0 * (i % 6 - 3).abs() / 3)];
  }

  int get _strokes => core.debugSessionStats().strokeCount.toInt();

  Future<void> _landed(int expected) async {
    await _nextFrame();
    if (_strokes != expected) _problem('the canvas holds $_strokes strokes, not $expected');
  }

  Future<List<int>?> _write(int strokes) async {
    final saves = _saves, before = _strokes;
    for (var i = 0; i < strokes; i++) {
      await _stroke(_word(i, 24), kind: PointerDeviceKind.stylus);
      for (var gap = 0; gap < 6; gap++) {
        await _tick();
      }
      if (i % 10 == 4) await _pause(const Duration(seconds: 1));
    }
    await _landed(before + strokes);
    if (_saves == saves) _problem('nothing was saved while writing');
    return null;
  }

  Future<List<int>> _lift(int times) async {
    final lifts = <int>[];
    final before = _strokes;
    for (var i = 0; i < times; i++) {
      final word = _word(i * 3, 12);
      await _stroke(word, kind: PointerDeviceKind.stylus);
      lifts.add(_bench._nowUs());
      await _pause(const Duration(milliseconds: 500));
    }
    await _landed(before + times);
    return lifts;
  }

  Future<List<int>> _undo(int times) async {
    final before = _strokes;
    for (var i = 0; i < times; i++) {
      _changes.add(_bench._nowUs());
      await _press(AppShortcuts.undo);
      await _pause(const Duration(milliseconds: 500));
    }
    await _landed(before - times);
    return [..._changes];
  }

  Future<List<int>> _erase(int times) async {
    final starts = <int>[];
    final area = partOf(_home, inkOnly).deflate(20);
    for (var i = 0; i < times; i++) {
      final before = core.debugSessionStats().undoLen;
      final from = area.topLeft + ui.Offset((i % 5 + 0.2) / 5 * area.width, (i ~/ 5 % 4 + 0.2) / 4 * area.height);
      starts.add(_bench._nowUs());
      await _stroke([for (var step = 0; step < 8; step++) from + ui.Offset(step * 6, step * 3)], kind: PointerDeviceKind.stylus);
      _changes.add(_bench._nowUs());
      await _pause(const Duration(milliseconds: 500));
      if (core.debugSessionStats().undoLen == before) _problem('sweep ${i + 1} erased nothing');
    }
    return starts;
  }

  ui.Offset _freePoint(ui.Offset wanted) {
    bool free(ui.Offset at) => !_frame.pinned.any((embed) =>
        (embed.kind == core.EmbedKind.web || embed.pdf) && embed.card(_viewport).outerRect.inflate(8).contains(at));
    return [
      wanted,
      for (var x = 0.15; x < 0.9; x += 0.1)
        for (var y = 0.2; y < 0.8; y += 0.1) ui.Offset(x * _viewport.width, y * _viewport.height),
    ].firstWhere(free, orElse: () => wanted);
  }

  Future<List<int>?> _pan(int frames, double step) async {
    final at = _freePoint(_viewport.center(ui.Offset.zero));
    final pointer = _pointer++;
    final viewId = _tester.view.viewId;
    final turn = (_viewport.shortestSide * 0.3 / step).round().clamp(1, frames ~/ 4);
    _send(PointerPanZoomStartEvent(viewId: viewId, timeStamp: _time, pointer: pointer, position: at));
    var pan = ui.Offset.zero;
    for (var i = 0; i < frames; i++) {
      final away = (i ~/ turn + 1) ~/ 2 % 2 == 0 ? 1.0 : -1.0;
      final by = ui.Offset(step * 0.8, step * 0.6) * away;
      pan += by;
      _send(PointerPanZoomUpdateEvent(viewId: viewId, timeStamp: _time, pointer: pointer, position: at, pan: pan, panDelta: by));
      await _tick();
      if (i % 20 == 10) await _lookAtPixels('panning');
    }
    _send(PointerPanZoomEndEvent(viewId: viewId, timeStamp: _time, pointer: pointer, position: at));
    return null;
  }

  Future<List<int>?> _zoom(int times) async {
    late ui.Offset at;
    for (var i = 0; i < times; i++) {
      final inward = i.isEven;
      if (inward) {
        at = _freePoint(ui.Offset(_viewport.width * (0.3 + i % 5 * 0.1), _viewport.height * (0.35 + i % 3 * 0.1)));
      }
      final pointer = _pointer++;
      final viewId = _tester.view.viewId;
      _send(PointerPanZoomStartEvent(viewId: viewId, timeStamp: _time, pointer: pointer, position: at));
      for (final part in [0.1, 0.2, 0.3]) {
        _send(PointerPanZoomUpdateEvent(viewId: viewId, timeStamp: _time, pointer: pointer, position: at,
            scale: inward ? 1 + part : 1 - part / 1.3));
        await _tick();
      }
      _send(PointerPanZoomEndEvent(viewId: viewId, timeStamp: _time, pointer: pointer, position: at));
      await _tick();
      if (i % 100 == 99) await _pause(const Duration(milliseconds: 200));
      if (i % 5 == 2) await _lookAtPixels('zooming');
    }
    return null;
  }

  Future<void> _drag(ui.Offset from, ui.Offset to) => _stroke([
    for (var i = 0; i <= 30; i++) ui.Offset.lerp(from, to, i / 30)!,
  ], kind: PointerDeviceKind.mouse);

  ui.Rect? _selected() => switch (_frame.selection ?? _frame.pages.map((page) => page.selection).nonNulls.firstOrNull) {
    core.SelectionOut(bounds: [final left, final top, final right, final bottom]) => ui.Rect.fromLTRB(left, top, right, bottom),
    _ => null,
  };

  Future<List<int>?> _dragSelected(int times) async {
    final inward = (_selected()?.center.dx ?? 0) > _viewport.width / 2 ? -1.0 : 1.0;
    for (var i = 0; i < times; i++) {
      final from = _selected()?.center;
      if (from == null) {
        _problem('nothing was selected to drag');
        return null;
      }
      final by = ui.Offset(_viewport.width * 0.08 * inward, -_viewport.height * 0.08) * (i.isEven ? 1 : -1);
      await _drag(from, from + by);
      await _pause(const Duration(milliseconds: 500));
      final landed = _selected()?.center;
      if (landed == null || (landed - from - by).distance > 2) {
        _problem('drag ${i + 1} ended ${landed == null ? 'nowhere' : '${(landed - from).dx.round()}, ${(landed - from).dy.round()} away'}, '
            'not ${by.dx.round()}, ${by.dy.round()} away');
      }
      await _lookAtPixels('dragging');
    }
    return null;
  }

  Future<void> _playSite(int id) async {
    final embed = _frame.pinned.firstWhere((embed) => embed.id == id);
    final rect = embed.pictureRect;
    await _stroke([rect.bottomCenter - ui.Offset(0, rect.height * 0.1)], kind: PointerDeviceKind.mouse);
    final waited = Stopwatch()..start();
    while (!_bench._site.said('playing')) {
      if (waited.elapsed > const Duration(seconds: 20)) {
        _problem('the test video did not play');
        break;
      }
      await Future<void>.delayed(const Duration(milliseconds: 100));
    }
    await _stroke([_freePoint(_viewport.center(ui.Offset.zero))], kind: PointerDeviceKind.mouse, buttons: kMiddleMouseButton);
  }

  Future<void> _lookAtPixels(String when) async {
    if (!_bench.watchPixels || _without.contains(HeavyPart.ink)) return;
    final screen = _picture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    final image = await screen.toImage(pixelRatio: 0.5);
    final pixels = (await image.toByteData())!.buffer.asUint32List();
    final counts = <int, int>{};
    for (var y = image.height ~/ 4; y < image.height * 3 ~/ 4; y++) {
      for (var x = image.width ~/ 4; x < image.width * 3 ~/ 4; x++) {
        counts.update(pixels[y * image.width + x], (count) => count + 1, ifAbsent: () => 1);
      }
    }
    image.dispose();
    if (counts.length < 50) _problem('the screen showed only ${counts.length} colours while $when');
  }
}

class _MemoryPeak {
  _MemoryPeak() : _peak = ProcessInfo.currentRss {
    try {
      File('/proc/self/clear_refs').writeAsStringSync('5');
      _kernel = true;
    } on FileSystemException {
      _timer = Timer.periodic(const Duration(milliseconds: 100), (_) => _sample());
    }
  }

  int _peak;
  bool _kernel = false;
  Timer? _timer;

  void _sample() {
    final now = ProcessInfo.currentRss;
    if (now > _peak) _peak = now;
  }

  int stop() {
    _timer?.cancel();
    if (!_kernel) {
      _sample();
      return _peak;
    }
    final line = File('/proc/self/status').readAsLinesSync().firstWhere((line) => line.startsWith('VmHWM:'));
    return int.parse(line.replaceAll(RegExp('[^0-9]'), '')) * 1024;
  }
}
