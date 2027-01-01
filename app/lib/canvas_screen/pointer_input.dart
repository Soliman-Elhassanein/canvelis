import 'dart:async';

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/render/flutter_presenter.dart' show moveHandle, rotateHandle;
import '../canvas/render/frame_owner.dart';
import '../canvas_feed.dart' show inputDeviceOf;
import '../embeds/page_presses.dart';
import '../input.dart';
import '../records.dart' show nowUs;
import '../screens/canvas_pointers.dart';
import '../screens/hold_to_paste.dart';
import '../screens/hold_to_straighten.dart';
import '../src/rust/api.dart' show Tool;
import 'canvas_host.dart';

class _EraseHold {
  _EraseHold(this.down, VoidCallback switchTool)
      : rest = down, timer = Timer(delay, switchTool);

  static const delay = Duration(milliseconds: 500);

  final PointerDownEvent down;
  final Timer timer;
  PointerEvent? rest;
  bool armed = false;
  bool clockValid = true;

  bool beforeDeadline(PointerEvent event) {
    final time = event.timeStamp;
    if (down.timeStamp.isNegative || time <= down.timeStamp || time < rest!.timeStamp) clockValid = false;
    return clockValid && time - down.timeStamp < delay;
  }
}

class CanvasPointerInput {
  CanvasPointerInput(
    this._host, {
    required this.activate,
    required this.selectionBox,
    required this.mayPaste,
    required this.canPaste,
    required this.paste,
    required this.spacePans,
    required this.dismissCompact,
    required this.pressTaken,
    required this.pages,
    this.finishPinchExit,
  });

  final CanvasHost _host;
  final void Function(Tool? tool) activate;
  final Rect? Function() selectionBox;
  final bool Function(PointerDownEvent) mayPaste;
  final Future<bool> Function() canPaste;
  final Future<void> Function(Offset at) paste;
  final bool Function() spacePans;
  final bool Function() dismissCompact;
  final bool Function(PointerDownEvent event) pressTaken;
  final PagePresses pages;
  final void Function(List<InputSample>)? finishPinchExit;
  final _laserPointers = <int>{};

  late final _pointers = CanvasPointers(elsewhere: pages.covers);
  late final _hold = HoldToPaste(
    canPaste: canPaste,
    stillWanted: () => _host.mounted() && _host.route?.isCurrent != false,
    open: (at) async {
      _cancelInput();
      final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
      if (await showPasteMenu(_host.context(), canvas, at) && _host.mounted()) await paste(at);
    },
  );

  int? _spacePan;
  bool get _hand => _spacePan != null || _host.controller.handSelected && !_host.pointing;
  Tool get _tool => _host.controller.tool.bridge;
  bool get _selecting => !_hand && _tool == Tool.select;

  ValueNotifier<Offset?> get position => _pointers.position;
  Offset? get hover => _pointers.hover;
  bool get panning => _pointers.middlePan != null;
  bool get grabbing => panning || (_hand && _pointers.handDragging);
  bool get quickSelecting => _pointers.quickSelect != null;

  PointerDownEvent? _pendingStroke;
  _EraseHold? _erase;

  bool get temporarilyErasing {
    final hold = _erase;
    return hold != null && hold.armed && _host.input.ownsPen(hold.down.pointer);
  }

  void _stopEraseHold({bool keepStroke = false}) {
    final hold = _erase;
    if (hold == null) return;
    hold.timer.cancel();
    _erase = null;
    if (!hold.armed) return;
    if (!keepStroke) {
      _host.feed.interruptHold(hold.down.pointer, finish: hold.rest == null);
    }
    _host.frames.changed(FrameReason.tools);
  }

  void otherPointerDown(PointerDownEvent event) {
    if (_erase?.down.pointer != event.pointer && !_isPalm(event)) _stopEraseHold();
  }

  bool _isPalm(PointerEvent event) => event.kind == PointerDeviceKind.touch && _host.settings.palmRejection;

  void _switchToEraser() {
    final hold = _erase!;
    if (!_host.input.ownsPen(hold.down.pointer) && !_host.feed.pendingPenDown(hold.down.pointer)) {
      _stopEraseHold();
      return;
    }
    hold.armed = true;
    _host.feed.endQuiet();
    _host.frames.changed(FrameReason.tools);
    _pointers.track(hold.rest!);
  }

  void toolChanging() {
    _stopEraseHold();
    cancelHold();
    drain(keepPenContact: true);
    _pointers
      ..quickSelect = null
      ..handDragging = false
      ..quickSelectTool = null;
  }

  void cancelHold() => _hold.cancel();

  void drain({bool keepPenContact = false}) {
    _pendingStroke = null;
    _stopEraseHold();
    _pointers.dropMiddle();
    _host.feed.drain(keepPenContact: keepPenContact);
  }

  void _cancelInput() {
    _pendingStroke = null;
    _pointers.dropMiddle();
    _host.feed.cancel();
  }

  bool dropShape() {
    if (_host.pointing || _hand || _tool != Tool.shape || !held) return false;
    _cancelInput();
    return true;
  }

  void _enqueue(PointerEvent event, InputKind kind, int arrivalUs, {double scale = 1, PenHoldAction? holdAction}) {
    if (event is! PointerSignalEvent && _laserPointers.contains(event.pointer)) {
      final sample = InputSample(
        id: event.pointer, kind: kind, pointer: event.pointer, device: inputDeviceOf(event.kind),
        x: event.localPosition.dx, y: event.localPosition.dy, timeUs: event.timeStamp.inMicroseconds,
        middleButton: event.kind == PointerDeviceKind.mouse && event.buttons & kMiddleMouseButton != 0,
      );
      _host.input.consume(sample);
      if (kind == InputKind.up || kind == InputKind.cancel) {
        _laserPointers.remove(event.pointer);
        if (sample.device == InputDevice.touch) finishPinchExit?.call([sample]);
      }
      return;
    }
    _host.feed.enqueue(event, kind, arrivalUs, holdAction: holdAction,
      refreshHz: View.of(_host.context()).display.refreshRate, prediction: _host.prefs.prediction, hand: _hand, scale: scale);
  }

  double _pinched = 1;
  bool _touchpadOnPage = false;

  void touchpad(PointerEvent event) {
    if (event is PointerPanZoomStartEvent) _pinched = 1;
    if (event is! PointerPanZoomEndEvent) _touchpadOnPage = !_host.pointing && pages.owns(event);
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
    if (!_isPalm(event)) _stopEraseHold();
    cancelHold();
    if (_pendingStroke != null || event.penSideButton && !CanvasPointers.isSecondary(event)) return;
    if (_host.compact && event.isPen && dismissCompact()) {
      if (!held && !pages.owns(event) && !event.penSideButton && !_hand && !_host.pointing &&
          (_tool == Tool.draw || _tool == Tool.highlight || _tool == Tool.shape)) {
        _pendingStroke = event;
      }
      return;
    }
    if (_host.compact && !event.isPen) _host.closePopovers();
    if (_host.pointing) {
      if (CanvasPointers.isSecondary(event)) return;
      _laserPointers.add(event.pointer);
    } else {
      if (pages.owns(event)) return;
      if (pages.takeTouchFor(event) case final first?) _down(first);
      if (pressTaken(event)) return;
    }
    if (!held && !_host.pointing && event.buttons == kPrimaryButton && spacePans()) _spacePan = event.pointer;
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
    final mayHold = alone || _host.settings.palmRejection && _pointers.onlyTouchesHeld;
    if (_pointers.hold(event, hand: _hand)) _host.frames.changed(FrameReason.tools);
    _enqueue(event, InputKind.down, nowUs());
    if (_host.pointing || press == CanvasPress.quickSelect) return;
    if (mayHold) _startEraseHold(event);
    if (alone) _startLongPress(event);
  }

  void drawFromVisual(PointerEvent event) {
    switch (event) {
      case PointerDownEvent():
        _down(event);
      case PointerMoveEvent():
        _move(event);
      default:
        _release(event);
    }
  }

  void hold(PointerEvent event, {required VoidCallback select}) {
    switch (event) {
      case PointerDownEvent():
        cancelHold();
        if (held || event.penSideButton) return;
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
    final down = _pendingStroke;
    if (down != null && down.pointer == event.pointer) {
      if ((event.localPosition - down.localPosition).distance <= HoldToStraighten.slopPx) return;
      _pendingStroke = null;
      if (event.penSideButton) return;
      _down(down);
    }
    if (event.penSideButton && _pointers.kindOf(event.pointer) != null) cancelHold();
    final hold = _erase;
    PenHoldAction? action;
    if (hold != null && hold.down.pointer == event.pointer) {
      if (event.penSideButton) {
        _stopEraseHold();
      } else if (hold.rest case final rest?) {
        final early = hold.beforeDeadline(event);
        if (!hold.armed || early) {
          hold.rest = event;
          if ((event.localPosition - hold.down.localPosition).distance > HoldToStraighten.slopPx) {
            _stopEraseHold(keepStroke: true);
          }
        } else if (event.localPosition != rest.localPosition) {
          hold.rest = null;
          action = PenHoldAction.erase;
        } else {
          hold.rest = event;
        }
      }
    }
    final move = _pointers.move(event, lockPan: _host.input.lockPan, hand: _hand, selectTool: _tool == Tool.select);
    if (move.changed) _host.frames.changed(FrameReason.tools);
    if (!move.follow) return;
    _enqueue(event, InputKind.move, nowUs(), holdAction: action);
    _hold.track(event, slop: !_hand && _tool == Tool.draw ? HoldToStraighten.slopPx : HoldToPaste.slopPx);
  }

  void _release(PointerEvent event) {
    if (_pendingStroke?.pointer == event.pointer) _pendingStroke = null;
    final kind = _pointers.kindOf(event.pointer);
    if (event is PointerCancelEvent && kind != null && kind != event.kind) event = event.copyWith(kind: kind);
    final release = _pointers.release(event);
    if (release.changed) _host.frames.changed(FrameReason.tools);
    if (!release.held) return;
    final hold = _erase;
    PenHoldAction? action;
    if (hold != null && hold.down.pointer == event.pointer) {
      if (hold.armed && hold.rest != null && (event is! PointerUpEvent || !hold.beforeDeadline(event))) {
        action = PenHoldAction.discard;
      }
      _stopEraseHold(keepStroke: true);
    }
    _enqueue(event, event is PointerUpEvent ? InputKind.up : InputKind.cancel, nowUs(),
        holdAction: action);
    if (_spacePan == event.pointer) _spacePan = null;
    if (release.quick) return;
    _hold.track(event);
    if (release.selectHand && !_hand) activate(null);
  }

  void _startEraseHold(PointerDownEvent event) {
    if (event.kind == PointerDeviceKind.stylus && !_hand && (_tool == Tool.draw || _tool == Tool.highlight) &&
        _host.settings.holdToErase) {
      _erase = _EraseHold(event, _switchToEraser);
    }
  }

  void _startLongPress(PointerDownEvent event) {
    final touch = event.kind == PointerDeviceKind.touch;
    final handPen = _hand && event.isPen;
    if (event.penSideButton || !touch && !_selecting && !handPen) return;
    final at = event.localPosition;
    final box = selectionBox();
    final onSelection = box != null && [box, moveHandle(box), rotateHandle(box)].any((area) => area.contains(at));
    final middle = event.kind == PointerDeviceKind.mouse && event.buttons & kMiddleMouseButton != 0;
    if (onSelection || middle || !mayPaste(event)) return;
    _hold.start(at);
  }

  bool get held => _pendingStroke != null || _pointers.anyHeld;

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

  Widget surface({required MouseCursor cursor, required Widget child}) => Positioned.fill(child: _surface(cursor, child));

  Widget? laserSurface(MouseCursor cursor) => !_host.pointing && _laserPointers.isEmpty ? null : Positioned.fill(
    key: const ValueKey('laser-surface'),
    child: IgnorePointer(ignoring: !_host.pointing, child: _surface(cursor, const SizedBox.expand())),
  );

  Widget _surface(MouseCursor cursor, Widget child) => CanvasPointerSurface(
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
  );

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

  void dispose() {
    _stopEraseHold();
    _pointers.dispose();
  }
}

class _Areas extends CustomClipper<Path> {
  const _Areas(this.areas);

  final List<Rect> areas;

  @override
  Path getClip(Size size) => areas.fold(Path(), (path, area) => path..addRect(area));

  @override
  bool shouldReclip(_Areas old) => !listEquals(areas, old.areas);
}
