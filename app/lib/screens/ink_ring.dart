import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../settings.dart';
import '../theme/brand.dart';

/// A ring of the tool's preset colors with its four sizes across the middle, opened where the user's
/// hand is. A pick applies at once and closes the ring.
class InkRing extends StatelessWidget {
  const InkRing({
    super.key,
    required this.center,
    required this.presets,
    required this.color,
    required this.width,
    required this.onColor,
    required this.onWidth,
    required this.onClose,
    this.hover,
  });

  /// Where the ring opens, in the coordinates of the enclosing stack. It moves inward to stay whole.
  final Offset center;
  final BrushPresets presets;
  final int color;
  final double width;
  final ValueChanged<int> onColor;
  final ValueChanged<double> onWidth;
  final VoidCallback onClose;

  /// The item under a held stylus, highlighted so a lift picks it.
  final InkRingItem? hover;

  static const radius = 104.0;
  static const _colorOrbit = 74.0;
  static const _swatch = 34.0;
  static const _sizeStep = 30.0;
  static const _sizeTarget = 28.0;

  /// The ring center after moving it inward so the whole ring fits in [bounds].
  static Offset fit(Offset center, Size bounds) => Offset(
    center.dx.clamp(radius + 4, math.max(radius + 4, bounds.width - radius - 4)),
    center.dy.clamp(radius + 4, math.max(radius + 4, bounds.height - radius - 4)),
  );

  /// The most colors that fit around the orbit without touching; the ring shows the first ones in row order.
  static const maxColors = 10;

  static List<(String, int)> _colors(BrushPresets presets) => presets.colors.take(maxColors).toList();

  static Offset _colorOffset(int i, int count) {
    final a = -math.pi / 2 + i * 2 * math.pi / count;
    return Offset(_colorOrbit * math.cos(a), _colorOrbit * math.sin(a));
  }

  static Offset _sizeOffset(int i) => Offset((i - 1.5) * _sizeStep, 0);

  /// The item at [point] (stack coordinates) for a ring centered at [center], or null.
  static InkRingItem? itemAt(Offset point, Offset center, BrushPresets presets) {
    final local = point - center;
    final colors = _colors(presets);
    for (var i = 0; i < colors.length; i++) {
      if ((local - _colorOffset(i, colors.length)).distance <= _swatch / 2 + 4) {
        return InkRingItem.color(colors[i].$2);
      }
    }
    for (final (i, size) in presets.sizes.take(BrushPresets.quickSizeCount).indexed) {
      if ((local - _sizeOffset(i)).distance <= _sizeTarget / 2 + 2) {
        return InkRingItem.size(size);
      }
    }
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final c = fit(center, MediaQuery.sizeOf(context));
    final sizes = presets.sizes.take(BrushPresets.quickSizeCount).toList();
    final maxSize = sizes.fold(1.0, math.max);
    return Stack(children: [
      Positioned.fill(
        child: GestureDetector(behavior: HitTestBehavior.opaque, onTap: onClose),
      ),
      Positioned(
        left: c.dx - radius,
        top: c.dy - radius,
        child: Container(
          key: const ValueKey('ink-ring'),
          width: radius * 2,
          height: radius * 2,
          decoration: BoxDecoration(
            color: t.surface.withValues(alpha: 0.94),
            shape: BoxShape.circle,
            border: Border.all(color: t.line),
            boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.22), blurRadius: 28, offset: const Offset(0, 10))],
          ),
        ),
      ),
      for (final (i, (name, value)) in _colors(presets).indexed)
        _place(c + _colorOffset(i, math.min(presets.colors.length, maxColors)), _swatch, _ColorDot(
          key: ValueKey('ink-ring-color-$name'),
          name: name,
          value: value,
          selected: value == color,
          hovered: hover == InkRingItem.color(value),
          onTap: () => onColor(value),
        )),
      for (var i = 0; i < sizes.length; i++)
        _place(c + _sizeOffset(i), _sizeTarget, _SizeDot(
          key: ValueKey('ink-ring-size-$i'),
          diameter: 3 + 13 * sizes[i] / maxSize,
          label: '${presets.name} size ${sizes[i]}',
          selected: sizes[i] == width,
          hovered: hover == InkRingItem.size(sizes[i]),
          onTap: () => onWidth(sizes[i]),
        )),
    ]);
  }

  static Widget _place(Offset center, double size, Widget child) => Positioned(
    left: center.dx - size / 2,
    top: center.dy - size / 2,
    width: size,
    height: size,
    child: child,
  );
}

/// One pickable item in the ring.
@immutable
class InkRingItem {
  const InkRingItem.color(int this.color) : width = null;
  const InkRingItem.size(double this.width) : color = null;

  final int? color;
  final double? width;

  @override
  bool operator ==(Object other) => other is InkRingItem && other.color == color && other.width == width;

  @override
  int get hashCode => Object.hash(color, width);
}

class _ColorDot extends StatelessWidget {
  const _ColorDot({
    super.key,
    required this.name,
    required this.value,
    required this.selected,
    required this.hovered,
    required this.onTap,
  });

  final String name;
  final int value;
  final bool selected;
  final bool hovered;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: name,
      excludeSemantics: true,
      child: Tooltip(
        message: name,
        child: GestureDetector(
          onTap: onTap,
          child: AnimatedScale(
            scale: hovered ? 1.25 : 1,
            duration: const Duration(milliseconds: 90),
            child: Container(
              decoration: BoxDecoration(
                color: Color(value),
                shape: BoxShape.circle,
                border: Border.all(
                  color: selected ? t.penTip : t.graphite.withValues(alpha: 0.6),
                  width: selected ? 3 : 1.5,
                ),
                boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.2), blurRadius: 4, offset: const Offset(0, 1))],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _SizeDot extends StatelessWidget {
  const _SizeDot({
    super.key,
    required this.diameter,
    required this.label,
    required this.selected,
    required this.hovered,
    required this.onTap,
  });

  final double diameter;
  final String label;
  final bool selected;
  final bool hovered;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: label,
      excludeSemantics: true,
      child: GestureDetector(
        onTap: onTap,
        child: AnimatedScale(
          scale: hovered ? 1.25 : 1,
          duration: const Duration(milliseconds: 90),
          child: Container(
            decoration: BoxDecoration(
              color: t.surface,
              shape: BoxShape.circle,
              border: Border.all(color: selected ? t.penTip : t.line, width: selected ? 2.5 : 1),
            ),
            alignment: Alignment.center,
            child: Container(
              width: diameter,
              height: diameter,
              decoration: BoxDecoration(color: t.ink, shape: BoxShape.circle),
            ),
          ),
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

/// One-time hint next to the dock about holding the pen tip.
class InkRingHint extends StatelessWidget {
  const InkRingHint({super.key, required this.onDismiss});

  final VoidCallback onDismiss;

  static const text = 'Hold the pen tip to change color and size';

  @override
  Widget build(BuildContext context) =>
      OneTimeHint(key: const ValueKey('ink-ring-hint'), text: text, onDismiss: onDismiss);
}
