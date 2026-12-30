import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart';

class HoldToStraighten {
  HoldToStraighten(this.straighten);

  static const holdTime = Duration(milliseconds: 450);

  static const slopPx = 6.0;

  final void Function(Offset at) straighten;

  Timer? _timer;
  Offset? _rest;

  void down(Offset at) {
    cancel();
    _rest = at;
  }

  void move(Offset at) {
    final rest = _rest;
    if (rest == null || (at - rest).distanceSquared <= slopPx * slopPx) return;
    _rest = at;
    _timer?.cancel();
    _timer = Timer(holdTime, () => straighten(at));
  }

  void cancel() {
    _timer?.cancel();
    _rest = null;
  }
}

class StraightenedRing extends StatelessWidget {
  const StraightenedRing({super.key, required this.at});

  static const size = 34.0;

  final Offset at;

  @override
  Widget build(BuildContext context) => Positioned(
    left: at.dx - size / 2,
    top: at.dy - size / 2,
    width: size,
    height: size,
    child: IgnorePointer(child: TweenAnimationBuilder<double>(
      tween: Tween(begin: 0, end: MediaQuery.disableAnimationsOf(context) ? 0 : 1),
      duration: const Duration(milliseconds: 350),
      builder: (context, t, child) => Opacity(
        opacity: math.min(t / 0.3, (1 - t) / 0.7),
        child: Transform.scale(scale: 0.4 + 0.9 * t, child: child),
      ),
      child: DecoratedBox(decoration: BoxDecoration(
        shape: BoxShape.circle,
        border: Border.fromBorderSide(BorderSide(color: BrandTokens.of(context).selection, width: 3)),
      )),
    )),
  );
}
