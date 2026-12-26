import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/render/flutter_presenter.dart' show moveHandle, rotateHandle;
import '../canvas/render/frame_owner.dart';
import '../embeds/page_presses.dart';
import '../input.dart';
import '../records.dart' show nowUs;
import '../screens/canvas_pointers.dart';
import '../screens/hold_to_paste.dart';
import '../screens/hold_to_straighten.dart';
import '../src/rust/api.dart' show Tool;
import 'canvas_host.dart';

class CanvasPointerInput {
  CanvasPointerInput(
    this._host, {
    required this.activate,
    required this.selectionBox,
    required this.mayPaste,
    required this.canPaste,
    required this.paste,
    required this.pressTaken,
    required this.pages,
  });

  final CanvasHost _host;
  final void Function(Tool? tool) activate;
  final Rect? Function() selectionBox;
  final bool Function(PointerDownEvent) mayPaste;
  final Future<bool> Function() canPaste;
  final Future<void> Function(Offset at) paste;
  final bool Function(PointerDownEvent event) pressTaken;
  final PagePresses pages;

  late final _pointers = CanvasPointers(elsewhere: pages.covers);
  late final _hold = HoldToPaste(
    canPaste: canPaste,
    stillWanted: () => _host.mounted() && ModalRoute.of(_host.context())?.isCurrent != false,
    open: (at) async {
      _cancelInput();
      final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
      if (await showPasteMenu(_host.context(), canvas, at) && _host.mounted()) await paste(at);
    },
  );

  bool get _hand => _host.controller.handSelected;
  Tool get _tool => _host.controller.tool.bridge;
  bool get _selecting => !_hand && _tool == Tool.select;

  ValueNotifier<Offset?> get position => _pointers.position;
  Offset? get hover => _pointers.hover;
  bool get panning => _pointers.middlePan != null;
  bool get grabbing => panning || (_hand && _pointers.handDragging);
  bool get quickSelecting => _pointers.quickSelect != null;

  void toolChanging() {
    cancelHold();
    drain(keepPenContact: true);
    _host.feed
      ..endQuiet()
      ..firstStrokePointer = null;
    _pointers
      ..quickSelect = null
      ..handDragging = false
      ..quickSelectTool = null;
  }

  void cancelHold() => _hold.cancel();

  void drain({bool keepPenContact = false}) {
    _pointers.dropMiddle();
    _host.feed.drain(keepPenContact: keepPenContact);
  }

  void _cancelInput() {
    _pointers.dropMiddle();
    _host.feed.cancel();
  }

  bool dropShape() {
    if (_hand || _tool != Tool.shape || !held) return false;
    _cancelInput();
    return true;
  }

  void _enqueue(PointerEvent event, InputKind kind, int arrivalUs, {double scale = 1}) => _host.feed.enqueue(event, kind, arrivalUs,
      refreshHz: View.of(_host.context()).display.refreshRate, prediction: _host.prefs.prediction, hand: _hand, scale: scale);

  double _pinched = 1;
  bool _touchpadOnPage = false;

  void touchpad(PointerEvent event) {
    if (event is PointerPanZoomStartEvent) _pinched = 1;
    if (event is! PointerPanZoomEndEvent) _touchpadOnPage = pages.owns(event);
    if (_touchpadOnPage) return;
    switch (event) {
      case PointerPanZoomUpdateEvent():
        final pinched = event.scale > 0 ? event.scale : _pinched;
        _enqueue(event, InputKind.touchpad, nowUs(), scale: pinched / _pinched);
        _pinched = pinched;
      case PointerPanZoomEndEvent():
        _enqueue(event, InputKind.touchpadEnd, nowUs());
    }
  }

  void _down(PointerDownEvent event) {
    cancelHold();
    if (_host.settings.compact) _host.closePopovers();
    if (pages.owns(event)) return;
    if (pages.takeTouchFor(event) case final first?) _down(first);
    if (pressTaken(event)) return;
    final press = _pointers.down(event, hand: _hand, selectTool: _tool == Tool.select);
    if (press == CanvasPress.ignore) return;
    if (press == CanvasPress.quickSelect) {
      final previousTool = _tool;
      activate(Tool.select);
      _pointers
        ..quickSelect = event.pointer
        ..quickSelectTool = previousTool;
    }
    final alone = !held;
    if (_pointers.hold(event, hand: _hand)) _host.frames.changed(FrameReason.tools);
    _enqueue(event, InputKind.down, nowUs());
    if (alone && press != CanvasPress.quickSelect) _startLongPress(event);
  }

  void hold(PointerEvent event, {required VoidCallback select}) {
    switch (event) {
      case PointerDownEvent():
        cancelHold();
        if (held) return;
        final before = _hand ? Tool.select : _tool;
        if (!_selecting) activate(Tool.select);
        select();
        if (before != Tool.select) _pointers.quickSelectTool = before;
        _pointers.hold(event, hand: false);
        _enqueue(event, InputKind.down, nowUs());
      case PointerMoveEvent():
        _move(event);
      default:
        _release(event);
    }
  }

  void _move(PointerMoveEvent event) {
    final move = _pointers.move(event, lockPan: _host.input.lockPan, hand: _hand, selectTool: _tool == Tool.select);
    if (move.changed) _host.frames.changed(FrameReason.tools);
    if (!move.follow) return;
    _enqueue(event, InputKind.move, nowUs());
    _hold.track(event, slop: !_hand && _tool == Tool.draw ? HoldToStraighten.slopPx : HoldToPaste.slopPx);
  }

  void _release(PointerEvent event) {
    final release = _pointers.release(event);
    if (release.changed) _host.frames.changed(FrameReason.tools);
    if (!release.held) return;
    _enqueue(event, event is PointerUpEvent ? InputKind.up : InputKind.cancel, nowUs());
    if (release.quick) return;
    _hold.track(event);
    if (release.selectHand && !_hand) activate(null);
  }

  void _startLongPress(PointerDownEvent event) {
    final touch = event.kind == PointerDeviceKind.touch;
    if (!touch && !_selecting) return;
    final at = event.localPosition;
    final box = selectionBox();
    final onSelection = box != null && [box, moveHandle(box), rotateHandle(box)].any((area) => area.contains(at));
    if (onSelection || event.buttons & kMiddleMouseButton != 0 || !mayPaste(event)) return;
    _hold.start(at);
  }

  bool get held => _pointers.anyHeld;

  void signal(PointerSignalEvent event) {
    final arrival = nowUs();
    if (event is PointerScrollEvent) {
      GestureBinding.instance.pointerSignalResolver.register(
        event, (_) {
          pages.inUse.visuals?.canvasWheel = event;
          _enqueue(event, InputKind.wheel, arrival);
        });
    }
  }

  void zoomFromMinimap(PointerSignalEvent event) {
    if (event is! PointerScrollEvent) return;
    final arrival = nowUs();
    final wheel = PointerScrollEvent(
      timeStamp: event.timeStamp,
      kind: event.kind,
      position: _host.feed.viewport!.center(Offset.zero),
      scrollDelta: event.scrollDelta,
    );
    GestureBinding.instance.pointerSignalResolver.register(
      event, (_) => _enqueue(wheel, InputKind.wheel, arrival));
  }

  void restoreQuickSelectTool() {
    bool waiting(Tool tool) => _pointers.quickSelectTool == tool && _pointers.quickSelect == null &&
        _host.controller.selectionCount == 0;
    final tool = _pointers.quickSelectTool;
    if (tool == null || !waiting(tool)) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_host.mounted() && !_pointers.anyHeld && waiting(tool)) activate(tool);
    });
  }

  Widget surface({required MouseCursor cursor, required Widget child}) => Positioned.fill(child: CanvasPointerSurface(
    pointers: _pointers,
    cursor: cursor,
    onDown: _down,
    onMove: _move,
    onRelease: _release,
    onSignal: signal,
    onTouchpadStart: touchpad,
    onTouchpad: touchpad,
    onTouchpadEnd: touchpad,
    child: child,
  ));

  Widget handles(List<Rect> areas, {required MouseCursor cursor}) => Positioned.fill(child: ClipPath(
    clipper: _Areas(areas),
    child: CanvasPointerSurface(
      pointers: _pointers,
      cursor: cursor,
      onDown: _down,
      onMove: _move,
      onRelease: _release,
      child: const SizedBox.expand(),
    ),
  ));

  void dispose() => _pointers.dispose();
}

class _Areas extends CustomClipper<Path> {
  const _Areas(this.areas);

  final List<Rect> areas;

  @override
  Path getClip(Size size) => areas.fold(Path(), (path, area) => path..addRect(area));

  @override
  bool shouldReclip(_Areas old) => !listEquals(areas, old.areas);
}
