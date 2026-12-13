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

enum _Wall { left, right, top, bottom }

class _FloatingPaletteState extends State<FloatingPalette> with SingleTickerProviderStateMixin {
  static const _diameter = 154.0;
  static const _margin = 7.0;
  static const _minimumTravel = 16.0;
  late final AnimationController _motion;
  Offset? _position;
  Offset? _lastPointer;
  _Wall? _lastWall;
  _Wall? _impact;
  Offset _from = Offset.zero;
  Offset _destination = Offset.zero;
  _Wall? _destinationWall;
  double _travelFraction = 1;
  bool _dragging = false;
  bool _reduceMotion = false;

  @override
  void initState() {
    super.initState();
    _motion = AnimationController(vsync: this)..addListener(_tick);
  }

  double get _side => math.max(0.0, math.min(_diameter,
      math.min(widget.field.width, widget.field.height) - 2 * _margin - _minimumTravel));

  Offset get _limit => Offset(
    widget.field.width - _side - _margin,
    widget.field.height - _side - _margin,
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
    if (_reduceMotion) _stop();
  }

  @override
  void didUpdateWidget(FloatingPalette oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.field != oldWidget.field || !widget.visible) {
      if (_position case final position?) _position = _clamp(position);
      _stop();
      _dragging = false;
      _lastPointer = null;
    }
  }

  void _stop() {
    _motion.stop();
    _impact = null;
    _destinationWall = null;
  }

  void _tick() {
    if (_impact != null) {
      setState(() {});
      return;
    }
    final progress = (1 - math.exp(-4 * _travelFraction * _motion.value)) /
        (1 - math.exp(-4 * _travelFraction));
    setState(() => _position = Offset.lerp(_from, _destination, progress));
  }

  void _squash(_Wall wall) {
    if (_reduceMotion) return;
    _impact = wall;
    _motion.duration = const Duration(milliseconds: 245);
    _motion.forward(from: 0);
  }

  void _move(Offset delta, {bool fling = false}) {
    final start = _at;
    var fraction = 1.0;
    _Wall? wall;
    void consider(_Wall edge, double limit, double from, double distance) {
      final arrival = (limit - from) / distance;
      if (arrival > 1 || (!fling && from == limit)) return;
      if (wall != null && (fling ? arrival >= fraction : arrival <= fraction)) return;
      fraction = math.max(0.0, arrival);
      wall = edge;
    }

    if (delta.dx < 0) consider(_Wall.left, _margin, start.dx, delta.dx);
    if (delta.dx > 0) consider(_Wall.right, _limit.dx, start.dx, delta.dx);
    if (delta.dy < 0) consider(_Wall.top, _margin, start.dy, delta.dy);
    if (delta.dy > 0) consider(_Wall.bottom, _limit.dy, start.dy, delta.dy);

    if (!fling || fraction < 0.001) {
      final end = _clamp(start + delta);
      if (wall case final hit?) {
        _lastWall = hit;
        _squash(hit);
      }
      _position = fling ? start : end;
      return;
    }

    _from = start;
    _destination = _clamp(start + delta * fraction);
    _destinationWall = wall;
    _travelFraction = -math.log(1 - fraction * (1 - math.exp(-4))) / 4;
    _impact = null;
    _motion.duration = Duration(milliseconds: math.max(1, (696 * _travelFraction).round()));
    _motion.forward(from: 0).then((_) {
      if (!mounted) return;
      if (_destinationWall case final hit?) {
        setState(() {
          _lastWall = hit;
          _squash(hit);
        });
      }
    });
  }

  @override
  void dispose() {
    _motion.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.visible || _side <= 0) return const SizedBox.shrink();
    final at = _at;
    final t = BrandTokens.of(context);
    final grip = switch (_lastWall) {
      null || _Wall.right => Alignment.centerLeft,
      _Wall.left => Alignment.centerRight,
      _Wall.top => Alignment.bottomCenter,
      _Wall.bottom => Alignment.topCenter,
    };
    final horizontalGrip = grip.x == 0;
    final impact = _impact;
    final verticalImpact = impact == _Wall.top || impact == _Wall.bottom;
    final progress = _motion.value;
    final deformation = impact == null || progress == 1 ? 0.0 : progress < 0.24
        ? progress / 0.24
        : progress < 0.61
            ? 1 - 1.15 * (progress - 0.24) / 0.37
            : -0.15 * (1 - progress) / 0.39;
    return Positioned(
      left: at.dx,
      top: at.dy,
      width: _side,
      height: _side,
      child: Transform.scale(
        alignment: switch (impact) {
          _Wall.left => Alignment.centerLeft,
          _Wall.right => Alignment.centerRight,
          _Wall.top => Alignment.topCenter,
          _Wall.bottom => Alignment.bottomCenter,
          null => Alignment.center,
        },
        scaleX: 1 + deformation * (verticalImpact ? 0.04 : -0.10),
        scaleY: 1 + deformation * (verticalImpact ? -0.17 : 0.05),
        child: FittedBox(
          child: Material(
            key: widget.surfaceKey,
            color: t.surface,
            elevation: 6,
            shape: CircleBorder(side: BorderSide(color: t.line)),
            clipBehavior: Clip.antiAlias,
            child: SizedBox.square(
              key: const ValueKey('floating-palette'),
              dimension: _diameter,
              child: Listener(
                behavior: HitTestBehavior.opaque,
                child: Stack(children: [
                  Positioned(
                    top: 23,
                    left: 26,
                    right: 26,
                    child: Column(children: [
                      SizedBox(
                        height: 56,
                        child: Wrap(children: [
                          for (final (name, value) in widget.presets.colors.take(BrushPresets.quickColorCount))
                            Semantics(
                              selected: value == widget.color,
                              child: Tooltip(
                                message: 'Quick color $name',
                                child: InkResponse(
                                  onTap: () => widget.onChanged(value, widget.width),
                                  child: SizedBox(width: 34, height: 28, child: Center(child: Container(
                                    width: 21,
                                    height: 21,
                                    decoration: BoxDecoration(
                                      color: Color(value),
                                      shape: BoxShape.circle,
                                      border: Border.all(color: t.line),
                                      boxShadow: value == widget.color ? [
                                        BoxShadow(color: t.surface, spreadRadius: 1),
                                        BoxShadow(color: t.ink, spreadRadius: 2.5),
                                      ] : null,
                                    ),
                                  ))),
                                ),
                              ),
                            ),
                        ]),
                      ),
                      Divider(height: 1, color: t.line),
                      const SizedBox(height: 3),
                      SizedBox(
                        width: 92,
                        child: Wrap(spacing: 4, runSpacing: 2, children: [
                          for (final size in widget.presets.sizes.take(BrushPresets.quickSizeCount))
                            _sizeButton(size, t),
                        ]),
                      ),
                    ]),
                  ),
                  Align(
                    alignment: grip,
                    child: Padding(
                      padding: const EdgeInsets.all(2),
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
                              _stop();
                              _move(delta);
                            });
                            return KeyEventResult.handled;
                          },
                          child: Builder(builder: (context) => MouseRegion(
                            cursor: _dragging ? SystemMouseCursors.grabbing : SystemMouseCursors.grab,
                            child: GestureDetector(
                              key: const ValueKey('floating-palette-grip'),
                              onTapDown: (_) {
                                Focus.of(context).requestFocus();
                                setState(_stop);
                              },
                              dragStartBehavior: DragStartBehavior.down,
                              onPanStart: (details) => setState(() {
                                Focus.of(context).requestFocus();
                                _stop();
                                _lastPointer = details.globalPosition;
                                _dragging = true;
                              }),
                              onPanUpdate: (details) => setState(() {
                                if (_lastPointer case final previous?) _move(details.globalPosition - previous);
                                _lastPointer = details.globalPosition;
                              }),
                              onPanEnd: (details) => setState(() {
                                _dragging = false;
                                _lastPointer = null;
                                final speed = details.velocity.pixelsPerSecond;
                                if (!_reduceMotion && speed.distance >= 140) {
                                  _stop();
                                  _move(speed * (0.174 * (1 - math.exp(-4))), fling: true);
                                }
                              }),
                              onPanCancel: () => setState(() {
                                _dragging = false;
                                _lastPointer = null;
                                _stop();
                              }),
                              child: Container(
                                width: horizontalGrip ? 34 : 20,
                                height: horizontalGrip ? 20 : 34,
                                alignment: Alignment.center,
                                decoration: BoxDecoration(
                                  color: t.desk,
                                  borderRadius: BorderRadius.circular(12),
                                  border: Focus.of(context).hasFocus ? Border.all(color: t.ink) : null,
                                ),
                                child: SizedBox(
                                  width: horizontalGrip ? 20 : 10,
                                  child: Wrap(alignment: WrapAlignment.center, children: [
                                    for (var i = 0; i < 8; i++)
                                      Padding(
                                        padding: const EdgeInsets.all(1.5),
                                        child: DecoratedBox(
                                          decoration: BoxDecoration(color: t.graphite, shape: BoxShape.circle),
                                          child: const SizedBox.square(dimension: 2),
                                        ),
                                      ),
                                  ]),
                                ),
                              ),
                            ),
                          )),
                        ),
                      ),
                    ),
                  ),
                ]),
              ),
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
          borderRadius: BorderRadius.circular(7),
          onTap: () => widget.onChanged(widget.color, size),
          child: Container(
            width: 44,
            height: 22,
            decoration: BoxDecoration(
              color: selected ? t.desk : null,
              border: selected ? Border.all(color: t.ink) : null,
              borderRadius: BorderRadius.circular(7),
            ),
            child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
              Container(
                width: dot,
                height: dot,
                decoration: BoxDecoration(
                  color: Color(widget.color),
                  shape: BoxShape.circle,
                  border: Border.all(color: t.line),
                ),
              ),
              const SizedBox(width: 4),
              Text(label, style: const TextStyle(fontSize: 11, fontWeight: FontWeight.w600)),
            ]),
          ),
        ),
      ),
    );
  }
}
