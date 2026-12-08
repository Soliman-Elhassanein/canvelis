import 'package:flutter/material.dart';

import '../canvas.dart' show paintHighlighter;
import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'settings_sheet.dart';
import '../theme/brand.dart';

/// Compact canvas top card showing navigation, title, Home, and More actions.
class CanvasTopBar extends StatelessWidget {
  const CanvasTopBar({
    super.key,
    required this.title,
    required this.onHome,
    required this.onMore,
    this.onBack,
    this.onBookmarks,
    this.cardKey,
  });

  final String title;
  final VoidCallback? onBack;
  final VoidCallback? onBookmarks;
  final VoidCallback onHome;
  final VoidCallback onMore;
  final Key? cardKey;

  @override
  Widget build(BuildContext context) {
    return Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480),
        child: Material(
          key: cardKey,
          color: BrandTokens.of(context).surface,
          surfaceTintColor: Colors.transparent,
          elevation: 2,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: BrandTokens.of(context).line),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 2),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (onBack != null)
                  IconButton(
                    tooltip: 'Back',
                    style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                    icon: Icon(
                      Icons.arrow_back,
                      color: BrandTokens.of(context).ink,
                      semanticLabel: 'Back to canvases',
                    ),
                    onPressed: onBack,
                  ),
                Flexible(
                  child: Padding(
                    padding: EdgeInsets.only(left: onBack == null ? 12 : 4, right: 4),
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: BrandTokens.of(context).ink,
                      ),
                    ),
                  ),
                ),
                if (onBookmarks != null)
                  IconButton(
                    tooltip: 'Bookmarks',
                    style: IconButton.styleFrom(
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(48, 48),
                    ),
                    icon: Icon(
                      Icons.bookmark_outline,
                      color: BrandTokens.of(context).ink,
                      semanticLabel: 'Bookmarks',
                    ),
                    onPressed: onBookmarks,
                  ),
                IconButton(
                  tooltip: 'Home',
                  style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                  icon: Icon(
                    Icons.center_focus_strong,
                    color: BrandTokens.of(context).ink,
                    semanticLabel: 'Home, reset view to 1x',
                  ),
                  onPressed: onHome,
                ),
                IconButton(
                  tooltip: 'More',
                  style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                  icon: Icon(
                    Icons.more_horiz,
                    color: BrandTokens.of(context).ink,
                    semanticLabel: 'More options',
                  ),
                  onPressed: onMore,
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

/// Floating drawing tool dock supporting left, right, top, and bottom placement.
class CanvasToolDock extends StatelessWidget {
  const CanvasToolDock({
    super.key,
    required this.position,
    required this.selectedTool,
    required this.canUndo,
    required this.canRedo,
    required this.onSelectTool,
    required this.onUndo,
    required this.onRedo,
    required this.pen,
    required this.highlighter,
    this.selectMode = core.SelectMode.lasso,
    this.dockKey,
  });

  final ToolPosition position;
  final core.Tool selectedTool;
  /// Color and width of the pen and the highlighter, shown on their buttons.
  final (int, double) pen;
  final (int, double) highlighter;
  /// Shown on the Select button: a lasso or a rectangle.
  final core.SelectMode selectMode;
  final bool canUndo;
  final bool canRedo;
  final ValueChanged<core.Tool> onSelectTool;
  final VoidCallback? onUndo;
  final VoidCallback? onRedo;
  final Key? dockKey;

  bool get _isVertical =>
      position == ToolPosition.left || position == ToolPosition.right;

  Widget _toolButton(BuildContext context, core.Tool tool, IconData icon, String tooltip, String semanticLabel) => IconButton(
    isSelected: selectedTool == tool,
    selectedIcon: Icon(icon, color: BrandTokens.of(context).ink, semanticLabel: semanticLabel),
    style: IconButton.styleFrom(
      visualDensity: VisualDensity.standard,
      minimumSize: const Size(48, 48),
      backgroundColor: selectedTool == tool ? BrandTokens.of(context).desk : null,
    ),
    icon: Icon(
      icon,
      color: BrandTokens.of(context).ink,
      semanticLabel: semanticLabel,
    ),
    tooltip: tooltip,
    onPressed: () => onSelectTool(tool),
  );

  @override
  Widget build(BuildContext context) {
    final items = <Widget>[
      for (final (tool, icon, label, brush) in [
        (core.Tool.draw, Icons.edit, 'Pen', (DrawingPresets.pen, pen)),
        (core.Tool.highlight, Icons.border_color, 'Highlighter', (DrawingPresets.highlighter, highlighter)),
        (core.Tool.erasePart, Icons.auto_fix_normal, 'Erase part', null),
        (core.Tool.eraseStroke, Icons.delete_sweep, 'Erase stroke', null),
      ])
        if (brush case (final presets, (final color, final width)))
          Stack(children: [
            _toolButton(context, tool, icon, label,
              '$label, ${presets.colorName(color)}, ${_px(width)} px'
                '${selectedTool == tool ? ', tap again for color and size' : ''}'),
            Positioned(
              right: 7,
              bottom: 7,
              child: IgnorePointer(
                child: Container(
                  width: 9,
                  height: 9,
                  decoration: BoxDecoration(
                    color: Color(color),
                    shape: BoxShape.circle,
                    border: Border.all(
                      color: Color(color).computeLuminance() > 0.85
                          ? BrandTokens.light.graphite
                          : Colors.white,
                      width: 1.5,
                    ),
                    boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.18), spreadRadius: 0.5)],
                  ),
                ),
              ),
            ),
          ])
        else
          _toolButton(context, tool, icon, label, label),
      _toolButton(context, core.Tool.select,
        selectMode == core.SelectMode.lasso ? Icons.gesture : Icons.crop_free, 'Select',
        'Select, ${selectMode.name}, tap again to choose lasso or rectangle'),
      _isVertical
          ? SizedBox(width: 28, child: Divider(height: 8, color: BrandTokens.of(context).line))
          : SizedBox(height: 28, child: VerticalDivider(width: 8, color: BrandTokens.of(context).line)),
      IconButton(
        style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
        icon: Icon(
          Icons.undo,
          color: canUndo ? BrandTokens.of(context).ink : BrandTokens.of(context).graphite.withValues(alpha: 0.5),
          semanticLabel: 'Undo',
        ),
        tooltip: 'Undo',
        onPressed: canUndo ? onUndo : null,
      ),
      IconButton(
        style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
        icon: Icon(
          Icons.redo,
          color: canRedo ? BrandTokens.of(context).ink : BrandTokens.of(context).graphite.withValues(alpha: 0.5),
          semanticLabel: 'Redo',
        ),
        tooltip: 'Redo',
        onPressed: canRedo ? onRedo : null,
      ),
    ];

    return Material(
      key: dockKey,
      color: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      elevation: 2,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: BrandTokens.of(context).line),
      ),
      child: Padding(
        padding: const EdgeInsets.all(4),
        child: _isVertical
            ? SingleChildScrollView(
                child: Column(mainAxisSize: MainAxisSize.min, children: items),
              )
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: Row(mainAxisSize: MainAxisSize.min, children: items),
              ),
      ),
    );
  }
}

String _px(double width) =>
    width == width.roundToDouble() ? width.toStringAsFixed(0) : width.toStringAsFixed(1);

/// Color swatches, preset sizes, a fine size slider and a sample stroke for one drawing tool.
class DrawingStylePopover extends StatelessWidget {
  const DrawingStylePopover({
    super.key,
    required this.presets,
    required this.color,
    required this.width,
    required this.onChanged,
    required this.overlap,
    required this.onOverlapChanged,
    this.forSelection = false,
    this.onColor,
    this.onWidth,
  });

  final BrushPresets presets;
  /// Edits the selected strokes of this kind instead of the tool: retitled, no overlap choice.
  final bool forSelection;
  /// When set, a color or size pick reports only what was picked, not the other value too.
  final ValueChanged<int>? onColor;
  final ValueChanged<double>? onWidth;

  void _color(int value) => onColor != null ? onColor!(value) : onChanged(value, width);

  void _width(double value) => onWidth != null ? onWidth!(value) : onChanged(color ?? presets.defaultColor, value);
  final int? color;
  final double width;
  final void Function(int color, double width) onChanged;
  final HighlighterOverlap overlap;
  final ValueChanged<HighlighterOverlap> onOverlapChanged;

  static TextStyle _label(BuildContext context) =>
      TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink);

  @override
  Widget build(BuildContext context) {
    final pickedColor = color;
    final colorName = pickedColor == null ? null : presets.colorName(pickedColor);
    final toolName = presets.name;
    return Material(
      color: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      elevation: 6,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: BrandTokens.of(context).line),
      ),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 308),
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(10),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(children: [
                Expanded(child: Text(
                  forSelection ? 'Selected ${toolName.toLowerCase()} strokes' : '$toolName color', style: _label(context))),
                if (!forSelection || (pickedColor != null && presets.colors.any((entry) => entry.$2 == pickedColor))) Container(
                  padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                  decoration: BoxDecoration(
                    color: BrandTokens.of(context).desk,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(colorName!,
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink)),
                ),
              ]),
              Wrap(children: [
                for (final (name, value) in presets.colors)
                  Tooltip(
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
                                  color: Color(value).computeLuminance() > 0.85
                                      ? BrandTokens.of(context).graphite
                                      : Colors.black.withValues(alpha: 0.14),
                                  width: 1.5,
                                ),
                                boxShadow: value == color
                                    ? [
                                        BoxShadow(color: Colors.white, spreadRadius: 2),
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
                  ),
              ]),
              const SizedBox(height: 4),
              Text('Size', style: _label(context)),
              const SizedBox(height: 4),
              Row(children: [
                for (final (index, size) in presets.sizes.indexed) ...[
                  if (index > 0) const SizedBox(width: 6),
                  Expanded(
                    child: Tooltip(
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
                            backgroundColor: size == width ? BrandTokens.of(context).desk : BrandTokens.of(context).desk,
                            foregroundColor: size == width ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
                            side: BorderSide(
                              color: size == width ? BrandTokens.of(context).ink : BrandTokens.of(context).line),
                            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
                          ),
                          child: Row(mainAxisSize: MainAxisSize.min, children: [
                            Container(
                              width: (size / presets.sizes.last * 14).clamp(4, 14),
                              height: (size / presets.sizes.last * 14).clamp(4, 14),
                              decoration: BoxDecoration(
                                color: pickedColor == null ? BrandTokens.of(context).ink : Color(pickedColor),
                                shape: BoxShape.circle,
                                border: pickedColor != null && Color(pickedColor).computeLuminance() > 0.85
                                    ? Border.all(color: BrandTokens.of(context).graphite, width: 1.0)
                                    : null,
                              ),
                            ),
                            const SizedBox(width: 4),
                            Text(_px(size), style: const TextStyle(fontSize: 12, fontWeight: FontWeight.w600)),
                          ]),
                        ),
                      ),
                    ),
                  ),
                ],
              ]),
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
                Text('When highlighters overlap', style: _label(context)),
                DropdownButton<HighlighterOverlap>(
                  value: overlap,
                  isExpanded: true,
                  underline: Divider(height: 1, color: BrandTokens.of(context).line),
                  items: [
                    for (final option in HighlighterOverlap.values)
                      DropdownMenuItem(value: option, child: Text(option.label)),
                  ],
                  onChanged: (value) {
                    if (value != null) onOverlapChanged(value);
                  },
                ),
                const SizedBox(height: 6),
              ],
              if (!forSelection) ExcludeSemantics(
                child: Container(
                  height: 32,
                  decoration: BoxDecoration(
                    color: (!presets.isHighlighter &&
                            Color(pickedColor ?? presets.defaultColor).computeLuminance() > 0.85)
                        ? const Color(PaperPalette.darkCharcoal)
                        : null,
                    border: Border.all(color: BrandTokens.of(context).desk),
                    borderRadius: BorderRadius.circular(7),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(7),
                    child: CustomPaint(
                      painter: _SampleStroke(pickedColor ?? presets.defaultColor, width, presets.isHighlighter, overlap)),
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

/// Fading pill showing the current formatted zoom readout while zooming.
class ZoomReadoutOverlay extends StatelessWidget {
  const ZoomReadoutOverlay({
    super.key,
    required this.text,
    required this.visible,
  });

  static const _superscriptMap = {
    '⁰': '0',
    '¹': '1',
    '²': '2',
    '³': '3',
    '⁴': '4',
    '⁵': '5',
    '⁶': '6',
    '⁷': '7',
    '⁸': '8',
    '⁹': '9',
  };

  /// Splits trailing Unicode superscripts into ASCII exponent digits for uniform UI font rendering.
  static (String base, String? exponent) splitSuperscript(String text) {
    final chars = text.runes.map(String.fromCharCode).toList();
    var split = chars.length;
    while (split > 0 && _superscriptMap.containsKey(chars[split - 1])) {
      split--;
    }
    if (split == chars.length) return (text, null);
    final base = chars.take(split).join();
    final exponent = chars.skip(split).map((c) => _superscriptMap[c]!).join();
    return (base, exponent);
  }

  final String text;
  final bool visible;

  @override
  Widget build(BuildContext context) {
    final (base, exponent) = splitSuperscript(text);
    final baseStyle = TextStyle(
      color: BrandTokens.of(context).onInk,
      fontSize: 13,
      fontWeight: FontWeight.w600,
      height: 1.2,
      fontFeatures: [FontFeature.tabularFigures()],
    );
    final expStyle = TextStyle(
      color: BrandTokens.of(context).onInk,
      fontSize: 9.5,
      fontWeight: FontWeight.w600,
      height: 1.0,
      fontFeatures: [FontFeature.tabularFigures()],
    );

    return IgnorePointer(
      child: AnimatedOpacity(
        opacity: visible ? 1.0 : 0.0,
        duration: const Duration(milliseconds: 150),
        child: Semantics(
          liveRegion: true,
          label: 'Zoom $text',
          excludeSemantics: true,
          child: Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
            decoration: BoxDecoration(
              color: BrandTokens.of(context).ink,
              borderRadius: BorderRadius.circular(999),
            ),
            child: exponent == null
                ? Text(base, style: baseStyle)
                : Row(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(base, style: baseStyle),
                      Padding(
                        padding: const EdgeInsets.only(left: 1),
                        child: Transform.translate(
                          offset: const Offset(0, -1.5),
                          child: Text(exponent, style: expStyle),
                        ),
                      ),
                    ],
                  ),
          ),
        ),
      ),
    );
  }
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

/// Floating pill showing the current page (`1 / N`) on paged canvases and opening the Pages panel.
class PageIndicatorPill extends StatelessWidget {
  const PageIndicatorPill({
    super.key,
    required this.activePageIndex,
    required this.pageCount,
    required this.onPressed,
  });

  final int activePageIndex;
  final int pageCount;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final current = pageCount <= 0 ? 1 : (activePageIndex + 1).clamp(1, pageCount);
    final total = pageCount <= 0 ? 1 : pageCount;
    return Semantics(
      container: true,
      button: true,
      label: 'Page $current of $total, open pages',
      excludeSemantics: true,
      child: Tooltip(
        message: 'Pages',
        excludeFromSemantics: true,
        child: Material(
          key: const ValueKey('page-indicator-pill'),
          color: BrandTokens.of(context).surface,
          elevation: 2,
          shape: StadiumBorder(side: BorderSide(color: BrandTokens.of(context).line)),
          child: InkWell(
            customBorder: const StadiumBorder(),
            onTap: onPressed,
            child: ConstrainedBox(
              constraints: const BoxConstraints(minWidth: 64, minHeight: 48),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14),
                child: Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.layers_outlined, size: 16, color: BrandTokens.of(context).ink),
                    const SizedBox(width: 6),
                    Text(
                      '$current / $total',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                        color: BrandTokens.of(context).ink,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// Opens the More menu containing navigation controls, per-canvas toolbar placement, and tuning.
Future<void> showCanvasMoreSheet({
  required BuildContext context,
  required double viewportWidth,
  required ToolPosition effectivePosition,
  required bool hasPositionOverride,
  required double smoothing,
  required bool prediction,
  required bool showInkToggle,
  required bool inkWanted,
  required ValueChanged<double> onSmoothingChanged,
  required ValueChanged<bool> onPredictionChanged,
  required ValueChanged<bool> onInkChanged,
  required Future<void> Function() onExport,
  Future<void> Function(ToolPosition)? onSelectToolPosition,
  Future<void> Function()? onResetToolPosition,
  bool canViewBack = false,
  bool minimapVisible = true,
  bool lockZoom = false,
  bool lockPan = false,
  int bookmarkCount = 0,
  String? canvasSummary,
  int? pageCount,
  VoidCallback? onOpenCanvasOptions,
  VoidCallback? onOpenPages,
  VoidCallback? onFitPage,
  VoidCallback? onFitWidth,
  VoidCallback? onFitAll,
  VoidCallback? onViewBack,
  VoidCallback? onOpenBookmarks,
  ValueChanged<bool>? onMinimapVisibleChanged,
  ValueChanged<bool>? onLockZoomChanged,
  ValueChanged<bool>? onLockPanChanged,
}) {
  Widget body(BuildContext sheetContext) => _CanvasMoreBody(
    effectivePosition: effectivePosition,
    hasPositionOverride: hasPositionOverride,
    smoothing: smoothing,
    prediction: prediction,
    showInkToggle: showInkToggle,
    inkWanted: inkWanted,
    onSelectToolPosition: onSelectToolPosition,
    onResetToolPosition: onResetToolPosition,
    onSmoothingChanged: onSmoothingChanged,
    onPredictionChanged: onPredictionChanged,
    onInkChanged: onInkChanged,
    onExport: onExport,
    canViewBack: canViewBack,
    minimapVisible: minimapVisible,
    lockZoom: lockZoom,
    lockPan: lockPan,
    bookmarkCount: bookmarkCount,
    canvasSummary: canvasSummary,
    pageCount: pageCount,
    onOpenCanvasOptions: onOpenCanvasOptions,
    onOpenPages: onOpenPages,
    onFitPage: onFitPage,
    onFitWidth: onFitWidth,
    onFitAll: onFitAll,
    onViewBack: onViewBack,
    onOpenBookmarks: onOpenBookmarks,
    onMinimapVisibleChanged: onMinimapVisibleChanged,
    onLockZoomChanged: onLockZoomChanged,
    onLockPanChanged: onLockPanChanged,
    onClose: () => Navigator.of(sheetContext).pop(),
  );

  if (viewportWidth < 600) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: BrandTokens.of(context).surface,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: body,
    );
  }

  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: BrandTokens.of(dialogContext).surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400, maxHeight: 620),
        child: body(dialogContext),
      ),
    ),
  );
}

class _CanvasMoreBody extends StatefulWidget {
  const _CanvasMoreBody({
    required this.effectivePosition,
    required this.hasPositionOverride,
    required this.smoothing,
    required this.prediction,
    required this.showInkToggle,
    required this.inkWanted,
    required this.onSelectToolPosition,
    required this.onResetToolPosition,
    required this.onSmoothingChanged,
    required this.onPredictionChanged,
    required this.onInkChanged,
    required this.onExport,
    required this.canViewBack,
    required this.minimapVisible,
    required this.lockZoom,
    required this.lockPan,
    required this.bookmarkCount,
    required this.onFitAll,
    required this.onViewBack,
    required this.onOpenBookmarks,
    required this.onMinimapVisibleChanged,
    required this.onLockZoomChanged,
    required this.onLockPanChanged,
    required this.canvasSummary,
    required this.pageCount,
    required this.onOpenCanvasOptions,
    required this.onOpenPages,
    required this.onFitPage,
    required this.onFitWidth,
    required this.onClose,
  });

  final ToolPosition effectivePosition;
  final bool hasPositionOverride;
  final double smoothing;
  final bool prediction;
  final bool showInkToggle;
  final bool inkWanted;
  final Future<void> Function(ToolPosition)? onSelectToolPosition;
  final Future<void> Function()? onResetToolPosition;
  final ValueChanged<double> onSmoothingChanged;
  final ValueChanged<bool> onPredictionChanged;
  final ValueChanged<bool> onInkChanged;
  final Future<void> Function() onExport;
  final bool canViewBack;
  final bool minimapVisible;
  final bool lockZoom;
  final bool lockPan;
  final int bookmarkCount;
  final String? canvasSummary;
  final int? pageCount;
  final VoidCallback? onOpenCanvasOptions;
  final VoidCallback? onOpenPages;
  final VoidCallback? onFitPage;
  final VoidCallback? onFitWidth;
  final VoidCallback? onFitAll;
  final VoidCallback? onViewBack;
  final VoidCallback? onOpenBookmarks;
  final ValueChanged<bool>? onMinimapVisibleChanged;
  final ValueChanged<bool>? onLockZoomChanged;
  final ValueChanged<bool>? onLockPanChanged;
  final VoidCallback onClose;

  @override
  State<_CanvasMoreBody> createState() => _CanvasMoreBodyState();
}

class _CanvasMoreBodyState extends State<_CanvasMoreBody> {
  late ToolPosition _position = widget.effectivePosition;
  late bool _hasOverride = widget.hasPositionOverride;
  late double _smoothing = widget.smoothing;
  late bool _prediction = widget.prediction;
  late bool _inkWanted = widget.inkWanted;
  late bool _minimapVisible = widget.minimapVisible;
  late bool _lockZoom = widget.lockZoom;
  late bool _lockPan = widget.lockPan;

  bool get _hasNavigationSection =>
      widget.onFitAll != null ||
      widget.onViewBack != null ||
      widget.onOpenBookmarks != null ||
      widget.onMinimapVisibleChanged != null ||
      widget.onLockZoomChanged != null ||
      widget.onLockPanChanged != null;

  @override
  Widget build(BuildContext context) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  'Options',
                  style: TextStyle(
                    fontSize: 18,
                    fontWeight: FontWeight.w600,
                    color: BrandTokens.of(context).ink,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Close',
                style: IconButton.styleFrom(
  visualDensity: VisualDensity.standard,
  minimumSize: const Size(48, 48),
),
                icon: Icon(
                  Icons.close,
                  color: BrandTokens.of(context).ink,
                  semanticLabel: 'Close options',
                ),
                onPressed: widget.onClose,
              ),
            ],
          ),
        ),
        Divider(height: 1, color: BrandTokens.of(context).line),
        Flexible(
          child: SingleChildScrollView(
            padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (widget.onOpenCanvasOptions != null) ...[
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      key: const ValueKey('more-canvas-options'),
                      onPressed: () {
                        widget.onClose();
                        widget.onOpenCanvasOptions!();
                      },
                      style: OutlinedButton.styleFrom(
                        visualDensity: VisualDensity.standard,
                        minimumSize: const Size(0, 48),
                        alignment: Alignment.centerLeft,
                        foregroundColor: BrandTokens.of(context).ink,
                        side: BorderSide(color: BrandTokens.of(context).line),
                      ),
                      icon: const Icon(Icons.tune, size: 18),
                      label: Text(
                        widget.canvasSummary != null
                            ? 'Canvas options · ${widget.canvasSummary}'
                            : 'Canvas options',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                  ),
                  if (widget.onOpenPages != null) ...[
                    const SizedBox(height: 8),
                    SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        key: const ValueKey('more-pages-button'),
                        onPressed: () {
                          widget.onClose();
                          widget.onOpenPages!();
                        },
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          minimumSize: const Size(0, 48),
                          alignment: Alignment.centerLeft,
                          foregroundColor: BrandTokens.of(context).ink,
                          side: BorderSide(color: BrandTokens.of(context).line),
                        ),
                        icon: const Icon(Icons.layers_outlined, size: 18),
                        label: Text(
                          widget.pageCount != null ? 'Pages (${widget.pageCount})' : 'Pages',
                        ),
                      ),
                    ),
                  ],
                  const SizedBox(height: 10),
                  Divider(height: 1, color: BrandTokens.of(context).line),
                  const SizedBox(height: 10),
                ],
                if (_hasNavigationSection) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Navigation',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: BrandTokens.of(context).ink,
                          ),
                        ),
                      ),
                      if (widget.onOpenBookmarks != null)
                        TextButton.icon(
                          onPressed: () {
                            widget.onClose();
                            widget.onOpenBookmarks!();
                          },
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.standard,
                            minimumSize: const Size(64, 48),
                            foregroundColor: BrandTokens.of(context).ink,
                          ),
                          icon: const Icon(Icons.bookmark_outline, size: 18),
                          label: Text('Bookmarks (${widget.bookmarkCount})'),
                        ),
                    ],
                  ),
                  if (widget.onFitAll != null || widget.onViewBack != null)
                    Row(
                      children: [
                        if (widget.onFitAll != null)
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: () {
                                widget.onFitAll!();
                                widget.onClose();
                              },
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.standard,
                                minimumSize: const Size(0, 48),
                                foregroundColor: BrandTokens.of(context).ink,
                                side: BorderSide(color: BrandTokens.of(context).line),
                              ),
                              icon: const Icon(Icons.fit_screen_outlined, size: 18),
                              label: const Text('Fit everything', maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ),
                        if (widget.onFitAll != null && widget.onViewBack != null)
                          const SizedBox(width: 8),
                        if (widget.onViewBack != null)
                          Expanded(
                            child: OutlinedButton.icon(
                              onPressed: widget.canViewBack
                                  ? () {
                                      widget.onViewBack!();
                                      widget.onClose();
                                    }
                                  : null,
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.standard,
                                minimumSize: const Size(0, 48),
                                foregroundColor: BrandTokens.of(context).ink,
                                side: BorderSide(color: BrandTokens.of(context).line),
                              ),
                              icon: const Icon(Icons.u_turn_left, size: 18),
                              label: const Text('Previous view', maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ),
                      ],
                    ),
                  if (widget.onFitPage != null || widget.onFitWidth != null) ...[
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        if (widget.onFitPage != null)
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const ValueKey('more-fit-page'),
                              onPressed: () {
                                widget.onFitPage!();
                                widget.onClose();
                              },
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.standard,
                                minimumSize: const Size(0, 48),
                                foregroundColor: BrandTokens.of(context).ink,
                                side: BorderSide(color: BrandTokens.of(context).line),
                              ),
                              icon: const Icon(Icons.crop_portrait, size: 18),
                              label: const Text('Fit page', maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ),
                        if (widget.onFitPage != null && widget.onFitWidth != null)
                          const SizedBox(width: 8),
                        if (widget.onFitWidth != null)
                          Expanded(
                            child: OutlinedButton.icon(
                              key: const ValueKey('more-fit-width'),
                              onPressed: () {
                                widget.onFitWidth!();
                                widget.onClose();
                              },
                              style: OutlinedButton.styleFrom(
                                visualDensity: VisualDensity.standard,
                                minimumSize: const Size(0, 48),
                                foregroundColor: BrandTokens.of(context).ink,
                                side: BorderSide(color: BrandTokens.of(context).line),
                              ),
                              icon: const Icon(Icons.swap_horiz, size: 18),
                              label: const Text('Fit width', maxLines: 1, overflow: TextOverflow.ellipsis),
                            ),
                          ),
                      ],
                    ),
                  ],
                  for (final (label, value, handler, assign) in [
                    (
                      'Show minimap',
                      _minimapVisible,
                      widget.onMinimapVisibleChanged,
                      (bool v) => _minimapVisible = v,
                    ),
                    (
                      'Lock zoom',
                      _lockZoom,
                      widget.onLockZoomChanged,
                      (bool v) => _lockZoom = v,
                    ),
                    (
                      'Lock pan',
                      _lockPan,
                      widget.onLockPanChanged,
                      (bool v) => _lockPan = v,
                    ),
                  ])
                    if (handler != null)
                      SwitchListTile(
                        dense: true,
                        visualDensity: VisualDensity.compact,
                        contentPadding: EdgeInsets.zero,
                        title: Text(label),
                        activeThumbColor: BrandTokens.of(context).ink,
                        value: value,
                        onChanged: (next) {
                          setState(() => assign(next));
                          handler(next);
                        },
                      ),
                  Divider(height: 12, color: BrandTokens.of(context).line),
                ],
                if (widget.onSelectToolPosition != null) ...[
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          'Tools for this canvas',
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                            color: BrandTokens.of(context).ink,
                          ),
                        ),
                      ),
                      if (_hasOverride && widget.onResetToolPosition != null)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.standard,
                            minimumSize: const Size(64, 48),
                          ),
                          onPressed: () async {
                            await widget.onResetToolPosition!();
                            if (mounted) setState(() => _hasOverride = false);
                          },
                          child: const Text('Use default'),
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  ToolPositionSelector(
                    selected: _position,
                    onSelected: (pos) async {
                      setState(() {
                        _position = pos;
                        _hasOverride = true;
                      });
                      await widget.onSelectToolPosition!(pos);
                    },
                  ),
                  const SizedBox(height: 16),
                  Divider(height: 1, color: BrandTokens.of(context).line),
                  const SizedBox(height: 12),
                ],
                Text(
                  'Smoothing',
                  style: TextStyle(
                    fontSize: 14,
                    fontWeight: FontWeight.w600,
                    color: BrandTokens.of(context).ink,
                  ),
                ),
                Slider(
                  value: _smoothing,
                  activeColor: BrandTokens.of(context).ink,
                  onChanged: (value) {
                    setState(() => _smoothing = value);
                    widget.onSmoothingChanged(value);
                  },
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('Prediction'),
                  activeThumbColor: BrandTokens.of(context).ink,
                  value: _prediction,
                  onChanged: (value) {
                    setState(() => _prediction = value);
                    widget.onPredictionChanged(value);
                  },
                ),
                if (widget.showInkToggle)
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Ink layer'),
                    activeThumbColor: BrandTokens.of(context).ink,
                    value: _inkWanted,
                    onChanged: (value) {
                      setState(() => _inkWanted = value);
                      widget.onInkChanged(value);
                    },
                  ),
                const SizedBox(height: 8),
                Semantics(
                  button: true,
                  label: 'Export run records',
                  child: Tooltip(
                    message: 'Export run records',
                    child: SizedBox(
                      width: double.infinity,
                      child: OutlinedButton.icon(
                        onPressed: widget.onExport,
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          foregroundColor: BrandTokens.of(context).ink,
                          side: BorderSide(color: BrandTokens.of(context).line),
                          minimumSize: const Size(120, 48),
                        ),
                        icon: const Icon(Icons.upload_file_outlined),
                        label: const Text('Export'),
                      ),
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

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
    builder: (dialogContext) => _PenDetectedDialog(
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
  Widget build(BuildContext context) => Material(
    color: BrandTokens.of(context).surface,
    surfaceTintColor: Colors.transparent,
    elevation: 6,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: BrandTokens.of(context).line),
    ),
    child: Padding(
      padding: const EdgeInsets.all(10),
      child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text('Select with', style: DrawingStylePopover._label(context)),
        const SizedBox(height: 6),
        Row(mainAxisSize: MainAxisSize.min, children: [
          for (final (option, icon, label) in [
            (core.SelectMode.lasso, Icons.gesture, 'Lasso'),
            (core.SelectMode.rectangle, Icons.crop_free, 'Rectangle'),
          ]) ...[
            if (option == core.SelectMode.rectangle) const SizedBox(width: 4),
            Semantics(
              button: true,
              selected: option == mode,
              label: 'Select with $label',
              excludeSemantics: true,
              child: OutlinedButton.icon(
                onPressed: () => onChanged(option),
                icon: Icon(icon),
                label: Text(label),
                style: OutlinedButton.styleFrom(
                  visualDensity: VisualDensity.standard,
                  minimumSize: const Size(48, 48),
                  backgroundColor: option == mode ? BrandTokens.of(context).desk : null,
                  foregroundColor: option == mode ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
                  side: BorderSide(color: option == mode ? BrandTokens.of(context).ink : BrandTokens.of(context).line),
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

/// Clone, Cut, Copy and Delete for the current selection.
class SelectionActionBar extends StatelessWidget {
  const SelectionActionBar({
    super.key,
    required this.count,
    required this.onClone,
    required this.onCut,
    required this.onCopy,
    required this.onDelete,
  });

  /// Bar size, for placing it: 4 buttons of 48 px, a divider and padding.
  static const size = Size(4 * 48 + 9 + 8, 56);

  final int count;
  final VoidCallback onClone;
  final VoidCallback onCut;
  final VoidCallback onCopy;
  final VoidCallback onDelete;

  Widget _button(BuildContext context, IconData icon, String tooltip, String label, VoidCallback onPressed, {Color? color}) => IconButton(
    style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48)),
    icon: Icon(icon, color: color ?? BrandTokens.of(context).ink, semanticLabel: label),
    tooltip: tooltip,
    onPressed: onPressed,
  );

  @override
  Widget build(BuildContext context) => Material(
    color: BrandTokens.of(context).surface,
    surfaceTintColor: Colors.transparent,
    elevation: 6,
    shape: RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(12),
      side: BorderSide(color: BrandTokens.of(context).line),
    ),
    child: Padding(
      padding: const EdgeInsets.all(4),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        _button(context, Icons.library_add, 'Clone (Ctrl+D)', 'Clone', onClone),
        _button(context, Icons.content_cut, 'Cut (Ctrl+X)', 'Cut', onCut),
        _button(context, Icons.content_copy, 'Copy (Ctrl+C)', 'Copy', onCopy),
        SizedBox(height: 32, child: VerticalDivider(width: 9, color: BrandTokens.of(context).line)),
        _button(context, Icons.delete, 'Delete (Del)', 'Delete $count ${count == 1 ? 'stroke' : 'strokes'}', onDelete,
          color: BrandTokens.of(context).danger),
      ]),
    ),
  );
}
