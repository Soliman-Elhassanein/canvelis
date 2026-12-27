import 'package:flutter/widgets.dart';

import '../canvas/app/web_address.dart';
import '../canvas/render/embed_images.dart' show EmbedKindName, PinnedPicture;
import '../canvas/render/frame_presenter.dart';
import '../canvas/render/pinned_card.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind;
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'page_presses.dart';
import 'pinned_in_use.dart';
import 'visual_box.dart';
import 'web_window.dart';

class LivePages extends StatelessWidget {
  const LivePages({super.key, required this.embeds, required this.inUse, required this.presses, required this.presenter,
      required this.viewport, required this.pixelRatio});

  final List<EmbedFrame> embeds;
  final PinnedInUse inUse;
  final PagePresses presses;
  final LayeredPresenter? presenter;
  final Size viewport;
  final double pixelRatio;

  Widget _page(BuildContext context, EmbedFrame embed, {Offset? parked}) {
    final rect = pinnedOnPixels(inUse.shownRect(embed), pixelRatio);
    final radius = embed.card.tlRadius;
    return Positioned.fromRect(
      key: ValueKey('page-${embed.id}'),
      rect: parked == null ? rect : parked & rect.size,
      child: Container(
        clipBehavior: Clip.antiAlias,
        decoration: BoxDecoration(
          borderRadius: BorderRadius.all(radius),
          boxShadow: rect.height > embed.pictureRect.height ? BrandTokens.of(context).pillShadows : null,
        ),
        child: MetaData(behavior: HitTestBehavior.opaque, child: scaledWindow(
          context,
          shown: rect.size,
          width: embed.pageWidth,
          pixelRatio: pixelRatio,
          pdf: embed.pdf,
          child: switch (embed.kind) {
            EmbedKind.pdf => inUse.pdfs.page(embed.id, zoom: embed.pageZoom),
            EmbedKind.visual => VisualBox(windows: inUse.visuals!, id: embed.id, zoom: embed.pageZoom),
            _ => _website(embed),
          },
        )),
      ),
    );
  }

  Widget _website(EmbedFrame embed) {
    final tab = inUse.websites.tab(embed.id);
    if (tab.page != null) {
      return WebPageArea(tab: tab, accepts: inUse.websites.accepts, zoom: embed.pageZoom, onEscape: inUse.release);
    }
    return Semantics(
      button: true,
      label: 'Open ${webSite(tab.address)}',
      onTap: () => inUse.use(embed),
      child: const SizedBox.expand(),
    );
  }

  bool _covered(int index) => embeds.skip(index + 1)
      .any((other) => other.card.outerRect.overlaps(embeds[index].card.outerRect));

  @override
  Widget build(BuildContext context) => PageGate(
    presses: presses,
    child: TapRegion(
      groupId: pinnedEmbedGroup,
      onTapOutside: (_) => inUse.release(),
      child: Stack(children: [
        for (final (index, embed) in embeds.indexed)
          if (embed.kind.windowed && embed.kind != EmbedKind.page && !embed.fullLength) ...[
            _page(context, embed),
            if (presenter case final presenter? when inUse.shown(embed.id) && _covered(index))
              Positioned.fill(child: IgnorePointer(child: CustomPaint(painter: _OverPage(presenter, embeds, embed.id)))),
          ],
        for (final embed in inUse.outOfView(embeds)) _page(context, embed, parked: viewport.bottomRight(Offset.zero)),
      ]),
    ),
  );
}

class _OverPage extends CustomPainter {
  _OverPage(this.presenter, this.embeds, this.page);

  final LayeredPresenter presenter;
  final List<EmbedFrame> embeds;
  final int page;

  @override
  void paint(Canvas canvas, Size size) => presenter.paintOnPage(canvas, embeds, page);

  @override
  bool shouldRepaint(_OverPage old) => true;
}
