import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas/render/embed_images.dart';
import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind;
import '../theme/brand.dart' show BrandTokens;
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_pill.dart';
import 'embed_title.dart';
import 'floating_layer.dart' show embedWindowMin, floatingMinSide;
import 'page_presses.dart';
import 'pdf_column.dart';
import 'pdf_comments.dart';
import 'pdf_window.dart';
import 'pinned_in_use.dart';
import 'visual_box.dart';
import 'web_window.dart';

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
    this.openPill,
    this.pillTop = 0,
    required this.togglePill,
    this.onPillDown,
    required this.pill,
    this.chrome = const [],
    this.marks = const [],
    required this.viewport,
    required this.accepts,
    required this.controls,
    required this.onResize,
    this.onLength,
    required this.onCorner,
    required this.titleOf,
    this.textButton,
    this.pageBar,
    this.recorder,
    this.draw,
    this.wideId,
    required this.onSignal,
    required this.onTouchpad,
  });

  final List<EmbedFrame> embeds;
  final PinnedInUse inUse;
  final PagePresses presses;
  final int? openPill;
  final double pillTop;
  final ValueChanged<EmbedFrame> togglePill;
  final void Function(EmbedFrame, PointerDownEvent)? onPillDown;
  final Widget Function(EmbedFrame, Widget Function(Widget), Widget?, double) pill;
  final List<Widget> chrome;
  final List<Widget> marks;
  final Size viewport;
  final bool Function(PointerDownEvent event) accepts;
  final Widget Function(Widget child) controls;
  final ResizePinned onResize;
  final ValueChanged<EmbedFrame>? onLength;
  final bool Function(EmbedFrame embed, PointerDownEvent event) onCorner;
  final Widget Function(EmbedFrame)? textButton;
  final Widget Function(EmbedFrame, EmbedTitle)? pageBar;
  final Widget Function(EmbedFrame)? recorder;
  final ValueChanged<PointerEvent>? draw;
  final int? wideId;
  final EmbedTitle Function(int id, String name) titleOf;
  final void Function(PointerSignalEvent event) onSignal;
  final void Function(PointerEvent event) onTouchpad;

  @override
  State<PinnedEmbeds> createState() => _PinnedEmbedsState();
}

class _Pull {
  _Pull(this.embed, this.corner, this.pointer, this.start, this.resize, this.first);

  final EmbedFrame embed;
  final EmbedCorner? corner;
  final int pointer;
  final Offset start;
  final ResizePinned resize;
  final Rect? first;
  Offset? by;

  void to(Offset next, {required bool commit}) {
    by = next;
    final from = embed.pictureRect;
    if (corner == null) {
      resize(embed, from.shift(next), width: embed.pageWidth, commit: commit);
      return;
    }
    if (first case final page?) {
      final left = corner == EmbedCorner.lowerLeft;
      final k = math.max(_leastScale(embed), 1 + (page.width * (left ? -next.dx : next.dx) + page.height * next.dy) /
          (page.width * page.width + page.height * page.height));
      resize(embed, (left ? from.topRight.translate(-from.width * k, 0) : from.topLeft) & (from.size * k), width: embed.pageWidth, commit: commit);
      return;
    }
    if (corner == EmbedCorner.lowerLeft) {
      resize(embed, scaledFromLeft(from, next, least: _leastScale(embed)), width: embed.pageWidth, commit: commit);
      return;
    }
    final zoom = embed.pageZoom;
    final rect = embed.text
        ? resizedWindow(from, next, zoom: zoom, least: const Size(_leastTextWidth, 0))
        : embed.page
        ? resizedWindow(from, next, zoom: zoom, least: const Size(200, 120))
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

  PinnedInUse get _inUse => widget.inUse;

  void _pullDown(EmbedFrame embed, EmbedCorner? corner, PointerDownEvent event, Rect? first) {
    if (_pull != null || !widget.accepts(event)) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    if (corner == null) {
      if (event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus) return;
      widget.onPillDown?.call(embed, event);
      if (embed.id != _inUse.id) _inUse.release();
    } else if (widget.onCorner(embed, event)) {
      return;
    }
    final proportional = embed.kind == EmbedKind.sound && corner == EmbedCorner.lowerRight;
    _pull = _Pull(embed, corner, event.pointer, event.localPosition, widget.onResize, proportional ? embed.pictureRect : first);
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
    if (pull.by case final by?) {
      pull.to(event is PointerCancelEvent ? Offset.zero : by, commit: true);
    } else if (pull.corner == null && event is PointerUpEvent) {
      widget.togglePill(pull.embed);
    }
  }

  void _step(EmbedFrame embed, double by) {
    final rect = embed.pictureRect;
    final k = math.max(_leastScale(embed), 1 + by / (embed.fullLength ? rect.width : rect.longestSide));
    widget.onResize(embed, Rect.fromLTWH(rect.left, rect.top, rect.width * k, rect.height * k), width: embed.pageWidth, commit: true);
  }

  Widget _corner(EmbedFrame embed, EmbedCorner corner, {Rect? first}) => Positioned.fromRect(
    key: ValueKey('pinned-${corner == EmbedCorner.lowerLeft ? 'scale' : 'resize'}-${embed.id}'),
    rect: EmbedCornerMark.centered(corner, first ?? _inUse.shownRect(embed)),
    child: EmbedControl(child: TapRegion(
      groupId: pinnedEmbedGroup,
      child: widget.controls(EmbedCornerMark(
        corner,
        name: embed.kind.noun,
        proportional: embed.fullLength || embed.kind == EmbedKind.sound,
        onDown: (event) => _pullDown(embed, corner, event, first),
        onMove: _pullMove,
        onEnd: _pullEnd,
        onStep: (by) => _step(embed, by),
      )),
    )),
  );

  bool _overUsed(Offset at) => _used != null && (_shape(_used!).outerRect.contains(at) ||
      Rect.fromCenter(center: _used!.pictureRect.topCenter.translate(0, -24), width: 64, height: 48).contains(at));

  void _signal(PointerSignalEvent event) {
    if (!widget.presses.takesSignal(event, _overUsed(event.localPosition) ? (_) {} : null)) widget.onSignal(event);
  }

  void _touchpad(PointerEvent event) {
    if (event is PointerPanZoomStartEvent) _touchpadOnCanvas = !_overUsed(event.localPosition);
    if (_touchpadOnCanvas) widget.onTouchpad(event);
  }

  Widget _forwardScroll(Widget bar) => Listener(
    onPointerSignal: _signal,
    onPointerPanZoomStart: _touchpad,
    onPointerPanZoomUpdate: _touchpad,
    onPointerPanZoomEnd: _touchpad,
    child: Stack(children: [bar]),
  );

  Widget _barOf(EmbedFrame embed) {
    final title = widget.titleOf(embed.id, embed.name);
    if (embed.kind == EmbedKind.visual) return VisualBar(windows: _inUse.visuals!, id: embed.id, title: title);
    if (embed.page) return widget.pageBar!(embed, title);
    if (embed.text) return widget.textButton!(embed);
    return embed.pdf
        ? _inUse.pdfs.bar(embed.id, title, PinnedUse(
            on: _inUse.pdfs.inUse(embed.id),
            grow: widget.onLength == null ? null : () => widget.onLength!(embed),
            start: () => _inUse.use(embed),
            leave: () => unawaited(_inUse.pdfs.leave(embed.id)),
          ))
        : WebBar(tab: _inUse.websites.tab(embed.id), title: title, done: _inUse.websites.used == embed.id ? _inUse.release : null, start: ([address]) => _inUse.use(embed, address));
  }

  Widget _previewNotes(EmbedFrame embed, List<RRect> covering) {
    final pdfs = _inUse.pdfs;
    final rect = embed.pictureRect;
    return Positioned.fromRect(
      rect: rect,
      child: ClipPath(
        clipper: _Uncovered(_shape(embed), covering, rect.topLeft),
        child: FittedBox(child: SizedBox.fromSize(
          size: rect.size / embed.pageZoom,
          child: PdfCommentPins(
            comments: pdfs.previewComments(embed.id),
            zoom: embed.pageZoom,
            open: (entry) async {
              _inUse.use(embed);
              await pdfs.frames.drawn;
              final reading = pdfs.readingOf(embed.id);
              await reading?.pdf.ready;
              if (reading != null && reading == pdfs.readingOf(embed.id)) {
                reading.marking.openComment(entry.spot.index, entry.mark, inCanvas: entry.inCanvas);
              }
            },
          ),
        )),
      ),
    );
  }

  Widget _pill(EmbedFrame embed, {Rect? first, double? top}) {
    if (!EmbedPill.fits(first ?? _inUse.shownRect(embed), recorder: embed.kind == EmbedKind.sound)) return const SizedBox.shrink();
    final open = embed.id == widget.openPill;
    final pdfs = _inUse.pdfs;
    final tools = !open || embed.kind == EmbedKind.image || embed.kind == EmbedKind.sound ? null : embed.fullLength
        ? PdfBar(reading: pdfs.columnReading(embed.id), tool: pdfs.toolOf(embed.id),
            title: embed.name, collapse: () => widget.onLength!(embed))
        : _barOf(embed);
    Widget drag(Widget child) => Listener(
      behavior: HitTestBehavior.opaque,
      onPointerDown: (event) => _pullDown(embed, null, event, null),
      onPointerMove: _pullMove,
      onPointerUp: _pullEnd,
      onPointerCancel: _pullEnd,
      child: child,
    );
    return Stack(children: [
      _forwardScroll(widget.controls(widget.pill(embed, drag, tools, top ?? widget.pillTop))),
      if (open) Positioned.fromRect(
        key: const ValueKey('pinned-ring'),
        rect: _inUse.shownRect(embed),
        child: IgnorePointer(child: DecoratedBox(decoration: BrandTokens.of(context).pillOutline)),
      ),
      if (open && (!embed.fullLength || first != null))
        for (final corner in EmbedCorner.values)
          if (inWindow(EmbedCornerMark.centered(corner, first ?? _inUse.shownRect(embed)), widget.viewport))
            _forwardScroll(_corner(embed, corner, first: first)),
    ]);
  }

  Widget _column(EmbedFrame embed) => Positioned.fill(
    key: ValueKey('pdf-column-${embed.id}'),
    child: PdfColumn(
      rect: embed.pictureRect,
      viewport: widget.viewport,
      pillTop: embed.id == widget.openPill ? widget.pillTop : null,
      reading: _inUse.pdfs.columnReading(embed.id),
      controls: (first, top) => _pill(embed, first: first, top: top),
    ),
  );

  Widget _recorder(EmbedFrame embed, List<RRect> covering) {
    void draw(PointerEvent event) {
      if (event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus) widget.draw?.call(event);
    }
    final rect = embed.pictureRect;
    return Positioned.fromRect(
      key: ValueKey('pinned-recorder-${embed.id}'),
      rect: rect,
      child: ClipPath(
        clipper: _Uncovered(embed.card, covering, rect.topLeft),
        child: Listener(
          behavior: HitTestBehavior.opaque,
          onPointerDown: draw, onPointerMove: draw, onPointerUp: draw, onPointerCancel: draw,
          child: widget.recorder!(embed),
        ),
      ),
    );
  }

  RRect _shape(EmbedFrame embed) => embed.card;

  @override
  Widget build(BuildContext context) {
    final used = _inUse.id;
    _used = widget.embeds.where((embed) => embed.id == used).firstOrNull;
    return Stack(children: [
        for (final (index, embed) in widget.embeds.indexed)
          if (embed.id == widget.wideId)
            const SizedBox.shrink()
          else if (embed.fullLength) _column(embed)
          else ...[
            if (embed.kind == EmbedKind.sound && widget.recorder != null)
              _forwardScroll(_recorder(embed, widget.embeds.skip(index + 1).map(_shape).toList())),
            if (embed.pdf && !_inUse.pdfs.shown(embed.id) && _inUse.pdfs.previewComments(embed.id).isNotEmpty)
              _previewNotes(embed, widget.embeds.skip(index + 1).map(_shape).toList()),
            KeyedSubtree(key: ValueKey(embed.id), child: _pill(embed)),
          ],
        ...widget.chrome.map(_forwardScroll),
        ...widget.marks.map(_forwardScroll),
    ]);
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
