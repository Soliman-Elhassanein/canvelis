import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/helper_page.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_keys.dart';
import '../canvas/render/pinned_card.dart' show fitsVisualViewport, paintVisualFrame;
import '../screens/canvas_pointers.dart' show PenPointer;
import '../screens/canvas_shortcuts.dart';
import 'embed_clipboard.dart';

class HelperPageView extends StatefulWidget {
  const HelperPageView({super.key, required this.page, required this.focus, required this.accepts,
      required this.zoom, this.onEscape, this.scrollable = true});

  final HelperPage page;
  final FocusNode focus;
  final bool Function(PointerDownEvent event) accepts;
  final double zoom;
  final bool scrollable;
  final VoidCallback? onEscape;

  @override
  State<HelperPageView> createState() => _HelperPageViewState();
}

class _HelperPageViewState extends State<HelperPageView> with WidgetsBindingObserver {
  static const _doubleClick = Duration(milliseconds: 400);
  static const _clickSlop = 6.0;

  final _touches = <int>{};
  final _pendingPens = <int, PointerDownEvent>{};
  final _pressed = <int, ({int button, int count, bool pen})>{};
  ({Duration time, Offset at, int button, int count})? _lastClick;

  static const _zoomRests = Duration(milliseconds: 150);
  static const _mostPixels = 4096;
  static const _leastScale = 0.25;

  late double _sharpFor = widget.zoom;
  late bool _scaled = widget.zoom != 1 || widget.onEscape != null;
  Timer? _sharpen;

  HelperPage get _page => widget.page;
  bool _inside = false;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _leave();
  }

  @override
  void didChangeViewFocus(ui.ViewFocusEvent event) {
    if (_inside && event.state == ui.ViewFocusState.unfocused && event.viewId == View.of(context).viewId) _leave();
  }

  void _enter() {
    if (_inside || _page.disposed) return;
    _page.cursor.value = SystemMouseCursors.basic;
    _inside = true;
  }

  void _hover(PointerHoverEvent event) {
    _enter();
    _page.tell('move', _at(event.localPosition, 0));
  }

  void _leave([PointerExitEvent? event]) {
    if (!_inside) return;
    _inside = false;
    if (!_page.disposed) {
      _page.tell('move', {..._at(event?.localPosition ?? const Offset(-1, -1), _mouseButtons(event)), 'left': true});
      _page.cursor.value = SystemMouseCursors.basic;
    }
  }

  @override
  void didUpdateWidget(HelperPageView oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.zoom == oldWidget.zoom) return;
    _scaled = true;
    _sharpen?.cancel();
    _sharpen = Timer(_zoomRests, () => setState(() => _sharpFor = widget.zoom));
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    _leave();
    _sharpen?.cancel();
    super.dispose();
  }

  Map<String, Object?> _at(Offset at, int buttons) =>
      {'x': at.dx.round(), 'y': at.dy.round(), 'held': heldKeys() | heldButtons(buttons)};

  static int _mouseButtons(PointerEvent? event) {
    if (event == null) return 0;
    return event.isPen ? event.buttons & kPrimaryButton : event.buttons;
  }

  static int _buttonOf(int buttons) =>
      buttons & kSecondaryButton != 0 ? 1 : buttons & kMiddleMouseButton != 0 ? 2 : 0;

  void _down(PointerDownEvent event) {
    if (event.penSideButton) return;
    widget.focus.requestFocus();
    if (!widget.accepts(event)) return;
    if (event.kind == PointerDeviceKind.touch) {
      _touches.add(event.pointer);
      _touch(event, 'down');
      return;
    }
    if (event.isPen) {
      _pendingPens[event.pointer] = event;
      return;
    }
    if (event.kind == PointerDeviceKind.mouse) _enter();
    _beginPress(event);
  }

  void _beginPress(PointerDownEvent event) {
    final button = _buttonOf(_mouseButtons(event));
    final last = _lastClick;
    final again = last != null && last.button == button && event.timeStamp - last.time < _doubleClick &&
        (event.localPosition - last.at).distance < _clickSlop;
    final count = again ? last.count % 3 + 1 : 1;
    _lastClick = (time: event.timeStamp, at: event.localPosition, button: button, count: count);
    _pressed[event.pointer] = (button: button, count: count, pen: event.isPen);
    _page.tell('move', _at(event.localPosition, 0));
    _press(event, up: false);
  }

  void _press(PointerEvent event, {required bool up}) {
    final press = _pressed[event.pointer]!;
    final cancel = press.pen && event is PointerCancelEvent;
    if (cancel) _lastClick = null;
    _page.tell('press', {
      ..._at(cancel ? const Offset(-1, -1) : event.localPosition, cancel ? 0 : _mouseButtons(event)),
      if (event is PointerDownEvent && !event.synthesized && event.kind == PointerDeviceKind.mouse &&
          event.buttons == kSecondaryMouseButton && _page.onSelectionAction != null) 'menuGesture': true,
      'button': press.button,
      'up': up,
      'count': press.count,
    });
  }

  void _touch(PointerEvent event, String phase) => _page.tell('touch', {
    'finger': event.pointer,
    'x': event.localPosition.dx,
    'y': event.localPosition.dy,
    'phase': phase,
  });

  void _move(PointerMoveEvent event) {
    final down = _pendingPens[event.pointer];
    if (down != null) {
      if (event.penSideButton) {
        _pendingPens.remove(event.pointer);
        return;
      }
      if ((event.localPosition - down.localPosition).distance < _clickSlop) return;
      _pendingPens.remove(event.pointer);
      _beginPress(down);
    }
    if (_touches.contains(event.pointer)) {
      _touch(event, 'move');
    } else if (_pressed.containsKey(event.pointer)) {
      _page.tell('move', _at(event.localPosition, _mouseButtons(event)));
    }
  }

  void _lift(PointerEvent event, String phase) {
    if (_pendingPens.remove(event.pointer) case final down?) {
      if (event is PointerCancelEvent) return;
      _beginPress(down);
    }
    if (_touches.remove(event.pointer)) {
      _touch(event, phase);
    } else if (_pressed.containsKey(event.pointer)) {
      _press(event, up: true);
      _pressed.remove(event.pointer);
    }
  }

  void _scroll(PointerEvent event, Offset by) => _page.tell('wheel', {
    ..._at(event.localPosition, 0),
    'dx': by.dx.round(),
    'dy': by.dy.round(),
  });

  void _signal(PointerSignalEvent event) {
    if (event is PointerScrollEvent) {
      GestureBinding.instance.pointerSignalResolver.register(event, (_) => _scroll(event, -event.scrollDelta));
    }
  }

  Future<void> _paste() async {
    if (await _page.paste()) return;
    if (await EmbedClipboard.system.canPaste(internal: false, text: false) && mounted && widget.focus.hasPrimaryFocus) {
      Actions.maybeInvoke(context, const PasteTextIntent(SelectionChangedCause.keyboard));
    }
  }

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    final areaKeys = context.findAncestorWidgetOfExactType<CanvasShortcuts>()?.areaKeys;
    if (areaKeys != null && areaKeys.any((key) => key.accepts(event, HardwareKeyboard.instance))) {
      return KeyEventResult.ignored;
    }
    final code = windowsKeyCode(event);
    final down = event is! KeyUpEvent;
    final held = heldKeys();
    final control = HardwareKeyboard.instance.isControlPressed;
    if (widget.onEscape case final leave? when event.logicalKey == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent) leave();
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.f6) {
      if (event is KeyDownEvent) node.previousFocus();
      return KeyEventResult.handled;
    }
    if (control && !HardwareKeyboard.instance.isAltPressed) {
      final edit = switch (code) {
        0x43 => () => _page.copy(),
        0x58 => () => _page.copy(cut: true),
        0x56 => _paste,
        _ => null,
      };
      if (edit != null) {
        if (event is KeyDownEvent) unawaited(edit());
        return KeyEventResult.handled;
      }
    }
    void send(String kind, int code, int character) =>
        _page.tell('key', {'kind': kind, 'code': code, 'native': 0, 'character': character, 'held': held});
    final typed = event.character;
    final units = code == 0x0D ? const [0x0D] : (typed ?? '').codeUnits;
    final types = down && !control && !HardwareKeyboard.instance.isAltPressed && units.isNotEmpty &&
        (code == 0x0D || (units.first >= 0x20 && units.first != 0x7F));
    send(down ? 'down' : 'up', code, units.length == 1 ? units.single : 0);
    if (types && units.length == 1) {
      send('char', units.single, units.single);
    } else if (types) {
      _page.tell('insert', {'text': typed});
    }
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) {
    final pixelRatio = MediaQuery.devicePixelRatioOf(context);
    return LayoutBuilder(builder: (context, constraints) {
      final size = constraints.biggest;
      final scale = (pixelRatio * _sharpFor).clamp(_leastScale, math.max(pixelRatio, _mostPixels / size.longestSide)).toDouble();
      if (_page case final SealedPage visual) visual.viewScale = scale;
      _page.resize(size.width.round(), size.height.round(), scale);
      return Focus(
        focusNode: widget.focus,
        onKeyEvent: _key,
        onFocusChange: (focused) {
          if (!focused) _leave();
          _page.tell('focus', {'on': focused});
        },
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: _down,
          onPointerMove: _move,
          onPointerUp: (event) => _lift(event, 'up'),
          onPointerCancel: (event) => _lift(event, 'cancel'),
          onPointerHover: _hover,
          onPointerSignal: widget.scrollable ? _signal : null,
          onPointerPanZoomStart: (_) {},
          onPointerPanZoomUpdate: widget.scrollable ? (event) => _scroll(event, event.localPanDelta) : null,
          child: ValueListenableBuilder(
            valueListenable: _page.cursor,
            builder: (context, cursor, child) => MouseRegion(
              cursor: _inside ? cursor : SystemMouseCursors.basic,
              onEnter: (event) {
                if (_pressed.containsKey(event.pointer)) _enter();
              },
              onExit: _leave,
              child: child,
            ),
            child: RepaintBoundary(child: CustomPaint(
              size: Size.infinite,
              painter: _PagePainter(_page.picture, scale, stretched: _scaled, visual: _page is SealedPage),
            )),
          ),
        ),
      );
    });
  }
}

class _PagePainter extends CustomPainter {
  _PagePainter(this.picture, this.scale, {required this.stretched, required this.visual}) : super(repaint: picture);

  final ValueNotifier<ui.Image?> picture;
  final double scale;
  final bool stretched;
  final bool visual;

  @override
  void paint(Canvas canvas, Size size) {
    final image = picture.value;
    if (image == null) return;
    if (visual && fitsVisualViewport(image, size)) {
      paintVisualFrame(canvas, image, Offset.zero & size);
      return;
    }
    final other = stretched && (image.width - size.width * scale).abs() > 1 &&
        (image.width * size.height - image.height * size.width).abs() <= size.longestSide;
    if (image.width < size.width * scale || image.height < size.height * scale) {
      canvas.drawImageRect(image, const Rect.fromLTWH(0, 0, 1, 1), Offset.zero & size, Paint());
    }
    canvas
      ..clipRect(Offset.zero & size)
      ..scale(other ? size.width / image.width : 1 / scale)
      ..drawImage(image, Offset.zero, Paint()..filterQuality = FilterQuality.low);
  }

  @override
  bool shouldRepaint(_PagePainter old) =>
      old.picture != picture || old.scale != scale || old.stretched != stretched || old.visual != visual;
}
