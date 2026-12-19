import 'dart:math' as math;

import '../input.dart';
import '../src/rust/api.dart' show FrameOut, PageFrameOut, SpaceKind;
import 'pages_panel.dart' show PullToAddPageIndicator;

/// Dragging the last page up past the bottom of the screen: let go far enough and a page is added.
class PagePull {
  /// How far past the threshold the drag has gone.
  double overscrollPx = 0;

  /// The bottom and horizontal center of the last page on screen, moved along with each pan step so
  /// the pull follows the finger between frames.
  double? lastBottomY;
  double? lastCenterX;
  double? _shownCenterX;

  /// The center to draw the pull at: the last page's own when this frame shows it.
  double? get centerX => _shownCenterX;

  void reset() => overscrollPx = 0;

  /// Reads where the last page is from [frame].
  void track(FrameOut frame) {
    lastBottomY = frame.lastPageBottomY;
    _shownCenterX = null;
    if (frame.spaceKind != SpaceKind.pages) {
      lastCenterX = null;
      return;
    }
    PageFrameOut? last;
    for (final page in frame.pages) {
      if (page.pageNumber == frame.pageCount && page.rectScreen.length >= 4) {
        last = page;
        break;
      }
    }
    if (last != null) {
      final center = (last.rectScreen[0] + last.rectScreen[2]) / 2.0;
      if (center.isFinite) lastCenterX = center;
      _shownCenterX = center;
    } else {
      _shownCenterX = lastCenterX;
    }
  }

  /// Moves the tracked page by one pan step and grows or shrinks the pull. Only a page canvas whose
  /// panning is not locked pulls ([active]); a hand-tool pan moves the page without pulling.
  void step(double dx, double dy, {required bool active, required double? viewportHeight, required bool handPanning}) {
    if (!active) {
      overscrollPx = 0;
      return;
    }
    final previous = lastBottomY;
    if (viewportHeight == null || previous == null || !previous.isFinite) return;
    final thresholdY = viewportHeight - 24.0;
    final next = previous + dy;
    lastBottomY = next;
    if (lastCenterX case final center? when center.isFinite) lastCenterX = center + dx;
    if (handPanning) return;
    if (dy < 0 && next <= thresholdY) {
      final past = previous > thresholdY ? thresholdY - next : -dy;
      overscrollPx = (overscrollPx + past).clamp(0.0, PullToAddPageIndicator.triggerThresholdPx * 1.35);
    } else if (dy > 0 && overscrollPx > 0) {
      overscrollPx = math.max(0.0, overscrollPx - dy);
      if (next > thresholdY + 4.0) overscrollPx = 0;
    }
  }

  /// The drag ended: true when it went far enough to add a page.
  bool end({required bool active}) {
    final ready = active && overscrollPx >= PullToAddPageIndicator.triggerThresholdPx;
    overscrollPx = 0;
    return ready;
  }
}

/// Pinching out past the lowest zoom: let go after [travelPx] of extra travel and the canvas
/// returns to the Desk.
class PinchExit {
  static const travelPx = 96.0;

  /// Extra pinch-out travel past the lowest zoom.
  double overscrollPx = 0;

  /// How far the pull to the Desk has gone, on the add-page indicator's scale.
  double get indicatorPx => overscrollPx * PullToAddPageIndicator.triggerThresholdPx / travelPx;

  void track(double oldDistance, double newDistance, {required bool atMin}) {
    final shrink = oldDistance - newDistance;
    if (shrink > 0 && atMin) {
      overscrollPx += shrink;
    } else if (shrink < 0 && overscrollPx > 0) {
      overscrollPx = math.max(0, overscrollPx + shrink);
    }
  }

  /// True when the last finger lifted in [samples] after enough travel; any lift ends the pull.
  bool finish(List<InputSample> samples, {required bool touching}) {
    if (overscrollPx <= 0 || touching) return false;
    if (!samples.any((s) => s.device == InputDevice.touch && (s.kind == InputKind.up || s.kind == InputKind.cancel))) {
      return false;
    }
    final leave = overscrollPx >= travelPx;
    overscrollPx = 0;
    return leave;
  }
}
