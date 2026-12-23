import 'dart:math' as math;

import '../input.dart';
import '../src/rust/api.dart' show FrameOut, PageFrameOut, SpaceKind;
import 'pages_panel.dart' show PullToAddPageIndicator;

class PagePull {
  double overscrollPx = 0;

  double? lastBottomY;
  double? lastCenterX;
  double? _shownCenterX;

  double? get centerX => _shownCenterX;

  void reset() => overscrollPx = 0;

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

  bool end({required bool active}) {
    final ready = active && overscrollPx >= PullToAddPageIndicator.triggerThresholdPx;
    overscrollPx = 0;
    return ready;
  }
}

class PinchExit {
  static const travelPx = 96.0;

  double overscrollPx = 0;

  double get indicatorPx => overscrollPx * PullToAddPageIndicator.triggerThresholdPx / travelPx;

  void track(double oldDistance, double newDistance, {required bool atMin}) {
    final shrink = oldDistance - newDistance;
    if (shrink > 0 && atMin) {
      overscrollPx += shrink;
    } else if (shrink < 0 && overscrollPx > 0) {
      overscrollPx = math.max(0, overscrollPx + shrink);
    }
  }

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
