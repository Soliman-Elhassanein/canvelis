import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas.dart' show paintHighlighter;
import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'canvas_dock.dart' show DockToolKind, DockToolPainter;
import 'instant_dropdown.dart';
import '../theme/brand.dart';

/// The canvas's top chips: Back and the title on the left, canvas settings on the right.
class CanvasTopBar extends StatelessWidget {
  const CanvasTopBar({
    super.key,
    required this.title,
    required this.onMore,
    this.onBack,
    this.onRename,
    this.cardKey,
    this.onRevealBack,
    this.onRevealSettings,
  });

  static const actionSize = 48.0;

  final String title;
  final VoidCallback? onBack;
  final VoidCallback? onRename;
  final VoidCallback onMore;
  final Key? cardKey;
  final VoidCallback? onRevealBack;
  final VoidCallback? onRevealSettings;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    Widget chip({Key? key, required Widget child}) => Material(
      key: key,
      color: t.surface.withValues(alpha: 0.96),
      surfaceTintColor: Colors.transparent,
      elevation: 2,
      shadowColor: Colors.black.withValues(alpha: 0.3),
      shape: StadiumBorder(side: BorderSide(color: t.line)),
      child: Padding(padding: const EdgeInsets.symmetric(horizontal: 2), child: child),
    );
    final buttonStyle = IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size.square(actionSize));
    final titleLabel = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.ink),
    );
    Widget revealable(Widget child, VoidCallback? onReveal, String label) {
      if (onReveal == null) return child;
      return Stack(children: [
        Visibility.maintain(visible: false, child: ExcludeSemantics(
          child: IgnorePointer(child: child),
        )),
        Semantics(
          button: true,
          label: label,
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onReveal,
            child: const SizedBox.square(dimension: actionSize),
          ),
        ),
      ]);
    }
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: revealable(chip(
              key: cardKey,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (onBack != null)
                  IconButton(
                    tooltip: 'Back',
                    style: buttonStyle,
                    icon: Icon(Icons.arrow_back, color: t.ink, semanticLabel: 'Back to canvases'),
                    onPressed: onBack,
                  ),
                Flexible(
                  child: Padding(
                    padding: EdgeInsets.only(left: onBack == null ? 16 : 2, right: 16),
                    child: onRename == null
                        ? titleLabel
                        : Tooltip(
                            message: 'Double-click to rename',
                            child: Semantics(
                              onTap: onRename,
                              child: GestureDetector(onDoubleTap: onRename, child: titleLabel),
                            ),
                          ),
                  ),
                ),
              ]),
            ), onRevealBack, 'Show Back'),
          ),
          ),
        ),
        const SizedBox(width: 12),
        revealable(chip(
          child: IconButton(
            key: const ValueKey('inspector-button'),
            tooltip: 'More',
            style: buttonStyle,
            icon: Icon(Icons.tune, color: t.ink, semanticLabel: 'Canvas settings'),
            onPressed: onMore,
          ),
        ), onRevealSettings, 'Show Canvas settings'),
      ],
    );
  }
}

String _px(double width) =>
    width == width.roundToDouble() ? width.toStringAsFixed(0) : width.toStringAsFixed(1);

/// Color swatches, preset sizes, a fine size slider and a sample stroke for one drawing tool.
class DrawingStylePopover extends StatefulWidget {
  const DrawingStylePopover({
    super.key,
    required this.presets,
    required this.color,
    required this.width,
    required this.onChanged,
    required this.overlap,
    required this.onOverlapChanged,
    this.smoothing = 0.5,
    this.prediction = false,
    this.onSmoothingChanged,
    this.onPredictionChanged,
    this.forSelection = false,
    this.onColor,
    this.onWidth,
    this.onAddColor,
    this.onMoveColor,
    this.onMoveSize,
    this.onAddSize,
    this.onClose,
    this.adding = false,
    this.onAdding,
  });

  final BrushPresets presets;

  /// Adds a picked color to the row; null hides the + button and the picker.
  final ValueChanged<int>? onAddColor;

  final void Function(int from, int? to)? onMoveColor;
  final void Function(int from, int? to)? onMoveSize;
  final VoidCallback? onAddSize;
  final VoidCallback? onClose;

  /// Whether the color picker is open under the controls.
  final bool adding;
  final ValueChanged<bool>? onAdding;
  /// Edits the selected strokes of this kind instead of the tool: retitled, no overlap choice.
  final bool forSelection;
  /// When set, a color or size pick reports only what was picked, not the other value too.
  final ValueChanged<int>? onColor;
  final ValueChanged<double>? onWidth;

  final int? color;
  final double width;
  final void Function(int color, double width) onChanged;
  final HighlighterOverlap overlap;
  final ValueChanged<HighlighterOverlap> onOverlapChanged;
  final double smoothing;
  final bool prediction;
  final ValueChanged<double>? onSmoothingChanged;
  final ValueChanged<bool>? onPredictionChanged;

  @override
  State<DrawingStylePopover> createState() => _DrawingStylePopoverState();

  /// Ink below 3:1 contrast with the panel (WCAG non-text minimum) is previewed on paper, as it is drawn.
  /// Near-white ink keeps its own dark backing.
  static bool previewOnPaper(Color ink, Color panel) {
    final a = ink.computeLuminance(), b = panel.computeLuminance();
    final contrast = (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05);
    return a <= 0.85 && contrast < 3;
  }
}

enum _PresetKind { color, size }

typedef _PresetDrag = ({_PresetKind kind, int index});

TextStyle _popoverLabelStyle(BuildContext context) =>
    TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink);

class _DrawingStylePopoverState extends State<DrawingStylePopover> {
  _PresetDrag? _drag;
  final _presetFocus = <_PresetDrag, FocusNode>{};
  bool _showHelp = false;
  bool _showSettings = false;
  bool _sizeAlreadySaved = false;

  @override
  void didUpdateWidget(DrawingStylePopover oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.width != widget.width) _sizeAlreadySaved = false;
  }

  @override
  void dispose() {
    for (final node in _presetFocus.values) {
      node.dispose();
    }
    super.dispose();
  }

  BrushPresets get presets => widget.presets;
  int? get color => widget.color;
  double get width => widget.width;
  bool get forSelection => widget.forSelection;
  bool get adding => widget.adding;
  ValueChanged<int>? get onAddColor => widget.onAddColor;

  void _color(int value) => widget.onColor != null
      ? widget.onColor!(value) : widget.onChanged(value, width);

  void _width(double value) => widget.onWidth != null
      ? widget.onWidth!(value) : widget.onChanged(color ?? presets.defaultColor, value);

  void _drop(_PresetDrag drag, int? to) {
    if (drag.index == to) return;
    (drag.kind == _PresetKind.color ? widget.onMoveColor : widget.onMoveSize)?.call(drag.index, to);
  }

  void _endDrag(_PresetDrag drag) {
    if (mounted && _drag == drag) setState(() => _drag = null);
  }

  Widget _movable(_PresetKind kind, int index, Widget child, Widget feedback) {
    if ((kind == _PresetKind.color ? widget.onMoveColor : widget.onMoveSize) == null) return child;
    final drag = (kind: kind, index: index);
    final focus = _presetFocus.putIfAbsent(drag, FocusNode.new);
    final dragging = Opacity(opacity: 0.25, child: child);

    Widget draggable(Set<PointerDeviceKind> devices, Widget contents, {Duration? hold}) =>
        _DeviceDraggable(
          key: hold == null ? ValueKey('drag-${kind.name}-$index') : null,
          data: drag,
          devices: devices,
          hold: hold,
          feedback: Material(type: MaterialType.transparency, child: feedback),
          childWhenDragging: dragging,
          onDragStarted: () => setState(() => _drag ??= drag),
          onDragCompleted: () => _endDrag(drag),
          onDraggableCanceled: (_, _) => _endDrag(drag),
          child: contents,
        );

    return DragTarget<_PresetDrag>(
      onWillAcceptWithDetails: (details) => _drag == details.data
          && details.data.kind == kind && details.data.index != index,
      onAcceptWithDetails: (details) => _drop(details.data, index),
      builder: (context, candidates, _) => DecoratedBox(
        decoration: BoxDecoration(
          color: candidates.isEmpty ? null : BrandTokens.of(context).line,
          borderRadius: BorderRadius.circular(8),
        ),
        child: draggable(
          const {PointerDeviceKind.mouse, PointerDeviceKind.trackpad},
          draggable(
            const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus},
            Focus(
              focusNode: focus,
              skipTraversal: true,
              onKeyEvent: (_, event) => _presetKey(event, drag),
              child: child,
            ),
            hold: const Duration(milliseconds: 300),
          ),
        ),
      ),
    );
  }

  KeyEventResult _presetKey(KeyEvent event, _PresetDrag item) {
    if (_drag != null || event is KeyUpEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    final count = item.kind == _PresetKind.color ? presets.colors.length : presets.sizes.length;
    final int next;
    if (key == LogicalKeyboardKey.delete) {
      _drop(item, null);
      next = math.min(item.index, count - 2);
    } else if (HardwareKeyboard.instance.isAltPressed) {
      final step = switch (key) {
        LogicalKeyboardKey.arrowLeft || LogicalKeyboardKey.arrowUp => -1,
        LogicalKeyboardKey.arrowRight || LogicalKeyboardKey.arrowDown => 1,
        _ => 0,
      };
      if (step == 0) return KeyEventResult.ignored;
      next = (item.index + step).clamp(0, count - 1).toInt();
      _drop(item, next);
    } else {
      return KeyEventResult.ignored;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final target = _presetFocus[(kind: item.kind, index: next)];
      target?.traversalDescendants.firstOrNull?.requestFocus();
    });
    return KeyEventResult.handled;
  }

  Widget _presetGrid({
    required _PresetKind kind,
    required int quickLimit,
    required List<Widget> items,
    required double slotWidth,
    required double slotHeight,
    required double boxPad,
    double spacing = 0,
    Widget? addButton,
  }) {
    if (forSelection) {
      return Padding(
        padding: EdgeInsets.symmetric(horizontal: boxPad),
        child: Wrap(
          spacing: spacing,
          runSpacing: 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            ...items,
            ?addButton,
          ],
        ),
      );
    }
    final count = math.min(quickLimit, items.length);
    final extras = items.skip(count).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          container: true,
          label: kind == _PresetKind.color ? 'Quick colors' : 'Quick sizes',
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: boxPad, vertical: 4),
            decoration: BoxDecoration(
              color: BrandTokens.of(context).desk,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < count; i++) ...[
                  if (i > 0 && spacing > 0) SizedBox(width: spacing),
                  items[i],
                ],
                if (count < quickLimit) ...[
                  if (count > 0 && spacing > 0) SizedBox(width: spacing),
                  SizedBox(width: slotWidth, height: slotHeight),
                ],
              ],
            ),
          ),
        ),
        if (extras.isNotEmpty || addButton != null)
          Padding(
            padding: EdgeInsets.only(left: boxPad, right: boxPad, top: 4),
            child: Wrap(
              spacing: spacing,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ...extras,
                ?addButton,
              ],
            ),
          ),
      ],
    );
  }

  Widget _trash(BrandTokens t) => DragTarget<_PresetDrag>(
    onWillAcceptWithDetails: (details) => _drag == details.data,
    onAcceptWithDetails: (details) => _drop(details.data, null),
    builder: (context, candidates, _) => Tooltip(
      message: 'Drop to remove preset',
      child: Container(
        key: const ValueKey('remove-preset'),
        width: 34,
        height: 34,
        decoration: BoxDecoration(
          color: candidates.isEmpty ? t.desk : t.line,
          borderRadius: BorderRadius.circular(8),
        ),
        child: const Icon(Icons.delete_outline, size: 19),
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final pickedColor = color;
    final colorName = pickedColor == null ? null : presets.colorName(pickedColor);
    final toolName = presets.name;
    final t = BrandTokens.of(context);
    final paper = !presets.isHighlighter && DrawingStylePopover.previewOnPaper(Color(pickedColor ?? presets.defaultColor), t.surface);
    return Material(
      color: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: BrandTokens.of(context).line),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 320),
        child: LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 316;
          final outerPad = compact ? 2.0 : 10.0;
          final boxPad = compact ? 1.5 : 4.0;
          final contentInset = EdgeInsets.symmetric(horizontal: compact ? 8 : 0);
          return Padding(
            padding: EdgeInsets.symmetric(horizontal: outerPad, vertical: 10),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: contentInset,
                  child: Row(children: [
                    Expanded(child: Text(
                      forSelection ? 'Selected ${toolName.toLowerCase()} strokes' : '$toolName color',
                      style: _popoverLabelStyle(context),
                    )),
                    if (_drag != null) _trash(t),
                    if (!forSelection)
                      IconButton(
                        tooltip: 'How presets work',
                        style: _showHelp
                            ? IconButton.styleFrom(
                                backgroundColor: t.desk,
                                side: BorderSide(color: t.ink),
                              )
                            : null,
                        icon: const Icon(Icons.info_outline, size: 18),
                        onPressed: () => setState(() {
                          _showHelp = !_showHelp;
                          if (_showHelp) _showSettings = false;
                        }),
                      ),
                    if (!forSelection &&
                        (widget.onSmoothingChanged != null || widget.onPredictionChanged != null))
                      IconButton(
                        key: const ValueKey('tool-settings-button'),
                        tooltip: '$toolName settings',
                        style: _showSettings
                            ? IconButton.styleFrom(
                                backgroundColor: t.desk,
                                side: BorderSide(color: t.ink),
                              )
                            : null,
                        icon: const Icon(Icons.settings_outlined, size: 18),
                        onPressed: () => setState(() {
                          _showSettings = !_showSettings;
                          if (_showSettings) _showHelp = false;
                        }),
                      ),
                    if (widget.onClose case final close?)
                      IconButton(
                        tooltip: 'Close presets',
                        icon: const Icon(Icons.close, size: 18),
                        onPressed: close,
                      ),
                  ]),
                ),
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (_showHelp && !forSelection)
                          Padding(
                            padding: contentInset,
                            child: Container(
                              padding: const EdgeInsets.all(8),
                              decoration: BoxDecoration(color: t.desk, borderRadius: BorderRadius.circular(8)),
                              child: const Text(
                                'Drag one color or size onto another to swap them. The shaded groups hold the first six colors '
                                'and first four sizes shown in the floating palette. Drag an item to the trash to remove it.',
                              ),
                            ),
                          ),
                        if (_showSettings && !forSelection)
                          Padding(
                            padding: contentInset.add(const EdgeInsets.only(bottom: 8)),
                            child: Material(
                              key: const ValueKey('tool-settings-panel'),
                              color: t.desk,
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(8),
                                side: BorderSide(color: t.line),
                              ),
                              child: Padding(
                                padding: const EdgeInsets.all(10),
                                child: Column(
                                  crossAxisAlignment: CrossAxisAlignment.stretch,
                                  children: [
                                    Text('$toolName settings', style: _popoverLabelStyle(context)),
                                    const SizedBox(height: 6),
                                    Row(children: [
                                      Expanded(
                                        child: Text(
                                          'Smoothing',
                                          style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ink),
                                        ),
                                      ),
                                      Text(
                                        '${(widget.smoothing * 100).round()}%',
                                        key: const ValueKey('tool-smoothing-value'),
                                        style: TextStyle(fontSize: 12, color: t.graphite),
                                      ),
                                    ]),
                                    Slider(
                                      key: const ValueKey('tool-smoothing-slider'),
                                      value: widget.smoothing.clamp(0.0, 1.0),
                                      activeColor: t.ink,
                                      semanticFormatterCallback: (value) => '${(value * 100).round()}%',
                                      label: '$toolName smoothing',
                                      onChanged: widget.onSmoothingChanged,
                                    ),
                                    SwitchListTile(
                                      key: const ValueKey('tool-prediction-switch'),
                                      dense: true,
                                      contentPadding: EdgeInsets.zero,
                                      title: Text(
                                        'Prediction',
                                        style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ink),
                                      ),
                                      subtitle: Text(
                                        'Extends stroke tip ahead of input',
                                        style: TextStyle(fontSize: 11, color: t.graphite),
                                      ),
                                      value: widget.prediction,
                                      onChanged: widget.onPredictionChanged,
                                    ),
                                  ],
                                ),
                              ),
                            ),
                          ),
                        if (!forSelection || (pickedColor != null && presets.colors.any((entry) => entry.$2 == pickedColor)))
                          Padding(
                            padding: contentInset,
                            child: Row(
                              mainAxisAlignment: MainAxisAlignment.spaceBetween,
                              children: [
                                Flexible(
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                                    decoration: BoxDecoration(
                                      color: BrandTokens.of(context).desk,
                                      borderRadius: BorderRadius.circular(999),
                                    ),
                                    child: Text(
                                      colorName ?? '',
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
                                    ),
                                  ),
                                ),
                                if (!forSelection) ...[
                                  const SizedBox(width: 8),
                                  Text('${presets.colors.length} of ${BrushPresets.savedColorLimit} saved',
                                    style: TextStyle(color: t.graphite, fontSize: 12)),
                                ],
                              ],
                            ),
                          ),
                        const SizedBox(height: 4),
                        _presetGrid(
                          kind: _PresetKind.color,
                          quickLimit: BrushPresets.quickColorCount,
                          slotWidth: 48,
                          slotHeight: 48,
                          boxPad: boxPad,
                          items: [
                            for (final (index, (name, value)) in presets.colors.indexed)
                              _movable(_PresetKind.color, index, Tooltip(
                                message: name,
                                child: Semantics(
                                  button: true,
                                  selected: value == color,
                                  label: '$toolName color $name',
                                  excludeSemantics: true,
                                  child: InkResponse(
                                    radius: 24,
                                    onTap: () => _color(value),
                                    child: SizedBox.square(
                                      dimension: 48,
                                      child: Center(
                                        child: Container(
                                          width: 26,
                                          height: 26,
                                          decoration: BoxDecoration(
                                            color: Color(value),
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: BrandTokens.of(context).graphite.withValues(alpha: 0.6),
                                              width: 1.5,
                                            ),
                                            boxShadow: value == color
                                                ? [
                                                    BoxShadow(color: BrandTokens.of(context).surface, spreadRadius: 2),
                                                    BoxShadow(color: BrandTokens.of(context).ink, spreadRadius: 3.5),
                                                  ]
                                                : null,
                                          ),
                                          child: value == color
                                              ? Icon(
                                                  Icons.check,
                                                  size: 16,
                                                  color: (presets.isHighlighter ||
                                                          Color(value).computeLuminance() > 0.7)
                                                      ? BrandTokens.light.ink
                                                      : Colors.white,
                                                )
                                              : null,
                                        ),
                                      ),
                                    ),
                                  ),
                                ),
                              ), SizedBox.square(
                                dimension: 48,
                                child: Center(
                                  child: Material(
                                    type: MaterialType.circle,
                                    color: Color(value),
                                    elevation: 6,
                                    child: const SizedBox.square(dimension: 28),
                                  ),
                                ),
                              )),
                          ],
                          addButton: onAddColor == null
                              ? null
                              : Tooltip(
                                  message: 'Add a color',
                                  child: Semantics(
                                    button: true,
                                    selected: adding,
                                    label: 'Add a ${toolName.toLowerCase()} color',
                                    excludeSemantics: true,
                                    child: InkResponse(
                                      key: const ValueKey('add-color'),
                                      radius: 24,
                                      onTap: () => widget.onAdding?.call(!adding),
                                      child: SizedBox.square(
                                        dimension: 48,
                                        child: Center(child: CustomPaint(
                                          size: const Size.square(26),
                                          painter: _DashedCircle(BrandTokens.of(context).graphite),
                                          child: SizedBox.square(
                                            dimension: 26,
                                            child: Icon(Icons.add, size: 18, color: BrandTokens.of(context).graphite)),
                                        )),
                                      ),
                                    ),
                                  ),
                                ),
                        ),
                        const SizedBox(height: 6),
                        Padding(
                          padding: contentInset,
                          child: Row(children: [
                            Expanded(child: Text('Size', style: _popoverLabelStyle(context))),
                            if (!forSelection)
                              Text('${presets.sizes.length} of ${BrushPresets.savedSizeLimit} saved',
                                style: TextStyle(color: t.graphite, fontSize: 12)),
                          ]),
                        ),
                        const SizedBox(height: 4),
                        _presetGrid(
                          kind: _PresetKind.size,
                          quickLimit: BrushPresets.quickSizeCount,
                          slotWidth: 64,
                          slotHeight: 48,
                          boxPad: boxPad,
                          spacing: 4,
                          items: [
                            for (final (index, size) in presets.sizes.indexed)
                              _movable(_PresetKind.size, index, SizedBox(width: 64, child: Tooltip(
                                message: '${_px(size)} px',
                                child: Semantics(
                                  button: true,
                                  selected: size == width,
                                  label: '$toolName size ${_px(size)} px',
                                  excludeSemantics: true,
                                  child: OutlinedButton(
                                    onPressed: () => _width(size),
                                    style: OutlinedButton.styleFrom(
                                      minimumSize: const Size(48, 48),
                                      padding: EdgeInsets.zero,
                                      backgroundColor: t.desk,
                                      foregroundColor: t.ink,
                                      side: BorderSide(
                                        color: size == width ? BrandTokens.of(context).ink : BrandTokens.of(context).line),
                                      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                                    ),
                                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                                      Container(
                                        key: ValueKey('size-dot-$index'),
                                        width: paper ? 22 : null,
                                        height: paper ? 22 : null,
                                        alignment: paper ? Alignment.center : null,
                                        decoration: paper ? BoxDecoration(color: t.sheetPlain, shape: BoxShape.circle) : null,
                                        child: Container(
                                          width: (size / presets.maxWidth * 18).clamp(4, 14),
                                          height: (size / presets.maxWidth * 18).clamp(4, 14),
                                          decoration: BoxDecoration(
                                            color: pickedColor == null ? BrandTokens.of(context).ink : Color(pickedColor),
                                            shape: BoxShape.circle,
                                            border: pickedColor != null && Color(pickedColor).computeLuminance() > 0.85
                                                ? Border.all(color: BrandTokens.of(context).graphite, width: 1.0)
                                                : null,
                                          ),
                                        ),
                                      ),
                                      const SizedBox(width: 4),
                                      Flexible(child: FittedBox(
                                        fit: BoxFit.scaleDown,
                                        child: Text(_px(size), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                                      )),
                                    ]),
                                  ),
                                ),
                              ),
                              ), Chip(label: Text('${_px(size)} px'))),
                          ],
                          addButton: widget.onAddSize == null
                              ? null
                              : IconButton(
                                  key: const ValueKey('add-size'),
                                  tooltip: 'Save current size',
                                  onPressed: () {
                                    if (presets.sizes.contains(width)) {
                                      setState(() => _sizeAlreadySaved = true);
                                    } else {
                                      widget.onAddSize!();
                                    }
                                  },
                                  icon: const Icon(Icons.add),
                                ),
                        ),
                        if (_sizeAlreadySaved && presets.sizes.contains(width))
                          Padding(
                            padding: contentInset,
                            child: const Text('This size is already saved. Choose a new size with the slider.'),
                          ),
                        Padding(
                          padding: contentInset,
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              Row(children: [
                                Expanded(
                                  child: Slider(
                                    value: width.clamp(presets.minWidth, presets.maxWidth),
                                    min: presets.minWidth,
                                    max: presets.maxWidth,
                                    activeColor: BrandTokens.of(context).ink,
                                    semanticFormatterCallback: (value) => '${_px(value)} px',
                                    label: '$toolName size',
                                    onChanged: (value) => _width((value * 2).roundToDouble() / 2),
                                  ),
                                ),
                                SizedBox(
                                  width: 44,
                                  child: Text('${_px(width)} px', textAlign: TextAlign.right,
                                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: BrandTokens.of(context).graphite)),
                                ),
                              ]),
                              if (presets.isHighlighter && !forSelection) ...[
                                const SizedBox(height: 4),
                                Text('When highlighters overlap', style: _popoverLabelStyle(context)),
                                const SizedBox(height: 6),
                                InstantDropdown<HighlighterOverlap>(
                                  value: widget.overlap,
                                  isExpanded: true,
                                  items: [
                                    for (final option in HighlighterOverlap.values)
                                      DropdownMenuItem(value: option, child: Text(option.label)),
                                  ],
                                  onChanged: (value) {
                                    if (value != null) widget.onOverlapChanged(value);
                                  },
                                ),
                                const SizedBox(height: 6),
                              ],
                              if (!forSelection) ExcludeSemantics(
                                child: Container(
                                  key: const ValueKey('sample-stroke'),
                                  height: 32,
                                  decoration: BoxDecoration(
                                    color: (!presets.isHighlighter &&
                                            Color(pickedColor ?? presets.defaultColor).computeLuminance() > 0.85)
                                        ? const Color(PaperPalette.darkCharcoal)
                                        : paper ? t.sheetPlain : null,
                                    border: Border.all(color: BrandTokens.of(context).desk),
                                    borderRadius: BorderRadius.circular(7),
                                  ),
                                  child: ClipRRect(
                                    borderRadius: BorderRadius.circular(7),
                                    child: CustomPaint(
                                      painter: _SampleStroke(pickedColor ?? presets.defaultColor, width, presets.isHighlighter, widget.overlap)),
                                  ),
                                ),
                              ),
                              if (adding && onAddColor != null) ...[
                                const SizedBox(height: 8),
                                Divider(height: 1, color: BrandTokens.of(context).line),
                                const SizedBox(height: 8),
                                // Without this wrap the canvas key bindings, which sit closer than the app-wide
                                // default text shortcuts, take keys such as Ctrl+Z from the hex field.
                                DefaultTextEditingShortcuts(
                                  child: ColorPickerPanel(
                                    initial: Color(pickedColor ?? presets.defaultColor),
                                    onAdd: (picked) => onAddColor!(picked.toARGB32()),
                                    onCancel: () => widget.onAdding?.call(false),
                                  ),
                                ),
                              ],
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
            ),
          );
        }),
      ),
    );
  }
}

/// A [Draggable] that only answers [devices], starting at once or after [hold].
class _DeviceDraggable extends Draggable<_PresetDrag> {
  const _DeviceDraggable({
    super.key,
    required super.data,
    required this.devices,
    this.hold,
    required super.feedback,
    required super.childWhenDragging,
    required super.onDragStarted,
    required super.onDragCompleted,
    required super.onDraggableCanceled,
    required super.child,
  }) : super(dragAnchorStrategy: childDragAnchorStrategy, maxSimultaneousDrags: 1);

  final Set<PointerDeviceKind> devices;
  final Duration? hold;

  @override
  MultiDragGestureRecognizer createRecognizer(GestureMultiDragStartCallback onStart) {
    final wait = hold;
    return (wait == null
        ? ImmediateMultiDragGestureRecognizer(supportedDevices: devices)
        : DelayedMultiDragGestureRecognizer(delay: wait, supportedDevices: devices))
      ..onStart = onStart;
  }
}

class _DashedCircle extends CustomPainter {
  const _DashedCircle(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5;
    final circle = Path()..addOval(Offset.zero & size);
    for (final metric in circle.computeMetrics()) {
      for (var d = 0.0; d < metric.length; d += 6) {
        canvas.drawPath(metric.extractPath(d, d + 3.5), paint);
      }
    }
  }

  @override
  bool shouldRepaint(_DashedCircle old) => old.color != color;
}

/// A color square, a hue bar and a hex code, with Cancel and Add.
class ColorPickerPanel extends StatefulWidget {
  const ColorPickerPanel({super.key, required this.initial, required this.onAdd, required this.onCancel});

  final Color initial;
  final ValueChanged<Color> onAdd;
  final VoidCallback onCancel;

  @override
  State<ColorPickerPanel> createState() => _ColorPickerPanelState();
}

class _ColorPickerPanelState extends State<ColorPickerPanel> {
  late HSVColor _hsv = HSVColor.fromColor(widget.initial.withValues(alpha: 1));
  late final _hex = TextEditingController(text: _hexOf(_hsv.toColor()));

  static String _hexOf(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  @override
  void dispose() {
    _hex.dispose();
    super.dispose();
  }

  void _set(HSVColor next) => setState(() {
    _hsv = next;
    _hex.text = _hexOf(next.toColor());
  });

  void _typed(String text) {
    final digits = text.trim().replaceFirst('#', '');
    if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(digits)) return;
    setState(() => _hsv = HSVColor.fromColor(Color(int.parse(digits, radix: 16)).withValues(alpha: 1)));
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final color = _hsv.toColor();
    Widget knob(Color fill) => Container(
      width: 18,
      height: 18,
      decoration: BoxDecoration(
        color: fill,
        shape: BoxShape.circle,
        border: Border.all(color: Colors.white, width: 2),
        boxShadow: const [BoxShadow(color: Colors.black54, blurRadius: 1, spreadRadius: 0.5)],
      ),
    );
    return Column(key: const ValueKey('color-picker'), mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      LayoutBuilder(builder: (context, box) {
        const height = 120.0;
        void pick(Offset at) => _set(_hsv
            .withSaturation((at.dx / box.maxWidth).clamp(0.0, 1.0))
            .withValue(1 - (at.dy / height).clamp(0.0, 1.0)));
        return Semantics(
          label: 'Color shade',
          child: GestureDetector(
            key: const ValueKey('color-picker-shade'),
            onPanDown: (d) => pick(d.localPosition),
            onPanUpdate: (d) => pick(d.localPosition),
            child: SizedBox(
              height: height,
              child: Stack(clipBehavior: Clip.none, children: [
                Positioned.fill(child: DecoratedBox(decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  color: HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor(),
                ))),
                Positioned.fill(child: DecoratedBox(decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  gradient: const LinearGradient(colors: [Colors.white, Colors.transparent]),
                ))),
                Positioned.fill(child: DecoratedBox(decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(8),
                  gradient: const LinearGradient(
                    begin: Alignment.bottomCenter, end: Alignment.topCenter, colors: [Colors.black, Colors.transparent]),
                ))),
                Positioned(left: _hsv.saturation * box.maxWidth - 9, top: (1 - _hsv.value) * height - 9, child: knob(color)),
              ]),
            ),
          ),
        );
      }),
      LayoutBuilder(builder: (context, box) {
        void pick(Offset at) => _set(_hsv.withHue((at.dx / box.maxWidth).clamp(0.0, 1.0) * 360));
        return Semantics(
          label: 'Hue',
          child: GestureDetector(
            key: const ValueKey('color-picker-hue'),
            onPanDown: (d) => pick(d.localPosition),
            onPanUpdate: (d) => pick(d.localPosition),
            child: SizedBox(
              height: 32,
              child: Stack(alignment: Alignment.centerLeft, clipBehavior: Clip.none, children: [
                Container(height: 14, decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(7),
                  gradient: LinearGradient(colors: [
                    for (var hue = 0.0; hue <= 360; hue += 60) HSVColor.fromAHSV(1, hue, 1, 1).toColor(),
                  ]),
                )),
                Positioned(left: _hsv.hue / 360 * box.maxWidth - 9, child: knob(HSVColor.fromAHSV(1, _hsv.hue, 1, 1).toColor())),
              ]),
            ),
          ),
        );
      }),
      Row(children: [
        Container(
          width: 28,
          height: 28,
          decoration: BoxDecoration(
            color: color,
            shape: BoxShape.circle,
            border: Border.all(color: t.graphite.withValues(alpha: 0.6), width: 1.5),
          ),
        ),
        const SizedBox(width: 8),
        Expanded(child: TextField(
          key: const ValueKey('color-picker-hex'),
          controller: _hex,
          onChanged: _typed,
          style: TextStyle(fontSize: 13, color: t.ink, fontFamily: 'monospace'),
          decoration: InputDecoration(
            isDense: true,
            labelText: 'Hex',
            filled: true,
            fillColor: t.desk,
            border: OutlineInputBorder(borderRadius: BorderRadius.circular(8)),
          ),
        )),
        const SizedBox(width: 6),
        OutlinedButton(
          onPressed: widget.onCancel,
          style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 10),
            foregroundColor: t.ink, side: BorderSide(color: t.line)),
          child: const Text('Cancel'),
        ),
        const SizedBox(width: 6),
        FilledButton(
          key: const ValueKey('color-picker-add'),
          onPressed: () => widget.onAdd(_hsv.toColor()),
          style: FilledButton.styleFrom(minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 12),
            backgroundColor: t.ink, foregroundColor: t.onInk),
          child: const Text('Add'),
        ),
      ]),
    ]);
  }
}

class _SampleStroke extends CustomPainter {
  _SampleStroke(this.color, this.width, this.isHighlighter, this.overlap);

  final int color;
  final double width;
  final bool isHighlighter;
  final HighlighterOverlap overlap;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..moveTo(14, size.height * 0.62);
    path.cubicTo(size.width * 0.35, size.height * 0.1, size.width * 0.6, size.height * 0.95,
      size.width - 14, size.height * 0.38);
    Paint stroke(Color color, double width) => Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round;
    if (!isHighlighter) {
      canvas.drawPath(path, stroke(Color(color), width));
      return;
    }
    canvas.drawLine(Offset(14, size.height / 2), Offset(size.width - 14, size.height / 2),
      stroke(const Color(DrawingPresets.darkInk), 2));
    paintHighlighter(canvas, null, color, overlap,
      (paint) => canvas.drawPath(path, stroke(paint.color, width)..blendMode = paint.blendMode));
  }

  @override
  bool shouldRepaint(_SampleStroke old) =>
      old.color != color || old.width != width || old.isHighlighter != isHighlighter || old.overlap != overlap;
}

/// Status pill shown beneath the top bar while pinch/wheel zoom or gesture pan is locked.
class ViewLockPill extends StatelessWidget {
  const ViewLockPill({
    super.key,
    required this.lockZoom,
    required this.lockPan,
    required this.onUnlock,
  });

  final bool lockZoom;
  final bool lockPan;
  final VoidCallback onUnlock;

  String get _label {
    if (lockZoom && lockPan) return 'View locked';
    if (lockZoom) return 'Zoom locked';
    return 'Pan locked';
  }

  @override
  Widget build(BuildContext context) {
    return Material(
      key: const ValueKey('view-lock-pill'),
      color: BrandTokens.of(context).desk,
      elevation: 2,
      shape: StadiumBorder(side: BorderSide(color: BrandTokens.of(context).line)),
      child: Padding(
        padding: const EdgeInsets.only(left: 12, right: 4),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.lock_outline, size: 16, color: BrandTokens.of(context).ink),
            const SizedBox(width: 6),
            Flexible(
              child: Text(
                _label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 12,
                  fontWeight: FontWeight.w600,
                  color: BrandTokens.of(context).ink,
                ),
              ),
            ),
            const SizedBox(width: 4),
            TextButton(
              onPressed: onUnlock,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.standard,
                minimumSize: const Size(64, 48),
                foregroundColor: BrandTokens.of(context).ink,
              ),
              child: const Text('Unlock'),
            ),
          ],
        ),
      ),
    );
  }
}

Widget canvasViewSection({
  required ToolPosition toolPosition,
  required ToolPosition? toolPositionOverride,
  required bool showInkToggle,
  required bool inkWanted,
  required MinimapPosition minimapPosition,
  required ZoomGaugePosition zoomGaugePosition,
  required bool keepHeaderHidden,
  required bool lockZoom,
  required bool lockPan,
  required ValueChanged<ToolPosition?> onSelectToolPosition,
  required ValueChanged<bool> onInkChanged,
  required ValueChanged<MinimapPosition> onMinimapPositionChanged,
  required ValueChanged<ZoomGaugePosition> onZoomGaugePositionChanged,
  required ValueChanged<bool> onKeepHeaderHiddenChanged,
  required ValueChanged<bool> onLockZoomChanged,
  required ValueChanged<bool> onLockPanChanged,
  required VoidCallback onExport,
  VoidCallback? onExportRecords,
}) => Builder(builder: (context) {
  final tokens = BrandTokens.of(context);
  final sectionTitle = Theme.of(context).textTheme.titleSmall;
  Widget placement<T>(
    String label, T value, List<DropdownMenuItem<T>> items, ValueChanged<T> onChanged,
  ) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 4),
    child: Row(children: [
      Expanded(child: Text(label, style: sectionTitle)),
      Semantics(
        label: label,
        child: InstantDropdown<T>(
          key: ValueKey(label),
          value: value,
          items: items,
          onChanged: (value) { if (value != null) onChanged(value); },
        ),
      ),
    ]),
  );
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('Display', style: sectionTitle),
        for (final (label, value, onChanged) in [
          ('Lock zoom', lockZoom, onLockZoomChanged),
          ('Lock pan', lockPan, onLockPanChanged),
        ])
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(label),
            value: value,
            onChanged: onChanged,
          ),
        Divider(height: 24, color: tokens.line),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(child: Text('Tool position', style: sectionTitle)),
              Semantics(
                label: 'Tool position',
                child: InstantDropdown<ToolPosition?>(
                  key: const ValueKey('canvas-tool-position'),
                  value: toolPositionOverride,
                  items: const [
                    DropdownMenuItem(value: null, child: Text('Default')),
                    DropdownMenuItem(value: ToolPosition.top, child: Text('Top')),
                    DropdownMenuItem(value: ToolPosition.bottom, child: Text('Bottom')),
                    DropdownMenuItem(value: ToolPosition.left, child: Text('Left')),
                    DropdownMenuItem(value: ToolPosition.right, child: Text('Right')),
                  ],
                  onChanged: onSelectToolPosition,
                ),
              ),
            ],
          ),
        ),
        placement('Zoom gauge', zoomGaugePosition, [
          DropdownMenuItem(
            value: ZoomGaugePosition.left,
            enabled: toolPosition != ToolPosition.left,
            child: const Text('Left'),
          ),
          DropdownMenuItem(
            value: ZoomGaugePosition.right,
            enabled: toolPosition != ToolPosition.right,
            child: const Text('Right'),
          ),
          const DropdownMenuItem(value: ZoomGaugePosition.off, child: Text('Off')),
        ], onZoomGaugePositionChanged),
        if (toolPosition == ToolPosition.left || toolPosition == ToolPosition.right)
          const Text('The gauge cannot have the same position as the drawing toolbar.'),
        placement('Minimap', minimapPosition, const [
          DropdownMenuItem(value: MinimapPosition.topLeft, child: Text('Top left')),
          DropdownMenuItem(value: MinimapPosition.topRight, child: Text('Top right')),
          DropdownMenuItem(value: MinimapPosition.bottomLeft, child: Text('Bottom left')),
          DropdownMenuItem(value: MinimapPosition.bottomRight, child: Text('Bottom right')),
          DropdownMenuItem(value: MinimapPosition.off, child: Text('Off')),
        ], onMinimapPositionChanged),
        SwitchListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          title: const Text('Keep Back and Settings hidden'),
          subtitle: const Text('Tap either top corner to reveal its button.'),
          value: keepHeaderHidden,
          onChanged: onKeepHeaderHiddenChanged,
        ),
        Divider(height: 24, color: tokens.line),
        if (showInkToggle)
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Ink layer'),
            value: inkWanted,
            onChanged: onInkChanged,
          ),
        const SizedBox(height: 8),
        for (final (label, icon, onPressed) in [
          ('Export', Icons.upload_file_outlined, onExport),
          if (onExportRecords != null) ('Export run records', Icons.timeline, onExportRecords),
        ]) ...[
          OutlinedButton.icon(
            onPressed: onPressed,
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.standard,
              foregroundColor: tokens.ink,
              side: BorderSide(color: tokens.line),
              minimumSize: const Size(120, 48),
            ),
            icon: Icon(icon),
            label: Text(label),
          ),
          const SizedBox(height: 8),
        ],
      ],
    ),
  );
});

/// One-time device popup shown after the first pen stroke lifts.
Future<void> showPenDetectedDialog({
  required BuildContext context,
  required bool initialPalmRejection,
  required bool initialFingerToPan,
  required Future<void> Function({required bool palmRejection, required bool fingerToPan})
  onChanged,
}) {
  return showDialog<void>(
    context: context,
    builder: (context) => _PenDetectedDialog(
      initialPalmRejection: initialPalmRejection,
      initialFingerToPan: initialFingerToPan,
      onChanged: onChanged,
    ),
  );
}

class _PenDetectedDialog extends StatefulWidget {
  const _PenDetectedDialog({
    required this.initialPalmRejection,
    required this.initialFingerToPan,
    required this.onChanged,
  });

  final bool initialPalmRejection;
  final bool initialFingerToPan;
  final Future<void> Function({required bool palmRejection, required bool fingerToPan})
  onChanged;

  @override
  State<_PenDetectedDialog> createState() => _PenDetectedDialogState();
}

class _PenDetectedDialogState extends State<_PenDetectedDialog> {
  late bool _palmRejection = widget.initialPalmRejection;
  late bool _fingerToPan = widget.initialFingerToPan;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Container(
                    width: 40,
                    height: 40,
                    decoration: BoxDecoration(
                      color: BrandTokens.of(context).desk,
                      borderRadius: BorderRadius.circular(10),
                    ),
                    child: Icon(Icons.edit, color: BrandTokens.of(context).ink, size: 20),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      'Pen detected',
                      style: TextStyle(
                        fontSize: 18,
                        fontWeight: FontWeight.w600,
                        color: BrandTokens.of(context).ink,
                      ),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              Text(
                'Tune how touch behaves while you draw. You can change these anytime in Settings.',
                style: TextStyle(fontSize: 13, height: 1.4, color: BrandTokens.of(context).graphite),
              ),
              const SizedBox(height: 12),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Palm rejection'),
                subtitle: const Text('Ignore touch while your pen is active'),
                activeThumbColor: BrandTokens.of(context).ink,
                value: _palmRejection,
                onChanged: (value) async {
                  setState(() => _palmRejection = value);
                  await widget.onChanged(
                    palmRejection: value,
                    fingerToPan: _fingerToPan,
                  );
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('Finger to pan'),
                subtitle: const Text('Drag with one finger to pan the canvas'),
                activeThumbColor: BrandTokens.of(context).ink,
                value: _fingerToPan,
                onChanged: (value) async {
                  setState(() => _fingerToPan = value);
                  await widget.onChanged(
                    palmRejection: _palmRejection,
                    fingerToPan: value,
                  );
                },
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: Semantics(
                  button: true,
                  label: 'Done',
                  child: Tooltip(
                    message: 'Done',
                    child: FilledButton(
                      onPressed: () => Navigator.of(context).pop(),
                      style: FilledButton.styleFrom(
                        visualDensity: VisualDensity.standard,
                        backgroundColor: BrandTokens.of(context).ink,
                        minimumSize: const Size(88, 48),
                      ),
                      child: const Text('Done'),
                    ),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

/// Lasso or Rectangle, opened by tapping the active Select button.
class SelectModePopover extends StatelessWidget {
  const SelectModePopover({super.key, required this.mode, required this.onChanged});

  final core.SelectMode mode;
  final ValueChanged<core.SelectMode> onChanged;

  @override
  Widget build(BuildContext context) => _ModePopover(
    title: 'Select with',
    selected: mode,
    onChanged: onChanged,
    options: const [
      (core.SelectMode.lasso, DockToolKind.lasso, 'Lasso', 'Select with Lasso'),
      (core.SelectMode.rectangle, DockToolKind.rectangle, 'Rectangle', 'Select with Rectangle'),
    ],
  );
}

/// Erase part or Erase stroke, opened by tapping the active Eraser.
class EraserModePopover extends StatelessWidget {
  const EraserModePopover({super.key, required this.mode, required this.onChanged});

  final EraserMode mode;
  final ValueChanged<EraserMode> onChanged;

  @override
  Widget build(BuildContext context) => _ModePopover(
    title: 'Eraser',
    selected: mode,
    onChanged: onChanged,
    options: const [
      (EraserMode.part, DockToolKind.erasePart, 'Erase part', 'Erase part'),
      (EraserMode.stroke, DockToolKind.eraseStroke, 'Erase stroke', 'Erase stroke'),
    ],
  );
}

/// Additional canvas toolbar options, opened by tapping the three-dots button in the dock.
class DockMoreOptionsPopover extends StatelessWidget {
  const DockMoreOptionsPopover({
    super.key,
    this.onAddImage,
    this.onEmbeds,
    required this.floatingPaletteVisible,
    required this.onFloatingPaletteChanged,
  });

  final VoidCallback? onAddImage;
  final VoidCallback? onEmbeds;
  final bool floatingPaletteVisible;
  final ValueChanged<bool> onFloatingPaletteChanged;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.line)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 220, maxWidth: 256),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (onAddImage case final addImage?) ...[
                Semantics(
                  button: true,
                  child: InkWell(
                    key: const ValueKey('dock-add-image'),
                    onTap: addImage,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 14),
                        child: Row(children: [
                          Icon(Icons.add_photo_alternate, size: 24, color: t.ink),
                          const SizedBox(width: 12),
                          Text('Add image', style: TextStyle(fontSize: 14, fontWeight: FontWeight.w500, color: t.ink)),
                          const Spacer(),
                          ExcludeSemantics(child: Container(
                            padding: const EdgeInsets.symmetric(horizontal: 4),
                            decoration: BoxDecoration(
                              border: Border.all(color: t.penTip),
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: Text('NEW', style: TextStyle(fontSize: 10, fontWeight: FontWeight.w700,
                              letterSpacing: 0.3, color: t.penTip)),
                          )),
                        ]),
                      ),
                    ),
                  ),
                ),
                Divider(height: 9, thickness: 1, color: t.line),
              ],
              if (onEmbeds case final embeds?) ...[
                ListTile(
                  minTileHeight: 48,
                  leading: Icon(Icons.image_outlined, color: t.ink),
                  title: const Text('Embeds'),
                  onTap: embeds,
                ),
                Divider(height: 9, thickness: 1, color: t.line),
              ],
              SwitchListTile(
                key: const ValueKey('floating-palette-switch'),
                dense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 14),
                title: Text('Floating palette', style: _popoverLabelStyle(context)),
                subtitle: Text(
                  'Show quick color & size circle',
                  style: TextStyle(fontSize: 12, color: t.graphite),
                ),
                value: floatingPaletteVisible,
                onChanged: onFloatingPaletteChanged,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ModePopover<T> extends StatelessWidget {
  const _ModePopover({required this.title, required this.selected, required this.onChanged, required this.options});

  final String title;
  final T selected;
  final ValueChanged<T> onChanged;
  final List<(T, DockToolKind, String, String)> options;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.line)),
      child: Padding(
        padding: const EdgeInsets.all(10),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          Text(title, style: _popoverLabelStyle(context)),
          const SizedBox(height: 6),
          Row(mainAxisSize: MainAxisSize.min, children: [
            for (final (i, (option, kind, label, semantics)) in options.indexed) ...[
              if (i > 0) const SizedBox(width: 4),
              Semantics(
                button: true,
                selected: option == selected,
                label: semantics,
                excludeSemantics: true,
                child: OutlinedButton.icon(
                  onPressed: () => onChanged(option),
                  icon: CustomPaint(size: const Size(14, 26), painter: DockToolPainter(kind: kind, tokens: t)),
                  label: Text(label),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.standard,
                    minimumSize: const Size(48, 48),
                    backgroundColor: option == selected ? t.desk : null,
                    foregroundColor: t.ink,
                    side: BorderSide(color: option == selected ? t.ink : t.line),
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
                  ),
                ),
              ),
            ],
          ]),
        ]),
      ),
    );
  }
}

/// Clone, Cut, Copy and Delete for the current selection; with one image alone, Float on screen and
/// Layer first, in two rows of three when one row does not fit.
class SelectionActionBar extends StatelessWidget {
  const SelectionActionBar({
    super.key,
    required this.count,
    this.twoRows = false,
    this.hasEmbed = false,
    required this.onClone,
    required this.onCut,
    required this.onCopy,
    required this.onDelete,
    this.onFloat,
    this.onLayer,
  });

  /// Bar size, for placing it: 48 px buttons, dividers and padding.
  static Size sizeFor({required bool image, bool twoRows = false}) => !image
      ? (twoRows ? const Size(2 * 48 + 8, 2 * 48 + 8) : const Size(4 * 48 + 9 + 8, 56))
      : twoRows
          ? const Size(3 * 48 + 8, 2 * 48 + 8)
          : const Size(6 * 48 + 18 + 8, 56);

  /// Where the Layer button sits in a bar with one image, in either layout.
  static const layerButton = Rect.fromLTWH(4 + 48, 4, 48, 48);

  final int count;

  final bool twoRows;
  final bool hasEmbed;
  final VoidCallback onClone;
  final VoidCallback onCut;
  final VoidCallback onCopy;
  final VoidCallback onDelete;

  /// Both set when the selection is one image.
  final VoidCallback? onFloat;
  final VoidCallback? onLayer;

  Widget _button(BuildContext context, IconData icon, String tooltip, String label, VoidCallback onPressed, {Color? color}) => IconButton(
    style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48)),
    icon: Icon(icon, color: color ?? BrandTokens.of(context).ink, semanticLabel: label),
    tooltip: tooltip,
    onPressed: onPressed,
  );

  @override
  Widget build(BuildContext context) {
    final divider = SizedBox(height: 32, child: VerticalDivider(width: 9, color: BrandTokens.of(context).line));
    final image = onFloat != null && onLayer != null;
    final float = image ? _button(context, Icons.picture_in_picture, 'Float on screen', 'Float on screen', onFloat!) : null;
    final layer = image ? _button(context, Icons.layers, 'Layer: move up or down', 'Layer', onLayer!) : null;
    final clone = _button(context, Icons.library_add, 'Clone (Ctrl+D)', 'Clone', onClone);
    final cut = _button(context, Icons.content_cut, 'Cut (Ctrl+X)', 'Cut', onCut);
    final copy = _button(context, Icons.content_copy, 'Copy (Ctrl+C)', 'Copy', onCopy);
    final delete = _button(context, Icons.delete, 'Delete (Del)',
      image ? 'Delete 1 image' : hasEmbed ? 'Delete $count items' : 'Delete $count ${count == 1 ? 'stroke' : 'strokes'}', onDelete,
      color: BrandTokens.of(context).danger);
    return Material(
      color: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: BrandTokens.of(context).line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: twoRows
            ? Column(mainAxisSize: MainAxisSize.min, children: [
                Row(mainAxisSize: MainAxisSize.min, children: image ? [float!, layer!, clone] : [clone, cut]),
                Row(mainAxisSize: MainAxisSize.min, children: image ? [cut, copy, delete] : [copy, delete]),
              ])
            : Row(mainAxisSize: MainAxisSize.min, children: [
                if (image) ...[float!, layer!, divider],
                clone,
                cut,
                copy,
                divider,
                delete,
              ]),
      ),
    );
  }
}

/// An embed's place in its layer group, counted from the top.
String layerPlace(int index, int count) => index == 0
    ? 'on top'
    : index == count - 1
        ? 'at the bottom'
        : '${index + 1} of $count from the top';

/// Move to top, up, down and to bottom for one embed, disabled at the ends. With nothing to order it
/// against, it says why instead.
class LayerMenu extends StatelessWidget {
  const LayerMenu({
    super.key,
    required this.name,
    required this.index,
    required this.count,
    required this.keys,
    required this.onStep,
    this.note,
  });

  final String name;

  /// From the top of its group.
  final int index;
  final int count;

  /// The shortcut of each step, as shown.
  final Map<core.LayerStep, String> keys;
  final ValueChanged<core.LayerStep> onStep;

  /// Why the order cannot change; shown alone.
  final String? note;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final sub = TextStyle(fontSize: 12, color: t.graphite);
    final note = this.note;
    Widget row(core.LayerStep step, IconData icon, String label, bool enabled) => Semantics(
      button: true,
      enabled: enabled,
      label: label,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: InkWell(
          key: ValueKey('layer-${step.name}'),
          autofocus: enabled && (step == core.LayerStep.top || (index == 0 && step == core.LayerStep.down)),
          onTap: enabled ? () => onStep(step) : null,
          child: ExcludeSemantics(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(children: [
                  Icon(icon, size: 24, color: enabled ? t.ink : t.graphite.withValues(alpha: 0.55)),
                  const SizedBox(width: 12),
                  Expanded(child: Text(label, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14,
                    fontWeight: FontWeight.w500, color: enabled ? t.ink : t.graphite.withValues(alpha: 0.55)))),
                  const SizedBox(width: 8),
                  Text(keys[step] ?? '', style: sub),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
    return Material(
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.line)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 220, maxWidth: 256),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: note != null
              ? Semantics(liveRegion: true, child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
                  child: Text(note, style: sub),
                ))
              : Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 6),
                    child: Text('$name · ${layerPlace(index, count)}', style: sub),
                  ),
                  row(core.LayerStep.top, Icons.vertical_align_top, 'Move to top', index > 0),
                  row(core.LayerStep.up, Icons.arrow_upward, 'Move up', index > 0),
                  row(core.LayerStep.down, Icons.arrow_downward, 'Move down', index < count - 1),
                  row(core.LayerStep.bottom, Icons.vertical_align_bottom, 'Move to bottom', index < count - 1),
                ]),
        ),
      ),
    );
  }
}

/// A one-time hint chip with a dismiss button.
class OneTimeHint extends StatelessWidget {
  const OneTimeHint({super.key, required this.text, required this.onDismiss});

  final String text;
  final VoidCallback onDismiss;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.ink,
      shape: const StadiumBorder(),
      elevation: 3,
      child: Padding(
        padding: const EdgeInsets.only(left: 16),
        child: Row(mainAxisSize: MainAxisSize.min, children: [
          Flexible(child: Text(text, style: TextStyle(color: t.onInk, fontSize: 13, fontWeight: FontWeight.w500))),
          IconButton(
            tooltip: 'Dismiss hint',
            style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48)),
            icon: Icon(Icons.close, size: 18, color: t.onInk, semanticLabel: 'Dismiss hint'),
            onPressed: onDismiss,
          ),
        ]),
      ),
    );
  }
}

