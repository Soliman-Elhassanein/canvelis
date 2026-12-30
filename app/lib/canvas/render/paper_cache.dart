import 'dart:ui' as ui;

import 'package:flutter/widgets.dart' show WidgetsBinding, WidgetsBindingObserver;

import '../../settings.dart' show PaperPalette;
import '../../src/rust/api.dart' show PaperPattern, PaperSpecOut;
import '../../src/rust/scene.dart' show InfinitePatternFrame;
import 'page_templates.dart' show templateDotDiameter;
import 'paper_painter.dart';
import 'picture_memory.dart';
import 'vello_compose.dart';

class _Reopen with WidgetsBindingObserver {
  _Reopen() {
    WidgetsBinding.instance.addObserver(this);
  }

  final scenes = <Object, VelloScene>{};

  @override
  void didHaveMemoryPressure() => scenes.clear();
}

class PaperCache implements PictureHolder {
  PaperCache(this._memory) {
    _memory.join(this);
  }

  static _Reopen? _reopen;

  final PictureMemory _memory;
  final _entries = <Object, (Object, int)>{};
  final _visibleScenes = <Object>{};
  DotPeriod? _period;
  int _used = 0;
  bool _disposed = false;
  int hits = 0;
  int sceneBuilds = 0;
  int periodBuilds = 0;

  @override
  int get bytes => _used + (_period?.bytes ?? 0);

  int get _budget => _disposed ? 0 : _memory.paperBudget(this);

  void beginFrame() => _visibleScenes.clear();

  Object? _lookup(Object key) {
    final entry = _entries.remove(key);
    if (entry != null) {
      _entries[key] = entry;
      if (entry.$1 is VelloScene) _visibleScenes.add(key);
      hits++;
      return entry.$1;
    }
    final scene = _reopen?.scenes.remove(key);
    if (scene != null) {
      hits++;
      _keepScene(key, scene);
    }
    return scene;
  }

  static int _sizeOf(VelloScene scene) => scene.words.lengthInBytes + scene.values.lengthInBytes +
      scene.points.lengthInBytes + scene.counts.lengthInBytes;

  void _keepScene(Object key, VelloScene scene) {
    assert(scene.images.isEmpty);
    if (_keep(key, scene, _sizeOf(scene))) _visibleScenes.add(key);
  }

  bool _reserved(Object key, bool forPicture) =>
      _visibleScenes.contains(key) || forPicture &&
          _visibleScenes.any((scene) => scene is (Object, double, bool) && scene.$1 == key);

  bool _fitsBesideVisibleScenes(int cost, int budget, {bool forPicture = false}) {
    if (_entries.length < PictureMemory.paperEntries && bytes + cost <= budget) return true;
    var reserved = _period?.bytes ?? 0;
    var count = 0;
    for (final entry in _entries.entries) {
      if (!_reserved(entry.key, forPicture)) continue;
      reserved += entry.value.$2;
      count++;
    }
    return count < PictureMemory.paperEntries && cost + reserved <= budget;
  }

  bool _keep(Object key, Object value, int cost) {
    final budget = _budget;
    if (cost > budget || value is ui.Picture && !_fitsBesideVisibleScenes(cost, budget, forPicture: true)) return false;
    if ((_period?.bytes ?? 0) + cost > budget) _period = null;
    while (_entries.isNotEmpty && (_entries.length >= PictureMemory.paperEntries || bytes + cost > budget)) {
      if (_visibleScenes.length == _entries.length && _entries.length < PictureMemory.paperEntries &&
          _used + cost <= budget) {
        _period = null;
        break;
      }
      final oldest = _entries.keys.firstWhere((key) => !_reserved(key, value is ui.Picture),
          orElse: () => _entries.keys.first);
      _visibleScenes.remove(oldest);
      final (old, size) = _entries.remove(oldest)!;
      _used -= size;
      if (old is ui.Picture) old.dispose();
    }
    _entries[key] = (value, cost);
    _used += cost;
    return true;
  }

  static int _infiniteCost(ui.Size size, PaperSpecOut spec, InfinitePatternFrame? pattern, double? ratio) {
    final custom = spec.pattern == PaperPattern.customPattern;
    final kind = custom ? spec.basePattern : spec.pattern;
    if (kind != PaperPattern.dotted || pattern == null || size.isEmpty || !size.isFinite ||
        pattern.coarseSpacingPx <= 1 || pattern.fineSpacingPx <= .5 || !pattern.fineSpacingPx.isFinite ||
        !pattern.phaseXPx.isFinite || !pattern.phaseYPx.isFinite) {
      return 0;
    }
    final step = pattern.fineSpacingPx;
    int grid(double spacing) =>
        (((size.width + 4) / spacing).ceil() + 1) * (((size.height + 4) / spacing).ceil() + 1);
    final coarse = grid(step * 4);
    final total = grid(step);
    if (total < 64) return 0;
    final fine = showFineDots(pattern.fineAlpha) ? total - coarse : 0;
    if (ratio == null) return (coarse + fine) * 8 + 1024;
    final scale = step / (custom ? spec.spacingMm : 8.0);
    final large = VelloCanvas.dotBytes(paperDotDiameter(scale * 4), ratio);
    final small = fine == 0 ? 0 : VelloCanvas.dotBytes(paperDotDiameter(scale), ratio);
    return coarse * large + fine * small + 1024;
  }

  DotPeriod? _columns(ui.Size size, InfinitePatternFrame pattern) {
    final step = pattern.fineSpacingPx;
    final start = -((pattern.phaseXPx + 2) / step).floor();
    if (_period?.covers(size.width, step, start) == true) return _period;
    _period = null;
    final cost = (((size.width + 4) / step).ceil() + 17) * 16;
    if (cost > PictureMemory.periodLimit || bytes + cost > _budget) return null;
    periodBuilds++;
    return _period = DotPeriod(size.width, step, start - 8);
  }

  static int _noImage(ui.Image image) => throw StateError('Unexpected image in paper geometry');

  VelloScene? record(ui.Size size, double ratio, PaperSpecOut spec, InfinitePatternFrame? pattern) {
    if (!ratio.isFinite || ratio <= 0) return null;
    final cost = _infiniteCost(size, spec, pattern, ratio);
    if (cost == 0 || cost > _budget) return null;
    final key = ((size, spec, pattern), ratio, false);
    if (_lookup(key) case final VelloScene hit) return hit;
    sceneBuilds++;
    final canvas = VelloCanvas(size, ratio, _noImage);
    paintInfinitePaper(canvas, size, spec, pattern, period: _columns(size, pattern!));
    final scene = canvas.finish();
    if (scene != null) _keepScene(key, scene);
    return scene;
  }

  void paintInfinite(ui.Canvas canvas, ui.Size size, PaperSpecOut spec, InfinitePatternFrame? pattern) {
    final cost = canvas is VelloCanvas ? 0 : _infiniteCost(size, spec, pattern, null);
    if (cost == 0 || cost > _budget) {
      paintInfinitePaper(canvas, size, spec, pattern);
      return;
    }
    _picture(canvas, (size, spec, pattern), cost, (target) =>
        paintInfinitePaper(target, size, spec, pattern, period: _columns(size, pattern!)));
  }

  static int _pageCost(ui.Rect page, ui.Rect visible, double scale, PaperSpecOut spec, double? ratio) {
    if (visible.isEmpty || !visible.isFinite || !scale.isFinite || scale <= 0) return 0;
    final spacing = switch (spec.pattern) {
      PaperPattern.dotted => 5.0,
      PaperPattern.customPattern when spec.basePattern == PaperPattern.dotted =>
        spec.spacingMm.clamp(PaperPalette.minSpacingMm, PaperPalette.maxSpacingMm),
      PaperPattern.dotGrid => 3.5,
      PaperPattern.isometricDots || PaperPattern.isometricGrid || PaperPattern.hexagonGrid => 5.0,
      PaperPattern.handwritingPractice => 8.0,
      PaperPattern.polarGrid => 0.0,
      _ => -1.0,
    };
    if (spacing < 0) return 0;
    if (spacing == 0) return 720 << 10;
    final step = spacing * scale;
    final dots = spec.pattern == PaperPattern.dotted || spec.pattern == PaperPattern.customPattern;
    if (step < 1.2 || dots && step <= 1.832) {
      return 0;
    }
    int cells(double span, double pageSpan) {
      final across = (span / step).ceil();
      if (!dots) return across + 4;
      return (across + 2).clamp(0, (pageSpan / step).floor() + 1);
    }
    final count = cells(visible.width, page.width) * cells(visible.height, page.height);
    if (count < 128) return 0;
    final lines = spec.pattern == PaperPattern.isometricGrid || spec.pattern == PaperPattern.hexagonGrid;
    if (lines) return count * 300 + 1024;
    if (spec.pattern == PaperPattern.handwritingPractice) return count * 128 + 1024;
    if (ratio == null) return count * 8 + 1024;
    final diameter = dots
        ? paperDotDiameter(scale, minDiameter: spec.pattern == PaperPattern.customPattern ? 1.4 : 1.2)
        : templateDotDiameter(scale);
    return count * VelloCanvas.dotBytes(diameter, ratio) + 1024;
  }

  void paintPage(ui.Canvas canvas, ui.Size viewport, ui.Rect rect, PaperSpecOut spec,
      double widthMm, double heightMm, {ui.Image? image}) {
    final cull = viewport.isEmpty ? null : ui.Offset.zero & viewport;
    void draw(ui.Canvas target) => paintPagePaper(target, rect, spec, pageWidthMm: widthMm,
        pageHeightMm: heightMm, backgroundImage: image, cullRect: cull);
    if (image != null || cull == null) return draw(canvas);
    final cost = _pageCost(rect, rect.intersect(cull), rect.width / (widthMm > 0 ? widthMm : 210), spec,
        canvas is VelloCanvas ? canvas.pixelRatio : null);
    if (cost == 0 || cost > _budget) return draw(canvas);
    final layout = (viewport, rect, spec, widthMm, heightMm);
    if (canvas is! VelloCanvas) return _picture(canvas, layout, cost, draw);
    if (!canvas.canAppendPaper || canvas.width != (viewport.width * canvas.pixelRatio).ceil() ||
        canvas.height != (viewport.height * canvas.pixelRatio).ceil()) {
      return draw(canvas);
    }
    final key = (layout, canvas.pixelRatio, canvas.completeFrame);
    if (canvas.hasPackedPaper && !_entries.containsKey(key) && !_fitsBesideVisibleScenes(cost, _budget)) {
      return draw(canvas);
    }
    if (_lookup(key) case final VelloScene hit) return canvas.appendPaper(hit);
    sceneBuilds++;
    final recording = VelloCanvas(viewport, canvas.pixelRatio, _noImage, completeFrame: canvas.completeFrame);
    draw(recording);
    final scene = recording.finish();
    if (scene == null) return draw(canvas);
    _keepScene(key, scene);
    canvas.appendPaper(scene);
  }

  void _picture(ui.Canvas canvas, Object key, int cost, void Function(ui.Canvas) draw) {
    if (_lookup(key) case final ui.Picture hit) return canvas.drawPicture(hit);
    if (!_fitsBesideVisibleScenes(cost, _budget, forPicture: true)) return draw(canvas);
    final recorder = ui.PictureRecorder();
    try {
      draw(ui.Canvas(recorder));
    } catch (_) {
      recorder.endRecording().dispose();
      rethrow;
    }
    final picture = recorder.endRecording();
    try {
      canvas.drawPicture(picture);
    } finally {
      if (!_keep(key, picture, picture.approximateBytesUsed)) picture.dispose();
    }
  }

  void clear() {
    _reopen?.scenes.clear();
    _release();
  }

  void _release() {
    for (final (value, _) in _entries.values) {
      if (value is ui.Picture) value.dispose();
    }
    _entries.clear();
    _visibleScenes.clear();
    _period = null;
    _used = 0;
  }

  @override
  void letGo(Kept rank, int bytes) => clear();

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    if (!_memory.hidden) {
      for (final entry in _entries.entries) {
        if (entry.value.$1 case final VelloScene scene) {
          final scenes = (_reopen ??= _Reopen()).scenes;
          scenes.remove(entry.key);
          scenes[entry.key] = scene;
          var total = scenes.values.fold<int>(0, (sum, value) => sum + _sizeOf(value));
          while (scenes.length > PictureMemory.paperEntries || total > PictureMemory.paperLimit) {
            total -= _sizeOf(scenes.remove(scenes.keys.first)!);
          }
        }
      }
    }
    _release();
    _memory.leave(this);
  }
}
