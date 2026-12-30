import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../src/rust/api.dart' show EmbedKind, FloatingEmbedOut, FloatingState, TextEmbed, TypedPageOut;
import '../theme/brand.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/typed_page_layout.dart' show PageImageInfo;
import '../canvas/render/vello_compose.dart';
import 'embed_bar.dart';
import 'embed_corner.dart';
import 'embed_title.dart';
import 'embed_pill.dart';
import 'pdf_window.dart';
import 'text_typing.dart' show TypedText;
import 'typed_page.dart';
import 'visual_box.dart';
import 'visual_prompt.dart';
import 'visual_windows.dart';
import 'web_window.dart';

const floatingMinSide = 96.0;
const embedWindowMin = Size(340, 200);
const embedDoublePressTime = Duration(milliseconds: 400);
const embedDoublePressSlop = 24.0;

const floatingActionsGroup = #floatingActions;

({Rect rect, double width}) _fitWindow(Rect chosen, Rect room, double width) {
  final chosenZoom = pageZoomOf(chosen.width, width);
  final least = floatingMinSide /
      math.min(math.max(embedWindowMin.width, width), math.max(embedWindowMin.height, chosen.height / chosenZoom));
  final most = math.min(room.width / embedWindowMin.width, room.height / embedWindowMin.height);
  final zoom = chosenZoom == 1
      ? math.min(1.0, room.height / embedWindowMin.height)
      : math.min(most, math.max(least, chosenZoom));
  final wanted = chosen.size * (zoom / chosenZoom);
  final size = Size(
    math.min(room.width, math.max(embedWindowMin.width * zoom, wanted.width)),
    math.min(room.height, math.max(embedWindowMin.height * zoom, wanted.height)),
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

typedef FloatingFit = ({Rect rect, double width});

extension FloatingCard on FloatingFit {
  Rect get windowContent => Rect.fromLTRB(rect.left, rect.top + embedBarHeight * zoom, rect.right, rect.bottom);

  double get zoom => pageZoomOf(rect.width, width);
}

FloatingFit fitFloating(Rect chosen, Rect area, {required bool phone, required EmbedKind kind, required double pageWidth}) {
  if (area.isEmpty) return (rect: chosen, width: pageWidth);
  final window = kind.windowed ? _fitWindow(chosen, area, pageWidth) : null;
  final rect = window?.rect ?? _fitPicture(chosen, area, area, phone: phone);
  return (rect: _inside(rect, area), width: window?.width ?? pageWidth);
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
    this.onPin,
    this.onFloat,
    required this.onClone,
    required this.onLayer,
    required this.onMinimize,
    required this.onCopy,
    this.onDelete,
    required this.titleOf,
    required this.controls,
    this.textOf,
    this.markdownButton,
    this.showsMarkdown,
    this.onConvert,
    this.textDrop,
    this.editText,
    this.pageOf,
    this.typingPage,
    this.onPageDone,
    this.onPageFull,
    this.editPage,
    this.onInsertPagePicture,
    this.onSavePageMarkdown,
    this.pageImageInfo,
    this.wideId,
    this.onToggleWide,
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
  final Widget Function(int id)? markdownButton;
  final bool Function(int id)? showsMarkdown;
  final ValueChanged<int>? onConvert;
  final Widget Function(int id, Size size)? textDrop;
  final void Function(int id, Offset? at)? editText;
  final TypedPageOut? Function(int id, int? stamp)? pageOf;
  final TypedText? typingPage;
  final VoidCallback? onPageDone;
  final VoidCallback? onPageFull;
  final void Function(int id, Offset? at)? editPage;
  final void Function(int id)? onInsertPagePicture;
  final ValueChanged<int>? onSavePageMarkdown;
  final PageImageInfo Function(int assetId)? pageImageInfo;
  final int? wideId;
  final void Function(int id)? onToggleWide;
  final Color paper;
  final int? typing;

  final Rect area;
  final bool phone;
  final EmbedImages images;
  final double pixelRatio;
  final int? actionsFor;
  final int? focused;

  final bool Function(PointerDownEvent event) accepts;
  final void Function(int id, Rect rect, double width, bool commit) onMove;
  final ValueChanged<int?> onActions;
  final ValueChanged<int> onFocus;
  final void Function(int id, FloatingFit shown)? onPin;
  final void Function(int id)? onFloat;
  final ValueChanged<int> onClone;

  final void Function(int id, Rect anchor) onLayer;

  final ValueChanged<int> onMinimize;
  final void Function(int id, {required bool cut}) onCopy;
  final ValueChanged<int>? onDelete;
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

enum _Pull { move, grip, draft, words, title, resize, scale }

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
      final room = math.min(widget.area.width / shown.width, widget.area.height / shown.height);
      scale = math.min(scale, math.max(1, room));
    }
    final next = _fit(embed, shown.shift(move).topLeft & shown.size * scale, fit.width);
    if ((next.rect.topLeft - shown.topLeft).distance + (next.rect.width - shown.width).abs() > _leastStep) {
      _commit(embed, next, moving: resize == 0);
    }
  }

  void _commit(FloatingEmbedOut embed, FloatingFit fit, {required bool moving}) {
    if (moving && embed.kind.windowed) {
      widget.onMove(embed.id, fit.rect.topLeft & floatingRectOf(embed).size, embed.pageWidth, true);
    } else {
      widget.onMove(embed.id, fit.rect, fit.width, true);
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

  bool _typing(int id) => widget.typingPage?.id == id || widget.typing == id;

  void _toggleActions(int id) {
    widget.onFocus(id);
    final show = widget.actionsFor != id;
    widget.onActions(show ? id : null);
    if (_typing(id)) return;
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

  bool emptyVisual(int id) => widget.visuals?.engine.visual(id)?.$1 == '' && widget.visuals?.editing != id;

  bool cancelWindowDrag() {
    final drag = _drag;
    if (drag == null || drag.pull != _Pull.title || !drag.embed.kind.windowed) return false;
    setState(() => _drag = null);
    return true;
  }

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
    if (event.kind == PointerDeviceKind.invertedStylus ||
        event.kind == PointerDeviceKind.stylus && (pull == _Pull.draft || event.buttons != kPrimaryButton) ||
        event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) {
      return;
    }
    widget.onFocus(embed.id);
    final visuals = widget.visuals;
    if ((pull == _Pull.resize || pull == _Pull.scale) && visuals != null && visuals.inUse(embed.id)) {
      visuals.focus.requestFocus();
    } else if (!_typing(embed.id)) {
      focusPicture(embed.id);
    }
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
    if (drag.pull == _Pull.title && drag.embed.kind.windowed) {
      setState(() {});
      return;
    }
    widget.onMove(drag.embed.id, drag.rect, drag.width, false);
  }

  Rect _scaledFromLeft(_Drag drag, Offset by) {
    final from = drag.embed.kind.windowed ? drag.from.windowContent : drag.from.rect;
    final most = math.min((from.right - widget.area.left) / from.width, (widget.area.bottom - from.top) / from.height);
    final card = scaledFromLeft(from, by, least: _leastScale(drag.embed, drag.from), most: most);
    if (drag.embed.kind.windowed) {
      final top = card.top - embedBarHeight * card.width / drag.from.width;
      return Rect.fromLTRB(card.left, top, card.right, card.bottom);
    }
    return card;
  }

  void _up(PointerUpEvent event) {
    final drag = _drag;
    if (drag == null || drag.pointer != event.pointer) return;
    _drag = null;
    if (drag.moved) {
      _lastTap = null;
      final fit = _fit(drag.embed, drag.rect, drag.width);
      _commit(drag.embed, fit, moving: drag.pull == _Pull.title);
      if (drag.pull == _Pull.resize && drag.embed.kind == EmbedKind.visual && fit.rect.size != drag.from.rect.size) {
        widget.visuals?.resized(drag.embed.id, Size(fit.width, fit.rect.height / fit.zoom - embedBarHeight));
      }
      return;
    }
    if (drag.pull == _Pull.grip || drag.pull == _Pull.draft || drag.pull == _Pull.title) return _toggleActions(drag.embed.id);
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
    if (cancelWindowDrag()) return;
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

  Widget _visual(FloatingEmbedOut embed, double zoom) => Material(
    color: BrandTokens.of(context).surface,
    child: VisualBox(windows: widget.visuals!, id: embed.id, zoom: zoom,
      entryDrag: EmbedPenBackground(
        draw: (event) => widget.visuals!.canvasInput(event, draw: true),
        child: _input(embed, const SizedBox.expand(), pull: _Pull.draft),
      ),
      still: CustomPaint(painter: _EmbedPainter(widget.images, embed.picture, embed.damaged, widget.pixelRatio,
          widget.composer, floatingSlot(embed.id), window: true))),
  );

  Widget _pageTools(int id, {bool wide = false}) => PageTools(
    id: id,
    wide: wide,
    markdown: widget.markdownButton?.call(id),
    onToggleWide: () => widget.onToggleWide?.call(id),
    onInsertPicture: widget.onInsertPagePicture == null ? null : () => widget.onInsertPagePicture!(id),
  );

  Widget _typedPageCard(int id, TypedPageOut page) => TypedPageWindow(
        key: ValueKey('typed-page-window-$id'),
        id: id,
        page: page,
        showMarkdown: widget.showsMarkdown?.call(id) ?? false,
        typing: widget.typingPage?.id == id ? widget.typingPage : null,
        onEdit: (at) => widget.editPage?.call(id, at),
        onDone: () => widget.onPageDone?.call(),
        onFull: () => widget.onPageFull?.call(),
        imageInfo: widget.pageImageInfo,
        imageOf: (assetId, side) => widget.images.lookup(assetId, side, widget.pixelRatio),
      );

  Widget _image(FloatingEmbedOut embed, FloatingFit fit) {
    final text = embed.kind == EmbedKind.text ? widget.textOf?.call(embed.id) : null;
    return KeyedSubtree(
        key: ValueKey('floating-picture-${embed.id}'),
        child: text == null ? _picture(embed, fit.rect.topLeft) : Stack(fit: StackFit.expand, children: [_input(embed, Semantics(
          label: '${embed.name}, floating, ${text.text}',
          onTap: () => widget.editText?.call(embed.id, null),
          child: ColoredBox(
            color: widget.paper,
            child: CustomPaint(
              size: Size.infinite,
              painter: widget.typing == embed.id ? null : _Words(text, embed.pageWidth, widget.paper, widget.showsMarkdown?.call(embed.id) ?? false),
            ),
          ),
        ), pull: _Pull.words), ?widget.textDrop?.call(embed.id, fit.rect.size)]),
    );
  }

  Widget _picture(FloatingEmbedOut embed, Offset origin) => _input(embed, Semantics(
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
                      widget.composer, floatingSlot(embed.id), origin: origin),
                ),
                ),
              ),
            ));

  void _layer(int id, BuildContext anchor) {
    final box = anchor.findRenderObject()! as RenderBox;
    final transform = box.getTransformTo(context.findRenderObject());
    widget.onLayer(id, MatrixUtils.transformRect(transform, Offset.zero & box.size));
  }

  List<PillAction> _actions(int id, EmbedKind kind, BuildContext anchor) => [
    (Icons.layers, 'Layer', () => _layer(id, anchor)),
    (Icons.library_add, 'Clone', () => widget.onClone(id)),
    if (kind == EmbedKind.text && widget.onConvert != null)
      (Icons.article_outlined, 'Convert to page', () => widget.onConvert!(id)),
    if (kind == EmbedKind.page && widget.onSavePageMarkdown != null)
      (Icons.download_outlined, 'Save as .md', () => widget.onSavePageMarkdown!(id)),
    (Icons.content_cut, 'Cut', () => widget.onCopy(id, cut: true)),
    (Icons.content_copy, 'Copy', () => widget.onCopy(id, cut: false)),
    if (widget.onDelete case final delete?) (Icons.delete_outline, 'Delete', () => delete(id)),
  ];

  Widget _wide(int id, TypedPageOut page, Rect rect, {FloatingEmbedOut? embed}) {
    final title = widget.titleOf(id, embed?.name ?? '');
    final open = widget.actionsFor == id;
    void toggle() => widget.onActions(open ? null : id);
    return Positioned.fill(
      key: ValueKey(embed == null ? 'wide-page-$id' : 'floating-embed-$id'),
      child: TapRegion(groupId: floatingActionsGroup, child: Stack(children: [
        Positioned.fromRect(rect: rect, child: Container(
          key: ValueKey('floating-picture-$id'),
          decoration: BoxDecoration(borderRadius: const BorderRadius.all(pillRadius), boxShadow: BrandTokens.of(context).pillShadows),
          foregroundDecoration: open ? BrandTokens.of(context).pillOutline : const BoxDecoration(),
          clipBehavior: Clip.antiAlias,
          child: _typedPageCard(id, page),
        )),
        EmbedPill(
          id: id, title: title, rect: rect, area: widget.area, open: open, toggle: toggle,
          drag: (child) => GestureDetector(
            supportedDevices: const {PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus, PointerDeviceKind.trackpad},
            onTap: toggle, child: child,
          ),
          pin: embed == null ? (pinned: true, press: () => widget.onFloat?.call(id))
              : (pinned: false, press: () => widget.onPin?.call(id, _shown(embed))),
          kind: EmbedKind.page,
          minimize: () => widget.onMinimize(id),
          tools: _pageTools(id, wide: true),
          actions: (anchor) => _actions(id, EmbedKind.page, anchor),
        ),
      ])),
    );
  }

  Widget _pillCard(FloatingEmbedOut embed, FloatingFit fit, List<Widget> controls) {
    final id = embed.id;
    final saved = embed.kind.windowed ? fit.windowContent : fit.rect;
    final rect = embed.kind == EmbedKind.visual
        ? _inside(widget.visuals!.draftRect(id, saved, fit.zoom), widget.area)
        : saved;
    final open = widget.actionsFor == id;
    final title = widget.titleOf(id, embed.name);
    final window = switch (embed.kind) {
      EmbedKind.pdf => widget.pdfWindow(id, title),
      EmbedKind.web => widget.webWindow(id, title, fit.zoom),
      EmbedKind.visual => _visual(embed, fit.zoom),
      EmbedKind.page => switch (widget.pageOf?.call(id, embed.textStamp)) {
        final page? => _typedPageCard(id, page),
        null => const SizedBox.shrink(),
      },
      _ => null,
    };
    final tools = !open ? null : switch (embed.kind) {
      EmbedKind.pdf when window is PdfWindow => PdfBar(reading: window.reading, tool: window.tool),
      EmbedKind.web when window is WebWindow => WebBar(tab: window.tab, title: title),
      EmbedKind.visual => VisualBar(windows: widget.visuals!, id: id, title: title, floating: true),
      EmbedKind.page => _pageTools(id),
      EmbedKind.text => widget.markdownButton?.call(id),
      _ => null,
    };
    controls.add(Positioned.fill(
      key: ValueKey('floating-controls-$id'),
      child: Stack(children: [
        widget.controls(EmbedPill(
          id: id, title: title, rect: rect, area: widget.area, open: open,
          toggle: () => _toggleActions(id),
          drag: (child) => _input(embed, child, pull: embed.kind.windowed ? _Pull.title : _Pull.grip),
          pin: (pinned: false, press: () => widget.onPin?.call(id, fit)),
          focus: _firstAction,
          palette: widget.paletteBounds,
          kind: embed.kind,
          minimize: () => widget.onMinimize(id),
          tools: tools,
          actions: (anchor) => _actions(id, embed.kind, anchor),
        ), .12),
        if (open && EmbedPill.fits(rect))
          for (final corner in EmbedCorner.values)
            Positioned.fromRect(rect: EmbedCornerMark.centered(corner, rect),
              child: EmbedControl(child: TapRegion(
                groupId: pinnedEmbedGroup,
                child: _cornerInput(embed, corner == EmbedCorner.lowerLeft ? _Pull.scale : _Pull.resize, corner),
              ))),
      ]),
    ));
    return Positioned.fromRect(
      key: ValueKey('floating-embed-$id'),
      rect: rect,
      child: _keyboardTarget(id, Container(
        decoration: BoxDecoration(borderRadius: const BorderRadius.all(pillRadius), boxShadow: BrandTokens.of(context).pillShadows),
        foregroundDecoration: open ? BrandTokens.of(context).pillOutline : const BoxDecoration(),
        clipBehavior: Clip.antiAlias,
        child: window == null ? _image(embed, fit) : Listener(
          onPointerDown: (_) => widget.onFocus(id),
          child: Semantics(
            container: true,
            explicitChildNodes: true,
            label: '${embed.kind.title}, ${embed.name}, floating, open',
            child: KeyedSubtree(
              key: ValueKey('floating-picture-$id'),
              child: scaledWindow(context, shown: rect.size, width: fit.width, pixelRatio: widget.pixelRatio,
                  pdf: embed.pdf, child: window),
            ),
          ),
        ),
      ), node: _pictureFocus.putIfAbsent(id, FocusNode.new)),
    );
  }

  Widget _cornerInput(FloatingEmbedOut embed, _Pull pull, EmbedCorner corner) =>
      widget.controls(Listener(
        onPointerSignal: (event) => GestureBinding.instance.pointerSignalResolver.register(event, (_) {}),
        onPointerPanZoomStart: (_) {},
        child: EmbedCornerMark(
          corner,
          key: ValueKey(pull == _Pull.scale ? 'floating-scale' : 'floating-resize'),
          name: embed.name,
          onDown: (event) => _down(embed, event, pull),
          onMove: _move,
          onEnd: (event) => event is PointerUpEvent ? _up(event) : _cancel(event as PointerCancelEvent),
          onStep: (by) => step(embed.id, resize: by),
        ),
      ), 0.12);

  @override
  Widget build(BuildContext context) {
    final open = [for (final e in widget.embeds) if (e.state == FloatingState.open) e];
    final drag = _drag;
    final pictures = <Widget>[];
    final controls = <Widget>[];
    final wideRect = Rect.fromLTWH(
      widget.area.left + 8,
      widget.area.top,
      math.min(math.max(160.0, widget.area.width - 56), math.max(200.0, (widget.area.width * 0.75).floorToDouble())),
      math.max(120.0, widget.area.height),
    );
    for (final embed in open) {
      if (widget.wideId == embed.id && embed.kind == EmbedKind.page) {
        final page = widget.pageOf?.call(embed.id, embed.textStamp);
        if (page != null) pictures.add(_wide(embed.id, page, wideRect, embed: embed));
        continue;
      }
      final fit = drag != null && drag.embed.id == embed.id && drag.moved ? _fit(embed, drag.rect, drag.width) : _shown(embed);
      final windows = widget.visuals;
      final prompt = windows?.prompt;
      if (windows != null && prompt != null && prompt.target == embed.id && !emptyVisual(embed.id)) {
        final area = widget.area;
        final width = math.min(fit.rect.width, area.width);
        final zoom = pageZoomOf(width, fit.width);
        final room = math.min(VisualPrompt.heightFor(prompt, width), math.max(0.0, area.height - 90 * zoom));
        final bottom = area.bottom - room;
        final height = math.min(fit.rect.height, math.max(1.0, bottom - area.top));
        final box = Rect.fromLTWH(fit.rect.left, math.min(fit.rect.top, bottom - height), width, height);
        pictures.add(_pillCard(embed, (rect: box, width: fit.width), controls));
        pictures.add(VisualPrompt.below(windows, prompt, box, area));
      } else {
        pictures.add(_pillCard(embed, fit, controls));
      }
    }
    if (widget.wideId case final id? when !open.any((embed) => embed.id == id)) {
      if (widget.pageOf?.call(id, null) case final page?) {
        pictures.add(_wide(id, page, wideRect));
      }
    }
    final active = controls.indexWhere((child) => child.key == ValueKey('floating-controls-${widget.actionsFor}'));
    if (active >= 0) controls.add(controls.removeAt(active));
    return Focus(
      focusNode: _layerFocus,
      includeSemantics: false,
      child: Stack(clipBehavior: Clip.none, children: [...pictures, ...controls]),
    );
  }
}

Object floatingSlot(int id) => (#floating, id);

class _Words extends CustomPainter {
  const _Words(this.text, this.width, this.paper, this.showMarkdown);

  final bool showMarkdown;

  final TextEmbed text;
  final double width;
  final Color paper;

  @override
  void paint(Canvas canvas, Size size) {
    final layout = TextBoxLayout.fromEmbed(text, width, paper: paper, showMarkdown: showMarkdown);
    paintTextBox(canvas, layout, Offset.zero & size, size.width / width);
    layout.dispose();
  }

  @override
  bool shouldRepaint(_Words old) => showMarkdown != old.showMarkdown || text != old.text || width != old.width || paper != old.paper;
}

class _EmbedPainter extends CustomPainter {
  _EmbedPainter(this.images, this.assetId, this.damaged, this.pixelRatio, this.composer, this.slot,
      {this.window = false, this.origin = Offset.zero});

  final bool window;
  final Offset origin;

  final EmbedImages images;
  final int assetId;
  final bool damaged;
  final double pixelRatio;
  final VelloComposer? composer;
  final Object slot;

  static double _oddMultipleBelow(double pixels, double source) {
    final factor = (pixels / source).ceil() - 1;
    return source * (factor.isOdd ? factor : factor - 1);
  }

  bool _showPicture(Canvas canvas, Size size, VelloComposer composer) {
    final image = images.lookup(assetId, size.longestSide, pixelRatio);
    if (image == null) {
      composer.refused('no image yet', slot: slot);
      return false;
    }
    final pixels = size * pixelRatio;
    final position = origin * pixelRatio;
    final phase = Offset(position.dx % 1, position.dy % 1);
    final source = Size(image.width.toDouble(), image.height.toDouble());
    final target = pixels.width >= 2 * source.width && pixels.height >= 2 * source.height
        ? Offset.zero & Size(_oddMultipleBelow(pixels.width, source.width), _oddMultipleBelow(pixels.height, source.height))
        : phase & pixels;
    final recording = VelloCanvas(Size(target.right, target.bottom), 1, composer.idOf);
    recording.drawImageRect(image, Offset.zero & source, target, Paint()..filterQuality = FilterQuality.low);
    final scene = recording.finish();
    if (scene == null) {
      composer.refused(recording.refused ?? 'no image yet', slot: slot);
      return false;
    }
    canvas.save();
    canvas.scale(size.width / target.width, size.height / target.height);
    canvas.translate(-target.left, -target.top);
    final shown = composer.show(canvas, scene, 1, slot: slot);
    canvas.restore();
    return shown;
  }

  @override
  void paint(Canvas canvas, Size size) {
    void draw(Canvas target) {
      if (window) {
        images.paintVisual(target, Offset.zero & size, assetId, pageWidth: size.width, damaged: damaged, pixelRatio: pixelRatio);
      } else {
        images.paint(target, Offset.zero & size, assetId, damaged: damaged, pixelRatio: pixelRatio);
      }
    }
    final composer = this.composer;
    if (composer != null && !size.isEmpty && !window && assetId > 0 && !damaged && !images.failed(assetId)) {
      if (_showPicture(canvas, size, composer)) return;
    } else if (composer != null && !size.isEmpty) {
      final recording = VelloCanvas(size, pixelRatio, composer.idOf);
      draw(recording);
      final scene = recording.finish();
      if (scene == null || scene.images.isEmpty) {
        composer.refused(recording.refused ?? 'no image yet', slot: slot);
      } else if (composer.show(canvas, scene, pixelRatio, slot: slot)) {
        return;
      }
    }
    draw(canvas);
  }

  @override
  bool shouldRepaint(_EmbedPainter old) => true;
}
