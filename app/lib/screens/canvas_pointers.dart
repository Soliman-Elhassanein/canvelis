import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../src/rust/api.dart' show Tool;

/// What a press on the canvas does.
enum CanvasPress {
  /// Nothing: the hand ignores right and button-less presses, and a right press is swallowed while
  /// another one selects or the Select tool is not in use.
  ignore,

  /// The canvas follows it as input.
  follow,

  /// A right press that switches to the Select tool for one gesture, then is followed.
  quickSelect,
}

/// Which pointers the canvas follows, and what the hand, the middle button and the right button do
/// with them. The screen asks it on each pointer event and acts on the answer.
class CanvasPointers {
  final _held = <int>{};
  ({int pointer, Offset origin})? _middleClick;

  /// Where the mouse or pen hovers over the canvas, for the brush cursor; null for touch.
  final position = ValueNotifier<Offset?>(null);

  /// Where the mouse or pen last hovered inside the canvas, where a paste goes.
  Offset? hover;

  /// The pointer panning the canvas with the middle mouse button.
  int? middlePan;

  /// The hand tool is dragging the canvas with a mouse or pen.
  bool handDragging = false;

  /// The right press selecting for one gesture, and the tool it interrupted.
  int? quickSelect;
  Tool? quickSelectTool;

  bool get anyHeld => _held.isNotEmpty;

  static bool isSecondary(PointerEvent event) {
    final mask = switch (event.kind) {
      PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => kSecondaryStylusButton,
      PointerDeviceKind.mouse => kSecondaryMouseButton,
      _ => 0,
    };
    return event.buttons & mask != 0;
  }

  /// Notes where a press or move happened, for the brush cursor.
  void track(PointerEvent event) => position.value = event.kind == PointerDeviceKind.touch ? null : event.localPosition;

  /// Notes where the mouse or pen hovers, for the brush cursor and pastes; null once it left.
  void hovered(PointerEvent? event) {
    if (event == null) {
      hover = position.value = null;
    } else if (event.kind != PointerDeviceKind.touch) {
      position.value = hover = event.localPosition;
    }
  }

  /// Forgets a middle click or middle-button pan in progress, as when input ends.
  void dropMiddle() {
    _middleClick = null;
    middlePan = null;
  }

  /// Decides what the press of [event] does, with the hand or a tool in use.
  CanvasPress down(PointerDownEvent event, {required bool hand, required bool selectTool}) {
    _middleClick = _held.isEmpty && event.kind == PointerDeviceKind.mouse && event.buttons == kMiddleMouseButton
        ? (pointer: event.pointer, origin: event.position)
        : null;
    final secondary = isSecondary(event);
    if (hand && (secondary || (event.kind != PointerDeviceKind.touch &&
        event.buttons & (kPrimaryButton | kMiddleMouseButton) == 0))) {
      return CanvasPress.ignore;
    }
    final quick = !hand && secondary && !selectTool && quickSelect == null && _held.isEmpty;
    if (secondary && !selectTool && !quick) return CanvasPress.ignore;
    return quick ? CanvasPress.quickSelect : CanvasPress.follow;
  }

  /// Follows [event]'s pointer from its press on; true when the hand starts dragging with it.
  bool hold(PointerDownEvent event, {required bool hand}) {
    _held.add(event.pointer);
    if (!hand || event.kind == PointerDeviceKind.touch || handDragging) return false;
    return handDragging = true;
  }

  /// Whether the canvas follows [event], and whether the middle-button pan started or ended with it.
  ({bool follow, bool changed}) move(PointerMoveEvent event,
      {required bool lockPan, required bool hand, required bool selectTool}) {
    var changed = false;
    final click = _middleClick;
    if (click != null && click.pointer == event.pointer) {
      if (event.buttons == kMiddleMouseButton && (event.position - click.origin).distance <= kPrecisePointerHitSlop) {
        return (follow: false, changed: false);
      }
      _middleClick = null;
      if (!lockPan && event.buttons & kMiddleMouseButton != 0 && middlePan != event.pointer) {
        middlePan = event.pointer;
        changed = true;
      }
    }
    if (middlePan == event.pointer && event.buttons & kMiddleMouseButton == 0) {
      middlePan = null;
      changed = true;
    }
    if (!_held.contains(event.pointer)) return (follow: false, changed: changed);
    final follow = hand || event.pointer == quickSelect || !isSecondary(event) || selectTool;
    return (follow: follow, changed: changed);
  }

  /// Ends [event]'s pointer, lifted or cancelled. [held] when the canvas followed it, [quick] when it
  /// was the right press selecting, [selectHand] for a middle click that picks the hand, and
  /// [changed] when the middle-button pan or the hand drag ended.
  ({bool held, bool quick, bool selectHand, bool changed}) release(PointerEvent event) {
    final held = _held.remove(event.pointer);
    final click = _middleClick;
    final selectHand = event is PointerUpEvent && held && click != null && click.pointer == event.pointer &&
        event.buttons == 0 && (event.position - click.origin).distance <= kPrecisePointerHitSlop;
    if (click?.pointer == event.pointer) _middleClick = null;
    final releaseMiddle = middlePan == event.pointer;
    final releaseHand = handDragging && _held.isEmpty;
    if (releaseMiddle) middlePan = null;
    if (releaseHand) handDragging = false;
    final quick = held && event.pointer == quickSelect;
    if (quick) quickSelect = null;
    return (held: held, quick: quick, selectHand: selectHand, changed: releaseMiddle || releaseHand);
  }

  void dispose() => position.dispose();
}

/// The canvas surface: hands pointer events to the screen, tracks where the mouse or pen hovers and
/// shows [cursor] over the painted canvas.
class CanvasPointerSurface extends StatelessWidget {
  const CanvasPointerSurface({
    super.key,
    required this.pointers,
    required this.cursor,
    required this.onDown,
    required this.onMove,
    required this.onRelease,
    required this.onSignal,
    required this.child,
  });

  final CanvasPointers pointers;
  final MouseCursor cursor;
  final void Function(PointerDownEvent event) onDown;
  final void Function(PointerMoveEvent event) onMove;

  /// A pointer was lifted or cancelled.
  final void Function(PointerEvent event) onRelease;
  final void Function(PointerSignalEvent event) onSignal;
  final Widget child;

  @override
  Widget build(BuildContext context) => Listener(
    behavior: HitTestBehavior.opaque,
    onPointerDown: (event) {
      pointers.track(event);
      onDown(event);
    },
    onPointerMove: (event) {
      pointers.track(event);
      onMove(event);
    },
    onPointerUp: onRelease,
    onPointerCancel: onRelease,
    onPointerSignal: onSignal,
    child: MouseRegion(
      cursor: cursor,
      onEnter: pointers.hovered,
      onHover: pointers.hovered,
      onExit: (_) => pointers.hovered(null),
      child: RepaintBoundary(child: child),
    ),
  );
}
