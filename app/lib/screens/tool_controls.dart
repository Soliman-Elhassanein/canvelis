import 'dart:async';

import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart' show AppSelectMode;
import '../canvas/app/canvas_controller.dart';
import '../canvas_prefs.dart';
import '../settings.dart';
import '../src/rust/api.dart' show SelectMode, Tool;
import 'canvas_controls.dart';

bool isEraserTool(Tool tool) => tool == Tool.erasePart || tool == Tool.eraseStroke;

/// The controls the dock opens: the style of the drawing tool in use, the Select and Eraser modes,
/// More options, and restyling the selected ink. One shows at a time; listeners rebuild the screen
/// when that changes.
class ToolControls extends ChangeNotifier {
  ToolControls({
    required this.controller,
    required this.prefs,
    required this.tool,
    required this.handSelected,
    required this.inkSelected,
    required this.activate,
    required this.brushChanged,
    required this.feelChanged,
    required this.overlapChanged,
  });

  final CanvasController controller;
  final CanvasPrefs prefs;
  final Tool Function() tool;
  final bool Function() handSelected;

  /// Ink is among the selection, so the drawing tools restyle it instead of switching.
  final bool Function() inkSelected;

  /// Switches to [Tool], or the hand for null.
  final void Function(Tool? tool) activate;
  final VoidCallback brushChanged;

  /// Smoothing or prediction changed; [prediction] tells which.
  final void Function({required bool prediction}) feelChanged;
  final void Function(HighlighterOverlap overlap) overlapChanged;

  bool styleOpen = false;
  bool selectModeOpen = false;
  bool eraserModeOpen = false;
  bool moreOpen = false;
  bool addingColor = false;

  /// The drawing tool whose controls restyle the selected ink, and the style they show.
  Tool? restyleTool;
  (int?, double) restyleStyle = (null, 0);

  /// Where the More options button and the dock were when More options opened.
  Rect? moreButton;
  Rect? dock;

  bool get anyOpen => styleOpen || selectModeOpen || eraserModeOpen || moreOpen || restyleTool != null;

  /// Closes every control without telling listeners, for a caller already rebuilding.
  void clear() {
    styleOpen = selectModeOpen = eraserModeOpen = moreOpen = addingColor = false;
    moreButton = null;
    dock = null;
  }

  void close() {
    if (!anyOpen) return;
    clear();
    restyleTool = null;
    notifyListeners();
  }

  /// A tap on the drawing tool already in use opens or closes its color and size controls.
  void select(Tool tool) {
    final brush = tool == Tool.draw || tool == Tool.highlight;
    if (brush && inkSelected()) {
      _restyle(restyleTool == tool ? null : tool, tool);
      return;
    }
    if (!handSelected() && tool == this.tool() && (brush || tool == Tool.select || isEraserTool(tool))) {
      moreOpen = false;
      moreButton = null;
      dock = null;
      if (brush) {
        styleOpen = !styleOpen;
        addingColor = false;
      } else if (tool == Tool.select) {
        selectModeOpen = !selectModeOpen;
      } else {
        eraserModeOpen = !eraserModeOpen;
      }
      notifyListeners();
      return;
    }
    activate(tool);
  }

  /// A press and hold on a drawing tool opens its controls.
  void hold(Tool tool) {
    if (tool != Tool.draw && tool != Tool.highlight) return;
    if (inkSelected()) {
      _restyle(tool, tool);
      return;
    }
    if (handSelected() || this.tool() != tool) activate(tool);
    clear();
    styleOpen = true;
    notifyListeners();
  }

  void _restyle(Tool? restyle, Tool tool) {
    restyleTool = restyle;
    controller.beginRestyle();
    restyleStyle = (null, tool == Tool.highlight ? prefs.settings.highlighterWidth : prefs.settings.penWidth);
    clear();
    notifyListeners();
  }

  /// Opens or closes More options; [measure] says where its button and the dock are.
  void toggleMore(({Rect? button, Rect? dock}) Function() measure) {
    final open = !moreOpen;
    final at = open ? measure() : (button: null, dock: null);
    clear();
    moreOpen = open;
    moreButton = at.button;
    dock = at.dock;
    restyleTool = null;
    notifyListeners();
  }

  /// Follows the More options button and the dock when they moved.
  void remeasure(({Rect? button, Rect? dock}) at) {
    if (!moreOpen || (at.button == moreButton && at.dock == dock)) return;
    moreButton = at.button;
    dock = at.dock;
    notifyListeners();
  }

  void restyle({int? color, double? width}) {
    controller.restyleSelection(highlighter: restyleTool == Tool.highlight, color: color, widthPx: width);
    restyleStyle = (color ?? restyleStyle.$1, width ?? restyleStyle.$2);
    notifyListeners();
  }

  void setSelectMode(SelectMode mode) {
    controller.setSelectMode(mode.app);
    unawaited(prefs.keep(prefs.settings.copyWith(selectMode: mode)));
    selectModeOpen = false;
    notifyListeners();
  }

  void setEraserMode(EraserMode mode) {
    activate(mode.tool);
    unawaited(prefs.keep(prefs.settings.copyWith(eraserMode: mode)));
    notifyListeners();
  }

  void setBrush(int color, double width) {
    prefs.setBrush(color, width);
    notifyListeners();
    brushChanged();
  }

  void addColor(int color) {
    if (!prefs.addColor(color)) return;
    addingColor = false;
    notifyListeners();
    brushChanged();
  }

  void setAdding(bool adding) {
    addingColor = adding;
    notifyListeners();
  }

  void setSmoothing(double value) {
    prefs.setSmoothing(value);
    notifyListeners();
    feelChanged(prediction: false);
  }

  void setPrediction(bool value) {
    prefs.setPrediction(value);
    notifyListeners();
    feelChanged(prediction: true);
  }

  void setOverlap(HighlighterOverlap overlap) {
    prefs.setOverlap(overlap);
    notifyListeners();
    overlapChanged(overlap);
  }

  void _presetsChanged(bool changed) {
    if (changed) notifyListeners();
  }

  void moveColor(int from, int? to) => _presetsChanged(prefs.moveColor(from, to));
  void moveSize(int from, int? to) => _presetsChanged(prefs.moveSize(from, to));
  void addSize() => _presetsChanged(prefs.addSize());
}

/// The open Select mode, Eraser mode or drawing style controls of [controls].
class ToolControlsPopover extends StatelessWidget {
  const ToolControlsPopover({super.key, required this.controls, required this.tool});

  final ToolControls controls;
  final Tool tool;

  @override
  Widget build(BuildContext context) {
    final prefs = controls.prefs;
    final settings = prefs.settings;
    if (controls.selectModeOpen) return SelectModePopover(mode: settings.selectMode, onChanged: controls.setSelectMode);
    if (controls.eraserModeOpen) return EraserModePopover(mode: settings.eraserMode, onChanged: controls.setEraserMode);
    final restyling = controls.restyleTool != null;
    final highlighting = (controls.restyleTool ?? tool) == Tool.highlight;
    return DrawingStylePopover(
      key: ValueKey((highlighting, restyling)),
      presets: highlighting ? settings.highlighterPresets : settings.penPresets,
      color: restyling ? controls.restyleStyle.$1 : highlighting ? settings.highlighterColor : settings.penColor,
      width: restyling ? controls.restyleStyle.$2 : highlighting ? settings.highlighterWidth : settings.penWidth,
      onChanged: controls.setBrush,
      onColor: restyling ? (color) => controls.restyle(color: color) : null,
      onWidth: restyling ? (width) => controls.restyle(width: width) : null,
      overlap: settings.highlighterOverlap,
      onOverlapChanged: controls.setOverlap,
      smoothing: highlighting ? settings.highlighterSmoothing : settings.penSmoothing,
      prediction: highlighting ? settings.highlighterPrediction : settings.penPrediction,
      onSmoothingChanged: restyling ? null : controls.setSmoothing,
      onPredictionChanged: restyling ? null : controls.setPrediction,
      forSelection: restyling,
      onAddColor: restyling || prefs.brushPresets.colors.length >= BrushPresets.savedColorLimit
          ? null : controls.addColor,
      onClose: restyling ? null : controls.close,
      onMoveColor: restyling ? null : controls.moveColor,
      onMoveSize: restyling ? null : controls.moveSize,
      onAddSize: restyling || prefs.brushPresets.sizes.length >= BrushPresets.savedSizeLimit
          ? null : controls.addSize,
      adding: controls.addingColor,
      onAdding: controls.setAdding,
    );
  }
}
