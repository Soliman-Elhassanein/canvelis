import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../settings.dart';
import '../theme/brand.dart';

class FloatingPalette extends StatefulWidget {
  const FloatingPalette({
    super.key,
    required this.field,
    required this.surfaceKey,
    required this.visible,
    required this.presets,
    required this.color,
    required this.width,
    required this.onChanged,
    this.initialPosition,
  });

  final Size field;
  final GlobalKey surfaceKey;
  final bool visible;
  final BrushPresets presets;
  final int color;
  final double width;
  final void Function(int color, double width) onChanged;
  final Offset? initialPosition;

  @override
  State<FloatingPalette> createState() => _FloatingPaletteState();
}

class _FloatingPaletteState extends State<FloatingPalette> with SingleTickerProviderStateMixin {
  static const _panel = Size(126, 155);
  static const _margin = 7.0;
  static const _minimumTravel = 16.0;
  late final AnimationController _motion;
  Offset? _position;
  Offset? _dragOrigin;
  Offset _from = Offset.zero;
  Offset _destination = Offset.zero;
  double _travelFraction = 1;
  bool get _dragging => _dragOrigin != null;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _motion = AnimationController(vsync: this)..addListener(_tick);
  }

  Size get _size {
    const space = 2 * _margin + _minimumTravel;
    final scale = math.min((widget.field.width - space) / _panel.width, (widget.field.height - space) / _panel.height);
    return _panel * scale.clamp(0.0, 1.0);
  }

  Offset get _limit => Offset(
    widget.field.width - _size.width - _margin,
    widget.field.height - _size.height - _margin,
  );

  Offset get _at => _clamp(_position ?? widget.initialPosition ?? Offset(
    math.min(64, widget.field.width * 0.055),
    math.max(72, widget.field.height * 0.24),
  ));

  Offset _clamp(Offset point) => Offset(
    point.dx.clamp(_margin, math.max(_margin, _limit.dx)),
    point.dy.clamp(_margin, math.max(_margin, _limit.dy)),
  );

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _reduceMotion = MediaQuery.disableAnimationsOf(context);
    if (_reduceMotion) _motion.stop();
  }

  @override
  void didUpdateWidget(FloatingPalette oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.field != oldWidget.field || !widget.visible) {
      if (_position case final position?) _position = _clamp(position);
      _motion.stop();
      _dragOrigin = null;
    }
  }

  void _tick() {
    final progress = (1 - math.exp(-4 * _travelFraction * _motion.value)) /
        (1 - math.exp(-4 * _travelFraction));
    setState(() => _position = Offset.lerp(_from, _destination, progress));
  }

  void _fling(Offset speed) {
    if (_reduceMotion || speed.distance < 140) return;
    final start = _at;
    final limit = _limit;
    if (start.dx <= _margin || start.dx >= limit.dx || start.dy <= _margin || start.dy >= limit.dy) return;
    final delta = speed * (0.174 * (1 - math.exp(-4)));
    var fraction = 1.0;
    if (delta.dx < 0) fraction = math.min(fraction, (_margin - start.dx) / delta.dx);
    if (delta.dx > 0) fraction = math.min(fraction, (limit.dx - start.dx) / delta.dx);
    if (delta.dy < 0) fraction = math.min(fraction, (_margin - start.dy) / delta.dy);
    if (delta.dy > 0) fraction = math.min(fraction, (limit.dy - start.dy) / delta.dy);
    if (fraction < 0.001) return;

    _from = start;
    _destination = _clamp(start + delta * fraction);
    _travelFraction = -math.log(1 - fraction * (1 - math.exp(-4))) / 4;
    _motion.duration = Duration(milliseconds: math.max(1, (696 * _travelFraction).round()));
    _motion.forward(from: 0);
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible || _size.isEmpty) return const SizedBox.shrink();
    final at = _at;
    final t = BrandTokens.of(context);
    return Positioned(
      left: at.dx,
      top: at.dy,
      width: _size.width,
      height: _size.height,
      child: FittedBox(
        child: Material(
          key: widget.surfaceKey,
          color: t.surface,
          surfaceTintColor: Colors.transparent,
          elevation: 4,
          shadowColor: t.shadow.withValues(alpha: .22),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.all(Radius.elliptical(_panel.width * .15, _panel.height * .15)),
            side: BorderSide(color: t.line),
          ),
          clipBehavior: Clip.antiAlias,
          child: SizedBox(
            key: const ValueKey('floating-palette'),
            width: _panel.width,
            height: _panel.height,
            child: Listener(
              behavior: HitTestBehavior.opaque,
              child: Stack(children: [
                Positioned(
                  top: 8,
                  left: (_panel.width - 108) / 2,
                  width: 108,
                  child: Column(children: [
                    SizedBox(
                      height: 68,
                      child: Wrap(children: [
                        for (final (name, value) in widget.presets.colors.take(BrushPresets.quickColorCount))
                          Semantics(
                            selected: value == widget.color,
                            child: Tooltip(
                              message: 'Quick color $name',
                              child: InkResponse(
                                onTap: () => widget.onChanged(value, widget.width),
                                child: SizedBox(width: 36, height: 34, child: Center(child: Container(
                                  width: 23,
                                  height: 23,
                                  decoration: BoxDecoration(
                                    color: Color(value),
                                    shape: BoxShape.circle,
                                    boxShadow: [
                                      BoxShadow(color: t.surface, spreadRadius: 2),
                                      BoxShadow(color: value == widget.color ? t.accent : t.line,
                                          spreadRadius: value == widget.color ? 3.5 : 3),
                                    ],
                                  ),
                                ))),
                              ),
                            ),
                          ),
                      ]),
                    ),
                    Divider(height: 12, indent: 3, endIndent: 3, color: t.line),
                    SizedBox(
                      width: 108,
                      child: Wrap(spacing: 4, runSpacing: 3, children: [
                        for (final size in widget.presets.sizes.take(BrushPresets.quickSizeCount))
                          _sizeButton(size, t),
                      ]),
                    ),
                  ]),
                ),
                Align(
                  alignment: Alignment.bottomCenter,
                  child: Tooltip(
                    message: 'Move palette with arrow keys or drag',
                    child: Focus(
                      onKeyEvent: (_, event) {
                        if (event is KeyUpEvent) return KeyEventResult.ignored;
                        final delta = switch (event.logicalKey) {
                          LogicalKeyboardKey.arrowLeft => const Offset(-16, 0),
                          LogicalKeyboardKey.arrowRight => const Offset(16, 0),
                          LogicalKeyboardKey.arrowUp => const Offset(0, -16),
                          LogicalKeyboardKey.arrowDown => const Offset(0, 16),
                          _ => null,
                        };
                        if (delta == null) return KeyEventResult.ignored;
                        setState(() {
                          _motion.stop();
                          _position = _clamp(_at + delta);
                        });
                        return KeyEventResult.handled;
                      },
                      child: Builder(builder: (context) => MouseRegion(
                        cursor: _dragging ? SystemMouseCursors.grabbing : SystemMouseCursors.grab,
                        child: GestureDetector(
                          key: const ValueKey('floating-palette-grip'),
                          onTapDown: (_) {
                            Focus.of(context).requestFocus();
                            _motion.stop();
                          },
                          dragStartBehavior: DragStartBehavior.down,
                          onPanStart: (details) => setState(() {
                            Focus.of(context).requestFocus();
                            _motion.stop();
                            _dragOrigin = _at - details.localPosition;
                          }),
                          onPanUpdate: (details) => setState(() {
                            if (_dragOrigin case final origin?) _position = _clamp(origin + details.localPosition);
                          }),
                          onPanEnd: (details) => setState(() {
                            if (!_dragging) return;
                            _dragOrigin = null;
                            _fling(details.velocity.pixelsPerSecond);
                          }),
                          onPanCancel: () => setState(() => _dragOrigin = null),
                          child: Container(
                            width: 80,
                            height: 16,
                            alignment: Alignment.center,
                            color: Colors.transparent,
                            child: Container(
                              width: 18,
                              height: 3,
                              decoration: BoxDecoration(
                                color: _dragging || Focus.of(context).hasFocus ? t.accent : t.grip,
                                borderRadius: BorderRadius.circular(2),
                              ),
                            ),
                          ),
                        ),
                      )),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }

  Widget _sizeButton(double size, BrandTokens t) {
    final label = size == size.roundToDouble() ? size.toStringAsFixed(0) : size.toStringAsFixed(1);
    final selected = size == widget.width;
    final dot = (size / widget.presets.maxWidth * 15).clamp(4.0, 12.0);
    return Semantics(
      selected: selected,
      child: Tooltip(
        message: 'Quick size $label px',
        child: InkWell(
          borderRadius: BorderRadius.circular(9),
          onTap: () => widget.onChanged(widget.color, size),
          child: Container(
            width: 52,
            height: 24,
            decoration: BoxDecoration(
              color: t.hover,
              border: selected ? Border.all(color: t.accent) : null,
              borderRadius: BorderRadius.circular(9),
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Container(
                width: dot,
                height: dot,
                decoration: BoxDecoration(
                  color: selected ? t.actionFill : t.ink,
                  shape: BoxShape.circle,
                ),
              ),
              const SizedBox(width: 4),
              Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: Text(label, style: TextStyle(
                color: t.ink, fontSize: 12, fontWeight: FontWeight.w500)))),
            ]),
          ),
        ),
      ),
    );
  }
}
