import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas.dart' show paintHighlighter;
import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'canvas_dock.dart' show DockToolKind, DockToolPainter;
import 'settings_sheet.dart';
import '../theme/brand.dart';

/// The canvas's top chips: Back and the title on the left, canvas settings on the right.
class CanvasTopBar extends StatelessWidget {
  const CanvasTopBar({
    super.key,
    required this.title,
    required this.onMore,
    this.onBack,
    this.cardKey,
  });

  final String title;
  final VoidCallback? onBack;
  final VoidCallback onMore;
  final Key? cardKey;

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
    final buttonStyle = IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48));
    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Expanded(
          child: Align(
            alignment: AlignmentDirectional.centerStart,
            child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 420),
            child: chip(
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
                    child: Text(
                      title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: t.ink),
                    ),
                  ),
                ),
              ]),
            ),
          ),
          ),
        ),
        const SizedBox(width: 12),
        chip(
          child: IconButton(
            key: const ValueKey('inspector-button'),
            tooltip: 'More',
            style: buttonStyle,
            icon: Icon(Icons.tune, color: t.ink, semanticLabel: 'Canvas settings'),
            onPressed: onMore,
          ),
        ),
      ],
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
    this.onAddColor,
    this.onMoveColor,
    this.adding = false,
    this.onAdding,
  });

  final BrushPresets presets;

  /// Adds a picked color to the row; null hides the + button and the picker.
  final ValueChanged<int>? onAddColor;

  /// Moves the color at the first index to the second; null turns off dragging.
  final void Function(int from, int to)? onMoveColor;

  /// Whether the color picker is open under the controls.
  final bool adding;
  final ValueChanged<bool>? onAdding;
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

  /// Ink below 3:1 contrast with the panel (WCAG non-text minimum) is previewed on paper, as it is drawn.
  /// Near-white ink keeps its own dark backing.
  static bool previewOnPaper(Color ink, Color panel) {
    final a = ink.computeLuminance(), b = panel.computeLuminance();
    final contrast = (math.max(a, b) + 0.05) / (math.min(a, b) + 0.05);
    return a <= 0.85 && contrast < 3;
  }

  /// Lets a color be dragged onto another to move it there: right away with a mouse, after a short hold on touch.
  Widget _movable(BuildContext context, int index, int value, Widget child) {
    final move = onMoveColor;
    if (move == null) return child;
    final feedback = Material(
      type: MaterialType.circle,
      color: Color(value),
      elevation: 6,
      child: const SizedBox.square(dimension: 34),
    );
    final dragging = Opacity(opacity: 0.25, child: child);
    return DragTarget<int>(
      onWillAcceptWithDetails: (details) => details.data != index,
      onAcceptWithDetails: (details) => move(details.data, index),
      builder: (context, candidates, _) => AnimatedScale(
        scale: candidates.isEmpty ? 1 : 1.15,
        duration: const Duration(milliseconds: 120),
        child: _DeviceDraggable(
          key: ValueKey('drag-color-$index'),
          data: index,
          devices: const {PointerDeviceKind.mouse, PointerDeviceKind.trackpad},
          feedback: feedback,
          childWhenDragging: dragging,
          child: _DeviceDraggable(
            data: index,
            hold: const Duration(milliseconds: 300),
            devices: const {PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.invertedStylus},
            feedback: feedback,
            childWhenDragging: dragging,
            child: child,
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final pickedColor = color;
    final colorName = pickedColor == null ? null : presets.colorName(pickedColor);
    final toolName = presets.name;
    final t = BrandTokens.of(context);
    final paper = !presets.isHighlighter && previewOnPaper(Color(pickedColor ?? presets.defaultColor), t.surface);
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
                for (final (index, (name, value)) in presets.colors.indexed)
                  _movable(context, index, value, Tooltip(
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
                  )),
                if (onAddColor != null)
                  Tooltip(
                    message: 'Add a color',
                    child: Semantics(
                      button: true,
                      selected: adding,
                      label: 'Add a ${toolName.toLowerCase()} color',
                      excludeSemantics: true,
                      child: InkResponse(
                        key: const ValueKey('add-color'),
                        radius: 24,
                        onTap: () => onAdding?.call(!adding),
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
                              key: ValueKey('size-dot-$index'),
                              width: paper ? 22 : null,
                              height: paper ? 22 : null,
                              alignment: paper ? Alignment.center : null,
                              decoration: paper ? BoxDecoration(color: t.sheetPlain, shape: BoxShape.circle) : null,
                              child: Container(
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
                      painter: _SampleStroke(pickedColor ?? presets.defaultColor, width, presets.isHighlighter, overlap)),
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
                    onCancel: () => onAdding?.call(false),
                  ),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }
}

/// A [Draggable] that only answers [devices], starting at once or after [hold].
class _DeviceDraggable extends Draggable<int> {
  const _DeviceDraggable({
    super.key,
    required super.data,
    required this.devices,
    this.hold,
    required super.feedback,
    required super.childWhenDragging,
    required super.child,
  });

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

/// The View section of the inspector: navigation, minimap, locks, tool position and tuning.
Widget canvasViewSection({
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
}) => _CanvasMoreBody(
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
  );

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

/// Erase part or Erase whole stroke, opened by tapping the active Eraser.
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
      (EraserMode.stroke, DockToolKind.eraseStroke, 'Erase whole stroke', 'Erase whole stroke'),
    ],
  );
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
          Text(title, style: DrawingStylePopover._label(context)),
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

