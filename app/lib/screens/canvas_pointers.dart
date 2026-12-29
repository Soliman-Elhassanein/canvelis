import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../src/rust/api.dart' show Tool;

extension PenPointer on PointerEvent {
  bool get isPen => kind == PointerDeviceKind.stylus || kind == PointerDeviceKind.invertedStylus;
  bool get penSideButton => isPen && buttons & (kPrimaryStylusButton | kSecondaryStylusButton) != 0;
}

enum CanvasPress {
  ignore,

  follow,

  quickSelect,
}

class CanvasPointers {
  CanvasPointers({this.elsewhere});

  final bool Function(PointerEvent event)? elsewhere;

  final _held = <int, PointerDeviceKind>{};
  ({int pointer, Offset origin})? _middleClick;

  final position = ValueNotifier<Offset?>(null);

  Offset? hover;

  int? middlePan;

  bool handDragging = false;

  int? quickSelect;
  Tool? quickSelectTool;

  PointerDeviceKind? kindOf(int pointer) => _held[pointer];
  bool get anyHeld => _held.isNotEmpty;
  bool get onlyTouchesHeld => _held.values.every((kind) => kind == PointerDeviceKind.touch);

  static bool isSecondary(PointerEvent event) {
    final mask = switch (event.kind) {
      PointerDeviceKind.stylus || PointerDeviceKind.invertedStylus => kSecondaryStylusButton,
      PointerDeviceKind.mouse => kSecondaryMouseButton,
      _ => 0,
    };
    return event.buttons & mask != 0;
  }

  void track(PointerEvent event) => position.value =
      event.kind == PointerDeviceKind.touch || (elsewhere?.call(event) ?? false) ? null : event.localPosition;

  void hovered(PointerEvent? event) {
    if (event == null) {
      hover = position.value = null;
    } else if (event.kind != PointerDeviceKind.touch) {
      hover = event.localPosition;
      track(event);
    }
  }

  void dropMiddle() {
    _middleClick = null;
    middlePan = null;
  }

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

  bool hold(PointerDownEvent event, {required bool hand}) {
    _held[event.pointer] = event.kind;
    if (!hand || event.kind == PointerDeviceKind.touch || handDragging) return false;
    return handDragging = true;
  }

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
    if (!_held.containsKey(event.pointer)) return (follow: false, changed: changed);
    final follow = hand || event.pointer == quickSelect || !isSecondary(event) || selectTool;
    return (follow: follow, changed: changed);
  }

  ({bool held, bool quick, bool selectHand, bool changed}) release(PointerEvent event) {
    final held = _held.remove(event.pointer) != null;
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

class CanvasPointerSurface extends StatelessWidget {
  const CanvasPointerSurface({
    super.key,
    required this.pointers,
    required this.cursor,
    required this.onDown,
    required this.onMove,
    required this.onRelease,
    this.onSignal,
    this.onTouchpadStart,
    this.onTouchpad,
    this.onTouchpadEnd,
    required this.child,
  });

  final CanvasPointers pointers;
  final MouseCursor cursor;
  final void Function(PointerDownEvent event) onDown;
  final void Function(PointerMoveEvent event) onMove;

  final void Function(PointerEvent event) onRelease;
  final void Function(PointerSignalEvent event)? onSignal;
  final void Function(PointerPanZoomStartEvent event)? onTouchpadStart;
  final void Function(PointerPanZoomUpdateEvent event)? onTouchpad;
  final void Function(PointerPanZoomEndEvent event)? onTouchpadEnd;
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
    onPointerPanZoomStart: onTouchpadStart,
    onPointerPanZoomUpdate: onTouchpad,
    onPointerPanZoomEnd: onTouchpadEnd,
    child: MouseRegion(
      cursor: cursor,
      onEnter: pointers.hovered,
      onHover: pointers.hovered,
      onExit: (_) => pointers.hovered(null),
      child: RepaintBoundary(child: child),
    ),
  );
}
