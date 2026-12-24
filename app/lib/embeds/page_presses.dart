import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../src/rust/api.dart' show EmbedFrame;

class PagePresses {
  PagePresses({required this.pageAt, required this.accepts, required this.used, required this.onPress});

  final EmbedFrame? Function(Offset at) pageAt;
  final bool Function(PointerDownEvent event) accepts;
  final int? Function() used;
  final void Function(EmbedFrame page) onPress;

  final _held = <int, ({_PageHit hit, PointerEvent last})>{};

  bool owns(PointerEvent event) => _held.containsKey(event.pointer);

  bool covers(PointerEvent event) => owns(event) || pageAt(event.localPosition) != null;

  MapEntry<int, ({_PageHit hit, PointerEvent last})>? get _touch =>
      _held.entries.where((held) => held.value.last.kind == PointerDeviceKind.touch).firstOrNull;

  void _handle(PointerEvent event, _PageHit hit) {
    switch (event) {
      case PointerDownEvent():
        final middle = event.kind == PointerDeviceKind.mouse && event.buttons & kMiddleMouseButton != 0;
        if (middle || !accepts(event) || event.kind == PointerDeviceKind.touch && _touch != null) return;
        onPress(hit.page);
      case PointerPanZoomStartEvent():
        if (used() != hit.page.id) return;
      case PointerHoverEvent():
        hit.send(event);
        return;
      case PointerSignalEvent():
        if (used() != hit.page.id) return;
        hit.send(event);
        GestureBinding.instance.pointerSignalResolver.register(event, (_) {});
        return;
      default:
        if (!owns(event)) return;
    }
    hit.send(event);
    if (event is PointerUpEvent || event is PointerCancelEvent || event is PointerPanZoomEndEvent) {
      _held.remove(event.pointer);
    } else {
      _held[event.pointer] = (hit: hit, last: event);
    }
  }

  PointerDownEvent? takeTouchFor(PointerDownEvent second) {
    if (second.kind != PointerDeviceKind.touch || !accepts(second)) return null;
    final touch = _touch;
    if (touch == null) return null;
    _held.remove(touch.key);
    final (:hit, :last) = touch.value;
    final cancel = PointerCancelEvent(
        timeStamp: last.timeStamp, pointer: last.pointer, kind: last.kind, device: last.device, position: last.position);
    hit.send(cancel.transformed(last.transform));
    if (defaultTargetPlatform == TargetPlatform.windows) {
      hit.send(PointerUpEvent(timeStamp: last.timeStamp, pointer: last.pointer, kind: last.kind, device: last.device,
          position: const Offset(-1e5, -1e5)).transformed(last.transform));
    }
    GestureBinding.instance.pointerRouter.route(cancel);
    return PointerDownEvent(timeStamp: last.timeStamp, pointer: last.pointer, kind: last.kind, device: last.device,
        position: last.position, buttons: last.buttons, pressure: last.pressure, pressureMin: last.pressureMin,
        pressureMax: last.pressureMax).transformed(last.transform);
  }
}

class PageGate extends SingleChildRenderObjectWidget {
  const PageGate({super.key, required this.presses, required super.child});

  final PagePresses presses;

  @override
  RenderObject createRenderObject(BuildContext context) => RenderPageGate(presses);

  @override
  void updateRenderObject(BuildContext context, RenderPageGate renderObject) => renderObject.presses = presses;
}

class RenderPageGate extends RenderProxyBox {
  RenderPageGate(this.presses);

  PagePresses presses;

  @override
  bool hitTest(BoxHitTestResult result, {required Offset position}) {
    final page = presses.pageAt(position);
    final inside = BoxHitTestResult();
    if (page == null || !child!.hitTest(inside, position: position)) return false;
    final path = inside.path.toList();
    for (final entry in path) {
      final HitTestEntry? seen = switch (entry.target) {
        final RenderTapRegion region => BoxHitTestEntry(region, position),
        final MouseTrackerAnnotation mouse => HitTestEntry(_PageMouse(mouse)),
        _ => null,
      };
      if (seen == null) continue;
      result.addWithRawTransform(transform: entry.transform, position: position, hitTest: (result, _) {
        result.add(seen);
        return true;
      });
    }
    result.add(_PageHit(this, position, page, path));
    return false;
  }

  @override
  void handleEvent(PointerEvent event, HitTestEntry entry) => presses._handle(event, entry as _PageHit);
}

class _PageHit extends BoxHitTestEntry {
  _PageHit(super.target, super.localPosition, this.page, this.path);

  final EmbedFrame page;
  final List<HitTestEntry> path;

  void send(PointerEvent event) {
    for (final entry in path) {
      entry.target.handleEvent(event.transformed(entry.transform!.multiplied(event.transform ?? Matrix4.identity())), entry);
    }
  }
}

class _PageMouse with Diagnosticable implements HitTestTarget, MouseTrackerAnnotation {
  const _PageMouse(this._page);

  final MouseTrackerAnnotation _page;

  @override
  MouseCursor get cursor => _page.cursor;

  @override
  PointerEnterEventListener? get onEnter => _page.onEnter;

  @override
  PointerExitEventListener? get onExit => _page.onExit;

  @override
  bool get validForMouseTracker => _page.validForMouseTracker;

  @override
  void handleEvent(PointerEvent event, HitTestEntry entry) {}

  @override
  bool operator ==(Object other) => other is _PageMouse && other._page == _page;

  @override
  int get hashCode => _page.hashCode;
}
