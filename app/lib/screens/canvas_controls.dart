import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/rust_engine.dart' show dashSample;
import '../canvas/render/embed_images.dart' show EmbedKindName;
import '../canvas/render/highlighter.dart' show inkPaint;
import '../canvas/render/paper_painter.dart' show isDarkPaper;
import '../settings.dart';
import '../src/rust/api.dart' show EmbedKind, EmbedListItem, LayerRoom, LayerStep, SelectMode, ShapeKind;
import 'action_strip.dart';
import 'color_picker_panel.dart';
import 'instant_dropdown.dart';
import 'settings_sheet.dart' show OneFingerChoice;
import '../theme/brand.dart';
import 'compact_switch.dart';
import '../theme/endless_sheet.dart';
import '../theme/wordmark.dart';
import 'desktop_window.dart';

class CanvasTopBar extends StatelessWidget {
  const CanvasTopBar({
    super.key,
    required this.title,
    required this.onMore,
    required this.onBookmarks,
    required this.onCopyArea,
    required this.onSearch,
    required this.onAssistant,
    required this.onEmbeds,
    required this.onPages,
    required this.onHelp,
    required this.topDock,
    required this.shortcuts,
    required this.windowControls,
    required this.insets,
    this.onBack,
    this.onRename,
    this.cardKey,
    this.onRevealBack,
    this.onRevealSettings,
  });

  static const actionSize = 48.0;
  static double optionsWidth(bool pages) => actionSize * (pages ? 8 : 7);

  static TextStyle titleStyle(BuildContext context) => Theme.of(context).textTheme.bodyMedium!.copyWith(
    fontSize: 15,
    fontWeight: MediaQuery.boldTextOf(context) ? FontWeight.bold : FontWeight.w600,
    color: BrandTokens.of(context).ink,
  );

  static double titleWidth(double text, {required bool back}) =>
      math.min(_maxTitleWidth, 2 * 2 + (back ? actionSize + 2 : 16) + text + 16);

  static const _maxTitleWidth = 420.0;

  final String title;
  final VoidCallback? onBack;
  final VoidCallback? onRename;
  final VoidCallback onMore;
  final VoidCallback onBookmarks;
  final VoidCallback onCopyArea;
  final VoidCallback onSearch;
  final VoidCallback onAssistant;
  final VoidCallback onEmbeds;
  final VoidCallback? onPages;
  final VoidCallback onHelp;
  final bool topDock;
  final bool shortcuts;
  final bool windowControls;
  final EdgeInsets insets;
  final Key? cardKey;
  final VoidCallback? onRevealBack;
  final VoidCallback? onRevealSettings;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final hidden = onRevealBack != null || onRevealSettings != null;
    final width = MediaQuery.sizeOf(context).width - insets.horizontal;
    final available = width - (windowControls ? DesktopWindowButtons.width : 0);
    final brand = !topDock && available >= 620;
    final narrow = available < 300;
    final tight = onBack != null && available < actionSize * 4 + 10;
    Widget action(String key, String label, IconData icon, VoidCallback? press) => IconButton(
      key: ValueKey(key),
      style: tight ? IconButton.styleFrom(minimumSize: const Size(40, actionSize), tapTargetSize: MaterialTapTargetSize.shrinkWrap) : null,
      tooltip: label,
      icon: Icon(icon, size: 20, semanticLabel: label == 'More' ? 'Canvas settings' : label),
      onPressed: press,
    );
    final titleLabel = Text(
      title,
      maxLines: 1,
      overflow: TextOverflow.ellipsis,
      style: titleStyle(context),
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
    return DecoratedBox(
      decoration: BoxDecoration(
        color: hidden ? null : t.surface,
        border: hidden ? null : Border(bottom: BorderSide(color: t.line)),
      ),
      child: Padding(
        padding: insets,
        child: Stack(children: [
          if (windowControls)
            Positioned.fill(child: GestureDetector(
              behavior: HitTestBehavior.opaque,
              excludeFromSemantics: true,
              onPanStart: (_) => DesktopWindow.move(),
              onDoubleTap: DesktopWindow.maximize,
            )),
          Row(children: [
            Expanded(child: Align(
              alignment: AlignmentDirectional.centerStart,
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: _maxTitleWidth),
                child: revealable(Material(
                  key: cardKey,
                  color: t.surface,
                  child: SizedBox(height: actionSize, child: Row(mainAxisSize: MainAxisSize.min, children: [
                    if (onBack != null)
                      IconButton(tooltip: 'Back', icon: Semantics(label: 'Back to canvases', child: EndlessSheet.header), onPressed: onBack)
                    else if (brand)
                      Padding(padding: const EdgeInsets.symmetric(horizontal: 9), child: EndlessSheet.header),
                    if (brand) ...[
                      const Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: Wordmark(size: 23))),
                      SizedBox(height: 22, child: VerticalDivider(width: 36, color: t.line)),
                    ],
                    Flexible(child: Padding(
                      padding: EdgeInsetsDirectional.only(start: brand ? 0 : onBack == null ? 18 : 4, end: 18),
                      child: onRename == null ? titleLabel : Tooltip(
                        message: 'Double-click to rename',
                        child: Semantics(onTap: onRename, child: GestureDetector(onDoubleTap: onRename, child: titleLabel)),
                      ),
                    )),
                  ])),
                ), onRevealBack, 'Show Back'),
              ),
            )),
            const SizedBox(width: 8),
            revealable(Material(
              color: t.surface,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (shortcuts) ...[
                  action('header-copy-area', 'Screenshot', Icons.crop, onCopyArea),
                  action('header-search', 'Search this canvas', Icons.search, onSearch),
                  action('header-embeds', 'Embeds', Icons.widgets_outlined, onEmbeds),
                ],
                if (!narrow) action('header-bookmarks', 'Open bookmarks', Icons.bookmark_border, onBookmarks),
                if (!narrow && onPages != null) action('header-pages', 'Pages', Icons.article_outlined, onPages),
                action('header-assistant', 'Assistant', Icons.auto_awesome_outlined, onAssistant),
                action('inspector-button', 'More', Icons.tune, onMore),
                action('header-help', 'Help', Icons.help_outline, onHelp),
              ]),
            ), onRevealSettings, 'Show Canvas settings'),
            if (windowControls) const DesktopWindowButtons(),
          ]),
        ]),
      ),
    );
  }
}

String _px(double width) =>
    width == width.roundToDouble() ? width.toStringAsFixed(0) : width.toStringAsFixed(1);

class _ToolMenu extends StatelessWidget {
  const _ToolMenu({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      clipBehavior: Clip.antiAlias,
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 4,
      shadowColor: t.shadow.withValues(alpha: .22),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: t.line)),
      child: child,
    );
  }
}

class _ToolHeading extends StatelessWidget {
  const _ToolHeading(this.title, this.close, {this.settings});

  final Widget? settings;
  final String title;
  final VoidCallback? close;

  @override
  Widget build(BuildContext context) => Row(children: [
    const SizedBox(width: 4),
    Expanded(child: Text(title, style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: BrandTokens.of(context).ink))),
    ?settings,
    if (close != null)
      IconButton(
        tooltip: title == 'More' ? 'Close more options' : 'Close ${title.toLowerCase()} options',
        onPressed: close,
        icon: const Icon(Icons.close, size: 20),
      ),
  ]);
}

class DrawingStylePopover extends StatefulWidget {
  final DeviceSettings? pens;
  final ShapePopover? shapes;
  final Widget? extraSetting;
  final ValueChanged<PenKind>? onPen;
  const DrawingStylePopover({
    this.pens,
    this.shapes,
    this.extraSetting,
    this.onPen,
    super.key,
    required this.presets,
    this.onPreset,
    required this.color,
    required this.width,
    required this.onChanged,
    required this.overlap,
    required this.onOverlapChanged,
    this.redTrail = false,
    this.onRedTrail,
    this.smoothing = 0.5,
    this.prediction = false,
    this.onSmoothingChanged,
    this.onPredictionChanged,
    this.forSelection = false,
    this.onColor,
    this.onWidth,
    this.onAddColor,
    this.onPickColor,
    this.onMoveColor,
    this.onMoveSize,
    this.onAddSize,
    this.onClose,
    this.adding = false,
    this.onAdding,
    this.paperColor = 0xFFFFFFFF,
  });

  final VoidCallback? onPreset;
  final BrushPresets presets;
  final int paperColor;

  final ValueChanged<int>? onAddColor;
  final Future<int?> Function()? onPickColor;

  final void Function(int from, int? to)? onMoveColor;
  final void Function(int from, int? to)? onMoveSize;
  final VoidCallback? onAddSize;
  final VoidCallback? onClose;

  final bool adding;
  final ValueChanged<bool>? onAdding;
  final bool forSelection;
  final ValueChanged<int>? onColor;
  final ValueChanged<double>? onWidth;

  final int? color;
  final double width;
  final void Function(int color, double width) onChanged;
  final HighlighterOverlap overlap;
  final ValueChanged<HighlighterOverlap> onOverlapChanged;
  final bool redTrail;
  final ValueChanged<bool>? onRedTrail;
  final double smoothing;
  final bool prediction;
  final ValueChanged<double>? onSmoothingChanged;
  final ValueChanged<bool>? onPredictionChanged;

  @override
  State<DrawingStylePopover> createState() => _DrawingStylePopoverState();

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
    final inlineAdd = kind == _PresetKind.size && items.length <= quickLimit && addButton != null;
    final count = math.min(quickLimit, items.length);
    final extras = items.skip(count).toList();
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Semantics(
          container: true,
          label: kind == _PresetKind.color ? 'Quick colors' : 'Quick sizes',
          child: Container(
            padding: EdgeInsets.symmetric(horizontal: boxPad, vertical: 1),
            decoration: BoxDecoration(
              color: BrandTokens.of(context).desk,
              borderRadius: BorderRadius.circular(9),
            ),
            child: widget.onPreset != null || widget.shapes != null ? Wrap(
              spacing: spacing,
              children: [
                ...items.take(count),
                if (inlineAdd) addButton else if (count < quickLimit) SizedBox(width: slotWidth, height: slotHeight),
              ],
            ) : Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                for (var i = 0; i < count; i++) ...[
                  if (i > 0 && spacing > 0) SizedBox(width: spacing),
                  items[i],
                ],
                if (inlineAdd) addButton else if (count < quickLimit) ...[
                  if (count > 0 && spacing > 0) SizedBox(width: spacing),
                  SizedBox(width: slotWidth, height: slotHeight),
                ],
              ],
            ),
          ),
        ),
        if (extras.isNotEmpty || (!inlineAdd && addButton != null))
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
    final toolName = widget.shapes == null ? presets.name : 'Shapes';
    final t = BrandTokens.of(context);
    final paper = !presets.isHighlighter && DrawingStylePopover.previewOnPaper(Color(pickedColor ?? presets.defaultColor), t.surface);
    return _ToolMenu(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 312),
        child: LayoutBuilder(builder: (context, constraints) {
          final compact = constraints.maxWidth < 304;
          final outerPad = compact ? 2.0 : math.min(8.0, (constraints.maxWidth - 296) / 2);
          final boxPad = compact ? 1.5 : 4.0;
          final contentInset = EdgeInsets.symmetric(horizontal: compact ? 8 : 0);
          return Padding(
            padding: EdgeInsets.symmetric(horizontal: outerPad, vertical: 5),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: contentInset,
                  child: Row(children: [
                    Expanded(child: Text(
                      forSelection ? 'Selected ${toolName.toLowerCase()} strokes' : widget.shapes != null ? toolName : '$toolName color',
                      style: TextStyle(fontSize: 16, fontWeight: FontWeight.w700, color: t.ink),
                    )),
                    if (_drag != null) _trash(t),
                    if (!forSelection)
                      IconButton(
                        tooltip: 'How presets work',
                        isSelected: _showHelp,
                        icon: const Icon(Icons.help_outline, size: 19),
                        onPressed: () => setState(() {
                          _showHelp = !_showHelp;
                          if (_showHelp) _showSettings = false;
                        }),
                      ),
                    if (!forSelection &&
                        (widget.onSmoothingChanged != null || widget.onPredictionChanged != null || widget.extraSetting != null))
                      IconButton(
                        key: const ValueKey('tool-settings-button'),
                        tooltip: '$toolName settings',
                        isSelected: _showSettings,
                        icon: const Icon(Icons.tune, size: 19),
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
                                    if (presets.isHighlighter && widget.onRedTrail != null)
                                      SegmentedButton<bool>(
                                        showSelectedIcon: false,
                                        segments: const [
                                          ButtonSegment(value: false, label: Text('Highlight')),
                                          ButtonSegment(value: true, label: Text('Red trail')),
                                        ],
                                        selected: {widget.redTrail},
                                        onSelectionChanged: (value) => widget.onRedTrail!(value.single),
                                      ),
                                    const SizedBox(height: 6),
                                    if (widget.shapes == null) ...[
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
                                      CompactSwitchTile(
                                        key: const ValueKey('tool-prediction-switch'),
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
                                    ?widget.extraSetting,
                                  ],
                                ),
                              ),
                            ),
                          ),
                        if (widget.shapes case final shapes?)
                          Padding(padding: contentInset.add(const EdgeInsets.only(bottom: 8)), child: shapes),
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
                                    onTap: () { _color(value); widget.onPreset?.call(); },
                                    child: SizedBox.square(
                                      dimension: 48,
                                      child: Center(
                                        child: Container(
                                          width: 22,
                                          height: 22,
                                          decoration: BoxDecoration(
                                            color: Color(value),
                                            shape: BoxShape.circle,
                                            border: Border.all(
                                              color: BrandTokens.of(context).graphite,
                                              width: 1.5,
                                            ),
                                            boxShadow: value == color
                                                ? [
                                                    BoxShadow(color: BrandTokens.of(context).surface, spreadRadius: 2),
                                                    BoxShadow(color: t.accent, spreadRadius: 3.5),
                                                  ]
                                                : null,
                                          ),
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
                          slotWidth: 56,
                          slotHeight: 48,
                          boxPad: boxPad,
                          spacing: 4,
                          items: [
                            for (final (index, size) in presets.sizes.indexed)
                              _movable(_PresetKind.size, index, SizedBox(width: 56, child: Tooltip(
                                message: '${_px(size)} px',
                                child: Semantics(
                                  button: true,
                                  selected: size == width,
                                  label: '$toolName size ${_px(size)} px',
                                  excludeSemantics: true,
                                  child: OutlinedButton(
                                    onPressed: () { _width(size); widget.onPreset?.call(); },
                                    style: OutlinedButton.styleFrom(
                                      minimumSize: const Size(48, 30),
                                      tapTargetSize: MaterialTapTargetSize.padded,
                                      padding: EdgeInsets.zero,
                                      backgroundColor: size == width ? t.selected : t.desk,
                                      foregroundColor: t.ink,
                                      side: BorderSide(
                                        color: size == width ? t.accent : t.edge),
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
                                Row(children: [
                                  Expanded(child: Text('When highlighters overlap', style: _popoverLabelStyle(context))),
                                  const SizedBox(width: 6),
                                  Flexible(child: ConstrainedBox(
                                    constraints: const BoxConstraints(maxWidth: 140),
                                    child: InstantDropdown<HighlighterOverlap>(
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
                                  )),
                                ]),
                                const SizedBox(height: 6),
                              ],
                              if (widget.pens case final pens?)
                                _PenSamples(pens, widget.onPen!)
                              else if (!forSelection && widget.shapes == null) ExcludeSemantics(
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
                                      painter: presets.isHighlighter
                                          ? _HighlighterSample(pickedColor ?? presets.defaultColor, width, widget.overlap, widget.paperColor)
                                          : _SampleStroke(pickedColor ?? presets.defaultColor, width)),
                                  ),
                                ),
                              ),
                              if (adding && onAddColor != null) ...[
                                const SizedBox(height: 8),
                                Divider(height: 1, color: BrandTokens.of(context).divider),
                                const SizedBox(height: 8),
                                DefaultTextEditingShortcuts(
                                  child: ColorPickerPanel(
                                    initial: Color(pickedColor ?? presets.defaultColor),
                                    onPick: widget.onPickColor,
                                    full: presets.colors.length >= BrushPresets.savedColorLimit,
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

class _SampleStroke extends CustomPainter {
  _SampleStroke(this.color, this.width);

  final int color;
  final double width;

  @override
  void paint(Canvas canvas, Size size) {
    final path = Path()..moveTo(14, size.height * 0.62);
    path.cubicTo(size.width * 0.35, size.height * 0.1, size.width * 0.6, size.height * 0.95,
      size.width - 14, size.height * 0.38);
    canvas.drawPath(path, Paint()
      ..color = Color(color)
      ..style = PaintingStyle.stroke
      ..strokeWidth = width
      ..strokeCap = StrokeCap.round);
  }

  @override
  bool shouldRepaint(_SampleStroke old) => old.color != color || old.width != width;
}

class _HighlighterSample extends CustomPainter {
  _HighlighterSample(this.color, this.width, this.overlap, this.paperColor);

  static const _scale = 0.4;

  final int color;
  final double width;
  final HighlighterOverlap overlap;
  final int paperColor;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawRect(Offset.zero & size, Paint()..color = Color(paperColor));
    final (ink, blend) = inkPaint(color, highlighter: true, darkPaper: isDarkPaper(paperColor), overlap: overlap);
    final paint = Paint()
      ..color = Color(ink)
      ..blendMode = blend
      ..strokeWidth = width * _scale
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(14, size.height / 2), Offset(size.width - 14, size.height / 2), paint);
    canvas.drawLine(Offset(size.width * 0.4, size.height * 1.4), Offset(size.width * 0.6, size.height * -0.4), paint);
  }

  @override
  bool shouldRepaint(_HighlighterSample old) =>
      old.color != color || old.width != width || old.overlap != overlap || old.paperColor != paperColor;
}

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
      shape: StadiumBorder(side: BorderSide(color: BrandTokens.of(context).edge)),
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

Widget _menuSwitch(String label, bool value, ValueChanged<bool> onChanged, TextStyle style, {Key? key}) =>
    MergeSemantics(
      child: InkWell(
        key: key,
        onTap: () => onChanged(!value),
        child: Row(children: [
          Expanded(child: Text(label, style: style)),
          SizedBox(
            height: 32,
            child: Center(child: CompactSwitch(value: value, onChanged: onChanged)),
          ),
        ]),
      ),
    );

Widget canvasViewSection({
  required ToolPosition toolPosition,
  required ToolPosition? toolPositionOverride,
  required MinimapPosition minimapPosition,
  required ZoomGaugePosition zoomGaugePosition,
  required CanvasLayout layout,
  ({bool hidden, ValueChanged<bool> toggle})? statusBar,
  required bool lockZoom,
  required bool lockPan,
  required bool embedsOverTools,
  required ValueChanged<bool> onEmbedsOverToolsChanged,
  required ValueChanged<ToolPosition?> onSelectToolPosition,
  required ValueChanged<MinimapPosition> onMinimapPositionChanged,
  required ValueChanged<ZoomGaugePosition> onZoomGaugePositionChanged,
  required ValueChanged<CanvasLayout> onLayoutChanged,
  required ValueChanged<bool> onLockZoomChanged,
  required ValueChanged<bool> onLockPanChanged,
  required VoidCallback onExport,
  VoidCallback? onExportRecords,
  VoidCallback? onEmbeds,
}) => Builder(builder: (context) {
  final tokens = BrandTokens.of(context);
  final sectionTitle = TextStyle(fontSize: 14, color: tokens.ink);
  Widget field(String label, Widget dropdown) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 2),
    child: LayoutBuilder(builder: (context, constraints) => Row(children: [
      Expanded(child: Text(label, style: sectionTitle)),
      const SizedBox(width: 8),
      Semantics(
        label: label,
        child: SizedBox(
          width: math.min(MediaQuery.textScalerOf(context).scale(112).clamp(112, 200), constraints.maxWidth * .6),
          child: dropdown,
        ),
      ),
    ])),
  );
  Widget placement<T>(
    String label, T value, List<DropdownMenuItem<T>> items, ValueChanged<T> onChanged,
  ) => field(label, InstantDropdown<T>(
    key: ValueKey(label),
    isExpanded: true,
    value: value,
    items: items,
    onChanged: (value) { if (value != null) onChanged(value); },
  ));
  return Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        for (final (label, value, onChanged) in [
          ('Lock zoom', lockZoom, onLockZoomChanged),
          ('Lock pan', lockPan, onLockPanChanged),
        ])
          _menuSwitch(label, value, onChanged, sectionTitle),
        field('Tool position', InstantDropdown<ToolPosition?>(
          key: const ValueKey('canvas-tool-position'),
          isExpanded: true,
          value: toolPositionOverride,
          items: const [
            DropdownMenuItem(value: null, child: Text('Default')),
            DropdownMenuItem(value: ToolPosition.top, child: Text('Top')),
            DropdownMenuItem(value: ToolPosition.bottom, child: Text('Bottom')),
            DropdownMenuItem(value: ToolPosition.left, child: Text('Left')),
            DropdownMenuItem(value: ToolPosition.right, child: Text('Right')),
          ],
          onChanged: onSelectToolPosition,
        )),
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
        placement('Layout', layout, const [
          DropdownMenuItem(value: CanvasLayout.full, child: Text('Standard')),
          DropdownMenuItem(value: CanvasLayout.hideHeader, child: Text('Auto-hide')),
          DropdownMenuItem(value: CanvasLayout.compact, child: Text('Compact')),
        ], onLayoutChanged),
        if (statusBar != null)
          _menuSwitch('Hide status bar', statusBar.hidden, statusBar.toggle, sectionTitle),
        _menuSwitch('Embeds over toolbar & zoom', embedsOverTools, onEmbedsOverToolsChanged, sectionTitle),
        Divider(height: 12, color: tokens.line),
        for (final (label, onPressed) in [
          ('Export', onExport),
          if (onExportRecords != null) ('Export run records', onExportRecords),
          if (onEmbeds != null) ('Embeds', onEmbeds),
        ])
          OutlinedButton(
            onPressed: onPressed,
            style: OutlinedButton.styleFrom(
              foregroundColor: tokens.ink,
              minimumSize: const Size(112, 32),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              alignment: AlignmentDirectional.centerStart,
              side: BorderSide.none,
              padding: EdgeInsets.zero,
            ),
            child: Text(label, style: sectionTitle),
          ),
      ],
    ),
  );
});

Future<({bool palmRejection, bool fingerToPan})?> showPenDetectedDialog({
  required BuildContext context,
  required bool initialPalmRejection,
}) => showDialog<({bool palmRejection, bool fingerToPan})>(
  context: context,
  builder: (context) => _PenDetectedDialog(initialPalmRejection),
);

class _PenDetectedDialog extends StatefulWidget {
  const _PenDetectedDialog(this.initialPalmRejection);

  final bool initialPalmRejection;

  @override
  State<_PenDetectedDialog> createState() => _PenDetectedDialogState();
}

class _PenDetectedDialogState extends State<_PenDetectedDialog> {
  late bool _palmRejection = widget.initialPalmRejection;
  bool _fingerToPan = true;

  @override
  Widget build(BuildContext context) {
    return Dialog(
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SingleChildScrollView(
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
              CompactSwitchTile(
                title: const Text('Palm rejection'),
                subtitle: const Text('Ignore touch while your pen is active'),
                value: _palmRejection,
                onChanged: (value) => setState(() => _palmRejection = value),
              ),
              OneFingerChoice(
                selected: _fingerToPan,
                onSelected: (value) => setState(() => _fingerToPan = value),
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
                      onPressed: () => Navigator.of(context).pop((
                        palmRejection: _palmRejection,
                        fingerToPan: _fingerToPan,
                      )),
                      style: FilledButton.styleFrom(minimumSize: const Size(88, 48)),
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

class SelectModePopover extends StatelessWidget {
  final VoidCallback onClose;

  const SelectModePopover({super.key, required this.onClose, required this.mode, required this.onChanged});

  final SelectMode mode;
  final ValueChanged<SelectMode> onChanged;

  @override
  Widget build(BuildContext context) => _ModePopover(
    onClose: onClose,
    title: 'Select',
    selected: mode,
    onChanged: onChanged,
    options: const [
      (SelectMode.lasso, 'Lasso', 'Select with Lasso'),
      (SelectMode.rectangle, 'Rectangle', 'Select with Rectangle'),
    ],
  );
}

class ShapePopover extends StatelessWidget {
  const ShapePopover({super.key, required this.settings, required this.onChanged, required this.onDashed});

  final DeviceSettings settings;
  final ValueChanged<ShapeKind> onChanged;
  final ValueChanged<bool> onDashed;

  @override
  Widget build(BuildContext context) => Column(mainAxisSize: MainAxisSize.min, children: [
    _ModeChoices(
      selected: settings.shapeKind,
      onChanged: onChanged,
      options: const [
        (ShapeKind.line, 'Line', 'Line'),
        (ShapeKind.arrow, 'Arrow', 'Arrow'),
        (ShapeKind.rectangle, 'Rectangle', 'Rectangle'),
        (ShapeKind.ellipse, 'Ellipse', 'Ellipse'),
      ],
    ),
    const SizedBox(height: 3),
    Row(children: [
      for (final broken in [false, true]) ...[
        if (broken) const SizedBox(width: 4),
        Expanded(child: _SampleButton(
          label: broken ? 'Dashed' : 'Solid',
          selected: settings.shapeDashed == broken,
          select: () => onDashed(broken),
          painter: _PenSample(broken ? PenKind.dashed : PenKind.ballpoint,
            Color(settings.penColor), settings.penWidth, straight: true),
        )),
      ],
    ]),
  ]);
}

class _AutoUnselectHeading extends StatefulWidget {
  const _AutoUnselectHeading(this.title, this.close, this.setting);

  final String title;
  final VoidCallback close;
  final (bool, ValueChanged<bool>) setting;

  @override
  State<_AutoUnselectHeading> createState() => _AutoUnselectHeadingState();
}

class _AutoUnselectHeadingState extends State<_AutoUnselectHeading> {
  bool _open = false;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final label = '${widget.title} settings';
    return Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      _ToolHeading(widget.title, widget.close, settings: IconButton(
        key: const ValueKey('tool-settings-button'),
        tooltip: label,
        isSelected: _open,
        icon: const Icon(Icons.tune, size: 19),
        onPressed: () => setState(() => _open = !_open),
      )),
      if (_open)
        Padding(
          padding: const EdgeInsets.only(bottom: 8),
          child: Material(
            key: const ValueKey('tool-settings-panel'),
            color: t.desk,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8), side: BorderSide(color: t.line)),
            child: Padding(
              padding: const EdgeInsets.all(10),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                Text(label, style: _popoverLabelStyle(context)),
                CompactSwitchTile(
                  title: Text('Auto unselect', style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.ink)),
                  value: widget.setting.$1,
                  onChanged: widget.setting.$2,
                ),
              ]),
            ),
          ),
        ),
    ]);
  }
}

class EraserModePopover extends StatelessWidget {
  const EraserModePopover({super.key, required this.onClose, required this.mode, required this.onChanged,
    required this.autoUnselect});

  final VoidCallback onClose;
  final EraserMode mode;
  final ValueChanged<EraserMode> onChanged;
  final (bool, ValueChanged<bool>) autoUnselect;

  @override
  Widget build(BuildContext context) => _ModePopover(
    onClose: onClose,
    title: 'Eraser',
    autoUnselect: autoUnselect,
    selected: mode,
    onChanged: onChanged,
    options: const [
      (EraserMode.part, 'Erase part', 'Erase part'),
      (EraserMode.stroke, 'Erase stroke', 'Erase stroke'),
    ],
  );
}

class TextChoicePopover extends StatelessWidget {
  const TextChoicePopover({super.key, required this.onClose, required this.onSelect,
    required this.colorRows, required this.autoUnselect});

  final VoidCallback onClose;
  final VoidCallback onSelect;
  final Widget colorRows;
  final (bool, ValueChanged<bool>) autoUnselect;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return _ToolMenu(
      child: SizedBox(
        width: 300,
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(vertical: 2),
          child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 10),
              child: _AutoUnselectHeading('Text', onClose, autoUnselect),
            ),
            Semantics(
              button: true,
              selected: true,
              child: InkWell(
                key: const ValueKey('text-choice-box'),
                onTap: onSelect,
                child: Ink(
                  color: t.selected,
                  padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 7),
                  child: Row(children: [
                    Icon(Icons.text_fields, size: 18, color: t.ink),
                    const SizedBox(width: 8),
                    Expanded(child: Text('Text box', style: TextStyle(fontSize: 13, fontWeight: FontWeight.w500, color: t.ink))),
                  ]),
                ),
              ),
            ),
            colorRows,
          ]),
        ),
      ),
    );
  }
}

class DockMoreOptionsPopover extends StatefulWidget {
  const DockMoreOptionsPopover({
    super.key,
    this.onClose,
    this.onAddImage,
    this.onAddPdf,
    this.onAddWebsite,
    this.onAddVisual,
    this.onAddMindMap,
    this.onAskMindMap,
    required this.onPage,
    this.onAddRecorder,
    this.onCopyArea,
    this.copyAreaKeys,
    this.onSearch,
    this.onEmbeds,
    required this.embedsOverTools,
    required this.onEmbedsOverToolsChanged,
    required this.floatingPaletteVisible,
    required this.onFloatingPaletteChanged,
  });

  final VoidCallback? onClose;
  final VoidCallback? onAddImage;
  final VoidCallback? onAddPdf;
  final VoidCallback? onAddWebsite;
  final VoidCallback? onAddVisual;
  final VoidCallback? onAddMindMap;
  final VoidCallback? onAskMindMap;
  final ValueChanged<PageSizePreset?> onPage;
  final VoidCallback? onAddRecorder;
  final VoidCallback? onCopyArea;
  final String? copyAreaKeys;
  final VoidCallback? onSearch;
  final VoidCallback? onEmbeds;
  final bool embedsOverTools;
  final ValueChanged<bool> onEmbedsOverToolsChanged;
  final bool floatingPaletteVisible;
  final ValueChanged<bool> onFloatingPaletteChanged;

  @override
  State<DockMoreOptionsPopover> createState() => _DockMoreOptionsPopoverState();
}

class _DockMoreOptionsPopoverState extends State<DockMoreOptionsPopover> {
  bool _pageOpen = false;
  bool _mapOpen = false;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final style = TextStyle(fontSize: 14, color: t.ink);
    Widget addRow(String key, String label, VoidCallback? onTap, {String? keys, bool? expanded}) => onTap == null
        ? const SizedBox.shrink()
        : Semantics(
            button: true,
            expanded: expanded,
            child: InkWell(
              key: ValueKey(key),
              borderRadius: BorderRadius.circular(9),
              onTap: onTap,
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 32),
                child: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 10),
                  child: Row(mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
                    Expanded(child: Text(label, style: style)),
                    if (expanded != null) Icon(expanded ? Icons.expand_less : Icons.expand_more, size: 18, color: t.ink),
                    if (keys != null) Flexible(child: Text(keys, textAlign: TextAlign.end,
                        style: TextStyle(fontSize: 12, color: t.graphite))),
                  ]),
                ),
              ),
            ),
          );
    return _ToolMenu(
      child: SizedBox(
        width: 256,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 10),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            _ToolHeading('More', widget.onClose),
            addRow('dock-add-image', 'Add image', widget.onAddImage),
            addRow('dock-add-pdf', 'Add PDF', widget.onAddPdf),
            addRow('dock-add-website', 'Add website', widget.onAddWebsite),
            addRow('dock-add-visual', 'Add visual', widget.onAddVisual),
            if (widget.onAddMindMap != null)
              addRow('dock-map', 'Add mind map', () => setState(() => _mapOpen = !_mapOpen), expanded: _mapOpen),
            if (_mapOpen)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: addRow('map-blank', 'Start with a blank map', widget.onAddMindMap),
              ),
            if (_mapOpen && widget.onAskMindMap != null)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: addRow('map-ask', 'Ask AI', widget.onAskMindMap),
              ),
            addRow('dock-page', 'Page', () => setState(() => _pageOpen = !_pageOpen), expanded: _pageOpen),
            if (_pageOpen)
              Padding(
                padding: const EdgeInsetsDirectional.only(start: 16),
                child: Column(children: [
                  addRow('text-choice-continuous', 'Continuous', () => widget.onPage(null)),
                  for (final size in [PageSizePreset.a4, PageSizePreset.letter])
                    addRow('text-choice-${size.name}', size.label, () => widget.onPage(size)),
                ]),
              ),
            addRow('dock-add-recorder', 'Audio recorder', widget.onAddRecorder),
            addRow('dock-copy-area', 'Screenshot', widget.onCopyArea, keys: widget.copyAreaKeys),
            addRow('dock-search-canvas', 'Search this canvas', widget.onSearch),
            addRow('dock-embeds', 'Embeds', widget.onEmbeds),
            Divider(height: 16, thickness: 1, color: t.line),
            _menuSwitch('Floating palette', widget.floatingPaletteVisible, widget.onFloatingPaletteChanged, style,
                key: const ValueKey('floating-palette-switch')),
            _menuSwitch('Embeds over toolbar & zoom', widget.embedsOverTools, widget.onEmbedsOverToolsChanged, style),
          ]),
        ),
      ),
    );
  }
}

class _ModePopover<T> extends StatelessWidget {
  const _ModePopover({this.autoUnselect, required this.title, required this.selected, required this.onChanged,
    required this.onClose, required this.options});

  final String title;
  final (bool, ValueChanged<bool>)? autoUnselect;
  final T selected;
  final ValueChanged<T> onChanged;
  final VoidCallback onClose;
  final List<(T, String, String)> options;

  @override
  Widget build(BuildContext context) {
    return _ToolMenu(child: SizedBox(
      width: 232,
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(10, 2, 10, 6),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          if (autoUnselect case final setting?)
            _AutoUnselectHeading(title, onClose, setting)
          else
            _ToolHeading(title, onClose),
          _ModeChoices(options: options, selected: selected, onChanged: onChanged),
        ]),
      ),
    ));
  }
}

class _ModeChoices<T> extends StatelessWidget {
  const _ModeChoices({required this.options, required this.selected, required this.onChanged});

  final List<(T, String, String)> options;
  final T selected;
  final ValueChanged<T> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return LayoutBuilder(builder: (context, constraints) => Wrap(spacing: 6, runSpacing: 3, children: [
      for (final (option, label, semantics) in options)
        SizedBox(
          width: (constraints.maxWidth - 6) / 2,
          child: Semantics(
            button: true,
            selected: option == selected,
            label: semantics,
            excludeSemantics: true,
            onTap: () => onChanged(option),
            child: OutlinedButton(
              onPressed: () => onChanged(option),
              style: OutlinedButton.styleFrom(
                padding: const EdgeInsets.symmetric(horizontal: 4),
                minimumSize: const Size(48, 32),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                textStyle: const TextStyle(fontSize: 13),
                backgroundColor: option == selected ? t.selected : t.hover,
                foregroundColor: option == selected ? t.actionFill : t.ink,
                side: option == selected ? BorderSide(color: t.accent, width: 1.5) : BorderSide.none,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
              ),
              child: Text(label),
            ),
          ),
        ),
    ]));
  }
}

String selectionLabel(int count, bool hasEmbed) {
  final noun = hasEmbed ? 'item' : 'stroke';
  return '$count $noun${count == 1 ? '' : 's'}';
}

class SelectionActionBar extends StatelessWidget {
  const SelectionActionBar({
    super.key,
    required this.count,
    this.twoRows = false,
    this.compact = false,
    this.hasEmbed = false,
    this.embedKind,
    required this.onClone,
    required this.onCut,
    required this.onCopy,
    required this.onDelete,
    this.onFloat,
    required this.onLayer,
    this.onRename,
  });

  static Size sizeFor({required bool image, bool floats = true, bool twoRows = false}) => !image
      ? (twoRows ? const Size(3 * 48 + 8, 2 * 48 + 8) : const Size(5 * 48 + 18 + 8, 56))
      : twoRows
          ? Size((floats ? 4 : 3) * 48 + 8, 2 * 48 + 8)
          : Size((floats ? 7 : 6) * 48 + 18 + 8, 56);

  static Rect layerButton({required bool floats}) => Rect.fromLTWH(floats ? 4 + 48 : 4, 4, 48, 48);

  final int count;

  final bool twoRows;
  final bool compact;
  final bool hasEmbed;
  final EmbedKind? embedKind;
  final VoidCallback onClone;
  final VoidCallback onCut;
  final VoidCallback onCopy;
  final VoidCallback onDelete;

  final VoidCallback? onFloat;
  final ValueChanged<BuildContext> onLayer;
  final VoidCallback? onRename;

  Widget _button(BuildContext context, IconData icon, String tooltip, String label, VoidCallback onPressed, {Color? color}) => IconButton(
    icon: Icon(icon, color: color ?? BrandTokens.of(context).ink, semanticLabel: label),
    tooltip: tooltip,
    onPressed: onPressed,
  );

  @override
  Widget build(BuildContext context) {
    final divider = SizedBox(height: 32, child: VerticalDivider(width: 9, color: BrandTokens.of(context).line));
    final image = onRename != null;
    final float = image && onFloat != null
        ? _button(context, Icons.picture_in_picture, 'Float on screen', 'Float on screen', onFloat!)
        : null;
    final layer = Builder(builder: (anchor) =>
        _button(context, Icons.layers, 'Layer: move up or down', 'Layer', () => onLayer(anchor)));
    final rename = image ? _button(context, Icons.edit, 'Rename', 'Rename', onRename!) : null;
    final clone = _button(context, Icons.library_add, 'Clone (Ctrl+D)', 'Clone', onClone);
    final cut = _button(context, Icons.content_cut, 'Cut (Ctrl+X)', 'Cut', onCut);
    final copy = _button(context, Icons.content_copy, 'Copy (Ctrl+C)', 'Copy', onCopy);
    final deleteLabel = switch (embedKind) {
      final kind? => 'Delete 1 ${kind.noun}',
      null => 'Delete ${selectionLabel(count, hasEmbed)}',
    };
    final delete = _button(context, Icons.delete, 'Delete (Del)', deleteLabel, onDelete,
      color: BrandTokens.of(context).danger);
    return PopoverCard(
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: compact ? ActionStrip(children: [?float, layer, ?rename, clone, cut, copy, delete]) : twoRows
            ? Column(mainAxisSize: MainAxisSize.min, children: [
                Row(mainAxisSize: MainAxisSize.min, children: [?float, layer, ?rename, clone, if (!image) cut]),
                Row(mainAxisSize: MainAxisSize.min, children: [if (image) cut, copy, delete]),
              ])
            : Row(mainAxisSize: MainAxisSize.min, children: [
                ?float,
                layer,
                ?rename,
                divider,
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

String? layerPlace(EmbedListItem? image, LayerRoom room) {
  if (!room.above && (image == null || image.layerIndex == 0)) return 'on top';
  if (!room.below && (image == null || image.layerIndex == image.layerCount - 1)) return 'at the bottom';
  return image == null ? null : '${image.layerIndex + 1} of ${image.layerCount} from the top';
}

class LayerMenu extends StatelessWidget {
  const LayerMenu({
    super.key,
    required this.heading,
    required this.enabled,
    required this.keys,
    required this.onStep,
    this.note,
  });

  final String heading;
  final Set<LayerStep> enabled;
  final Map<LayerStep, String> keys;
  final ValueChanged<LayerStep> onStep;

  final String? note;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final sub = TextStyle(fontSize: 12, color: t.graphite);
    final note = this.note;
    final first = enabled.firstOrNull;
    Widget row(LayerStep step, IconData icon, String label, bool enabled) => Semantics(
      button: true,
      enabled: enabled,
      label: label,
      child: Tooltip(
        message: label,
        excludeFromSemantics: true,
        child: InkWell(
          key: ValueKey('layer-${step.name}'),
          autofocus: enabled && step == first,
          onTap: enabled ? () => onStep(step) : null,
          child: ExcludeSemantics(
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 32),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(children: [
                  Icon(icon, size: 18, color: enabled ? t.ink : t.graphite),
                  const SizedBox(width: 12),
                  Expanded(child: Text(label, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 14,
                    fontWeight: FontWeight.w500, color: enabled ? t.ink : t.graphite))),
                  const SizedBox(width: 8),
                  Text(keys[step] ?? '', style: sub),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
    return PopoverCard(
      child: ConstrainedBox(
        constraints: const BoxConstraints(minWidth: 196, maxWidth: 228),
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
                    child: Text(heading, style: sub),
                  ),
                  row(LayerStep.top, Icons.vertical_align_top, 'Move to top', enabled.contains(LayerStep.top)),
                  row(LayerStep.up, Icons.arrow_upward, 'Move up', enabled.contains(LayerStep.up)),
                  row(LayerStep.down, Icons.arrow_downward, 'Move down', enabled.contains(LayerStep.down)),
                  row(LayerStep.bottom, Icons.vertical_align_bottom, 'Move to bottom', enabled.contains(LayerStep.bottom)),
                ]),
        ),
      ),
    );
  }
}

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
            icon: Icon(Icons.close, size: 18, color: t.onInk, semanticLabel: 'Dismiss hint'),
            onPressed: onDismiss,
          ),
        ]),
      ),
    );
  }
}


class _SampleButton extends StatelessWidget {
  const _SampleButton({required this.label, required this.selected, required this.select, required this.painter});

  final String label;
  final bool selected;
  final VoidCallback select;
  final _PenSample painter;

  @override
  Widget build(BuildContext context) {
    final tokens = BrandTokens.of(context);
    return Semantics(
      selected: selected,
      child: OutlinedButton(
        onPressed: select,
        style: OutlinedButton.styleFrom(
          padding: painter.straight ? EdgeInsets.zero : const EdgeInsets.only(top: 13, bottom: 5),
          minimumSize: const Size(48, 36),
          tapTargetSize: MaterialTapTargetSize.padded,
          backgroundColor: selected ? tokens.selected : tokens.hover,
          side: selected ? BorderSide(color: tokens.accent, width: 1.5) : BorderSide.none,
          shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(7)),
          foregroundColor: tokens.ink,
        ),
        child: Column(mainAxisSize: MainAxisSize.min, children: [
          CustomPaint(size: const Size(62, 19), painter: painter),
          if (!painter.straight) const SizedBox(height: 4),
          FittedBox(fit: BoxFit.scaleDown, child: Text(label, style: const TextStyle(fontSize: 12, height: 1.2))),
        ]),
      ),
    );
  }
}

class _PenSamples extends StatelessWidget {
  const _PenSamples(this.settings, this.select);

  final DeviceSettings settings;
  final ValueChanged<PenKind> select;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final columns = ((constraints.maxWidth + 4) / 88).floor().clamp(1, PenKind.values.length);
      return Wrap(spacing: 4, runSpacing: 4, children: [
        for (final kind in PenKind.values)
          SizedBox(
            width: (constraints.maxWidth + 4) / columns - 4,
            child: _SampleButton(
              label: kind.label,
              selected: settings.penKind == kind,
              select: () => select(kind),
              painter: _PenSample(kind, Color(settings.colorFor(kind)), settings.widthFor(kind)),
            ),
          ),
      ]);
    });
  }
}

class _PenSample extends CustomPainter {
  const _PenSample(this.kind, this.color, this.width, {this.straight = false});

  final bool straight;

  final PenKind kind;
  final Color color;
  final double width;

  @override
  void paint(Canvas canvas, Size size) {
    final w = math.min(width, kind == PenKind.dashed ? 5.0 : 10.0);
    if (!straight || color.computeLuminance() > .85) {
      canvas.drawRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(5)),
        Paint()..color = color.computeLuminance() > .85 ? const Color(PaperPalette.darkCharcoal) : Colors.white);
    }
    final paint = Paint()..color = color;
    if (kind == PenKind.fountain) {
      canvas.drawPath(Path()
        ..moveTo(6, 13)
        ..quadraticBezierTo(17, 4 - w, 31, 10 - w * .45)
        ..quadraticBezierTo(45, 16 - w, 56, 6)
        ..quadraticBezierTo(45, 16 + w, 31, 10 + w * .45)
        ..quadraticBezierTo(17, 4 + w, 6, 13), paint);
    } else {
      final path = straight ? (Path()..moveTo(6, 10)..lineTo(56, 10))
          : (Path()..moveTo(6, 12)..quadraticBezierTo(19, 5, 31, 10)..quadraticBezierTo(43, 15, 56, 7));
      paint..style = PaintingStyle.stroke..strokeCap = StrokeCap.round..strokeWidth = w;
      if (kind == PenKind.dashed) {
        final sample = path.computeMetrics().first;
        for (final (start, end) in dashSample(w, sample.length)) {
          canvas.drawPath(sample.extractPath(start, end), paint);
        }
      } else {
        canvas.drawPath(path, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_PenSample old) => old.kind != kind || old.width != width || old.color != color || old.straight != straight;
}
