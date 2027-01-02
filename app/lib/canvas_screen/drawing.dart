import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/render/frame_owner.dart';
import '../keyboard_shortcuts.dart';
import '../screens/brush_cursor.dart';
import '../screens/canvas_controls.dart' show DockMoreOptionsPopover, OneTimeHint;
import '../screens/canvas_dock.dart';
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/compact_dock.dart';
import '../screens/floating_palette.dart';
import '../screens/hold_to_straighten.dart';
import '../screens/pen_setup.dart';
import '../screens/tool_controls.dart';
import '../settings.dart';
import '../src/rust/api.dart' show Tool;
import 'canvas_host.dart';

class CanvasDrawing {
  CanvasDrawing(
    this._host, {
    required this.inkSelected,
    required this.selectedText,
    required this.onBoxColor,
    required this.toolChanging,
    required this.brushChanging,
  });

  final CanvasHost _host;
  final bool Function() inkSelected;
  final int? Function() selectedText;
  final void Function(int id, int? color, {required bool background}) onBoxColor;
  final bool Function() toolChanging;
  final VoidCallback brushChanging;

  final toolsFocus = FocusNode(debugLabel: 'Compact tools');
  ({Tool? tool, bool laser}) _previous = (tool: Tool.draw, laser: false);
  ({Tool? tool, bool laser}) _beforeText = (tool: Tool.draw, laser: false);
  ({Tool? tool, bool laser}) get _current => (tool: handSelected ? null : tool, laser: _host.laserSelected);
  CompactPanel? get panel => _tools.panel;
  void toggleMap() => _tools.togglePanel(CompactPanel.map);

  final _dockKey = GlobalKey();
  final _dockMoreAnchor = GlobalKey();
  final _paletteSurface = GlobalKey();
  bool _inkWanted = false;
  bool _penPopupRequested = false;
  double _uiScale = defaultUiScale;
  StraightenedRing? ring;

  late final hold = HoldToStraighten((at) {
    if (!_host.mounted() || _host.feed.drawingReleasePending ||
        _host.feed.drawingMovedBeyond(at, HoldToStraighten.slopPx) || !_host.controller.straightenStroke()) {
      return;
    }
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
    selectedText: selectedText,
    onBoxColor: onBoxColor,
    activate: activate,
    brushChanged: () {
      brushChanging();
      _applyBrushes();
      _syncInk();
    },
    feelChanged: ({required prediction}) {
      brushChanging();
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
  (int?, int?) get textColors => (_tools.fontColor, _tools.backgroundColor);
  TextInsertKind get textKind => _tools.textKind;
  bool get handSelected => _host.controller.handSelected;
  bool get popoverOpen => _tools.anyOpen;
  bool get _brushTool => !handSelected && (tool == Tool.draw || tool == Tool.highlight);
  bool get _shaping => !handSelected && tool == Tool.shape;
  bool get _paletteVisible => !_host.compact && (_brushTool || _shaping) && _host.settings.floatingPaletteVisible;
  double get _cursorDiameter => isEraserTool(tool) ? eraserCursorDiameterPx : _host.prefs.brushWidth;

  void start() {
    _host.controller.start(_host.settings.selectMode.app);
    _host.presenter.overlap = _host.settings.highlighterOverlap;
    _applyBrushes();
    _applyStrokeFeel();
  }

  static bool _supportsPen(PenKind kind) => switch (kind) {
    PenKind.fountain || PenKind.ballpoint || PenKind.dashed => false,
  };

  void wantInkAfterFirstFrame() {
    if (!PenKind.values.any(_supportsPen)) return;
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
      _supportsPen(_host.settings.penKind) &&
      (_uiScale - defaultUiScale).abs() < 1e-4 &&
      _host.settings.penColor == DrawingPresets.pen.defaultColor &&
      _host.settings.penWidth == DrawingPresets.pen.defaultWidth;

  void strokeStarted(Offset at) {
    ring = null;
    if (handSelected || _host.pointing) return;
    final enabled = switch (tool) {
      Tool.draw => _host.settings.holdToStraighten,
      Tool.highlight => _host.settings.highlighterHoldToStraighten,
      _ => false,
    };
    if (enabled) hold.down(at);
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
    if (!handSelected || _host.laserSelected) activate(null);
  }

  void restoreAfterText() => switchTool(_beforeText.tool, laser: _beforeText.laser);

  void activate(Tool? tool, {bool laser = false}) {
    if (tool == Tool.text && (handSelected || this.tool != Tool.text)) {
      _beforeText = _current;
    }
    if (tool != null && isEraserTool(tool) && (handSelected || !isEraserTool(this.tool))) {
      _previous = _current;
    }
    switchTool(tool, laser: laser);
  }

  void switchTool(Tool? tool, {bool laser = false}) {
    if (!toolChanging()) return;
    _applyTool(tool, laser: laser);
  }

  void eraseReleased() {
    if (!handSelected && isEraserTool(tool) && _host.settings.eraserOnce) {
      _applyTool(_previous.tool, laser: _previous.laser);
    }
  }

  void _applyTool(Tool? tool, {required bool laser}) {
    _host.laserSelected = laser;
    if (laser) ring = null;
    if (tool == Tool.shape) _tools.applyShape(_host.settings);
    _host.controller.activateTool(tool?.app);
    _tools
      ..clear()
      ..restyleTool = null;
    _host.frames.changed(FrameReason.tools);
    _applyStrokeFeel();
    _syncInk();
  }

  void shortcut(Tool? tool) {
    final typing = FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;
    if (typing) return;
    if (tool == null) return selectHand();
    if (tool == Tool.text) {
      _tools.select(Tool.text);
      return;
    }
    if (!handSelected && this.tool == tool) return;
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
    if (!_host.ink.enabled) return;
    _host.ink.followCompactControls([
      if (_host.compact)
        for (final key in [_dockKey, _host.compactPanelKey, _host.inspectorKey])
          if (key.currentContext?.findRenderObject() case final RenderBox box when box.hasSize)
            Rect.fromPoints(box.localToGlobal(Offset.zero), box.localToGlobal(box.size.bottomRight(Offset.zero))),
    ]);
    final box = _paletteSurface.currentContext?.findRenderObject() as RenderBox?;
    final bounds = box != null && box.hasSize
        ? Rect.fromPoints(
            box.localToGlobal(Offset.zero),
            box.localToGlobal(box.size.bottomRight(Offset.zero)),
          )
        : null;
    _host.ink.followPalette(bounds);
  }

  Rect? paletteBounds() => _paletteVisible ? _host.rectInStack(_paletteSurface.currentContext) : null;

  Future<void> setEmbedsOverTools(bool enabled) => _host.keep(_host.settings.copyWith(embedsOverTools: enabled));

  Future<void> _setPaletteVisible(bool visible) async {
    if (visible == _host.settings.floatingPaletteVisible) return;
    await _host.keep(_host.settings.copyWith(floatingPaletteVisible: visible));
  }

  Widget _styleRegion(Widget child, {bool enabled = true}) =>
      TapRegion(enabled: enabled, groupId: #drawingStyle, onTapOutside: (_) {
        if (panel == CompactPanel.map || panel == CompactPanel.gauge) return;
        if (_host.route?.isCurrent ?? true) closePopovers();
      }, child: child);

  Tool get eraserTool => _host.settings.eraserMode.tool;

  Widget dock(CanvasChromeLayout layout, {required bool panning, required bool erasing,
      required VoidCallback onFull, required VoidCallback? onBack, required String title,
      required VoidCallback? onRename, required VoidCallback onSettings, required VoidCallback? onPages,
      required VoidCallback onBookmarks, required bool canUndo, required bool canRedo,
      required VoidCallback onUndo, required VoidCallback onRedo}) {
    final settings = _host.settings;
    final dock = CanvasDock(
      handKeys: AppShortcuts.effective(AppShortcuts.hand, settings.shortcutOverrides).keys
          .map((key) => AppShortcuts.capNames(key).join(' ')).join(' / '),
      position: layout.toolPosition,
      selectedTool: erasing ? eraserTool : tool,
      handSelected: handSelected && !_host.laserSelected || !layout.compact && panning,
      laserSelected: _host.laserSelected && (layout.compact || !panning),
      onSelectLaser: () => activate(null, laser: true),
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
    );
    if (!layout.compact) return _host.quiet(_styleRegion(dock));
    return _styleRegion(CompactDock(
      layout: layout, dock: dock, controls: _tools, focus: toolsFocus,
      panelKey: _host.compactPanelKey, drawing: _host.input.drawing,
      onFull: () { closePopovers(); onFull(); },
      onEraser: () => !handSelected && isEraserTool(tool)
          ? switchTool(_previous.tool, laser: _previous.laser)
          : activate(settings.eraserMode.tool),
      actions: [
        if (onBack != null) ('Back', Icons.arrow_back, onBack),
        (title, Icons.edit, onRename),
        ('Settings', Icons.tune, onSettings),
        ('Map', Icons.map_outlined, toggleMap),
        ('Zoom gauge', Icons.zoom_in, () => _tools.togglePanel(CompactPanel.gauge)),
        if (onPages != null) ('Pages', Icons.description_outlined, onPages),
        ('Bookmarks', Icons.bookmarks_outlined, onBookmarks),
        ('More options', Icons.more_horiz, dock.onMoreOptions),
      ],
    ));
  }

  ({CanvasCursorKind? kind, MouseCursor cursor}) cursor(
    BuildContext context, {
    required bool overlayOpen,
    required bool grabbing,
    required bool quickSelecting,
  }) => canvasCursorFor(
    overlayOpen: overlayOpen || popoverOpen || _host.pointing && !grabbing,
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
      diameter: erasing ? eraserCursorDiameterPx : _cursorDiameter,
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
      required List<({String id, String label, VoidCallback run})> extra,
      required int paperColor, required VoidCallback onAddImage, required VoidCallback? onAddPdf,
      required VoidCallback onCopyArea, required VoidCallback onAddWebsite, required VoidCallback? onAddVisual, required VoidCallback onAddMindMap, required VoidCallback onAskMindMap, required VoidCallback? onAddRecorder,
      required VoidCallback onSearch, required VoidCallback onEmbeds}) {
    if (panel != null) return null;
    if (_tools.moreOpen) {
      final inMore = !layout.headerShortcuts || _host.settings.keepHeaderHidden;
      final copyArea = AppShortcuts.effective(AppShortcuts.copyArea, _host.settings.shortcutOverrides);
      final apple = [TargetPlatform.macOS, TargetPlatform.iOS].contains(Theme.of(_host.context()).platform);
      final keys = copyArea == AppShortcuts.copyArea
          ? AppShortcuts.display(copyArea, apple: apple)
          : copyArea.keys.map(AppShortcuts.capNames);
      final more = _styleRegion(DockMoreOptionsPopover(
          extra: extra,
          onClose: closePopovers,
          onCopyArea: inMore ? onCopyArea : null,
          copyAreaKeys: keys.map((parts) => parts.join(' ')).join(' / '),
          onAddImage: onAddImage,
          onAddRecorder: onAddRecorder,
          onPage: (size) {
            activate(Tool.text);
            _tools.setTextKind(switch (size) {
              PageSizePreset.a4 => TextInsertKind.a4Page,
              PageSizePreset.letter => TextInsertKind.letterPage,
              _ => TextInsertKind.continuousPage,
            });
          },
          onAddPdf: onAddPdf,
          onAddMindMap: onAddMindMap,
          onAskMindMap: onAskMindMap,
          onAddWebsite: onAddWebsite,
          onAddVisual: onAddVisual == null ? null : () {
            selectHand();
            onAddVisual();
          },
          onSearch: inMore ? onSearch : null,
          onEmbeds: inMore ? onEmbeds : null,
          embedsOverTools: _host.settings.embedsOverTools,
          onEmbedsOverToolsChanged: setEmbedsOverTools,
          floatingPaletteVisible: _host.settings.floatingPaletteVisible,
          onFloatingPaletteChanged: _setPaletteVisible,
      ));
      if (layout.compact) return ToolControlsSlot(layout: layout, child: SingleChildScrollView(key: _host.compactPanelKey, child: more));
      return DockMoreSlot(layout: layout, button: _tools.moreButton, dock: _tools.dock, child: more);
    }
    if (!popoverOpen) return null;
    return ToolControlsSlot(key: const ValueKey('brush-controls'), layout: layout, child: Offstage(
      key: layout.compact ? _host.compactPanelKey : null, offstage: picking,
      child: _styleRegion(ToolControlsPopover(
        onPickColor: onPickColor,
        controls: _tools,
        redTrail: _host.redTrail,
        onRedTrail: (value) {
          if (value == _host.redTrail) return;
          if (!toolChanging()) return;
          _host.redTrail = value;
          _host.frames.changed(FrameReason.tools);
        },
        tool: tool,
        paperColor: paperColor,
      ), enabled: !picking),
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
    toolsFocus.dispose();
    hold.cancel();
    _tools.dispose();
  }
}
