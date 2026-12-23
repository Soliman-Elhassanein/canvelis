import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' show EmbedKind, FloatingEmbedOut, FloatingState;
import '../theme/brand.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/vello_compose.dart';

const floatingGripHeight = 24.0;
const floatingMinSide = 96.0;
const embedWindowMin = Size(340, 200);
const _barHeight = 48.0;
const _barGap = 6.0;

const floatingActionsGroup = #floatingActions;

enum FloatingBarPlace { above, below, over }

Rect _fitWindow(Rect chosen, Rect room) => Rect.fromLTWH(
  chosen.left,
  chosen.top,
  math.max(embedWindowMin.width, math.min(chosen.width, room.width)),
  math.max(embedWindowMin.height, math.min(chosen.height, room.height)),
);

Rect _inside(Rect rect, Rect room) => Rect.fromLTWH(
  rect.left.clamp(room.left, math.max(room.left, room.right - rect.width)).toDouble(),
  rect.top.clamp(room.top, math.max(room.top, room.bottom - rect.height)).toDouble(),
  rect.width,
  rect.height,
);

Rect _fitPicture(Rect chosen, Rect area, Rect room, {required bool phone}) {
  var rect = chosen;
  final cap = (phone ? 0.5 : 0.8) * area.width * area.height;
  if (room.width > 0 && room.height > 0 && rect.width > 0 && rect.height > 0) {
    final k = [1.0, math.sqrt(cap / (rect.width * rect.height)), room.width / rect.width, room.height / rect.height]
        .reduce(math.min);
    if (k < 1) rect = Rect.fromCenter(center: rect.center, width: rect.width * k, height: rect.height * k);
  }
  final side = rect.longestSide;
  if (side > 0 && side < floatingMinSide) {
    final g = floatingMinSide / side;
    rect = Rect.fromCenter(center: rect.center, width: rect.width * g, height: rect.height * g);
  }
  return rect;
}

({Rect rect, FloatingBarPlace bar}) fitFloating(Rect chosen, Rect area, {required bool phone, bool window = false}) {
  final room = Rect.fromLTRB(area.left, area.top + floatingGripHeight, area.right, area.bottom);
  final rect = _inside(window ? _fitWindow(chosen, room) : _fitPicture(chosen, area, room, phone: phone), room);
  final need = floatingGripHeight + _barGap + _barHeight;
  final bar = rect.top - need >= area.top
      ? FloatingBarPlace.above
      : rect.bottom + _barGap + _barHeight <= room.bottom
          ? FloatingBarPlace.below
          : FloatingBarPlace.over;
  return (rect: rect, bar: bar);
}

Rect floatingRectOf(FloatingEmbedOut embed) =>
    Rect.fromLTWH(embed.rect[0], embed.rect[1], embed.rect[2], embed.rect[3]);

class FloatingLayer extends StatefulWidget {
  const FloatingLayer({
    super.key,
    required this.embeds,
    required this.area,
    required this.phone,
    required this.images,
    required this.pixelRatio,
    required this.actionsFor,
    required this.focused,
    required this.accepts,
    required this.onMove,
    required this.onActions,
    required this.onFocus,
    required this.onPin,
    required this.onClone,
    required this.onLayer,
    required this.onMinimize,
    required this.onClose,
    required this.controls,
    required this.pdfWindow,
    required this.webWindow,
    this.paletteBounds,
    this.composer,
  });

  final List<FloatingEmbedOut> embeds;

  final Rect area;
  final bool phone;
  final EmbedImages images;
  final double pixelRatio;
  final int? actionsFor;
  final int? focused;

  final bool Function(PointerDownEvent event) accepts;
  final void Function(int id, Rect rect, bool commit) onMove;
  final ValueChanged<int?> onActions;
  final ValueChanged<int> onFocus;
  final void Function(int id, Rect shown) onPin;
  final ValueChanged<int> onClone;

  final void Function(int id, Rect anchor) onLayer;

  final ValueChanged<int> onMinimize;
  final ValueChanged<int> onClose;
  final Widget Function(Widget child, double quietOpacity) controls;
  final Widget Function(int id) pdfWindow;
  final Widget Function(int id) webWindow;
  final Rect? paletteBounds;

  final VelloComposer? composer;

  @override
  State<FloatingLayer> createState() => FloatingLayerState();
}

enum _Pull { move, resize, scale }

class _Drag {
  _Drag(this.id, this.pointer, this.start, this.from, this.chosen, {required this.pull, required this.window}) : rect = from;

  final int id;
  final int pointer;
  final Offset start;

  final Rect from;
  final Rect chosen;
  final _Pull pull;
  final bool window;
  Rect rect;
  bool moved = false;
}

class FloatingLayerState extends State<FloatingLayer> {
  final _layerFocus = FocusNode(skipTraversal: true);
  final _pictureFocus = <int, FocusNode>{};
  final _firstAction = FocusNode(debugLabel: 'First floating action');

  bool get hasKeyboardFocus => _layerFocus.hasFocus;

  void focusPicture(int id) => _pictureFocus[id]?.requestFocus();

  void step(int id, {Offset move = Offset.zero, double resize = 0}) {
    if (_drag != null || widget.area.isEmpty) return;
    final embed = widget.embeds.where((e) => e.id == id && e.state == FloatingState.open).firstOrNull;
    if (embed == null) return;
    final shown = _fit(floatingRectOf(embed), window: embed.kind != EmbedKind.image).rect;
    final scale = math.max(floatingMinSide, shown.longestSide + resize) / shown.longestSide;
    final next = _fit(Rect.fromLTWH(
      shown.left + move.dx, shown.top + move.dy, shown.width * scale, shown.height * scale,
    ), window: embed.kind != EmbedKind.image).rect;
    if (next != shown) widget.onMove(id, next, true);
  }

  @override
  void dispose() {
    _layerFocus.dispose();
    for (final node in _pictureFocus.values) {
      node.dispose();
    }
    _firstAction.dispose();
    widget.composer?.keepOnly(const {});
    super.dispose();
  }

  void _toggleActions(int id) {
    widget.onFocus(id);
    final show = widget.actionsFor != id;
    widget.onActions(show ? id : null);
    if (!show) {
      focusPicture(id);
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && widget.actionsFor == id) _firstAction.requestFocus();
    });
  }

  Widget _keyboardTarget(int id, Widget child, {FocusNode? node}) => Shortcuts(
    shortcuts: const {
      SingleActivator(LogicalKeyboardKey.enter): ActivateIntent(),
      SingleActivator(LogicalKeyboardKey.space): ActivateIntent(),
    },
    child: Actions(
      actions: {ActivateIntent: CallbackAction<ActivateIntent>(onInvoke: (_) {
        _toggleActions(id);
        return null;
      })},
      child: Focus(
        focusNode: node,
        onFocusChange: (focused) {
          if (focused) widget.onFocus(id);
        },
        child: child,
      ),
    ),
  );

  _Drag? _drag;
  ({int id, Duration time, Offset at})? _lastTap;

  static const _doubleTapTime = Duration(milliseconds: 400);
  static const _doubleTapSlop = 24.0;
  static const _moveSlop = 2.0;

  ({Rect rect, FloatingBarPlace bar}) _fit(Rect chosen, {required bool window}) =>
      fitFloating(chosen, widget.area, phone: widget.phone, window: window);

  @override
  void didUpdateWidget(FloatingLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final open = {for (final e in widget.embeds) if (e.state == FloatingState.open) e.id};
    for (final id in _pictureFocus.keys.where((id) => !open.contains(id)).toList()) {
      _pictureFocus.remove(id)!.dispose();
    }
    widget.composer?.keepOnly({for (final id in open) floatingSlot(id)});
    final drag = _drag;
    if (drag != null && !open.contains(drag.id)) {
      _drag = null;
    }
  }

  void _down(FloatingEmbedOut embed, PointerDownEvent event, _Pull pull) {
    if (_drag != null || !widget.accepts(event)) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    widget.onFocus(embed.id);
    focusPicture(embed.id);
    final chosen = floatingRectOf(embed);
    _drag = _Drag(embed.id, event.pointer, event.position, _fit(chosen, window: embed.kind != EmbedKind.image).rect, chosen,
        pull: pull, window: embed.kind != EmbedKind.image);
  }

  void _move(PointerMoveEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    final d = event.position - drag.start;
    if (!drag.moved && d.dx.abs() + d.dy.abs() <= _moveSlop) return;
    drag.moved = true;
    final from = drag.from;
    if (drag.pull == _Pull.scale) {
      drag.rect = _scaledFromLeft(from, d, window: drag.window);
    } else if (drag.pull == _Pull.resize && drag.window) {
      drag.rect = Rect.fromLTWH(from.left, from.top, math.max(embedWindowMin.width, from.width + d.dx),
          math.max(embedWindowMin.height, from.height + d.dy));
    } else if (drag.pull == _Pull.resize) {
      final k = [(from.width + d.dx) / from.width, (from.height + d.dy) / from.height, floatingMinSide / from.longestSide]
          .reduce(math.max);
      drag.rect = Rect.fromLTWH(from.left, from.top, from.width * k, from.height * k);
    } else {
      drag.rect = from.shift(d);
    }
    widget.onMove(drag.id, drag.rect, false);
  }

  Rect _scaledFromLeft(Rect from, Offset by, {required bool window}) {
    final wanted = 1 + (from.height * by.dy - from.width * by.dx) / (from.width * from.width + from.height * from.height);
    final most = math.min((from.right - widget.area.left) / from.width, (widget.area.bottom - from.top) / from.height);
    final least = window
        ? math.max(embedWindowMin.width / from.width, embedWindowMin.height / from.height)
        : floatingMinSide / from.longestSide;
    final k = math.max(least, math.min(wanted, most));
    return Rect.fromLTWH(from.right - from.width * k, from.top, from.width * k, from.height * k);
  }

  void _up(PointerUpEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    _drag = null;
    if (drag.moved) {
      _lastTap = null;
      widget.onMove(drag.id, _fit(drag.rect, window: drag.window).rect, true);
      return;
    }
    if (drag.pull != _Pull.move) return;
    final last = _lastTap;
    if (last != null && last.id == drag.id && event.timeStamp - last.time <= _doubleTapTime &&
        (event.position - last.at).distance < _doubleTapSlop) {
      _lastTap = null;
      widget.onActions(widget.actionsFor == drag.id ? null : drag.id);
    } else {
      _lastTap = (id: drag.id, time: event.timeStamp, at: event.position);
    }
  }

  void _cancel(PointerCancelEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    _drag = null;
    if (drag.moved) widget.onMove(drag.id, drag.chosen, true);
  }

  Widget _input(FloatingEmbedOut embed, Widget child, {_Pull pull = _Pull.move, MouseCursor cursor = SystemMouseCursors.grab}) =>
      Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) => _down(embed, event, pull),
        onPointerMove: _move,
        onPointerUp: _up,
        onPointerCancel: _cancel,
        onPointerSignal: (event) => GestureBinding.instance.pointerSignalResolver.register(event, (_) {}),
        onPointerPanZoomStart: (_) {},
        child: MouseRegion(cursor: cursor, child: child),
      );

  Widget _frame(FloatingEmbedOut embed, bool focused, BrandTokens t, Widget child) => DecoratedBox(
    key: ValueKey('floating-picture-${embed.id}'),
    position: DecorationPosition.foreground,
    decoration: BoxDecoration(
      borderRadius: BorderRadius.circular(embedRadius),
      border: focused ? Border.all(color: t.penTip, width: 2) : Border.all(color: embedEdgeColor),
    ),
    child: DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(embedRadius),
        boxShadow: embedShadows,
      ),
      child: ClipRRect(borderRadius: BorderRadius.circular(embedRadius), child: child),
    ),
  );

  Widget _window(FloatingEmbedOut embed, bool focused, BrandTokens t) => Listener(
    onPointerDown: (_) => widget.onFocus(embed.id),
    child: Semantics(
      container: true,
      explicitChildNodes: true,
      label: '${embed.kind.title}, ${embed.name}, floating, open',
      child: _frame(embed, focused, t, (embed.pdf ? widget.pdfWindow : widget.webWindow)(embed.id)),
    ),
  );

  Widget _image(FloatingEmbedOut embed, bool focused, BrandTokens t) => _input(embed, Semantics(
              image: true,
              enabled: true,
              onTap: () => _toggleActions(embed.id),
              label: 'Image, ${embed.name}, floating, open',
              child: Tooltip(
                message: '${embed.name} · drag to move, double-click for actions',
                excludeFromSemantics: true,
                waitDuration: const Duration(milliseconds: 800),
                child: _frame(embed, focused, t, ColoredBox(
                  color: Colors.white,
                  child: CustomPaint(
                  size: Size.infinite,
                  painter: _EmbedPainter(widget.images, embed.picture, embed.damaged, widget.pixelRatio,
                      widget.composer, floatingSlot(embed.id)),
                ),
                )),
              ),
            ));

  Widget _picture(FloatingEmbedOut embed, Rect rect, BrandTokens t) {
    final focused = widget.focused == embed.id;
    final name = embed.name;
    return Positioned(
      key: ValueKey('floating-embed-${embed.id}'),
      left: rect.left,
      top: rect.top - floatingGripHeight,
      width: rect.width,
      height: rect.height + floatingGripHeight,
      child: TapRegion(
        groupId: floatingActionsGroup,
        child: Stack(clipBehavior: Clip.none, children: [
          Positioned(
            left: 0,
            top: floatingGripHeight,
            right: 0,
            bottom: 0,
            child: _keyboardTarget(embed.id, embed.kind == EmbedKind.image ? _image(embed, focused, t) : _window(embed, focused, t),
                node: _pictureFocus.putIfAbsent(embed.id, FocusNode.new)),
          ),
          _corner(embed, _Pull.resize, rect.width),
          _corner(embed, _Pull.scale, rect.width),
          Positioned(
            left: rect.width / 2 - 24,
            top: 0,
            width: 48,
            height: 48,
            child: widget.controls(_keyboardTarget(embed.id, _input(embed, Semantics(
              button: true,
              enabled: true,
              label: widget.actionsFor == embed.id ? 'Hide actions for $name' : 'Show actions for $name',
              onTap: () => _toggleActions(embed.id),
              expanded: widget.actionsFor == embed.id,
              child: Tooltip(
                message: 'Drag to move · double-click for actions',
                excludeFromSemantics: true,
                waitDuration: const Duration(milliseconds: 800),
                child: Align(
                  alignment: Alignment.topCenter,
                  child: Container(
                    key: ValueKey('floating-grip-${embed.id}'),
                    width: 48,
                    height: floatingGripHeight,
                    decoration: BoxDecoration(
                      color: t.surface,
                      border: Border(
                        top: BorderSide(color: focused ? t.penTip : t.graphite),
                        left: BorderSide(color: focused ? t.penTip : t.graphite),
                        right: BorderSide(color: focused ? t.penTip : t.graphite),
                      ),
                      borderRadius: const BorderRadius.vertical(top: Radius.circular(9)),
                      boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12), blurRadius: 6, offset: Offset(0, -2))],
                    ),
                    child: CustomPaint(painter: _SixDots(focused ? t.penTip : t.graphite)),
                  ),
                ),
              ),
            ))), 0.4),
          ),
        ]),
      ),
    );
  }

  Widget _corner(FloatingEmbedOut embed, _Pull pull, double room) {
    final left = pull == _Pull.scale;
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      bottom: 0,
      width: (room / 3).clamp(math.min(24, room / 2), 48).toDouble(),
      height: 48,
      child: widget.controls(_input(embed, Semantics(
        label: left ? 'Resize ${embed.name}, keeping its shape' : 'Resize ${embed.name}',
        onIncrease: () => step(embed.id, resize: 1),
        onDecrease: () => step(embed.id, resize: -1),
        child: Tooltip(
          message: left ? 'Resize, keeping the shape' : 'Resize',
          excludeFromSemantics: true,
          waitDuration: const Duration(milliseconds: 800),
          child: CustomPaint(
            key: ValueKey(left ? 'floating-scale' : 'floating-resize'),
            size: Size.infinite,
            painter: left ? const _ScaleMark() : const _ResizeMark(),
          ),
        ),
      ), pull: pull, cursor: left ? SystemMouseCursors.resizeUpRightDownLeft : SystemMouseCursors.resizeUpLeftDownRight), 0.12),
    );
  }

  Widget _bar(FloatingEmbedOut embed, ({Rect rect, FloatingBarPlace bar}) fit, BrandTokens t) {
    final columns = widget.area.width >= 5 * _barHeight ? 5 : (widget.area.width ~/ _barHeight).clamp(1, 3).toInt();
    final width = columns * _barHeight;
    final height = (5 / columns).ceil() * _barHeight;
    final rect = fit.rect;
    final above = rect.top - floatingGripHeight - _barGap - height;
    final below = rect.bottom + _barGap;
    final over = rect.top + _barGap;
    final preferred = above >= widget.area.top ? above : below + height <= widget.area.bottom ? below : over;
    final left = (rect.center.dx - width / 2)
        .clamp(widget.area.left, math.max(widget.area.left, widget.area.right - width)).toDouble();
    Rect at(double x, double y) => Rect.fromLTWH(x,
      y.clamp(widget.area.top, math.max(widget.area.top, widget.area.bottom - height)).toDouble(), width, height);
    var bar = at(left, preferred);
    if (widget.paletteBounds case final palette? when palette.overlaps(bar)) {
      final candidates = [
        at(left, above),
        at(left, below),
        at(left, over),
        at(palette.right + _barGap, preferred),
        at(palette.left - _barGap - width, preferred),
        at(left, palette.top - _barGap - height),
        at(left, palette.bottom + _barGap),
      ];
      bar = candidates.firstWhere((candidate) =>
          widget.area.intersect(candidate) == candidate && !palette.overlaps(candidate),
        orElse: () => bar);
    }
    final layerAt = Rect.fromLTWH(bar.left + (2 % columns) * _barHeight,
      bar.top + (2 ~/ columns) * _barHeight, _barHeight, _barHeight);
    Widget button(IconData icon, String tooltip, String label, VoidCallback onPressed, {FocusNode? focus}) => IconButton(
      focusNode: focus,
      style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48),
        fixedSize: const Size(48, 48)),
      icon: Icon(icon, color: t.ink, semanticLabel: label),
      tooltip: tooltip,
      onPressed: onPressed,
    );
    return Positioned(
      key: ValueKey('floating-actions-${embed.id}'),
      left: bar.left,
      top: bar.top,
      child: widget.controls(TapRegion(
        groupId: floatingActionsGroup,
        onTapOutside: (_) => widget.onActions(null),
        child: Semantics(
          container: true,
          label: '${embed.name} actions',
          child: Material(
            color: t.surface,
            surfaceTintColor: Colors.transparent,
            elevation: 6,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.line)),
            child: SizedBox(
              width: width,
              height: height,
              child: FocusTraversalGroup(
                policy: WidgetOrderTraversalPolicy(),
                child: Wrap(children: [
                  button(Icons.push_pin, 'Pin to canvas', 'Pin to canvas', () => widget.onPin(embed.id, rect), focus: _firstAction),
                  button(Icons.library_add, 'Clone (Ctrl+D)', 'Clone ${embed.name}', () => widget.onClone(embed.id)),
                  button(Icons.layers, 'Layer: move up or down', 'Layer', () => widget.onLayer(embed.id, layerAt)),
                  button(Icons.minimize, 'Minimize', 'Minimize ${embed.name}', () => widget.onMinimize(embed.id)),
                  button(Icons.close, 'Close (stays in Embeds)', 'Close ${embed.name}', () => widget.onClose(embed.id)),
                ]),
              ),
            ),
          ),
        ),
      ), 0.12),
    );
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final open = [for (final e in widget.embeds) if (e.state == FloatingState.open) e];
    final drag = _drag;
    final pictures = <Widget>[];
    Widget? bar;
    for (final embed in open) {
      final fit = _fit(drag != null && drag.id == embed.id && drag.moved ? drag.rect : floatingRectOf(embed),
          window: embed.kind != EmbedKind.image);
      pictures.add(_picture(embed, fit.rect, t));
      if (widget.actionsFor == embed.id) bar = _bar(embed, fit, t);
    }
    return Focus(
      focusNode: _layerFocus,
      includeSemantics: false,
      child: Stack(clipBehavior: Clip.none, children: [...pictures, ?bar]),
    );
  }
}

Object floatingSlot(int id) => (#floating, id);

class _EmbedPainter extends CustomPainter {
  _EmbedPainter(this.images, this.assetId, this.damaged, this.pixelRatio, this.composer, this.slot);

  final EmbedImages images;
  final int assetId;
  final bool damaged;
  final double pixelRatio;
  final VelloComposer? composer;
  final Object slot;

  @override
  void paint(Canvas canvas, Size size) {
    final composer = this.composer;
    if (composer != null && !size.isEmpty) {
      final recording = VelloCanvas(size, pixelRatio, composer.idOf);
      images.paint(recording, Offset.zero & size, assetId, damaged: damaged, pixelRatio: pixelRatio);
      final scene = recording.finish();
      if (scene == null || scene.images.isEmpty) {
        composer.refused(recording.refused ?? 'no image yet', slot: slot);
      } else if (composer.show(canvas, scene, pixelRatio, slot: slot)) {
        return;
      }
    }
    images.paint(canvas, Offset.zero & size, assetId, damaged: damaged, pixelRatio: pixelRatio);
  }

  @override
  bool shouldRepaint(_EmbedPainter old) => true;
}

class _SixDots extends CustomPainter {
  _SixDots(this.color);

  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..color = color;
    final origin = Offset(size.width / 2 - 12 * 0.75, size.height / 2 - 12 * 0.75);
    for (final x in [7.0, 12.0, 17.0]) {
      for (final y in [9.0, 15.0]) {
        canvas.drawCircle(origin + Offset(x, y) * 0.75, 1.8 * 0.75, paint);
      }
    }
  }

  @override
  bool shouldRepaint(_SixDots old) => old.color != color;
}

class _ResizeMark extends CustomPainter {
  const _ResizeMark();

  @override
  void paint(Canvas canvas, Size size) {
    final corner = Offset(size.width - 8, size.height - 8);
    final path = Path()
      ..moveTo(corner.dx, corner.dy - 14)
      ..lineTo(corner.dx, corner.dy - 5)
      ..arcToPoint(corner.translate(-5, 0), radius: const Radius.circular(5))
      ..lineTo(corner.dx - 14, corner.dy);
    _paintMark(canvas, path, 4);
  }

  @override
  bool shouldRepaint(_ResizeMark old) => false;
}

class _ScaleMark extends CustomPainter {
  const _ScaleMark();

  @override
  void paint(Canvas canvas, Size size) {
    const reach = 10.0;
    const head = 5.5;
    final low = Offset(9, size.height - 9);
    final high = low.translate(reach, -reach);
    _paintMark(canvas, Path()
      ..moveTo(low.dx, low.dy)
      ..lineTo(high.dx, high.dy)
      ..moveTo(high.dx - head, high.dy)
      ..lineTo(high.dx, high.dy)
      ..lineTo(high.dx, high.dy + head)
      ..moveTo(low.dx, low.dy - head)
      ..lineTo(low.dx, low.dy)
      ..lineTo(low.dx + head, low.dy), 2);
  }

  @override
  bool shouldRepaint(_ScaleMark old) => false;
}

void _paintMark(Canvas canvas, Path path, double width) {
  canvas.drawPath(path, Paint()
    ..color = Colors.black.withValues(alpha: 0.7)
    ..style = PaintingStyle.stroke
    ..strokeWidth = width + 3
    ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 1.5));
  canvas.drawPath(path, Paint()
    ..color = Colors.white
    ..style = PaintingStyle.stroke
    ..strokeWidth = width);
}
