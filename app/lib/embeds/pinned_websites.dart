import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

import '../canvas/render/website_card.dart';
import '../src/rust/api.dart' show EmbedFrame;
import '../theme/brand.dart' show selectionColor;
import 'web_window.dart';
import 'web_windows.dart';

const _ringWidth = 3.0;
const _ringGap = 2.0;

class PinnedWebsites extends StatefulWidget {
  const PinnedWebsites({
    super.key,
    required this.embeds,
    required this.windows,
    required this.viewport,
    required this.pixelRatio,
    required this.onSignal,
  });

  final List<EmbedFrame> embeds;
  final WebWindows windows;
  final Size viewport;
  final double pixelRatio;
  final void Function(PointerSignalEvent event) onSignal;

  @override
  State<PinnedWebsites> createState() => _PinnedWebsitesState();
}

class _PinnedWebsitesState extends State<PinnedWebsites> {
  EmbedFrame? _lastUsed;

  WebWindows get _windows => widget.windows;

  Rect _onPixels(Rect rect) {
    final ratio = widget.pixelRatio;
    return Offset((rect.left * ratio).roundToDouble() / ratio, (rect.top * ratio).roundToDouble() / ratio) & rect.size;
  }

  PinnedUse _use(int id, {required bool on, double zoom = 1, bool barShown = true}) =>
      PinnedUse(on: on, start: ([address]) => _windows.use(id, address), leave: _windows.leave, zoom: zoom, barShown: barShown);

  Widget _scaled(Size page, Widget child) => FittedBox(fit: BoxFit.fill, child: SizedBox.fromSize(size: page, child: child));

  Widget _restingBar(EmbedFrame embed, Rect bar, Iterable<RRect> covering) => Positioned.fromRect(
    key: ValueKey('pinned-bar-${embed.id}'),
    rect: bar,
    child: ClipPath(
      clipper: _Uncovered(embed.card(widget.viewport), [for (final card in covering) card], bar.topLeft),
      child: _scaled(Size(embed.pageWidth!, websiteBarHeight),
          Material(child: WebBar(tab: _windows.tab(embed.id), pinned: _use(embed.id, on: false)))),
    ),
  );

  List<Widget> _inUse(EmbedFrame embed) {
    final onScreen = widget.embeds.contains(embed);
    final bar = embed.bar(widget.viewport);
    final shape = embed.card(widget.viewport);
    final card = onScreen ? _onPixels(shape.outerRect) : widget.viewport.bottomRight(Offset.zero) & shape.outerRect.size;
    final width = embed.pageWidth!;
    final height = width * embed.rect[3] / embed.rect[2] + (bar == null ? 0 : websiteBarHeight);
    return [
      Positioned.fromRect(
        rect: card.inflate(_ringGap + _ringWidth),
        child: IgnorePointer(child: DecoratedBox(decoration: BoxDecoration(
          border: Border.all(color: selectionColor, width: _ringWidth),
          borderRadius: BorderRadius.circular(shape.tlRadiusX + _ringGap + _ringWidth),
        ))),
      ),
      Positioned.fromRect(
        key: ValueKey('website-in-use-${embed.id}'),
        rect: card,
        child: TapRegion(
          groupId: pinnedWebsiteGroup,
          onTapOutside: (_) => _windows.leave(),
          child: Listener(
            onPointerSignal: (event) => GestureBinding.instance.pointerSignalResolver.register(event, (_) {}),
            child: ClipRRect(
              borderRadius: BorderRadius.circular(shape.tlRadiusX),
              child: _scaled(Size(width, height), WebWindow(
                tab: _windows.tab(embed.id),
                accepts: _windows.accepts,
                pinned: _use(embed.id, on: true, zoom: embed.pageZoom, barShown: bar != null),
              )),
            ),
          ),
        ),
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final used = _windows.used;
    final shown = widget.embeds.where((embed) => embed.id == used).firstOrNull ?? _lastUsed;
    _lastUsed = shown?.id == used ? shown : null;
    final cards = [for (final embed in widget.embeds) embed.card(widget.viewport)];
    return Listener(
      onPointerSignal: widget.onSignal,
      child: Stack(children: [
        for (final (index, embed) in widget.embeds.indexed)
          if (embed.id != used)
            if (embed.bar(widget.viewport) case final bar?) _restingBar(embed, bar, cards.skip(index + 1)),
        if (_lastUsed case final embed?) ..._inUse(embed),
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
