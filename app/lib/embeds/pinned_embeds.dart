import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart' show EmbedFrame;
import '../theme/brand.dart' show selectionColor;
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_title.dart';
import 'floating_layer.dart' show embedWindowMin, floatingMinSide;
import 'pinned_in_use.dart';
import 'web_window.dart';

const _ringWidth = 3.0;
const _ringGap = 2.0;
const _mostWindowSide = 16000.0;
const _pullSlop = 2.0;
const _leastImageSide = 4.0;

typedef ResizePinned = void Function(EmbedFrame embed, Rect rect, {required double? width, required bool commit});

class PinnedEmbeds extends StatefulWidget {
  const PinnedEmbeds({
    super.key,
    required this.embeds,
    required this.inUse,
    required this.cornersOn,
    this.chrome = const [],
    this.marks = const [],
    required this.viewport,
    required this.pixelRatio,
    required this.accepts,
    required this.controls,
    required this.onResize,
    required this.titleOf,
    required this.onSignal,
    required this.onTouchpad,
  });

  final List<EmbedFrame> embeds;
  final PinnedInUse inUse;
  final int? cornersOn;
  final List<Widget> chrome;
  final List<Widget> marks;
  final Size viewport;
  final double pixelRatio;
  final bool Function(PointerDownEvent event) accepts;
  final Widget Function(Widget child) controls;
  final ResizePinned onResize;
  final EmbedTitle Function(int id, String name) titleOf;
  final void Function(PointerSignalEvent event) onSignal;
  final void Function(PointerEvent event) onTouchpad;

  @override
  State<PinnedEmbeds> createState() => _PinnedEmbedsState();
}

class _Pull {
  _Pull(this.embed, this.corner, this.pointer, this.start, this.resize);

  final EmbedFrame embed;
  final EmbedCorner corner;
  final int pointer;
  final Offset start;
  final ResizePinned resize;
  Offset? by;

  void to(Offset next, {required bool commit}) {
    by = next;
    final from = embed.pictureRect;
    final pageWidth = embed.pageWidth;
    if (corner == EmbedCorner.lowerLeft) {
      resize(embed, scaledFromLeft(from, next, least: _leastScale(embed)), width: pageWidth, commit: commit);
      return;
    }
    if (pageWidth == null) {
      final size = Size(math.max(math.min(from.width, _leastImageSide), from.width + next.dx),
          math.max(math.min(from.height, _leastImageSide), from.height + next.dy));
      resize(embed, from.topLeft & size, width: null, commit: commit);
      return;
    }
    final zoom = embed.pageZoom;
    final width = (from.width + next.dx).clamp(embedWindowMin.width * zoom, _mostWindowSide * zoom);
    final height = (from.height + next.dy).clamp((embedWindowMin.height - embedBarHeight) * zoom, _mostWindowSide * zoom);
    resize(embed, Rect.fromLTWH(from.left, from.top, width, height), width: width / zoom, commit: commit);
  }
}

double _leastScale(EmbedFrame embed) => math.min(1, embed.pageWidth == null
    ? _leastImageSide / embed.pictureRect.longestSide
    : floatingMinSide / embed.pictureRect.shortestSide);

class _PinnedEmbedsState extends State<PinnedEmbeds> {
  EmbedFrame? _lastUsed;
  _Pull? _pull;
  bool _touchpadOnCanvas = false;

  PinnedInUse get _inUse => widget.inUse;

  void _pullDown(EmbedFrame embed, EmbedCorner corner, PointerDownEvent event) {
    if (_pull != null || _inUse.websites.leaving || !widget.accepts(event)) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    _pull = _Pull(embed, corner, event.pointer, event.localPosition, widget.onResize);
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
    final k = math.max(_leastScale(embed), 1 + by / rect.longestSide);
    widget.onResize(embed, Rect.fromLTWH(rect.left, rect.top, rect.width * k, rect.height * k), width: embed.pageWidth, commit: true);
  }

  Widget _corner(EmbedFrame embed, EmbedCorner corner) => Positioned.fromRect(
    key: ValueKey('pinned-${corner == EmbedCorner.lowerLeft ? 'scale' : 'resize'}-${embed.id}'),
    rect: EmbedCornerMark.areaOf(corner, embed.pictureRect),
    child: TapRegion(
      groupId: pinnedEmbedGroup,
      child: widget.controls(EmbedCornerMark(
        corner,
        name: embed.pageWidth == null ? 'image' : embed.pdf ? 'PDF' : 'website',
        onDown: (event) => _pullDown(embed, corner, event),
        onMove: _pullMove,
        onEnd: _pullEnd,
        onStep: (by) => _step(embed, by),
      )),
    ),
  );

  bool _overUsed(Offset at) => _lastUsed?.card(widget.viewport).outerRect.contains(at) ?? false;

  void _signal(PointerSignalEvent event) {
    if (!_overUsed(event.localPosition)) widget.onSignal(event);
  }

  void _touchpad(PointerEvent event) {
    if (event is PointerPanZoomStartEvent) _touchpadOnCanvas = !_overUsed(event.localPosition);
    if (_touchpadOnCanvas) widget.onTouchpad(event);
  }

  Rect _onPixels(Rect rect) {
    final ratio = widget.pixelRatio;
    return Offset((rect.left * ratio).roundToDouble() / ratio, (rect.top * ratio).roundToDouble() / ratio) & rect.size;
  }

  PinnedUse _use(EmbedFrame embed, {required bool on, double zoom = 1, bool barShown = true}) =>
      PinnedUse(on: on, start: ([address]) => _inUse.use(embed, address), leave: _inUse.leave, zoom: zoom, barShown: barShown);

  EmbedTitle _title(EmbedFrame embed) => widget.titleOf(embed.id, embed.name);

  Widget _restingBar(EmbedFrame embed, Rect bar, Iterable<RRect> covering) => Positioned.fromRect(
    key: ValueKey('pinned-bar-${embed.id}'),
    rect: bar,
    child: ClipPath(
      clipper: _Uncovered(embed.card(widget.viewport), [for (final card in covering) card], bar.topLeft),
      child: scaledEmbedBar(bar, Listener(
        onPointerDown: (_) => _inUse.leave(),
        child: Material(child: embed.pageWidth == null
            ? EmbedBar(title: _title(embed))
            : embed.pdf
                ? _inUse.pdfs.restingBar(embed.id, _title(embed), _use(embed, on: false))
                : WebBar(tab: _inUse.websites.tab(embed.id), title: _title(embed), pinned: _use(embed, on: false))),
      )),
    ),
  );

  List<Widget> _shownInUse(EmbedFrame embed) {
    final onScreen = widget.embeds.contains(embed);
    final bar = embed.bar(widget.viewport);
    final shape = embed.card(widget.viewport);
    final card = onScreen ? _onPixels(shape.outerRect) : widget.viewport.bottomRight(Offset.zero) & shape.outerRect.size;
    final width = embed.pageWidth!;
    final height = width * embed.rect[3] / embed.rect[2] + (bar == null ? 0 : embedBarHeight);
    final use = _use(embed, on: true, zoom: embed.pageZoom, barShown: bar != null);
    return [
      Positioned.fromRect(
        rect: card.inflate(_ringGap + _ringWidth),
        child: IgnorePointer(child: DecoratedBox(decoration: BoxDecoration(
          border: Border.all(color: selectionColor, width: _ringWidth),
          borderRadius: BorderRadius.circular(shape.tlRadiusX + _ringGap + _ringWidth),
        ))),
      ),
      Positioned.fromRect(
        key: ValueKey('embed-in-use-${embed.id}'),
        rect: card,
        child: TapRegion(
          groupId: pinnedEmbedGroup,
          onTapOutside: embed.pdf ? null : (_) => _inUse.leave(),
          child: Listener(
            onPointerSignal: (event) => GestureBinding.instance.pointerSignalResolver.register(event, (_) {}),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(shape.tlRadiusX),
              child: FittedBox(fit: BoxFit.fill, child: SizedBox(width: width, height: height, child: embed.pdf
                  ? MediaQuery(
                      data: MediaQuery.of(context).copyWith(devicePixelRatio: widget.pixelRatio * embed.pageZoom),
                      child: _inUse.pdfs.windowInUse(embed.id, _title(embed), use),
                    )
                  : WebWindow(tab: _inUse.websites.tab(embed.id), accepts: _inUse.websites.accepts, title: _title(embed), pinned: use))),
            ),
          ),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final used = _inUse.id;
    final shown = widget.embeds.where((embed) => embed.id == used).firstOrNull ?? _lastUsed;
    _lastUsed = shown?.id == used ? shown : null;
    final cards = [for (final embed in widget.embeds) embed.card(widget.viewport)];
    final pullable = widget.embeds.where((embed) => embed.id == (used ?? widget.cornersOn)).firstOrNull;
    return Listener(
      onPointerSignal: _signal,
      onPointerPanZoomStart: _touchpad,
      onPointerPanZoomUpdate: _touchpad,
      onPointerPanZoomEnd: _touchpad,
      child: Stack(children: [
        for (final (index, embed) in widget.embeds.indexed)
          if (embed.id != used)
            if (embed.bar(widget.viewport) case final bar?) _restingBar(embed, bar, cards.skip(index + 1)),
        ...widget.chrome,
        if (_lastUsed case final embed?) ..._shownInUse(embed),
        if (pullable case final embed?)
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
