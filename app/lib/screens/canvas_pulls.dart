import 'dart:math' as math;

import '../input.dart';
import '../src/rust/api.dart' show FrameOut, PageFrameOut, SpaceKind;

class PagePull {
  static const fraction = .20;
  double _pulled = 0;
  double progress = 0;

  double? lastBottomY;
  double? lastCenterX;
  double? _shownCenterX;

  double? get centerX => _shownCenterX;

  void reset() {
    _pulled = 0;
    progress = 0;
  }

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

  double step(double dx, double dy, {required bool active, required double? viewportHeight}) {
    final previous = lastBottomY;
    if (!active || viewportHeight == null || viewportHeight <= 0 || previous == null || !previous.isFinite) {
      reset();
      return dy;
    }
    final distance = viewportHeight * fraction;
    final offscreen = math.max(0.0, previous - viewportHeight);
    final travel = math.max(dy, -(offscreen + distance - _pulled));
    lastBottomY = previous + travel;
    if (lastCenterX case final center? when center.isFinite) lastCenterX = center + dx;
    _pulled = (_pulled - travel - offscreen).clamp(0.0, distance);
    progress = _pulled / distance;
    return travel;
  }
}

class PinchExit {
  static const travelPx = 96.0;

  double overscrollPx = 0;

  double get progress => (overscrollPx / travelPx).clamp(0.0, 1.0);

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
