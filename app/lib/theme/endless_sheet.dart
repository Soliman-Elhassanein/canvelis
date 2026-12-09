import 'dart:math' as math;

import 'package:flutter/widgets.dart';

import 'brand.dart';

/// The Endless Sheet logo: rounded-square sheets nested inside each other, each smaller and turned
/// a little more, closing in on a pen-tip red dot. This painter is the only place its geometry
/// lives; the in-app logo, the animation, `brand/*.svg` and every platform icon come from it.
class EndlessSheetPainter extends CustomPainter {
  const EndlessSheetPainter({this.small = false, this.loop = 0, this.rounded = true, this.monochrome = false});

  /// The simplified version for 32 px and below: 3 sheets with thicker lines.
  final bool small;

  /// Progress through one zoom-in loop, from 0 to 1. Because every sheet is the next one scaled
  /// and turned, the picture at 1 is the picture at 0, so the loop has no visible jump.
  final double loop;

  /// Rounded tile corners (radius 22% of the size). Off for full-bleed icons the platform masks.
  final bool rounded;

  /// Sheets and dot in one opaque color on a transparent tile, for themed (monochrome) icons.
  final bool monochrome;

  static final _monochromeInk = BrandTokens.light.onPenTip;

  static const _step = 0.70;
  static const _turnDegrees = 14.0;
  static const _side = 56.0;
  static const _stroke = 5.0;
  static const _corner = 7.0;
  static const _dot = 4.6;
  static const _firstLevel = -3;
  static const _lastLevel = 8;

  static const _smallStep = 0.58;
  static const _smallSide = 78.0;
  static const _smallStroke = 9.0;
  static const _smallDot = 8.5;
  static const _smallSheets = 3;

  static const _cornerRatio = 0.22;

  static double _pow(double base, int k) => math.pow(base, k).toDouble();

  /// One sheet in the 100-unit tile: its side, turn, line width and corner radius.
  static List<({double side, double turn, double stroke, double corner})> sheets({bool small = false}) {
    if (small) {
      return [
        for (var k = 0; k < _smallSheets; k++)
          (
            side: _smallSide * _pow(_smallStep, k),
            turn: _turnDegrees * k,
            stroke: _smallStroke * _pow(_smallStep, k),
            corner: _corner * _pow(_smallStep, k),
          ),
      ];
    }
    return [
      for (var k = _firstLevel; k <= _lastLevel; k++)
        (
          side: _side * _pow(_step, k),
          turn: _turnDegrees * k,
          stroke: _stroke * _pow(_step, k),
          corner: _corner * _pow(_step, k),
        ),
    ];
  }

  static double dotRadius({bool small = false}) => small ? _smallDot : _dot;

  @override
  void paint(Canvas canvas, Size size) {
    const t = BrandTokens.light;
    final unit = size.shortestSide / 100;
    canvas.save();
    canvas.translate((size.width - 100 * unit) / 2, (size.height - 100 * unit) / 2);
    canvas.scale(unit);
    final tile = rounded
        ? RRect.fromRectAndRadius(const Rect.fromLTWH(0, 0, 100, 100), const Radius.circular(100 * _cornerRatio))
        : RRect.fromRectAndRadius(const Rect.fromLTWH(0, 0, 100, 100), Radius.zero);
    canvas.clipRRect(tile);
    if (!monochrome) canvas.drawRect(const Rect.fromLTWH(0, 0, 100, 100), Paint()..color = t.ink);

    canvas.save();
    canvas.translate(50, 50);
    if (!small && loop != 0) {
      final grow = math.pow(1 / _step, loop).toDouble();
      canvas.scale(grow);
      canvas.rotate(-_turnDegrees * loop * math.pi / 180);
    }
    final line = Paint()
      ..color = monochrome ? _monochromeInk : t.surface
      ..style = PaintingStyle.stroke
      ..isAntiAlias = true;
    for (final s in sheets(small: small)) {
      canvas.save();
      canvas.rotate(s.turn * math.pi / 180);
      line.strokeWidth = s.stroke;
      canvas.drawRRect(
        RRect.fromRectAndRadius(Rect.fromCenter(center: Offset.zero, width: s.side, height: s.side),
          Radius.circular(s.corner)),
        line,
      );
      canvas.restore();
    }
    canvas.restore();
    canvas.drawCircle(const Offset(50, 50), dotRadius(small: small),
      Paint()..color = monochrome ? _monochromeInk : t.penTip);
    canvas.restore();
  }

  @override
  bool shouldRepaint(EndlessSheetPainter old) =>
      old.small != small || old.loop != loop || old.rounded != rounded || old.monochrome != monochrome;

  /// The same picture as SVG, in a 100-unit view box. With [animate], the sheets zoom in forever
  /// (SMIL), for the README.
  static String toSvg({bool small = false, bool animate = false, bool rounded = true}) {
    const t = BrandTokens.light;
    String hex(Color c) => '#${(c.toARGB32() & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';
    String n(double v) {
      final s = v.toStringAsFixed(4);
      return s.contains('.') ? s.replaceFirst(RegExp(r'\.?0+$'), '') : s;
    }

    final out = StringBuffer()
      ..writeln('<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 100 100" width="512" height="512">')
      ..writeln('  <title>Canvelis</title>')
      ..writeln('  <defs><clipPath id="tile"><rect width="100" height="100" rx="${rounded ? n(100 * _cornerRatio) : '0'}"/></clipPath></defs>')
      ..writeln('  <g clip-path="url(#tile)">')
      ..writeln('    <rect width="100" height="100" fill="${hex(t.ink)}"/>')
      ..writeln('    <g transform="translate(50 50)">');
    var indent = '      ';
    if (animate && !small) {
      out
        ..writeln('$indent<g>')
        ..writeln('$indent  <animateTransform attributeName="transform" type="scale" from="1" to="${n(1 / _step)}" dur="2.4s" repeatCount="indefinite"/>')
        ..writeln('$indent  <g>')
        ..writeln('$indent    <animateTransform attributeName="transform" type="rotate" from="0" to="${n(-_turnDegrees)}" dur="2.4s" repeatCount="indefinite"/>');
      indent = '$indent    ';
    }
    out.writeln('$indent<g fill="none" stroke="${hex(t.surface)}">');
    for (final s in sheets(small: small)) {
      final h = s.side / 2;
      out.writeln('$indent  <rect x="${n(-h)}" y="${n(-h)}" width="${n(s.side)}" height="${n(s.side)}" '
          'rx="${n(s.corner)}" stroke-width="${n(s.stroke)}" transform="rotate(${n(s.turn)})"/>');
    }
    out.writeln('$indent</g>');
    if (animate && !small) {
      out
        ..writeln('      </g>')
        ..writeln('      </g>');
    }
    out
      ..writeln('    </g>')
      ..writeln('    <circle cx="50" cy="50" r="${n(dotRadius(small: small))}" fill="${hex(t.penTip)}"/>')
      ..writeln('  </g>')
      ..writeln('</svg>');
    return out.toString();
  }
}

/// The logo as a widget. At 32 px and below it uses the small version. With [animate] it plays one
/// zoom-in loop and then stays still; it never moves when the system asks for less motion.
class EndlessSheet extends StatefulWidget {
  const EndlessSheet({super.key, required this.size, this.animate = false});

  final double size;
  final bool animate;

  static const loopDuration = Duration(milliseconds: 2400);

  @override
  State<EndlessSheet> createState() => _EndlessSheetState();
}

class _EndlessSheetState extends State<EndlessSheet> with SingleTickerProviderStateMixin {
  late final AnimationController _loop = AnimationController(vsync: this, duration: EndlessSheet.loopDuration);
  bool _started = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_started || !widget.animate) return;
    _started = true;
    if (!MediaQuery.disableAnimationsOf(context)) {
      _loop.forward().whenComplete(() {
        if (mounted) _loop.value = 0;
      });
    }
  }

  @override
  void dispose() {
    _loop.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final small = widget.size <= 32;
    return Semantics(
      label: 'Canvelis logo',
      image: true,
      child: SizedBox.square(
        dimension: widget.size,
        child: AnimatedBuilder(
          animation: _loop,
          builder: (context, _) => CustomPaint(
            painter: EndlessSheetPainter(small: small, loop: Curves.easeInOut.transform(_loop.value)),
          ),
        ),
      ),
    );
  }
}
