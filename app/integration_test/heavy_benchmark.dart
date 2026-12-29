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
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/keyboard_shortcuts.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/records.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/screens/compact_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart' show listEquals, mapEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' hide Transform;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show LogicalKeyboardKey, PhysicalKeyboardKey;
import 'package:flutter_test/flutter_test.dart';

import 'heavy_metrics.dart';
import 'heavy_scene.dart';
import 'heavy_site.dart';
import 'heavy_stress.dart';
import 'heavy_visual.dart';
import 'stroke_feeder.dart';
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
  HeavyBenchmark(this.tester, {required this.size, required this.folder, this.log, this.watchPixels = false, this.verifyZoom = false});

  final WidgetTester tester;
  final HeavySize size;
  final Directory folder;
  final IOSink? log;
  final bool watchPixels;
  final bool verifyZoom;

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
    final view = tester.view;
    await _windowAtRest();
    final hz = view.display.refreshRate;
    hardware.addAll({
      'refresh_hz': hz,
      'device_pixel_ratio': view.devicePixelRatio,
      'physical_size': [view.physicalSize.width.round(), view.physicalSize.height.round()],
    });
    _site = await HeavySite.start();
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
          final memory = <List<int>>[];
          final start = _nowUs();
          void sample() => memory.add([_nowUs() - start, ProcessInfo.currentRss]);
          sample();
          final timer = Timer.periodic(const Duration(seconds: 1), (_) => sample());
          try {
            final sustained = amounts == HeavyAmounts.all && name == 'all';
            final result = await canvas.run(amounts, onStress: sustained ? (partial) {
              partial['rss_start_us'] = start;
              partial['rss_us_bytes'] = memory;
              variants[name] = partial;
              onProgress?.call(report);
            } : null);
            if (sustained && !heavyStressComplete(result['stress'] as Map<String, Object?>? ?? {})) {
              problems.add('${space.name} $name: incomplete mixed stress run');
            }
            result['rss_us_bytes'] = memory;
            if (memory.length < 2 || memory.any((row) => row.last <= 0)) problems.add('${space.name} $name: missing RSS samples');
            variants[name] = result;
          } finally {
            timer.cancel();
            await canvas.close();
            sample();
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

class _TimedStore extends FileStore {
  _TimedStore(this.clock, {required super.journalDirectory, required super.onSaveOutcome});

  final int Function() clock;
  final saved = <({int start, int end})>[];

  @override
  Future<void> save() async {
    final start = clock();
    await super.save();
    saved.add((start: start, end: clock()));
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
  late ui.Size _viewport;
  late final HeavyEmbeds _embeds;
  late final _TimedStore _store;
  late VoidCallback _rebuild;
  late ui.Rect _home;
  late ui.Offset _inkFromWebsite;
  var _saves = 0;
  var _pointer = 100;
  var _due = 0;
  var _sampledZooms = 0;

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

  Future<Map<String, Object?>> run(HeavyAmounts amounts, {void Function(Map<String, Object?>)? onStress}) async {
    final opening = Stopwatch()..start();
    await _openCanvas();
    final result = <String, Object?>{'open_ms': opening.elapsedMilliseconds, 'strokes': _strokes};
    final actions = result['actions'] = <String, Object?>{};
    Future<void> measure(String name, Future<List<int>?> Function() act) async =>
        actions[name] = await _measure(name, act);

    await _press(AppShortcuts.pen);
    if (_bench.verifyZoom) {
      _due = _bench._nowUs();
      await _lift(amounts.lifts);
      await _undo(amounts.lifts);
      await _store.flush();
      await _settle('zoom verification');
      await _checkInk(result, 'after_undo');
      final score = HeavyZoomScore();
      await _zoom(HeavyZoomScore.requiredZooms, verification: score);
      result['zoom_pixels'] = score.toJson();
      if (!score.complete) _problem('zoom verification failed: ${score.toJson()}');
      await _goHome();
      await _settle('after zoom verification');
      await _checkInk(result, 'after_zoom');
      return _finish(result);
    }
    late int prior;
    await measure('write', () {
      prior = _store.saved.length;
      return _write(amounts.strokes);
    });
    if (_embeds.website != null) {
      await _store.flush();
      result['video'] = await _videoDuringWrites(prior);
    }
    await measure('pen_lift', () => _lift(amounts.lifts));
    await measure('undo', () => _undo(amounts.undos));
    final middle = _viewport.center(ui.Offset.zero);
    core.zoomAt(x: middle.dx, y: middle.dy, factor: 1.5);
    await measure('pan_slow', () => _pan(amounts.panFrames, 2));
    await measure('pan_fast', () => _pan(amounts.panFrames, 40));
    await measure('zoom', () => _zoom(amounts.zooms));
    result['zoom_attempts'] = amounts.zooms;
    result['zoom_samples'] = _sampledZooms;
    await _goHome();
    await _press(AppShortcuts.select);
    if (!_without.contains(HeavyPart.ink)) {
      final area = partOf(partOf(_home, inkOnly), const ui.Rect.fromLTRB(0.05, 0.1, 0.45, 0.9));
      if (core.selectionCount() != 0) _problem('selection was not empty before selecting ink');
      _due = _bench._nowUs();
      await _drag(area.topLeft, area.bottomRight);
      await _nextFrame();
      if (core.selectionCount() == 0 || _selection?.hasInk != true) {
        _problem('drag_selection rectangle $area did not select ink, bounds=${_selected()}');
      }
      await measure('drag_selection', () => _dragSelected('drag_selection', amounts.drags));
      core.clearSelection();
    }
    for (final (name, ids) in [('drag_image', _embeds.images), ('drag_pdf', _embeds.pdfs)]) {
      if (ids.isEmpty) continue;
      if (core.selectionCount() != 0) _problem('selection was not cleared before $name');
      core.selectEmbeds(ids: [ids.last]);
      _rebuild();
      await _nextFrame();
      if (core.selectionCount() != 1 || !_frame.pinned.any((card) => card.id == ids.last && card.selected)) {
        _problem('$name did not select embed ${ids.last}');
      }
      await measure(name, () => _dragSelected(name, amounts.drags, embed: ids.last));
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
    if (onStress != null) {
      await _stress((sample) {
        result['stress'] = sample;
        onStress(result);
      });
    }
    return _finish(result);
  }

  Future<void> _stress(void Function(Map<String, Object?>) checkpoint) async {
    final evidence = HeavyStressEvidence();
    final site = _bench._site;
    final pending = <({String name, int start, int end, bool changed})>[];
    var word = 0;

    void collect() {
      if (pending.isEmpty) return;
      final video = site.presentations;
      for (final action in pending) {
        bool inside(int at) => at >= action.start && at < action.end;
        final frames = _frames.where((frame) => inside(frame.startUs));
        evidence.record(action.name,
            elapsedUs: action.end - action.start,
            frameUs: frames.map((frame) => frame.endUs - frame.startUs),
            canvasFrames: _looks.where((look) => inside(look.atUs)).length,
            videoFrames: video.where((frame) => inside(frame.atUs)).length,
            changed: action.changed);
      }
      pending.clear();
    }

    site.beginCapture();
    _startWatching();
    try {
      await runHeavyStress(
        nowUs: _bench._nowUs,
        checkpoint: checkpoint,
        evidence: evidence,
        drain: () async {
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          collect();
        },
        cycle: () async {
          _viewport = _tester.view.physicalSize / _tester.view.devicePixelRatio;
          core.home();
          _rebuild();
          await _nextFrame();
          await _press(AppShortcuts.pen);
          _home = homeIn(_space, _viewport, _frame);
          final firstVideo = site.video.length;
          final current = <({String name, int start, int end, bool changed})>[];
          Future<void> measure(String name, Future<bool> Function() act) async {
            final start = _due = _bench._nowUs();
            final changed = await act();
            current.add((name: name, start: start, end: _bench._nowUs(), changed: changed));
          }

          final before = core.debugSessionStats();
          await measure('stroke', () async {
            await _stroke(_word(word++, 24), kind: PointerDeviceKind.stylus);
            await _landed(before.strokeCount.toInt() + 1);
            final after = core.debugSessionStats();
            return after.strokeCount == before.strokeCount + BigInt.one && after.undoLen == before.undoLen + BigInt.one;
          });
          await measure('undo', () async {
            await _press(AppShortcuts.undo);
            await _landed(before.strokeCount.toInt());
            final after = core.debugSessionStats();
            return after.strokeCount == before.strokeCount && after.undoLen == before.undoLen;
          });
          final middle = _viewport.center(ui.Offset.zero);
          core.zoomAt(x: middle.dx, y: middle.dy, factor: 1.5);
          _rebuild();
          await _nextFrame();
          for (final (name, step) in [('pan_slow', 2.0), ('pan_fast', 40.0)]) {
            await measure(name, () async {
              final revision = _frame.viewRevision;
              await _pan(60, step);
              await _nextFrame();
              return revision != null && _frame.viewRevision != null && revision != _frame.viewRevision;
            });
          }
          await measure('zoom', () async {
            await _zoom(10);
            return _sampledZooms == 10;
          });
          collect();
          pending.addAll(current);
          _frames.removeWhere((frame) => frame.startUs < current.first.start);
          _looks.removeWhere((look) => look.atUs < current.first.start);
          _shownAt.clear();
          site.video.removeRange(0, firstVideo);
          site.capture.removeRange(0, firstVideo);
        },
      );
    } finally {
      _watching = false;
    }
    await _goHome();
  }

  Future<Map<String, Object?>> _finish(Map<String, Object?> result) async {
    final texture = _texture;
    result['texture'] = {
      'opened': texture?.opened,
      'failure': texture?.failure,
      'recoveries': texture?.recoveries,
      'motion_reject_reasons': {...?texture?.motionRejectReasons},
    };
    if (texture?.adapter case final adapter?) _bench.hardware['adapter'] = adapter;
    if (_embeds.visual case final id?) {
      await _press(AppShortcuts.select);
      if (_bench.verifyZoom) {
        final cards = _frame.pinned;
        final visual = cards.singleWhere((card) => card.id == id);
        final web = _website(_frame);
        final above = web != null && web.contains(visual.pictureRect.center) &&
            cards.indexOf(visual) > cards.indexWhere((card) => card.id == _embeds.website);
        result['visual_above_website'] = above;
        if (!above) _problem('the visual does not overlap the website from above');
      }
      result['visual_changed'] = await _switchColour(id);
    }
    await _store.flush();
    final strokes = _strokes;
    final order = [for (final card in _frame.pinned) card.id];
    final expected = {..._embeds.images, ..._embeds.pdfs, ?_embeds.website, ?_embeds.visual};
    if (order.length != expected.length || !order.toSet().containsAll(expected)) _problem('missing pinned content before reopen');
    final opened = texture?.opened == true;
    final reserved = core.debugSessionStats().directReservedBytes.toInt();
    await close();
    if (_picture.currentContext != null || texture?.opened == true) _problem('canvas or texture still open after close');
    if (opened && texture != null) {
      var stats = await texture.globalStats();
      for (var i = 0; i < 40 && !heavyGpuReleased(stats); i++) {
        await _nextFrame();
        stats = await texture.globalStats();
      }
      final retained = core.debugSessionStats().directReservedBytes.toInt();
      result['gpu'] = {'direct_reserved_bytes': reserved, 'post_close_reserved_bytes': retained, 'post_close': stats};
      if (!heavyGpuReleased(stats) || retained != 0) _problem('GPU cleanup incomplete or missing');
    }
    core.newCanvas();
    result['post_close_rss_bytes'] = ProcessInfo.currentRss;
    if (await _store.openPath(_store.path!) != CanvasOpenResult.opened) throw StateError('the edited canvas did not reopen');
    goHome(_space, _viewport);
    final reopened = core.frame(width: _viewport.width, height: _viewport.height, frameIntervalUs: BigInt.zero);
    if (strokes != _strokes) _problem('stroke count changed on reopen');
    if (!listEquals(order, [for (final card in reopened.pinned) card.id])) _problem('pinned order changed on reopen');
    if (_embeds.visual case final id?) {
      result['visual_preview_red'] = await _savedVisualIsRed(reopened, id);
      if (result['visual_preview_red'] != true) _problem('reopened visual $id has no valid red preview');
    }
    result['reopened_strokes'] = _strokes;
    if (_bench.verifyZoom) {
      await _mountCanvas(File(_store.path!));
      await _checkInk(result, 'after_reopen');
      await close();
    }
    core.newCanvas();
    return result;
  }

  Future<void> _openCanvas() async {
    _viewport = _tester.view.physicalSize / _tester.view.devicePixelRatio;
    final ink = await _bench._ink(_space, _without);
    final id = await core.openDocument(bytes: ink);
    _bench._site.forget();
    _embeds = await addEmbeds(_space, _bench.size, _viewport,
        folder: _bench.folder.path, site: _bench._site.address, without: _without);
    if (_bench.verifyZoom) {
      final home = goHome(_space, _viewport);
      final frame = core.frame(width: _viewport.width, height: _viewport.height, frameIntervalUs: BigInt.zero);
      final web = _website(frame)!;
      if (_embeds.visual case final visual?) {
        final size = frame.pinned.singleWhere((card) => card.id == visual).pictureRect.size;
        final rect = ui.Rect.fromCenter(center: web.center, width: size.width, height: size.height);
        if (!core.resizePinnedEmbed(id: visual, rect: [rect.left, rect.top, rect.width, rect.height], commit: true)) {
          throw StateError('could not overlap the visual and website');
        }
        core.reorderEmbed(id: visual, step: core.LayerStep.top);
      }
      final center = home.topLeft + ui.Offset(home.width * 0.25, home.height * 0.72);
      _inkFromWebsite = (center - web.topLeft) / web.width;
      core.setTool(tool: core.Tool.draw);
      core.setPenStyle(color: 0xffff00ff, widthPx: 16);
      StrokeFeeder(heavySeed + 1).draw([for (var i = -24; i <= 24; i++) (center.dx + i, center.dy, 1.0)]);
    }
    final file = File('${_bench.folder.path}/heavy.cnvl')..writeAsBytesSync(await core.saveDocument(canvasId: id));
    _store = _TimedStore(_bench._nowUs, journalDirectory: '${_bench.folder.path}/journal', onSaveOutcome: (status) {
      if (status == core.SaveStatus.saved) _saves++;
      if (status != core.SaveStatus.saved) _problem('saving gave ${status.name}');
    });
    if (await _store.openPath(file.path) != CanvasOpenResult.opened) throw StateError('the heavy canvas did not open');
    await _mountCanvas(file);
    if (_embeds.website case final id?) await _playSite(id);
  }

  Future<void> _mountCanvas(File file) async {
    final screen = StatefulBuilder(builder: (context, setState) {
      _rebuild = () => setState(() {});
      return CanvasScreen(
        inkLayer: false,
        autosave: _store.autosave,
        canvasPath: file.path,
        canvasIdHex: 'heavy',
        settings: DeviceSettings(canvasFolder: _bench.folder.path, penPopupShown: true, selectMode: core.SelectMode.rectangle,
            seenHints: const {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
        onUpdateSettings: (next) async => next,
      );
    });
    await _pumpHome(RepaintBoundary(key: _picture, child: screen));
    _open = true;
    SchedulerBinding.instance.addTimingsCallback(_timed);
    await _nextFrame();
    await _goHome();
    await _settle('opening');
  }

  Future<void> _pumpHome(Widget home) => _tester.pumpWidget(MaterialApp(
    debugShowCheckedModeBanner: false,
    theme: CanvelisTheme.light(),
    builder: (_, child) => VelloGlCollector(child: child ?? const SizedBox.shrink()),
    home: home,
  ));

  Future<void> _goHome() async {
    core.home();
    _rebuild();
    await _pause(const Duration(milliseconds: 200));
    _home = homeIn(_space, _viewport, _frame);
  }

  Future<void> close() async {
    if (!_open) return;
    _open = false;
    _watching = false;
    SchedulerBinding.instance.removeTimingsCallback(_timed);
    await _store.flush();
    final texture = _texture;
    await _pumpHome(const SizedBox.shrink());
    await _nextFrame();
    await texture?.flushCloses();
    await Future<void>.delayed(const Duration(milliseconds: 500));
  }

  void _problem(String what) => _bench.problems.add('${_space.name} $_name: $what');

  Future<List<Map<String, Object?>>> _videoDuringWrites(int prior) async {
    final site = _bench._site;
    final writes = _store.saved.skip(prior).toList();
    if (writes.isEmpty) _problem('no successful save for video measurement');
    final scores = <Map<String, Object?>>[];
    const margin = 1000000;
    for (final write in writes) {
      final duration = write.end - write.start;
      final remaining = write.end + margin - _bench._nowUs();
      if (remaining > 0) await Future<void>.delayed(Duration(microseconds: remaining));
      final before = _saves;
      final idleStart = _bench._nowUs();
      final windowUs = duration + 2 * margin;
      await Future<void>.delayed(Duration(microseconds: windowUs + 2000000));
      final controlSaves = _saves - before;
      await Future<void>.delayed(const Duration(milliseconds: 1200));
      final presented = site.presentations;
      final controlStart = heavyControlStart(presented, saveStartUs: write.start, idleStartUs: idleStart, marginUs: margin);
      List<HeavyVideoFrame> window(int from) {
        final samples = <HeavyVideoFrame>[];
        HeavyVideoFrame? previous;
        for (final frame in presented) {
          final atUs = frame.atUs - from;
          final sample = (atUs: atUs, shownUs: frame.shownUs, mediaUs: frame.mediaUs, sequence: frame.sequence);
          if (atUs < 0) {
            previous = sample;
            continue;
          }
          if (samples.isEmpty && previous != null) samples.add(previous);
          samples.add(sample);
          if (atUs > windowUs) break;
        }
        return samples;
      }
      final score = scoreHeavyVideo(
        saving: window(write.start - margin),
        control: controlStart == null ? const [] : window(controlStart),
        startUs: margin,
        endUs: margin + duration,
        windowEndUs: windowUs,
        saves: writes.where((other) => other.end >= write.start - margin && other.start < write.end + margin).length,
        controlSaves: controlSaves,
      );
      score['estimated_presentation_offset_us'] = site.presentationOffsetUs;
      score['window_start_us'] = write.start - margin;
      score['control_window_start_us'] = controlStart;
      final issues = score['problems']! as List<String>;
      if (controlStart == null) issues.add('no matching control phase');
      final captures = {
        'save': site.evidence(write.start - margin, write.end + margin, raw: true),
        'control': site.evidence(controlStart ?? idleStart, (controlStart ?? idleStart) + windowUs, raw: true),
      };
      score['capture'] = captures;
      for (final entry in captures.entries) {
        for (final issue in heavyCaptureIssues(entry.value)) {
          final message = '${entry.key}: $issue';
          if (!issues.contains(message)) issues.add(message);
          score['added_delay_us'] = null;
        }
      }
      score['comparison_verified'] = score['added_delay_us'] != null;
      for (final issue in issues) {
        _problem('write save ${scores.length + 1}: $issue');
      }
      scores.add(score);
    }
    return scores;
  }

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
    _bench._site.beginCapture();
    final video = _bench._site.video;
    final memory = _MemoryPeak();
    _startWatching();
    final start = _due = _bench._nowUs();
    final List<int>? moments;
    final int end, peak;
    try {
      try {
        moments = await act();
        end = _bench._nowUs();
      } finally {
        peak = memory.stop();
      }
      await Future<void>.delayed(const Duration(milliseconds: 1200));
    } finally {
      _watching = false;
    }
    final frames = _frames.where((frame) => frame.buildEndUs >= start && frame.startUs <= end).toList();
    final looks = _looks.where((look) => look.atUs >= start && look.atUs <= end).toList();
    final presented = _bench._site.presentations;
    final visibleVideo = _embeds.website != null && !const {'pan_slow', 'pan_fast', 'zoom'}.contains(name);
    final capture = _bench._site.evidence(start, end);
    if (visibleVideo) {
      for (final issue in {...heavyVideoIssues(presented, start, end), ...heavyCaptureIssues(capture)}) {
        _problem('$name: $issue');
      }
    }
    if (name == 'zoom' && !_without.contains(HeavyPart.ink) && looks.any((look) => look.path == null)) {
      _problem('zoom had a frame with no ink path');
    }
    _bench.log?.writeln(jsonEncode({
      'space': _space.name,
      'variant': _name,
      'action': name,
      'start_us': start,
      'end_us': end,
      'moments_us': ?moments,
      if (_embeds.website != null) 'estimated_presentation_offset_us': _bench._site.presentationOffsetUs,
      if (_embeds.website != null)
        'video_us': [for (final frame in video) [frame.atUs, frame.shownUs, frame.mediaUs, frame.sequence]],
      if (_embeds.website != null) 'video_capture': [for (var i = 0; i < video.length; i++) _bench._site.captureRow(i)],
      'frames_us': [for (final frame in frames) [frame.startUs, frame.buildEndUs, frame.rasterStartUs, frame.endUs]],
      'looks': [
        for (final look in looks) [look.atUs, look.path, look.recorded ?? look.workedOut, look.noInk, look.emptyEmbeds],
      ],
    }));
    return {
      'seconds': (end - start) / 1000000,
      if (_embeds.website != null) 'video_frames': presented.where((frame) => frame.atUs >= start && frame.atUs <= end).length,
      if (_embeds.website != null) 'video_capture': capture,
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

  int _generation = 0;

  void _startWatching() {
    _frames.clear();
    _looks.clear();
    _changes.clear();
    _shownAt.clear();
    _seen = _painter;
    _rejects = {...?_texture?.motionRejectReasons};
    _watching = true;
    final generation = ++_generation;
    void sample(Duration _) {
      if (!_watching || generation != _generation) return;
      SchedulerBinding.instance.addPostFrameCallback(sample);
      _look();
    }
    SchedulerBinding.instance.addPostFrameCallback(sample);
  }

  void _look() {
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
    final physical = switch (activator.trigger) {
      LogicalKeyboardKey.keyP => PhysicalKeyboardKey.keyP,
      LogicalKeyboardKey.keyS => PhysicalKeyboardKey.keyS,
      LogicalKeyboardKey.keyE => PhysicalKeyboardKey.keyE,
      LogicalKeyboardKey.keyZ => PhysicalKeyboardKey.keyZ,
      _ => throw StateError('unsupported heavy shortcut ${shortcut.id}'),
    };
    if (activator.control) {
      await _tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft, physicalKey: PhysicalKeyboardKey.controlLeft);
    }
    try {
      if (!await _tester.sendKeyEvent(activator.trigger, physicalKey: physical)) {
        _problem('canvas did not handle ${shortcut.id}');
      }
    } finally {
      if (activator.control) {
        await _tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft, physicalKey: PhysicalKeyboardKey.controlLeft);
      }
    }
    await _nextFrame();
    if (shortcut == AppShortcuts.undo) return;
    final dock = _tester.widgetList<CanvasDock>(find.bySubtype<CanvasDock>()).singleOrNull ??
        _tester.widgetList<CompactDock>(find.bySubtype<CompactDock>()).singleOrNull?.dock;
    if (dock == null) {
      _problem('could not verify ${shortcut.id} on a unique canvas dock');
      return;
    }
    final expected = shortcut == AppShortcuts.pen ? core.Tool.draw :
        shortcut == AppShortcuts.select ? core.Tool.select : dock.eraserMode.tool;
    if (dock.handSelected || dock.selectedTool != expected) _problem('${shortcut.id} did not activate ${expected.name}');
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
      final history = core.debugSessionStats();
      _changes.add(_bench._nowUs());
      await _press(AppShortcuts.undo);
      await _pause(const Duration(milliseconds: 500));
      final after = core.debugSessionStats();
      if (after.undoLen != history.undoLen - BigInt.one || after.strokeCount != history.strokeCount - BigInt.one) {
        _problem('undo ${i + 1} did not remove one stroke and one history entry');
      }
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
        (embed.kind == core.EmbedKind.web || embed.kind == core.EmbedKind.visual || embed.pdf) && embed.card.outerRect.inflate(8).contains(at));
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

  ui.Rect? _website(core.FrameOut frame) =>
      frame.pinned.where((embed) => embed.id == _embeds.website).singleOrNull?.pictureRect;

  Future<bool?> _captureInk(ui.Rect? web) async {
    final screen = _picture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
    ui.Image? image;
    try {
      image = await screen.toImage();
      final rgba = await image.toByteData();
      if (rgba == null) return null;
      if (web == null || !web.isFinite || web.isEmpty) return false;
      final center = web.topLeft + _inkFromWebsite * web.width;
      return heavyInkVisible(rgba, width: image.width, x: center.dx.floor(), y: center.dy.floor());
    } on Exception catch (error) {
      debugPrint('heavy: ink readback failed: $error');
      return null;
    } finally {
      image?.dispose();
    }
  }

  Future<void> _checkInk(Map<String, Object?> result, String stage) async {
    final ink = await _captureInk(_website(_frame));
    result['ink_$stage'] = ink;
    if (ink != true) _problem('$stage: ${ink == null ? "missing capture" : "missing ink"}');
  }

  Future<List<int>?> _zoom(int times, {HeavyZoomScore? verification}) async {
    late ui.Offset at;
    _sampledZooms = 0;
    for (var i = 0; i < times; i++) {
      final previous = verification == null ? null : _website(_frame);
      if (verification != null) _due = _bench._nowUs();
      final before = _looks.length;
      final zoom = core.zoomGauge().currentLog10;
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
      if (verification != null) {
        await _nextFrame();
        final current = core.zoomGauge().currentLog10;
        final web = _website(_frame);
        final changed = zoom.isFinite && current.isFinite && previous != null && web != null &&
            (inward ? current > zoom && web.width > previous.width : current < zoom && web.width < previous.width);
        final ink = await _captureInk(web);
        verification.record(changed: changed, ink: ink);
        _bench.log?.writeln(jsonEncode({
          'space': _space.name, 'zoom': i + 1, 'before': zoom.isFinite ? zoom : null,
          'after': current.isFinite ? current : null, 'changed': changed, 'ink': ink,
        }));
        continue;
      }
      if (_looks.length > before && zoom != core.zoomGauge().currentLog10) _sampledZooms++;
      if (i % 100 == 99) await _pause(const Duration(milliseconds: 200));
      if (i % 5 == 2) await _lookAtPixels('zooming');
    }
    if (verification == null && _sampledZooms != times) _problem('${times - _sampledZooms} of $times zooms had no canvas sample or zoom change');
    return null;
  }

  Future<void> _drag(ui.Offset from, ui.Offset to) => _stroke([
    for (var i = 0; i <= 30; i++) ui.Offset.lerp(from, to, i / 30)!,
  ], kind: PointerDeviceKind.mouse);

  core.SelectionOut? get _selection => _frame.selection ?? _frame.pages.map((page) => page.selection).nonNulls.firstOrNull;

  ui.Rect? _selected() => switch (_selection) {
    core.SelectionOut(bounds: [final left, final top, final right, final bottom]) => ui.Rect.fromLTRB(left, top, right, bottom),
    _ => null,
  };

  Future<List<int>?> _dragSelected(String action, int times, {int? embed}) async {
    ui.Rect? card() => _frame.pinned.where((e) => e.id == embed && e.selected).singleOrNull?.pictureRect;
    bool selected(ui.Rect? rect) => embed == null
        ? _selection?.hasInk == true
        : rect != null && rect.isFinite && core.selectionCount() == 1;
    final inward = (_selected()?.center.dx ?? 0) > _viewport.width / 2 ? -1.0 : 1.0;
    for (var i = 0; i < times; i++) {
      final label = '$action drag ${i + 1} target=${embed ?? 'ink'}';
      final bounds = _selected();
      final before = embed == null ? null : card();
      if (bounds == null || !bounds.isFinite || !selected(before)) {
        _problem('$label invalid selection, bounds=$bounds card=$before count=${core.selectionCount()}');
        return null;
      }
      var from = bounds.center;
      final by = ui.Offset(_viewport.width * 0.08 * inward, -_viewport.height * 0.08) * (i.isEven ? 1 : -1);
      int? pill;
      if (before != null) {
        final canvas = _tester.renderObject(_canvas);
        final hits = _tester.hitTestOnBinding(from).path.map((entry) => entry.target);
        if (!hits.contains(canvas)) {
          for (final element in find.byType(MetaData).evaluate()) {
            if (element.widget case MetaData(metaData: (#embedPill, int id)) when hits.contains(element.renderObject)) {
              pill = id;
              from = before.bottomCenter.translate(0, -before.height / 6);
              break;
            }
          }
        }
        final top = _frame.pinned.where((e) => e.card.contains(from)).lastOrNull?.id;
        final route = pill == null ? hits : _tester.hitTestOnBinding(from).path.map((entry) => entry.target);
        if (top != embed || !bounds.contains(from) || !route.contains(canvas)) {
          _problem('$label blocked at $from, bounds=$bounds card=$before top=$top centerPill=$pill '
              'hits=${route.map((hit) => hit.runtimeType).toList()}');
          return null;
        }
        if (pill != null) {
          debugPrint('heavy: ${_space.name} $_name $label center=${bounds.center} hit pill=$pill, dragging at $from inside $before');
        }
      }
      await _drag(from, from + by);
      await _pause(const Duration(milliseconds: 500));
      final landed = _selected();
      final after = embed == null ? null : card();
      if (landed == null || !landed.isFinite || (landed.center - bounds.center - by).distance > 2 ||
          !selected(after) || (before != null && after != null && (after.center - before.center - by).distance > 2)) {
        _problem('$label pointer=$from -> ${from + by} centerPill=$pill expected=$by '
            'actual=${landed == null ? null : landed.center - bounds.center} bounds=$bounds -> $landed '
            'card=$before -> $after count=${core.selectionCount()} active=${core.gestureActive()}');
      }
      await _lookAtPixels('dragging');
    }
    return null;
  }

  Future<VisualChecks> _visualReference(core.EmbedFrame card, List<VisualCard> above, List<VisualCard> drawn) async {
    final frame = _frame;
    final cards = frame.pinned;
    final rect = card.pictureRect;
    if (!rect.isFinite || rect.shortestSide < 5 || !(ui.Offset.zero & _viewport).contains(rect.center) ||
        rect.width > _viewport.width || rect.height > _viewport.height) {
      throw StateError('invalid visual reference bounds');
    }
    final source = _pictures;
    if (!source.livePages.contains(card.id)) throw StateError('visual missing from live pages');
    if (_bench.verifyZoom) {
      final web = _website(frame);
      if (web == null || !web.contains(rect.center) ||
          cards.indexWhere((e) => e.id == card.id) <= cards.indexWhere((e) => e.id == _embeds.website)) {
        throw StateError('expected the top visual over the website');
      }
      return visualChecks(rect, (_, _) => visualBlue, (_, _) => visualRed, above: above, shadowReach: cardShadowReach);
    }
    final reference = source.createExportPresenter();
    try {
      reference.embeds.memory.relieve(hidden: true);
      reference.livePages = {...source.livePages};
      final base = ui.PictureRecorder();
      try {
        reference.paintExportScreen(ui.Canvas(base), frame, pixelRatio: 1);
      } finally {
        base.endRecording().dispose();
      }
      if (!reference.leftOver) throw StateError('missing export overlay');

      Future<VisualPixel> crop(ui.Rect area, int? colour) async {
        final x = area.left.floor(), y = area.top.floor();
        final width = area.right.ceil() - x, height = area.bottom.ceil() - y;
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder)..translate(-x.toDouble(), -y.toDouble());
        if (colour != null) {
          canvas
            ..save()
            ..clipRRect(card.card)
            ..drawColor(ui.Color(0xff000000 | (colour >> 8)), ui.BlendMode.src);
          reference.paintOnPage(canvas, cards, card.id);
          canvas.restore();
        }
        reference.paintOver(canvas);
        final picture = recorder.endRecording();
        ui.Image? image;
        try {
          image = await picture.toImage(width, height);
          final bytes = await image.toByteData();
          if (bytes == null) throw StateError('missing reference pixels');
          return (px, py) => bytes.getUint32(((py - y) * width + px - x) * 4);
        } finally {
          image?.dispose();
          picture.dispose();
        }
      }

      if (above.isNotEmpty) {
        for (final embed in cards.where((embed) => above.any((entry) => entry.$1 == embed.id))) {
          debugPrint('heavy: ${_space.name} $_name visual ${card.id} upper=${embed.id} kind=${embed.kind.name} '
              'inkFrom=${embed.inkFrom} liveImage=${source.embeds.has(embed.picture)} exportImage=${reference.embeds.has(embed.picture)}');
        }
      }
      final checks = visualChecks(rect, await crop(rect, visualBlue), await crop(rect, visualRed),
          above: above, shadowReach: cardShadowReach);
      if (needsInkControl(checks)) {
        final area = partOf(_home, inkOnly).deflate(20).intersect(ui.Offset.zero & _viewport);
        if (area.isEmpty) throw StateError('ink control area outside viewport');
        addInkControl(checks, area, await crop(area, null), cards: [
          for (final embed in cards) if (embed.pictureRect.overlaps(area)) (embed.id, embed.card),
          for (final card in drawn) if (card.$2.outerRect.overlaps(area)) card,
        ]);
      }
      return checks;
    } finally {
      reference.dispose();
    }
  }

  Future<bool> _showsVisualColour(ui.Image image, ui.Rect rect, StringBuffer samples, {required bool red}) async {
    samples
      ..clear()
      ..write('image=${image.width}x${image.height}');
    if (rect.shortestSide < 5) {
      samples.write(' too small');
      return false;
    }
    final bytes = await image.toByteData();
    if (bytes == null) {
      samples.write(' missing RGBA');
      return false;
    }
    const offsets = [-0.2, 0.0, 0.2];
    var matched = true;
    for (final dx in offsets) {
      for (final dy in offsets) {
        final x = (rect.center.dx + rect.width * dx).floor();
        final y = (rect.center.dy + rect.height * dy).floor();
        samples.write(' ($x,$y)');
        if (x < 0 || y < 0 || x >= image.width || y >= image.height) {
          samples.write(' outside');
          matched = false;
          continue;
        }
        final at = (y * image.width + x) * 4;
        final rgba = bytes.buffer.asUint8List(bytes.offsetInBytes + at, 4);
        samples.write(' rgba=$rgba');
        if (!matchesVisual(bytes.getUint32(at), red ? visualRed : visualBlue)) {
          matched = false;
          samples.write(' mismatch');
        }
      }
    }
    return matched;
  }

  Future<bool> _savedVisualIsRed(core.FrameOut reopened, int id) async {
    final card = reopened.pinned.where((embed) => embed.id == id).singleOrNull;
    final samples = StringBuffer();
    void trace(String stage) => debugPrint('heavy: ${_space.name} $_name visual $id reopen $stage '
        'kind=${card?.kind.name} damaged=${card?.damaged} asset=${card?.assetId} $samples');
    trace('lookup');
    if (card == null || card.kind != core.EmbedKind.visual || card.damaged) return false;
    final bytes = core.imageAssetBytes(assetId: card.assetId);
    if (bytes == null) {
      trace('missing asset bytes');
      return false;
    }
    ui.Codec? codec;
    ui.Image? image;
    try {
      codec = await ui.instantiateImageCodec(bytes);
      image = (await codec.getNextFrame()).image;
      final bounds = ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble());
      final red = await _showsVisualColour(image, bounds, samples, red: true);
      trace('red=$red');
      return red;
    } on Exception catch (error) {
      trace('decode or readback failed: $error');
      _problem('reading reopened visual $id preview failed: $error');
      return false;
    } finally {
      image?.dispose();
      codec?.dispose();
    }
  }

  Future<bool> _switchColour(int id) async {
    PinnedEmbeds? pinned() => _tester.widgetList<PinnedEmbeds>(find.bySubtype<PinnedEmbeds>()).singleOrNull;
    final visuals = pinned()?.inUse.visuals;
    final samples = StringBuffer();
    final mismatches = <ui.Offset>[];
    late final VisualChecks expected;
    late final ui.Rect blueBounds;
    late final Object bluePage;
    var clicked = false;
    var stage = 'activation';
    var attempts = 0;
    var captures = 0;
    String trace(String event) {
      final card = _frame.pinned.where((embed) => embed.id == id).singleOrNull;
      final page = visuals?.page;
      final picture = page?.picture.value;
      final details = 'visual $id $stage $event active=${visuals?.id} asking=${visuals?.asking} pinned=${visuals?.pinned} '
          'failure=${visuals?.failure} page=${page != null} loading=${page?.loading} '
          'picture=${picture == null ? "none" : "${picture.width}x${picture.height}"} '
          'viewport=${_viewport.width}x${_viewport.height} dpr=${_tester.view.devicePixelRatio} '
          'cardXYWH=${card?.rect} inkFrom=${card?.inkFrom} attempts=$attempts captures=$captures $samples';
      debugPrint('heavy: ${_space.name} $_name $details');
      return details;
    }

    String hits(ui.Offset point) {
      final route = _tester.hitTestOnBinding(point).path.map((entry) => entry.target);
      final pills = [
        for (final element in find.byType(MetaData).evaluate())
          if (element.widget case MetaData(metaData: (#embedPill, int pill)) when route.contains(element.renderObject)) pill,
      ];
      return 'at=${point.dx},${point.dy} page=${pinned()?.presses.pageAt(point)?.id} pills=$pills '
          'canvas=${route.contains(_tester.renderObject(_canvas))} inkPick=${core.inkAboveEmbed(x: point.dx, y: point.dy)}';
    }

    bool failed(String reason) {
      for (final point in mismatches) {
        samples.write(' ${hits(point)}');
      }
      final consequence = clicked
          ? 'live red not established before saving'
          : 'no click sent, a non-red preview is secondary';
      _problem('the visual did not switch colour (${trace(reason)}, $consequence)');
      return false;
    }

    if (visuals == null) return failed('missing unique visual host');
    List<VisualCard> drawnCards() {
      final host = pinned();
      if (host == null) throw StateError('missing pinned cards for visual $id');
      return [
        for (final embed in host.embeds)
          if (host.inUse.shown(embed.id))
            (embed.id, ui.RRect.fromRectAndRadius(pinnedOnPixels(host.inUse.shownRect(embed), _pictures.pixelRatio), embed.card.tlRadius))
          else
            (embed.id, embed.card),
      ];
    }

    List<VisualCard> coveringCards(List<VisualCard> drawn) {
      final projected = [for (final embed in _frame.pinned) (embed.id, embed.card)];
      final above = cardsAboveVisual(projected, id);
      final painted = cardsAboveVisual(drawn, id);
      if (above.isNotEmpty || painted.isNotEmpty) {
        trace('projectedAbove=${visualCardBounds(above)} drawnAbove=${visualCardBounds(painted)} shadowReach=$cardShadowReach');
      }
      return {...above, ...painted}.toList();
    }

    Future<ui.Offset?> shown({required bool red}) async {
      attempts = captures = 0;
      samples.clear();
      mismatches.clear();
      final waited = Stopwatch()..start();
      while (waited.elapsed < const Duration(seconds: 10)) {
        await _pause(const Duration(milliseconds: 100));
        attempts++;
        if (visuals.failure != null || visuals.id != id) return null;
        final page = visuals.page;
        if (page == null || page.picture.value == null) continue;
        final card = _frame.pinned.where((embed) => embed.id == id).singleOrNull;
        if (card == null || card.kind != core.EmbedKind.visual) return null;
        final boundary = find.descendant(of: find.byKey(ObjectKey(page)), matching: find.byType(RepaintBoundary));
        if (boundary.evaluate().isEmpty) continue;
        final isolated = await _tester.renderObject<RenderRepaintBoundary>(boundary).toImage();
        try {
          captures++;
          final bounds = ui.Rect.fromLTWH(0, 0, isolated.width.toDouble(), isolated.height.toDouble());
          final matched = await _showsVisualColour(isolated, bounds, samples, red: red);
          if (matched || captures == 1) trace('isolated=$matched');
          if (!matched) continue;
        } finally {
          isolated.dispose();
        }
        if (!red) {
          stage = 'blue reference';
          blueBounds = card.pictureRect;
          bluePage = page;
          final drawn = drawnCards();
          expected = await _visualReference(card, coveringCards(drawn), drawn);
        }
        stage = red ? 'red composite' : 'blue composite';
        final current = _frame.pinned.where((embed) => embed.id == id).singleOrNull;
        if (current?.pictureRect != blueBounds || card.pictureRect != blueBounds || visuals.page != page || !identical(page, bluePage) ||
            visuals.failure != null || visuals.id != id) {
          return null;
        }
        final drawn = drawnCards();
        final above = coveringCards(drawn);
        for (final (x, y) in expected.keys) {
          requireClearSample(blueBounds.contains(ui.Offset(x + 0.5, y + 0.5)) ? above : drawn, x, y);
        }
        final screen = _picture.currentContext!.findRenderObject()! as RenderRepaintBoundary;
        final image = await screen.toImage();
        try {
          final bytes = await image.toByteData();
          if (bytes == null) throw StateError('missing canvas RGBA');
          int pixel(int x, int y) {
            if (x < 0 || y < 0 || x >= image.width || y >= image.height) throw StateError('outside canvas ($x,$y)');
            return bytes.getUint32((y * image.width + x) * 4);
          }
          samples.clear();
          samples.write('image=${image.width}x${image.height}');
          final host = pinned();
          for (final entry in expected.entries) {
            final (x, y) = entry.key;
            final mismatch = visualMismatch({entry.key: entry.value}, pixel, red: red);
            final point = ui.Offset(x + 0.5, y + 0.5);
            final at = (y * image.width + x) * 4;
            final rgba = bytes.buffer.asUint8List(bytes.offsetInBytes + at, 4);
            samples.write(' ($x,$y) rgba=$rgba');
            if (host != null) {
              final stack = [for (final embed in host.embeds) if (embed.card.contains(point)) embed.id];
              samples.write(' cards=$stack page=${host.presses.pageAt(point)?.id}');
            }
            if (mismatch != null) {
              mismatches.add(point);
              samples.write(' mismatch $mismatch');
            }
          }
          if (_bench.verifyZoom) {
            final web = _website(_frame);
            if (web == null) throw StateError('missing website for zoom ink control');
            final center = web.topLeft + _inkFromWebsite * web.width;
            final ink = heavyInkVisible(bytes, width: image.width, x: center.dx.floor(), y: center.dy.floor());
            samples.write(' zoomInk=$ink at=$center');
            if (!ink) return null;
          }
          if (mismatches.isNotEmpty) return null;
          trace('matched ${expected.length} composite points');
          return card.pictureRect.center;
        } finally {
          image.dispose();
        }
      }
      return null;
    }

    try {
      visuals.use(id);
      trace('use');
      if (visuals.asking) {
        visuals.confirm(id);
        trace('confirm');
      }
      stage = 'blue before click';
      final center = await shown(red: false);
      if (center == null) return failed('not observed');
      stage = 'click';
      samples.clear();
      trace(hits(center));
      _due = _bench._nowUs();
      await _stroke([center], kind: PointerDeviceKind.mouse);
      clicked = true;
      stage = 'red after click';
      if (await shown(red: true) == null) return failed('not observed');
      return true;
    } on StateError catch (error) {
      return failed('$error');
    } on Exception catch (error) {
      return failed('$error');
    } finally {
      stage = 'save preview';
      samples.clear();
      trace('start');
      await visuals.rest();
      trace('end');
    }
  }

  Future<void> _playSite(int id) async {
    final embed = _frame.pinned.where((embed) => embed.id == id).singleOrNull;
    if (embed == null) {
      _problem('could not find the pinned test website $id');
      return;
    }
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
