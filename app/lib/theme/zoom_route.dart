import 'package:flutter/widgets.dart';

/// Switches between screens by zooming: a screen that [zooms] grows out of [origin] when it
/// appears and shrinks back into it when it goes; other screens cross-fade underneath. When the
/// system asks for less motion, every switch is a short cross-fade.
class ZoomSwitcher extends StatelessWidget {
  const ZoomSwitcher({super.key, required this.child, required this.zooms, this.origin});

  final Widget child;

  /// Which screens zoom (the canvas); the rest fade.
  final bool Function(Widget screen) zooms;

  /// Where the zooming screen comes from, in global coordinates; the middle of the window if null.
  final Rect? origin;

  static const duration = Duration(milliseconds: 220);
  static const reducedDuration = Duration(milliseconds: 120);

  @override
  Widget build(BuildContext context) {
    final reduced = MediaQuery.maybeDisableAnimationsOf(context) ?? false;
    return AnimatedSwitcher(
      duration: reduced ? reducedDuration : duration,
      switchInCurve: Curves.easeOutCubic,
      switchOutCurve: Curves.easeInCubic,
      layoutBuilder: (current, previous) => Stack(
        fit: StackFit.expand,
        children: [...previous, ?current],
      ),
      transitionBuilder: (screen, animation) => _InputAfterSwitch(
        animation: animation,
        child: _transition(context, screen, animation, reduced),
      ),
      child: child,
    );
  }

  Widget _transition(BuildContext context, Widget screen, Animation<double> animation, bool reduced) {
    if (reduced || !zooms(screen)) return FadeTransition(opacity: animation, child: screen);
    return AnimatedBuilder(
      animation: animation,
      child: screen,
      builder: (context, screen) {
        final size = MediaQuery.sizeOf(context);
        final full = Offset.zero & size;
        final from = origin ??
            Rect.fromCenter(center: full.center, width: size.width * 0.85, height: size.height * 0.85);
        final t = animation.value;
        final rect = Rect.lerp(from, full, t)!;
        return Opacity(
          opacity: (t * 2.5).clamp(0.0, 1.0),
          child: Transform(
            transform: Matrix4.translationValues(rect.left, rect.top, 0)
              ..multiply(Matrix4.diagonal3Values(rect.width / size.width, rect.height / size.height, 1)),
            child: screen,
          ),
        );
      },
    );
  }
}

/// A screen takes input only once it has fully arrived, and its tickers stop as soon as it starts
/// to leave, so a leaving canvas never drives the core under the screen that replaced it.
class _InputAfterSwitch extends StatelessWidget {
  const _InputAfterSwitch({required this.animation, required this.child});

  final Animation<double> animation;
  final Widget child;

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: animation,
    child: child,
    builder: (context, child) => TickerMode(
      enabled: animation.status == AnimationStatus.forward || animation.status == AnimationStatus.completed,
      child: IgnorePointer(ignoring: animation.status != AnimationStatus.completed, child: child),
    ),
  );
}
