import 'dart:async';

import 'canvas/adapters/failure_log.dart';
import 'settings.dart';

typedef SettingsWriter = Future<void> Function(DeviceSettings next);

class CanvasPrefs {
  CanvasPrefs(this.settings, {required this.highlighting, required this.writers});

  static const brushSaveDelay = Duration(milliseconds: 400);

  DeviceSettings settings;

  final bool Function() highlighting;

  final ({SettingsWriter? enqueue, SettingsWriter? update}) Function() writers;

  Timer? _brushSave;
  Future<void> _saves = Future.value();

  bool get canSave {
    final (:enqueue, :update) = writers();
    return enqueue != null || update != null;
  }

  BrushPresets get brushPresets => highlighting() ? settings.highlighterPresets : settings.penPresets;
  int get brushColor => highlighting() ? settings.highlighterColor : settings.penColor;
  double get brushWidth => highlighting() ? settings.highlighterWidth : settings.penWidth;
  double get smoothing => highlighting() ? settings.highlighterSmoothing : settings.penSmoothing;
  bool get prediction => highlighting() ? settings.highlighterPrediction : settings.penPrediction;

  Future<void> keep(DeviceSettings next) {
    settings = next;
    return persist(next);
  }

  Future<void> persist(DeviceSettings next) {
    final (:enqueue, :update) = writers();
    final writer = enqueue ?? update;
    if (writer == null) return Future.value();
    Future<void> write() async {
      try {
        await writer(next);
      } catch (error, stack) {
        logFailure('Persisting canvas settings failed', error, stack);
      }
    }
    if (enqueue != null) return write();
    return _saves = _saves.then((_) => write());
  }

  void adopt(DeviceSettings incoming) {
    settings = incoming.copyWith(
      penKind: settings.penKind,
      penColor: settings.fountainColor,
      penWidth: settings.fountainWidth,
      ballpointColor: settings.ballpointColor,
      ballpointWidth: settings.ballpointWidth,
      dashedColor: settings.dashedColor,
      dashedWidth: settings.dashedWidth,
      shapeDashed: settings.shapeDashed,
      shapeFill: settings.shapeFill,
      shapeFillOpacity: settings.shapeFillOpacity,
      highlighterHoldToStraighten: settings.highlighterHoldToStraighten,
      textOnce: settings.textOnce,
      eraserOnce: settings.eraserOnce,
      highlighterColor: settings.highlighterColor,
      highlighterWidth: settings.highlighterWidth,
      highlighterOverlap: settings.highlighterOverlap,
      penSmoothing: settings.penSmoothing,
      penPrediction: settings.penPrediction,
      highlighterSmoothing: settings.highlighterSmoothing,
      highlighterPrediction: settings.highlighterPrediction,
      penPalette: settings.penPalette,
      highlighterPalette: settings.highlighterPalette,
      penSizes: settings.penSizes,
      highlighterSizes: settings.highlighterSizes,
      minimapVisible: settings.minimapVisible,
      embedsOverTools: settings.embedsOverTools,
      floatingPaletteVisible: settings.floatingPaletteVisible,
      exportFormat: settings.exportFormat,
      exportRange: settings.exportRange,
      exportDirectory: settings.exportDirectory,
    );
  }

  void setBrush(int color, double width) {
    settings = highlighting()
        ? settings.copyWith(highlighterColor: color, highlighterWidth: width)
        : switch (settings.penKind) {
            PenKind.ballpoint => settings.copyWith(ballpointColor: color, ballpointWidth: width),
            PenKind.dashed => settings.copyWith(dashedColor: color, dashedWidth: width),
            PenKind.fountain => settings.copyWith(penColor: color, penWidth: width),
          };
    _saveBrushesLater();
  }

  void setSmoothing(double value) {
    final clamped = value.clamp(0.0, 1.0);
    settings = highlighting()
        ? settings.copyWith(highlighterSmoothing: clamped)
        : settings.copyWith(penSmoothing: clamped);
    _saveBrushesLater();
  }

  void setPrediction(bool value) {
    settings = highlighting()
        ? settings.copyWith(highlighterPrediction: value)
        : settings.copyWith(penPrediction: value);
    saveBrushes();
  }

  void setOverlap(HighlighterOverlap overlap) {
    settings = settings.copyWith(highlighterOverlap: overlap);
    saveBrushes();
  }

  bool addColor(int color) {
    final palette = _palette();
    if (!palette.contains(color)) {
      if (palette.length >= BrushPresets.savedColorLimit) return false;
      palette.add(color);
    }
    settings = _withPalette(palette);
    setBrush(color, brushWidth);
    saveBrushes();
    return true;
  }

  bool moveColor(int from, int? to) {
    final palette = _palette();
    if (!_move(palette, from, to)) return false;
    settings = _withPalette(palette);
    saveBrushes();
    return true;
  }

  bool moveSize(int from, int? to) {
    final sizes = [...brushPresets.sizes];
    if (!_move(sizes, from, to)) return false;
    _setSizes(sizes);
    return true;
  }

  bool addSize() {
    final sizes = brushPresets.sizes;
    if (sizes.length >= BrushPresets.savedSizeLimit || sizes.contains(brushWidth)) return false;
    _setSizes([...sizes, brushWidth]);
    return true;
  }

  void saveBrushes() {
    _brushSave?.cancel();
    unawaited(persist(settings));
  }

  void saveWaitingBrushes() {
    if (_brushSave?.isActive ?? false) saveBrushes();
  }

  bool hintOpen(String id) => canSave && !settings.seenHints.contains(id);

  bool dismissHint(String id) {
    if (!hintOpen(id)) return false;
    unawaited(keep(settings.copyWith(seenHints: {...settings.seenHints, id})));
    return true;
  }

  Future<void> setCanvasToolPosition(String canvasIdHex, ToolPosition? position) {
    final positions = Map<String, ToolPosition>.from(settings.perCanvasPositions);
    if (position == null) {
      positions.remove(canvasIdHex);
    } else {
      positions[canvasIdHex] = position;
    }
    return keep(settings.copyWith(perCanvasPositions: positions));
  }

  void dispose() => saveWaitingBrushes();

  void _saveBrushesLater() {
    _brushSave?.cancel();
    _brushSave = Timer(brushSaveDelay, saveBrushes);
  }

  List<int> _palette() => [for (final (_, value) in brushPresets.colors) value];

  DeviceSettings _withPalette(List<int> palette) => highlighting()
      ? settings.copyWith(highlighterPalette: palette)
      : settings.copyWith(penPalette: palette);

  void _setSizes(List<double> sizes) {
    settings = highlighting() ? settings.copyWith(highlighterSizes: sizes) : settings.copyWith(penSizes: sizes);
    saveBrushes();
  }

  static bool _move<T>(List<T> items, int from, int? to) {
    if (from < 0 || from >= items.length) return false;
    if (to == null) {
      items.removeAt(from);
      return true;
    }
    if (to < 0 || to >= items.length) return false;
    final item = items[from];
    items[from] = items[to];
    items[to] = item;
    return true;
  }
}
