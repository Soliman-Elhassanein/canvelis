import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas/render/embed_images.dart';
import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind;
import '../theme/brand.dart' show selectionColor;
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_title.dart';
import 'floating_layer.dart' show embedWindowMin, floatingMinSide;
import 'page_presses.dart';
import 'pdf_column.dart';
import 'pinned_in_use.dart';
import 'visual_box.dart';
import 'web_window.dart';

const _ringWidth = 3.0;
const _ringGap = 2.0;
const _pullSlop = 2.0;
const _leastImageSide = 4.0;
const _leastTextWidth = 40.0;

typedef ResizePinned = void Function(EmbedFrame embed, Rect rect, {required double width, required bool commit});

class PinnedEmbeds extends StatefulWidget {
  const PinnedEmbeds({
    super.key,
    required this.embeds,
    required this.inUse,
    required this.presses,
    required this.cornersOn,
    this.chrome = const [],
    this.marks = const [],
    required this.viewport,
    required this.pixelRatio,
    required this.accepts,
    required this.controls,
    required this.onResize,
    this.onLength,
    required this.onCorner,
    required this.titleOf,
    this.textButton,
    this.barInk,
    required this.onHold,
    required this.onSignal,
    required this.onTouchpad,
  });

  final List<EmbedFrame> embeds;
  final PinnedInUse inUse;
  final PagePresses presses;
  final int? cornersOn;
  final List<Widget> chrome;
  final List<Widget> marks;
  final Size viewport;
  final double pixelRatio;
  final bool Function(PointerDownEvent event) accepts;
  final Widget Function(Widget child) controls;
  final ResizePinned onResize;
  final ValueChanged<EmbedFrame>? onLength;
  final bool Function(EmbedFrame embed, PointerDownEvent event) onCorner;
  final CustomPainter? Function(EmbedFrame embed, Rect bar)? barInk;
  final Widget Function(EmbedFrame)? textButton;
  final EmbedTitle Function(int id, String name) titleOf;
  final void Function(int id, PointerEvent event) onHold;
  final void Function(PointerSignalEvent event) onSignal;
  final void Function(PointerEvent event) onTouchpad;

  @override
  State<PinnedEmbeds> createState() => _PinnedEmbedsState();
}

class _Pull {
  _Pull(this.embed, this.corner, this.pointer, this.start, this.resize, this.first);

  final EmbedFrame embed;
  final EmbedCorner corner;
  final int pointer;
  final Offset start;
  final ResizePinned resize;
  final Rect? first;
  Offset? by;

  void to(Offset next, {required bool commit}) {
    by = next;
    final from = embed.pictureRect;
    if (first case final page?) {
      final k = math.max(_leastScale(embed), 1 + (page.width * next.dx + page.height * next.dy) /
          (page.width * page.width + page.height * page.height));
      resize(embed, from.topLeft & (from.size * k), width: embed.pageWidth, commit: commit);
      return;
    }
    if (corner == EmbedCorner.lowerLeft) {
      resize(embed, scaledFromLeft(from, next, least: _leastScale(embed)), width: embed.pageWidth, commit: commit);
      return;
    }
    final zoom = embed.pageZoom;
    final rect = embed.text
        ? resizedWindow(from, next, zoom: zoom, least: const Size(_leastTextWidth, 0))
        : embed.kind == EmbedKind.image
        ? Rect.fromLTWH(from.left, from.top, math.max(math.min(from.width, _leastImageSide), from.width + next.dx),
            math.max(math.min(from.height, _leastImageSide), from.height + next.dy))
        : resizedWindow(from, next, zoom: zoom, least: Size(embedWindowMin.width, embedWindowMin.height - embedBarHeight));
    resize(embed, rect, width: rect.width / zoom, commit: commit);
  }
}

double _leastScale(EmbedFrame embed) => math.min(1, embed.kind.windowed
    ? floatingMinSide / embed.pictureRect.shortestSide
    : _leastImageSide / embed.pictureRect.longestSide);

class _PinnedEmbedsState extends State<PinnedEmbeds> {
  EmbedFrame? _used;
  _Pull? _pull;
  bool _touchpadOnCanvas = false;
  ({int pointer, EmbedFrame embed, double down})? _held;

  PinnedInUse get _inUse => widget.inUse;

  void _pullDown(EmbedFrame embed, EmbedCorner corner, PointerDownEvent event, Rect? first) {
    if (_pull != null || !widget.accepts(event)) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    if (widget.onCorner(embed, event)) return;
    _pull = _Pull(embed, corner, event.pointer, event.localPosition, widget.onResize, first);
  }

  void _pullMove(PointerMoveEvent event) {
    final pull = _pull;
    if (pull == null || pull.pointer != event.pointer) return;
    final by = event.localPosition - pull.start;
    if (pull.by == null && by.dx.abs() + by.dy.abs() <= _pullSlop) return;
    pull.to(by, commit: false);
  }

  void _pullEnd(PointerEvent event) {
    final pull = _pull;
    if (pull == null || pull.pointer != event.pointer) return;
    _pull = null;
    if (pull.by case final by?) pull.to(by, commit: true);
  }

  void _step(EmbedFrame embed, double by) {
    final rect = embed.pictureRect;
    final k = math.max(_leastScale(embed), 1 + by / (embed.fullLength ? rect.width : rect.longestSide));
    widget.onResize(embed, Rect.fromLTWH(rect.left, rect.top, rect.width * k, rect.height * k), width: embed.pageWidth, commit: true);
  }

  Widget _corner(EmbedFrame embed, EmbedCorner corner, {Rect? first}) => Positioned.fromRect(
    key: ValueKey('pinned-${corner == EmbedCorner.lowerLeft ? 'scale' : 'resize'}-${embed.id}'),
    rect: EmbedCornerMark.areaOf(corner, first ?? embed.pictureRect),
    child: TapRegion(
      groupId: pinnedEmbedGroup,
      child: widget.controls(EmbedCornerMark(
        corner,
        name: embed.kind.noun,
        onDown: (event) => _pullDown(embed, corner, event, first),
        onMove: _pullMove,
        onEnd: _pullEnd,
        onStep: (by) => _step(embed, by),
      )),
    ),
  );

  bool _overUsed(Offset at) => _used != null && _shape(_used!).outerRect.contains(at);

  void _signal(PointerSignalEvent event) {
    if (!widget.presses.takesSignal(event, _overUsed(event.localPosition) ? (_) {} : null)) widget.onSignal(event);
  }

  void _touchpad(PointerEvent event) {
    if (event is PointerPanZoomStartEvent) _touchpadOnCanvas = !_overUsed(event.localPosition);
    if (_touchpadOnCanvas) widget.onTouchpad(event);
  }

  Widget _barOf(EmbedFrame embed) {
    final EmbedTitle(:key, :name, :onRename) = widget.titleOf(embed.id, embed.name);
    final title = EmbedTitle(key: key, name: name, onRename: onRename, onPress: (event) => _hold(embed, event));
    if (embed.kind == EmbedKind.visual) return VisualBar(windows: _inUse.visuals!, id: embed.id, title: title);
    if (!embed.kind.windowed) {
      return EmbedBar(title: title, children: [if (embed.text && embed.pictureRect.width >= 112) ?widget.textButton?.call(embed)]);
    }
    return embed.pdf
        ? _inUse.pdfs.bar(embed.id, title, PinnedUse(
            on: _inUse.pdfs.inUse(embed.id),
            grow: widget.onLength == null ? null : () => widget.onLength!(embed),
            start: () => _inUse.use(embed),
            leave: () => unawaited(_inUse.pdfs.leave(embed.id)),
          ))
        : WebBar(tab: _inUse.websites.tab(embed.id), title: title, start: ([address]) => _inUse.use(embed, address));
  }

  void _hold(EmbedFrame embed, PointerDownEvent event) {
    if (event.buttons & kPrimaryButton == 0 || !widget.accepts(event)) return;
    _inUse.release();
    _held = (pointer: event.pointer, embed: embed, down: 0);
  }

  void _moveHeld(PointerEvent event) {
    if (_held?.pointer != event.pointer) return;
    if (event is PointerDownEvent) {
      _held = (pointer: event.pointer, embed: _held!.embed, down: _held!.embed.pictureRect.center.dy - event.localPosition.dy);
    }
    final (:pointer, :embed, :down) = _held!;
    widget.onHold(embed.id, event.transformed(Matrix4.translationValues(0, down, 0)..multiply(event.transform ?? Matrix4.identity())));
    if (event is PointerUpEvent || event is PointerCancelEvent) _held = null;
  }

  Widget _column(EmbedFrame embed, List<RRect> covering) {
    final title = widget.titleOf(embed.id, embed.name);
    return Positioned.fill(
      key: ValueKey('pdf-column-${embed.id}'),
      child: PdfColumn(
        embed: embed,
        viewport: widget.viewport,
        decorate: (bar, child) => _surface(embed, bar, covering, child),
        reading: _inUse.pdfs.columnReading(embed.id),
        title: EmbedTitle(key: title.key, name: title.name, onRename: title.onRename, onPress: (event) => _hold(embed, event)),
        collapse: () => widget.onLength!(embed),
        corner: (first) => _corner(embed, EmbedCorner.lowerRight, first: first),
      ),
    );
  }

  Widget _bar(EmbedFrame embed, Rect bar, List<RRect> covering) => Positioned.fromRect(
    key: ValueKey('pinned-bar-${embed.id}'),
    rect: bar,
    child: _surface(embed, bar, covering, TapRegion(
      groupId: pinnedEmbedGroup,
      child: Listener(
        onPointerDown: (_) {
          if (embed.id != _inUse.id) _inUse.release();
        },
        child: scaledEmbedBar(bar, Material(child: _barOf(embed))),
      ),
    )),
  );

  Widget _surface(EmbedFrame embed, Rect bar, List<RRect> covering, Widget child) => ClipPath(
    clipper: _Uncovered(_shape(embed), covering, bar.topLeft),
    child: CustomPaint(foregroundPainter: widget.barInk?.call(embed, bar), child: child),
  );

  bool _needsDone(EmbedFrame embed) => embed.pdf && !embed.fullLength && _inUse.pdfs.inUse(embed.id);

  RRect _shape(EmbedFrame embed) => embed.card(widget.viewport, inUse: _needsDone(embed));

  Widget _ring(EmbedFrame embed) {
    final shape = _shape(embed);
    return Positioned.fromRect(
      key: const ValueKey('pinned-ring'),
      rect: pinnedOnPixels(shape.outerRect, widget.pixelRatio).inflate(_ringGap + _ringWidth),
      child: IgnorePointer(child: DecoratedBox(decoration: BoxDecoration(
        border: Border.all(color: selectionColor, width: _ringWidth),
        borderRadius: BorderRadius.circular(shape.tlRadiusX + _ringGap + _ringWidth),
      ))),
    );
  }

  @override
  Widget build(BuildContext context) {
    final used = _inUse.id;
    _used = widget.embeds.where((embed) => embed.id == used).firstOrNull;
    final pullable = widget.embeds.where((embed) => embed.id == (used ?? widget.cornersOn)).firstOrNull;
    return Listener(
      onPointerDown: _moveHeld,
      onPointerMove: _moveHeld,
      onPointerUp: _moveHeld,
      onPointerCancel: _moveHeld,
      onPointerSignal: _signal,
      onPointerPanZoomStart: _touchpad,
      onPointerPanZoomUpdate: _touchpad,
      onPointerPanZoomEnd: _touchpad,
      child: Stack(children: [
        for (final (index, embed) in widget.embeds.indexed)
          if (embed.fullLength) _column(embed, widget.embeds.skip(index + 1).map(_shape).toList())
          else if (embed.bar(widget.viewport, inUse: _needsDone(embed)) case final bar?)
            _bar(embed, bar, widget.embeds.skip(index + 1).map(_shape).toList()),
        ...widget.chrome,
        if (_used case final embed?) _ring(embed),
        if (pullable case final embed? when !embed.fullLength)
          for (final corner in EmbedCorner.values)
            if (inWindow(EmbedCornerMark.areaOf(corner, embed.pictureRect), widget.viewport)) _corner(embed, corner),
        ...widget.marks,
      ]),
    );
  }
}

class _Uncovered extends CustomClipper<Path> {
  _Uncovered(this.card, this.covering, this.origin);

  final RRect card;
  final List<RRect> covering;
  final Offset origin;

  @override
  Path getClip(Size size) {
    var path = Path()..addRRect(card);
    for (final other in covering) {
      if (other.outerRect.overlaps(origin & size)) {
        path = Path.combine(PathOperation.difference, path, Path()..addRRect(other));
      }
    }
    return path.shift(-origin);
  }

  @override
  bool shouldReclip(_Uncovered old) => true;
}
