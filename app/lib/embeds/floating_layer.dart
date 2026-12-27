import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' show EmbedKind, FloatingEmbedOut, FloatingState, TextEmbed;
import '../theme/brand.dart';
import '../screens/action_strip.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/vello_compose.dart';
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_title.dart';
import 'visual_box.dart';
import 'visual_prompt.dart';
import 'visual_windows.dart';

const floatingGripHeight = 24.0;
const floatingMinSide = 96.0;
const embedWindowMin = Size(340, 200);
const embedDoublePressTime = Duration(milliseconds: 400);
const embedDoublePressSlop = 24.0;
const _barHeight = 48.0;
const _barGap = 6.0;

const floatingActionsGroup = #floatingActions;

enum FloatingBarPlace { above, below, over }

({Rect rect, double width}) _fitWindow(Rect chosen, Rect room, double width) {
  final chosenZoom = pageZoomOf(chosen.width, width);
  final least = floatingMinSide /
      math.min(math.max(embedWindowMin.width, width), math.max(embedWindowMin.height, chosen.height / chosenZoom));
  final most = math.min(room.width / embedWindowMin.width, room.height / embedWindowMin.height);
  final zoom = chosenZoom == 1 ? 1.0 : math.max(least, math.min(chosenZoom, most));
  final wanted = chosen.size * (zoom / chosenZoom);
  final size = Size(
    math.max(embedWindowMin.width * zoom, math.min(wanted.width, room.width)),
    math.max(embedWindowMin.height * zoom, math.min(wanted.height, room.height)),
  );
  return (rect: chosen.topLeft & size, width: size.width == wanted.width ? width : size.width / zoom);
}

Rect _inside(Rect rect, Rect room) => Rect.fromLTWH(
  rect.left.clamp(room.left, math.max(room.left, room.right - rect.width)).toDouble(),
  rect.top.clamp(room.top, math.max(room.top, room.bottom - rect.height)).toDouble(),
  rect.width,
  rect.height,
);

Rect _scaled(Rect rect, double k) => Rect.fromCenter(center: rect.center, width: rect.width * k, height: rect.height * k);

Rect _fitPicture(Rect chosen, Rect area, Rect room, {required bool phone}) {
  var rect = chosen;
  final cap = (phone ? 0.5 : 0.8) * area.width * area.height;
  if (room.width > 0 && room.height > 0 && rect.width > 0 && rect.height > 0) {
    final k = [1.0, math.sqrt(cap / (rect.width * rect.height)), room.width / rect.width, room.height / rect.height]
        .reduce(math.min);
    if (k < 1) rect = _scaled(rect, k);
  }
  final side = rect.longestSide;
  return side > 0 && side < floatingMinSide ? _scaled(rect, floatingMinSide / side) : rect;
}

typedef FloatingFit = ({Rect rect, double width, Rect? strip, FloatingBarPlace bar});

extension FloatingCard on FloatingFit {
  Rect get card => strip?.expandToInclude(rect) ?? rect;

  double get zoom => pageZoomOf(rect.width, width);
}

FloatingFit fitFloating(Rect chosen, Rect area, {required bool phone, required EmbedKind kind, required double pageWidth}) {
  final image = !kind.windowed;
  Rect? stripOver(Rect rect) => image ? embedBar(rect, pageZoomOf(rect.width, pageWidth), area.size) : null;
  var room = Rect.fromLTRB(area.left, area.top + floatingGripHeight, area.right, area.bottom);
  final window = image ? null : _fitWindow(chosen, room, pageWidth);
  var rect = window?.rect ?? _fitPicture(chosen, area, room, phone: phone);
  if (stripOver(rect) case final strip?) {
    final k = room.height / (rect.height + strip.height);
    if (k < 1) rect = _scaled(rect, k);
    room = Rect.fromLTRB(room.left, room.top + (stripOver(rect)?.height ?? 0), room.right, room.bottom);
  }
  rect = _inside(rect, room);
  final strip = stripOver(rect);
  final need = floatingGripHeight + _barGap + _barHeight;
  final bar = (strip ?? rect).top - need >= area.top
      ? FloatingBarPlace.above
      : rect.bottom + _barGap + _barHeight <= room.bottom
          ? FloatingBarPlace.below
          : FloatingBarPlace.over;
  return (rect: rect, width: window?.width ?? pageWidth, strip: strip, bar: bar);
}

Rect floatingRectOf(FloatingEmbedOut embed) =>
    Rect.fromLTWH(embed.rect[0], embed.rect[1], embed.rect[2], embed.rect[3]);

class FloatingLayer extends StatefulWidget {
  const FloatingLayer({
    super.key,
    required this.embeds,
    required this.area,
    this.compactScale,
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
    required this.onRename,
    required this.titleOf,
    required this.controls,
    this.textOf,
    this.textButton,
    this.textDrop,
    this.editText,
    this.paper = Colors.white,
    this.typing,
    required this.pdfWindow,
    required this.webWindow,
    this.visuals,
    this.paletteBounds,
    this.composer,
  });

  final List<FloatingEmbedOut> embeds;
  final TextEmbed? Function(int id)? textOf;
  final Widget Function(int id, double width, int? color)? textButton;
  final Widget Function(int id, Size size)? textDrop;
  final void Function(int id, Offset? at)? editText;
  final Color paper;
  final int? typing;

  final Rect area;
  final double? compactScale;
  final bool phone;
  final EmbedImages images;
  final double pixelRatio;
  final int? actionsFor;
  final int? focused;

  final bool Function(PointerDownEvent event) accepts;
  final void Function(int id, Rect rect, double width, bool commit) onMove;
  final ValueChanged<int?> onActions;
  final ValueChanged<int> onFocus;
  final void Function(int id, FloatingFit shown) onPin;
  final ValueChanged<int> onClone;

  final void Function(int id, Rect anchor) onLayer;

  final ValueChanged<int> onMinimize;
  final ValueChanged<int> onClose;
  final ValueChanged<int> onRename;
  final EmbedTitle Function(int id, String name) titleOf;
  final Widget Function(Widget child, double quietOpacity) controls;
  final Widget Function(int id, EmbedTitle title) pdfWindow;
  final Widget Function(int id, EmbedTitle title, double zoom) webWindow;
  final VisualWindows? visuals;
  final Rect? paletteBounds;

  final VelloComposer? composer;

  @override
  State<FloatingLayer> createState() => FloatingLayerState();
}

enum _Pull { move, grip, words, title, resize, scale }

class _Drag {
  _Drag(this.embed, this.pointer, this.start, this.from, this.pull) : rect = from.rect, width = from.width;

  final FloatingEmbedOut embed;
  final int pointer;
  final Offset start;

  final FloatingFit from;
  final _Pull pull;
  Rect rect;
  double width;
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
    final fit = _shown(embed);
    final shown = fit.rect;
    var scale = math.max(_leastScale(embed, fit), 1 + resize / shown.longestSide);
    if (embed.kind.windowed && scale > 1) {
      final room = math.min(widget.area.width / shown.width, (widget.area.height - floatingGripHeight) / shown.height);
      scale = math.min(scale, math.max(1, room));
    }
    final next = _fit(embed, shown.shift(move).topLeft & shown.size * scale, fit.width);
    if ((next.rect.topLeft - shown.topLeft).distance + (next.rect.width - shown.width).abs() > _leastStep) {
      widget.onMove(id, next.rect, next.width, true);
    }
  }

  static double _leastScale(FloatingEmbedOut embed, FloatingFit from) => math.min(1, floatingMinSide / (!embed.kind.windowed
      ? from.rect.longestSide
      : math.min(from.rect.width, from.rect.height - embedBarHeight * from.zoom)));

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
  ({int id, PointerDownEvent event})? _lastWordPress;
  ({int id, Duration time, Offset at})? _lastTap;

  static const _moveSlop = 2.0;
  static const _leastStep = 0.001;

  FloatingFit _fit(FloatingEmbedOut embed, Rect chosen, double pageWidth) =>
      fitFloating(chosen, widget.area, phone: widget.phone, kind: embed.kind, pageWidth: pageWidth);

  FloatingFit _shown(FloatingEmbedOut embed) => _fit(embed, floatingRectOf(embed), embed.pageWidth);

  @override
  void didUpdateWidget(FloatingLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    final open = {for (final e in widget.embeds) if (e.state == FloatingState.open) e.id};
    for (final id in _pictureFocus.keys.where((id) => !open.contains(id)).toList()) {
      _pictureFocus.remove(id)!.dispose();
    }
    widget.composer?.keepOnly({for (final id in open) floatingSlot(id)});
    final drag = _drag;
    if (drag != null && !open.contains(drag.embed.id)) {
      _drag = null;
    }
  }

  void _down(FloatingEmbedOut embed, PointerDownEvent event, _Pull pull) {
    if (_drag != null || !widget.accepts(event)) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    widget.onFocus(embed.id);
    focusPicture(embed.id);
    final fit = _shown(embed);
    if (embed.kind == EmbedKind.text && (pull == _Pull.words || pull == _Pull.resize || pull == _Pull.scale)) {
      final last = _lastWordPress;
      _lastWordPress = null;
      if (last != null && last.id == embed.id && event.kind == last.event.kind &&
          event.timeStamp - last.event.timeStamp <= embedDoublePressTime &&
          (event.position - last.event.position).distance < embedDoublePressSlop) {
        final local = (context.findRenderObject()! as RenderBox).globalToLocal(event.position);
        widget.editText?.call(embed.id, (local - fit.rect.topLeft) / fit.zoom);
        return;
      }
      _lastWordPress = (id: embed.id, event: event);
    }
    _drag = _Drag(embed, event.pointer, event.position, fit, pull);
  }

  void _move(PointerMoveEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    final box = context.findRenderObject()! as RenderBox;
    final d = box.globalToLocal(event.position) - box.globalToLocal(drag.start);
    if (!drag.moved && d.dx.abs() + d.dy.abs() <= _moveSlop) return;
    _lastWordPress = null;
    drag.moved = true;
    final from = drag.from.rect;
    if (drag.pull == _Pull.scale) {
      drag.rect = _scaledFromLeft(drag, d);
    } else if (drag.pull == _Pull.resize) {
      final zoom = drag.from.zoom;
      double side(double was, double by, double room) =>
          math.max(math.min(was, floatingMinSide), math.min(was + by, math.max(was, room)));
      final least = Size(math.max(embedWindowMin.width, floatingMinSide / zoom), math.max(embedWindowMin.height, floatingMinSide / zoom));
      drag.rect = !drag.embed.kind.windowed
          ? Rect.fromLTWH(from.left, from.top, side(from.width, d.dx, widget.area.right - from.left),
              side(from.height, d.dy, widget.area.bottom - from.top))
          : resizedWindow(from, d, zoom: zoom, least: least);
      if (drag.embed.kind == EmbedKind.text) {
        final scale = drag.rect.width / from.width;
        drag.rect = from.topLeft & from.size * scale;
      } else {
        drag.width = drag.rect.width / zoom;
      }
    } else {
      drag.rect = from.shift(d);
    }
    widget.onMove(drag.embed.id, drag.rect, drag.width, false);
  }

  Rect _scaledFromLeft(_Drag drag, Offset by) {
    final from = drag.from.card;
    final most = math.min((from.right - widget.area.left) / from.width, (widget.area.bottom - from.top) / from.height);
    final card = scaledFromLeft(from, by, least: _leastScale(drag.embed, drag.from), most: most);
    final strip = (drag.from.strip?.height ?? 0) * (card.width / from.width);
    return Rect.fromLTRB(card.left, card.top + strip, card.right, card.bottom);
  }

  void _up(PointerUpEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    _drag = null;
    if (drag.moved) {
      _lastTap = null;
      final fit = _fit(drag.embed, drag.rect, drag.width);
      widget.onMove(drag.embed.id, fit.rect, fit.width, true);
      return;
    }
    if (drag.pull == _Pull.grip) return _toggleActions(drag.embed.id);
    if (drag.pull != _Pull.move) return;
    final last = _lastTap;
    if (last != null && last.id == drag.embed.id && event.timeStamp - last.time <= embedDoublePressTime &&
        (event.position - last.at).distance < embedDoublePressSlop) {
      _lastTap = null;
      widget.onActions(widget.actionsFor == drag.embed.id ? null : drag.embed.id);
    } else {
      _lastTap = (id: drag.embed.id, time: event.timeStamp, at: event.position);
    }
  }

  void _cancel(PointerCancelEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    _drag = null;
    if (drag.moved) widget.onMove(drag.embed.id, floatingRectOf(drag.embed), drag.embed.pageWidth, true);
  }

  Widget _input(FloatingEmbedOut embed, Widget child, {_Pull pull = _Pull.move}) =>
      Listener(
        behavior: HitTestBehavior.opaque,
        onPointerDown: (event) => _down(embed, event, pull),
        onPointerMove: _move,
        onPointerUp: _up,
        onPointerCancel: _cancel,
        onPointerSignal: (event) => GestureBinding.instance.pointerSignalResolver.register(event, (_) {}),
        onPointerPanZoomStart: (_) {},
        child: MouseRegion(cursor: SystemMouseCursors.grab, child: child),
      );

  Widget _frame(Rect card, bool focused, BrandTokens t, Widget child) {
    final corners = BorderRadius.all(embedCard(card).tlRadius);
    return DecoratedBox(
      position: DecorationPosition.foreground,
      decoration: BoxDecoration(borderRadius: corners, border: focused ? Border.all(color: t.penTip, width: 2) : null),
      child: DecoratedBox(
        decoration: BoxDecoration(borderRadius: corners, boxShadow: embedShadows),
        child: ClipRRect(borderRadius: corners, child: child),
      ),
    );
  }

  Widget _visual(FloatingEmbedOut embed, double zoom) => Material(
    color: BrandTokens.of(context).surface,
    child: Column(children: [
      VisualBar(windows: widget.visuals!, id: embed.id, title: widget.titleOf(embed.id, embed.name)),
      Expanded(child: VisualBox(windows: widget.visuals!, id: embed.id, zoom: zoom,
        still: CustomPaint(painter: _EmbedPainter(widget.images, embed.picture, embed.damaged, widget.pixelRatio,
            widget.composer, floatingSlot(embed.id))))),
    ]),
  );

  EmbedTitle _windowTitle(FloatingEmbedOut embed) {
    final title = widget.titleOf(embed.id, embed.name);
    return EmbedTitle(key: title.key, name: title.name, onRename: title.onRename,
        onPress: (event) => _down(embed, event, _Pull.title));
  }

  Widget _window(FloatingEmbedOut embed, FloatingFit fit) => Listener(
    onPointerMove: _move,
    onPointerUp: _up,
    onPointerCancel: _cancel,
    onPointerDown: (_) => widget.onFocus(embed.id),
    child: Semantics(
      container: true,
      explicitChildNodes: true,
      label: '${embed.kind.title}, ${embed.name}, floating, open',
      child: KeyedSubtree(
        key: ValueKey('floating-picture-${embed.id}'),
        child: scaledWindow(context, shown: fit.rect.size, width: fit.width, pixelRatio: widget.pixelRatio, pdf: embed.pdf, child: embed.pdf
            ? widget.pdfWindow(embed.id, _windowTitle(embed))
            : embed.kind == EmbedKind.visual ? _visual(embed, fit.zoom)
            : widget.webWindow(embed.id, _windowTitle(embed), fit.zoom)),
      ),
    ),
  );

  Widget _image(FloatingEmbedOut embed, FloatingFit fit) {
    final strip = fit.strip;
    final text = embed.kind == EmbedKind.text ? widget.textOf?.call(embed.id) : null;
    return Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      if (strip != null)
        SizedBox(
          height: strip.height,
          child: _input(embed, scaledEmbedBar(strip, Material(child: EmbedBar(
            title: widget.titleOf(embed.id, embed.name),
            children: [if (text != null) ?widget.textButton?.call(embed.id, embed.pageWidth, text.background)],
          ))), pull: _Pull.title),
        ),
      Expanded(
        key: ValueKey('floating-picture-${embed.id}'),
        child: text == null ? _picture(embed) : Stack(fit: StackFit.expand, children: [_input(embed, Semantics(
          label: '${embed.name}, floating, ${text.text}',
          onTap: () => widget.editText?.call(embed.id, null),
          child: ColoredBox(
            color: widget.paper,
            child: CustomPaint(
              size: Size.infinite,
              painter: widget.typing == embed.id ? null : _Words(text, embed.pageWidth, widget.paper),
            ),
          ),
        ), pull: _Pull.words), ?widget.textDrop?.call(embed.id, fit.rect.size)]),
      ),
    ]);
  }

  Widget _picture(FloatingEmbedOut embed) => _input(embed, Semantics(
              image: true,
              enabled: true,
              onTap: () => _toggleActions(embed.id),
              label: 'Image, ${embed.name}, floating, open',
              child: Tooltip(
                message: '${embed.name} · drag to move, double-click for actions',
                excludeFromSemantics: true,
                waitDuration: const Duration(milliseconds: 800),
                child: ColoredBox(
                  color: Colors.white,
                  child: CustomPaint(
                  size: Size.infinite,
                  painter: _EmbedPainter(widget.images, embed.picture, embed.damaged, widget.pixelRatio,
                      widget.composer, floatingSlot(embed.id)),
                ),
                ),
              ),
            ));

  Widget _card(FloatingEmbedOut embed, FloatingFit fit, BrandTokens t) {
    final rect = fit.card;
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
            child: _keyboardTarget(embed.id, _frame(rect, focused, t, !embed.kind.windowed ? _image(embed, fit) : _window(embed, fit)),
                node: _pictureFocus.putIfAbsent(embed.id, FocusNode.new)),
          ),
          _corner(embed, _Pull.resize, rect.width),
          _corner(embed, _Pull.scale, rect.width),
          Positioned(
            left: rect.width / 2 - 24 * (widget.compactScale ?? 1),
            top: 0,
            width: 48 * (widget.compactScale ?? 1),
            height: widget.compactScale != null ? 48 * widget.compactScale! : floatingGripHeight * (!embed.kind.windowed ? 2 : 1 + math.min(1, fit.zoom)),
            child: widget.controls(_keyboardTarget(embed.id, _input(embed, Semantics(
              button: true,
              enabled: true,
              label: widget.actionsFor == embed.id ? 'Hide actions for $name' : 'Show actions for $name',
              onTap: () => _toggleActions(embed.id),
              expanded: widget.actionsFor == embed.id,
              child: Tooltip(
                message: widget.compactScale == null ? 'Drag to move · double-click for actions' : 'Drag to move · tap for actions',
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
            ), pull: widget.compactScale == null ? _Pull.move : _Pull.grip)), 0.4),
          ),
        ]),
      ),
    );
  }

  Widget _corner(FloatingEmbedOut embed, _Pull pull, double room) {
    final left = pull == _Pull.scale;
    final corner = left ? EmbedCorner.lowerLeft : EmbedCorner.lowerRight;
    return Positioned(
      left: left ? 0 : null,
      right: left ? null : 0,
      bottom: 0,
      width: (room / 3).clamp(math.min(24, room / 2), EmbedCornerMark.side).toDouble(),
      height: EmbedCornerMark.side,
      child: widget.controls(Listener(
        onPointerSignal: (event) => GestureBinding.instance.pointerSignalResolver.register(event, (_) {}),
        onPointerPanZoomStart: (_) {},
        child: EmbedCornerMark(
          corner,
          key: ValueKey(left ? 'floating-scale' : 'floating-resize'),
          name: embed.name,
          onDown: (event) => _down(embed, event, pull),
          onMove: _move,
          onEnd: (event) => event is PointerUpEvent ? _up(event) : _cancel(event as PointerCancelEvent),
          onStep: (by) => step(embed.id, resize: by),
        ),
      ), 0.12),
    );
  }

  Widget _bar(FloatingEmbedOut embed, FloatingFit fit, BrandTokens t) {
    final columns = widget.area.width >= 6 * _barHeight ? 6 : (widget.area.width ~/ _barHeight).clamp(1, 3).toInt();
    final scale = widget.compactScale;
    final width = scale == null ? columns * _barHeight : math.min(widget.area.width, 6 * _barHeight * scale);
    final height = scale == null ? (6 / columns).ceil() * _barHeight : _barHeight * scale;
    final rect = fit.card;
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
      style: IconButton.styleFrom(fixedSize: const Size(48, 48)),
      icon: Icon(icon, color: t.ink, semanticLabel: label),
      tooltip: tooltip,
      onPressed: onPressed,
    );
    Widget row(List<Widget> children) => scale == null ? Wrap(children: children) : FittedBox(child:
        SizedBox(width: width / scale, height: _barHeight, child: ActionStrip(children: children)));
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
          child: PopoverCard(
            child: SizedBox(
              width: width,
              height: height,
              child: FocusTraversalGroup(
                policy: WidgetOrderTraversalPolicy(),
                child: row([
                  button(Icons.push_pin, 'Pin to canvas', 'Pin to canvas', () => widget.onPin(embed.id, fit), focus: _firstAction),
                  button(Icons.library_add, 'Clone (Ctrl+D)', 'Clone ${embed.name}', () => widget.onClone(embed.id)),
                  Builder(builder: (anchor) => button(Icons.layers, 'Layer: move up or down', 'Layer', () {
                    if (scale == null) return widget.onLayer(embed.id, layerAt);
                    final box = anchor.findRenderObject()! as RenderBox;
                    final transform = box.getTransformTo(context.findRenderObject());
                    widget.onLayer(embed.id, MatrixUtils.transformRect(transform, Offset.zero & box.size));
                  })),
                  button(Icons.edit, 'Rename', 'Rename ${embed.name}', () => widget.onRename(embed.id)),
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
      final fit = drag != null && drag.embed.id == embed.id && drag.moved ? _fit(embed, drag.rect, drag.width) : _shown(embed);
      final windows = widget.visuals;
      final prompt = windows?.prompt;
      if (windows != null && prompt != null && prompt.target == embed.id) {
        final area = widget.area;
        final width = math.min(fit.rect.width, area.width);
        final zoom = pageZoomOf(width, fit.width);
        final room = math.min(VisualPrompt.heightFor(prompt, width), math.max(0.0, area.height - floatingGripHeight - 90 * zoom));
        final bottom = area.bottom - room;
        final height = math.min(fit.rect.height, math.max(1.0, bottom - area.top - floatingGripHeight));
        final box = Rect.fromLTWH(fit.rect.left, math.min(fit.rect.top, bottom - height), width, height);
        pictures.add(_card(embed, (rect: box, width: fit.width, strip: null, bar: fit.bar), t));
        pictures.add(VisualPrompt.below(windows, prompt, box, area));
      } else {
        pictures.add(_card(embed, fit, t));
      }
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

class _Words extends CustomPainter {
  const _Words(this.text, this.width, this.paper);

  final TextEmbed text;
  final double width;
  final Color paper;

  @override
  void paint(Canvas canvas, Size size) {
    final layout = TextBoxLayout.fromEmbed(text, width, paper: paper);
    paintTextBox(canvas, layout, Offset.zero & size, size.width / width);
    layout.dispose();
  }

  @override
  bool shouldRepaint(_Words old) => text != old.text || width != old.width || paper != old.paper;
}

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
