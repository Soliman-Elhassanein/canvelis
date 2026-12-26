import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/render/frame_owner.dart';
import '../ink_layer.dart';
import '../screens/brush_cursor.dart';
import '../screens/canvas_controls.dart' show DockMoreOptionsPopover, OneTimeHint;
import '../screens/canvas_dock.dart';
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/floating_palette.dart';
import '../screens/hold_to_straighten.dart';
import '../screens/pen_setup.dart';
import '../screens/tool_controls.dart';
import '../settings.dart';
import '../src/rust/api.dart' show Tool;
import 'canvas_host.dart';

class CanvasDrawing {
  CanvasDrawing(this._host, {required this.inkSelected, required this.toolChanging});

  final CanvasHost _host;
  final bool Function() inkSelected;
  final VoidCallback toolChanging;

  final _dockKey = GlobalKey();
  final _dockMoreAnchor = GlobalKey();
  final _paletteSurface = GlobalKey();
  bool _inkWanted = false;
  bool _penPopupRequested = false;
  double _uiScale = defaultUiScale;
  StraightenedRing? ring;

  late final hold = HoldToStraighten((at) {
    if (!_host.mounted() || !_host.controller.straightenStroke()) return;
    ring = StraightenedRing(key: UniqueKey(), at: at);
    if (_host.ink.enabled) unawaited(_host.ink.setEnabled(false));
    _host.frames.changed(FrameReason.ink);
  });

  late final _tools = ToolControls(
    controller: _host.controller,
    prefs: _host.prefs,
    tool: () => tool,
    handSelected: () => handSelected,
    inkSelected: inkSelected,
    activate: activate,
    brushChanged: () {
      _applyBrushes();
      _syncInk();
    },
    feelChanged: ({required prediction}) {
      _applyStrokeFeel();
      if (prediction) unawaited(_host.ink.setPrediction(_host.prefs.prediction));
    },
    overlapChanged: (overlap) {
      _host.presenter.overlap = overlap;
      _host.engine.invalidateTiles();
      _host.feed.invalidatePresentation();
    },
  )..addListener(() => _host.frames.changed(FrameReason.tools));

  Tool get tool => _host.controller.tool.bridge;
  bool get handSelected => _host.controller.handSelected;
  bool get popoverOpen => _tools.anyOpen;
  bool get inkWanted => _inkWanted;
  bool get _brushTool => !handSelected && (tool == Tool.draw || tool == Tool.highlight);
  bool get _shaping => !handSelected && tool == Tool.shape;
  bool get _paletteVisible => (_brushTool || _shaping) && _host.settings.floatingPaletteVisible;
  double get _cursorDiameter => isEraserTool(tool) ? eraserCursorDiameterPx : _host.prefs.brushWidth;

  void start() {
    _host.controller.start(_host.settings.selectMode.app);
    _host.presenter.overlap = _host.settings.highlighterOverlap;
    _applyBrushes();
    _applyStrokeFeel();
  }

  void wantInk(bool wanted) {
    _inkWanted = wanted;
    _host.frames.changed(FrameReason.tools);
    _syncInk();
  }

  void wantInkAfterFirstFrame() {
    _inkWanted = true;
    WidgetsBinding.instance.addPostFrameCallback((_) => _syncInk());
  }

  void scaled(double uiScale) {
    if ((uiScale - _uiScale).abs() < 1e-4) return;
    _uiScale = uiScale;
    _syncInk();
  }

  void _applyStrokeFeel() => _host.controller.applyStrokeFeel(
      smoothing: _host.prefs.smoothing, prediction: _host.prefs.prediction, nativeInk: _host.ink.enabled);

  void _applyBrushes() {
    final settings = _host.settings;
    _host.controller.applyBrushes(
      kind: settings.penKind,
      pen: (color: settings.penColor, widthPx: settings.penWidth),
      highlighter: (color: settings.highlighterColor, widthPx: settings.highlighterWidth),
    );
  }

  bool get _nativeInkDrawsBrush => !handSelected && tool == Tool.draw &&
      switch (_host.settings.penKind) { PenKind.fountain || PenKind.ballpoint || PenKind.dashed => false } &&
      (_uiScale - defaultUiScale).abs() < 1e-4 &&
      _host.settings.penColor == DrawingPresets.pen.defaultColor &&
      _host.settings.penWidth == DrawingPresets.pen.defaultWidth;

  void strokeStarted(Offset at) {
    ring = null;
    if (!handSelected && tool == Tool.draw && _host.settings.holdToStraighten) hold.down(at);
  }

  void strokeEnded() {
    hold.cancel();
    if (_inkWanted && _nativeInkDrawsBrush && !_host.ink.enabled) unawaited(_syncInk());
  }

  void followShift() {
    if (_shaping) _host.controller.setShapeExact(HardwareKeyboard.instance.isShiftPressed);
  }

  Future<void> _syncInk() async {
    if (!_host.mounted()) return;
    final ink = _host.ink;
    final enabled = _inkWanted && _nativeInkDrawsBrush;
    if (enabled != ink.enabled) {
      await ink.setEnabled(enabled);
      await ink.setPrediction(_host.prefs.prediction);
    }
    _host.controller.applyPrediction(_host.prefs.prediction, nativeInk: ink.enabled);
    _host.frames.changed(FrameReason.tools);
  }

  void firstPenLifted() {
    if (_penPopupRequested || !_host.mounted()) return;
    _penPopupRequested = true;
    unawaited(_host.prefs.keep(_host.settings.copyWith(penPopupShown: true)));
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_host.mounted()) unawaited(askPenSetup(_host.context(), _host.prefs, _host.input));
    });
  }

  void selectHand() {
    if (!handSelected) activate(null);
  }

  void activate(Tool? tool) {
    toolChanging();
    if (tool == Tool.shape) _host.controller.setShape(_host.settings.shapeKind.app, dashed: _host.settings.shapeDashed);
    _host.controller.activateTool(tool?.app);
    _tools
      ..clear()
      ..restyleTool = null;
    _host.frames.changed(FrameReason.tools);
    _applyStrokeFeel();
    _syncInk();
  }

  void shortcut(Tool tool) {
    final typing = FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;
    if (typing || (!handSelected && this.tool == tool)) return;
    activate(tool);
  }

  void prepareSelect() {
    if (handSelected || tool != Tool.select) _tools.select(Tool.select);
  }

  void closePopovers() => _tools.close();

  void clearPopovers() {
    _tools.clear();
    _host.frames.changed(FrameReason.tools);
  }

  void follow({required int selected}) {
    if (selected == 0) _tools.restyleTool = null;
  }

  ({Rect? button, Rect? dock}) _measureDockMore() => (
    button: _host.rectInStack(_dockMoreAnchor.currentContext),
    dock: _host.rectInStack(_dockKey.currentContext),
  );

  void remeasure() {
    _measureNativePalette();
    _tools.remeasure(_measureDockMore());
  }

  void _measureNativePalette() {
    if (!InkLayer.supported) return;
    final box = _paletteSurface.currentContext?.findRenderObject() as RenderBox?;
    final bounds = _host.ink.enabled && box != null && box.hasSize
        ? Rect.fromPoints(
            box.localToGlobal(Offset.zero),
            box.localToGlobal(box.size.bottomRight(Offset.zero)),
          )
        : null;
    _host.ink.followPalette(bounds);
  }

  Rect? paletteBounds() => _paletteVisible ? _host.rectInStack(_paletteSurface.currentContext) : null;

  Future<void> _setPaletteVisible(bool visible) async {
    if (visible == _host.settings.floatingPaletteVisible) return;
    await _host.keep(_host.settings.copyWith(floatingPaletteVisible: visible));
  }

  Widget _styleRegion(Widget child, {bool enabled = true}) =>
      TapRegion(enabled: enabled, groupId: #drawingStyle, onTapOutside: (_) {
        if (ModalRoute.of(_host.context())?.isCurrent ?? true) closePopovers();
      }, child: child);

  Widget dock(ToolPosition position, {required bool panning, required bool canUndo, required bool canRedo,
      required VoidCallback onUndo, required VoidCallback onRedo}) {
    final settings = _host.settings;
    return _host.quiet(_styleRegion(CanvasDock(
      position: position,
      selectedTool: tool,
      handSelected: handSelected || panning,
      onSelectHand: selectHand,
      selectMode: settings.selectMode,
      shapeKind: settings.shapeKind,
      eraserMode: settings.eraserMode,
      canUndo: canUndo,
      canRedo: canRedo,
      penKind: settings.penKind,
      pen: (settings.penColor, settings.penWidth),
      highlighter: (settings.highlighterColor, settings.highlighterWidth),
      onSelectTool: _tools.select,
      onHoldTool: _tools.hold,
      onMoreOptions: () => _tools.toggleMore(_measureDockMore),
      moreOptionsOpen: _tools.moreOpen,
      moreOptionsAnchorKey: _dockMoreAnchor,
      dockKey: _dockKey,
      onUndo: onUndo,
      onRedo: onRedo,
    )));
  }

  ({CanvasCursorKind? kind, MouseCursor cursor}) cursor(
    BuildContext context, {
    required bool overlayOpen,
    required bool grabbing,
    required bool quickSelecting,
  }) => canvasCursorFor(
    overlayOpen: overlayOpen || popoverOpen,
    grabbing: grabbing,
    hand: handSelected,
    selecting: quickSelecting || tool == Tool.select,
    selectMode: _host.settings.selectMode,
    text: tool == Tool.text,
    brush: tool == Tool.draw || tool == Tool.highlight || tool == Tool.shape || isEraserTool(tool),
    brushDiameter: _cursorDiameter * _uiScale,
    scale: View.of(context).devicePixelRatio.round().clamp(1, 4),
  );

  Widget brushCursor(ValueNotifier<Offset?> position, CanvasCursorKind? kind, {required bool erasing}) => Positioned.fill(
    child: BrushCursorOverlay(
      key: const ValueKey('brush-cursor-overlay'),
      position: position,
      kind: kind,
      diameter: _cursorDiameter,
      visible: kind != null,
      forceOverlay: erasing,
    ),
  );

  Widget palette(CanvasChromeLayout layout) => Positioned(
    key: const ValueKey('floating-palette-slot'),
    left: layout.paletteInsets.left,
    top: layout.paletteInsets.top,
    width: layout.paletteField.width,
    height: layout.paletteField.height,
    child: Stack(children: [
      FloatingPalette(
        field: layout.paletteField,
        initialPosition: layout.paletteInitialPosition,
        surfaceKey: _paletteSurface,
        visible: _paletteVisible,
        presets: _host.prefs.brushPresets,
        color: _host.prefs.brushColor,
        width: _host.prefs.brushWidth,
        onChanged: _tools.setBrush,
      ),
    ]),
  );

  Widget? popover(CanvasChromeLayout layout, {required Future<int?> Function() onPickColor, required bool picking,
      required int paperColor, required VoidCallback onAddImage, required VoidCallback? onAddPdf,
      required VoidCallback onAddWebsite, required VoidCallback? onAddVisual, required VoidCallback onEmbeds}) {
    if (_tools.moreOpen) {
      return DockMoreSlot(
        layout: layout,
        button: _tools.moreButton,
        dock: _tools.dock,
        child: _styleRegion(DockMoreOptionsPopover(
          onAddImage: onAddImage,
          onAddPdf: onAddPdf,
          onAddWebsite: onAddWebsite,
          onAddVisual: onAddVisual == null ? null : () {
            selectHand();
            onAddVisual();
          },
          onEmbeds: onEmbeds,
          floatingPaletteVisible: _host.settings.floatingPaletteVisible,
          onFloatingPaletteChanged: _setPaletteVisible,
        )),
      );
    }
    if (!popoverOpen) return null;
    return ToolControlsSlot(key: const ValueKey('brush-controls'), layout: layout, child: Offstage(
      offstage: picking,
      child: _styleRegion(ToolControlsPopover(onPickColor: onPickColor, controls: _tools, tool: tool, paperColor: paperColor),
          enabled: !picking),
    ));
  }

  Widget? menuHint(CanvasChromeLayout layout) {
    final hint = toolMenuHint(highlighter: tool == Tool.highlight);
    if (!_brushTool || popoverOpen || !_host.prefs.hintOpen(hint.id)) return null;
    return HintSlot.bottom(layout: layout, child: _host.quiet(OneTimeHint(
      key: hint.key,
      text: hint.text,
      onDismiss: () => _host.dismissHint(hint.id),
    )));
  }

  void dispose() {
    hold.cancel();
    _tools.dispose();
  }
}
