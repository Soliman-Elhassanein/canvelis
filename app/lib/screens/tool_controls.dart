import 'dart:async';

import 'package:flutter/material.dart';

import 'text_color_rows.dart';
import '../canvas/adapters/rust_engine.dart' show AppSelectMode, AppShape;
import '../canvas/app/canvas_controller.dart';
import '../canvas_prefs.dart';
import '../kit/compact_switch.dart';
import '../settings.dart';
import '../src/rust/api.dart' show SelectMode, ShapeKind, Tool;
import 'canvas_controls.dart';
import 'text_colors.dart';

enum CompactPanel { tools, map, gauge }

enum TextInsertKind { box, continuousPage, a4Page, letterPage }

bool isEraserTool(Tool tool) => tool == Tool.erasePart || tool == Tool.eraseStroke;

class ToolControls extends ChangeNotifier with TextColors {
  ToolControls({
    required this.controller,
    required this.prefs,
    required this.tool,
    required this.handSelected,
    required this.inkSelected,
    this.selectedText,
    this.onBoxColor,
    required this.activate,
    required this.brushChanged,
    required this.feelChanged,
    required this.overlapChanged,
  });

  final CanvasController controller;
  final CanvasPrefs prefs;
  final Tool Function() tool;
  final bool Function() handSelected;

  final bool Function() inkSelected;
  final int? Function()? selectedText;
  final void Function(int id, int? color, {required bool background})? onBoxColor;

  final void Function(Tool? tool) activate;
  final VoidCallback brushChanged;

  final void Function({required bool prediction}) feelChanged;
  final void Function(HighlighterOverlap overlap) overlapChanged;

  CompactPanel? panel;
  int? toolsText;

  void togglePanel(CompactPanel value) {
    final next = panel == value ? null : value;
    final target = next == CompactPanel.tools ? toolsText ?? selectedText?.call() : null;
    close();
    toolsText = target;
    panel = next;
    notifyListeners();
  }

  bool styleOpen = false;
  bool selectModeOpen = false;
  bool shapesOpen = false;
  bool eraserModeOpen = false;
  bool textMenuOpen = false;
  TextInsertKind textKind = TextInsertKind.box;
  bool moreOpen = false;
  bool addingColor = false;

  Tool? restyleTool;
  (int?, double) restyleStyle = (null, 0);

  Rect? moreButton;
  Rect? dock;

  bool get anyOpen => panel != null || styleOpen || selectModeOpen || shapesOpen || eraserModeOpen || textMenuOpen || moreOpen || restyleTool != null;

  void clear() {
    panel = null;
    toolsText = null;
    recolorBox = null;
    styleOpen = selectModeOpen = shapesOpen = eraserModeOpen = textMenuOpen = moreOpen = addingColor = false;
    moreButton = null;
    dock = null;
  }

  void close() {
    if (!anyOpen) return;
    clear();
    restyleTool = null;
    notifyListeners();
  }

  void select(Tool tool) {
    if (tool == Tool.text) {
      final id = panel == CompactPanel.tools ? toolsText : selectedText?.call();
      if (panel == CompactPanel.tools) clear();
      if (!handSelected() && this.tool() == Tool.text) {
        moreOpen = false;
        moreButton = null;
        dock = null;
        textMenuOpen = !textMenuOpen;
        textKind = TextInsertKind.box;
      } else {
        textKind = TextInsertKind.box;
        activate(Tool.text);
        textMenuOpen = true;
      }
      recolorBox = !textMenuOpen || id == null ? null : (color, {required background}) => onBoxColor?.call(id, color, background: background);
      notifyListeners();
      return;
    }
    final brush = tool == Tool.draw || tool == Tool.highlight;
    if (brush && inkSelected()) {
      _restyle(restyleTool == tool ? null : tool, tool);
      return;
    }
    if (!handSelected() && tool == this.tool() && (brush || tool == Tool.select || tool == Tool.shape || isEraserTool(tool))) {
      moreOpen = false;
      moreButton = null;
      dock = null;
      if (brush) {
        styleOpen = !styleOpen;
        addingColor = false;
      } else if (tool == Tool.select) {
        selectModeOpen = !selectModeOpen;
      } else if (tool == Tool.shape) {
        shapesOpen = !shapesOpen;
        addingColor = false;
      } else {
        eraserModeOpen = !eraserModeOpen;
      }
      notifyListeners();
      return;
    }
    activate(tool);
  }

  void toggleStyle() {
    final open = styleOpen || restyleTool != null;
    close();
    if (open) return;
    if (inkSelected()) {
      _restyle(Tool.draw, Tool.draw);
      return;
    }
    styleOpen = true;
    notifyListeners();
  }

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

  void setEraserOnce(bool enabled) {
    unawaited(prefs.keep(prefs.settings.copyWith(eraserOnce: enabled)));
    notifyListeners();
  }

  void setTextOnce(bool enabled) {
    unawaited(prefs.keep(prefs.settings.copyWith(textOnce: enabled)));
    notifyListeners();
  }

  void setTextKind(TextInsertKind kind) {
    textKind = kind;
    textMenuOpen = false;
    recolorBox = null;
    notifyListeners();
  }

  void setSelectMode(SelectMode mode) {
    controller.setSelectMode(mode.app);
    unawaited(prefs.keep(prefs.settings.copyWith(selectMode: mode)));
    selectModeOpen = false;
    notifyListeners();
  }

  void applyShape(DeviceSettings settings) {
    controller.setShape(settings.shapeKind.app, dashed: settings.shapeDashed, fillOpacity: settings.shapeFill ? settings.shapeFillOpacity : 0);
  }

  void setShape(ShapeKind kind) {
    final settings = prefs.settings.copyWith(shapeKind: kind);
    applyShape(settings);
    unawaited(prefs.keep(settings));
    close();
  }

  void setShapeStyle({bool? fill, bool? dashed, int? opacity}) {
    final settings = prefs.settings.copyWith(shapeFill: fill, shapeDashed: dashed, shapeFillOpacity: opacity);
    applyShape(settings);
    unawaited(prefs.keep(settings));
    notifyListeners();
  }

  void setHighlighterHold(bool enabled) {
    unawaited(prefs.keep(prefs.settings.copyWith(highlighterHoldToStraighten: enabled)));
    notifyListeners();
  }

  void setEraserMode(EraserMode mode) {
    activate(mode.tool);
    unawaited(prefs.keep(prefs.settings.copyWith(eraserMode: mode)));
    notifyListeners();
  }

  void setPen(PenKind kind) {
    if (kind == prefs.settings.penKind) return;
    prefs.settings = prefs.settings.copyWith(penKind: kind);
    prefs.saveBrushes();
    notifyListeners();
    brushChanged();
  }

  void setBrush(int color, double width) {
    prefs.setBrush(color, width);
    notifyListeners();
    brushChanged();
  }

  void addColor(int color) {
    if (prefs.brushPresets.colors.length >= BrushPresets.savedColorLimit) {
      prefs.setBrush(color, prefs.brushWidth);
    } else if (!prefs.addColor(color)) {
      return;
    }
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

class ToolControlsPopover extends StatelessWidget {
  const ToolControlsPopover({
    super.key,
    required this.controls,
    required this.redTrail,
    required this.onRedTrail,
    required this.tool,
    required this.paperColor,
    required this.onPickColor,
  });

  final ToolControls controls;
  final bool redTrail;
  final ValueChanged<bool> onRedTrail;
  final Tool tool;
  final int paperColor;
  final Future<int?> Function() onPickColor;

  @override
  Widget build(BuildContext context) {
    final prefs = controls.prefs;
    final settings = prefs.settings;
    if (controls.selectModeOpen) return SelectModePopover(onClose: controls.close, mode: settings.selectMode, onChanged: controls.setSelectMode);
    if (controls.eraserModeOpen) {
      return EraserModePopover(
        onClose: controls.close,
        mode: settings.eraserMode,
        onChanged: controls.setEraserMode,
        autoUnselect: (settings.eraserOnce, controls.setEraserOnce),
      );
    }
    if (controls.textMenuOpen) {
      return TextChoicePopover(
        onClose: controls.close,
        colorRows: TextColorRows(controls: controls, onPickColor: onPickColor),
        autoUnselect: (settings.textOnce, controls.setTextOnce),
        onSelect: () => controls.setTextKind(TextInsertKind.box),
      );
    }
    final restyling = controls.restyleTool != null;
    final highlighting = (controls.restyleTool ?? tool) == Tool.highlight;
    final shaping = controls.shapesOpen;
    final closed = settings.shapeKind == ShapeKind.rectangle || settings.shapeKind == ShapeKind.ellipse;
    return DrawingStylePopover(
      key: ValueKey((highlighting, restyling, shaping)),
      shapes: shaping ? ShapePopover(settings: settings, onChanged: controls.setShape, onDashed: (value) => controls.setShapeStyle(dashed: value)) : null,
      extraSetting: shaping
          ? Column(mainAxisSize: MainAxisSize.min, children: [
              CompactSwitchTile(
                title: const Text('Fill'),
                value: closed && settings.shapeFill,
                onChanged: closed ? (value) => controls.setShapeStyle(fill: value) : null,
              ),
              if (closed && settings.shapeFill) ...[
                Row(children: [
                  const Expanded(child: Text('Fill opacity')),
                  Text('${settings.shapeFillOpacity}%'),
                ]),
                Slider(
                  value: settings.shapeFillOpacity.toDouble(),
                  max: 100,
                  divisions: 100,
                  semanticFormatterCallback: (value) => '${value.round()}%',
                  label: '${settings.shapeFillOpacity}%',
                  onChanged: (value) => controls.setShapeStyle(opacity: value.round()),
                ),
              ],
            ])
          : highlighting && !restyling
              ? CompactSwitchTile(title: const Text('Hold to straighten'), value: settings.highlighterHoldToStraighten,
                  onChanged: redTrail ? null : controls.setHighlighterHold)
              : null,
      presets: highlighting ? settings.highlighterPresets : settings.penPresets,
      color: restyling ? controls.restyleStyle.$1 : highlighting ? settings.highlighterColor : settings.penColor,
      width: restyling ? controls.restyleStyle.$2 : highlighting ? settings.highlighterWidth : settings.penWidth,
      onPreset: settings.compact ? controls.close : null,
      onChanged: controls.setBrush,
      onPickColor: restyling ? null : onPickColor,
      pens: highlighting || restyling || shaping ? null : settings,
      onPen: controls.setPen,
      onColor: restyling ? (color) => controls.restyle(color: color) : null,
      onWidth: restyling ? (width) => controls.restyle(width: width) : null,
      overlap: settings.highlighterOverlap,
      onOverlapChanged: controls.setOverlap,
      redTrail: redTrail,
      onRedTrail: onRedTrail,
      smoothing: highlighting ? settings.highlighterSmoothing : settings.penSmoothing,
      prediction: highlighting ? settings.highlighterPrediction : settings.penPrediction,
      onSmoothingChanged: restyling ? null : controls.setSmoothing,
      onPredictionChanged: restyling ? null : controls.setPrediction,
      forSelection: restyling,
      onAddColor: restyling ? null : controls.addColor,
      onClose: restyling ? null : controls.close,
      onMoveColor: restyling ? null : controls.moveColor,
      onMoveSize: restyling ? null : controls.moveSize,
      onAddSize: restyling || prefs.brushPresets.sizes.length >= BrushPresets.savedSizeLimit
          ? null : controls.addSize,
      adding: controls.addingColor,
      onAdding: controls.setAdding,
      paperColor: paperColor,
    );
  }
}
