import 'package:flutter/material.dart';

import '../canvas/render/pinned_card.dart' show embedBarHeight, pageZoomOf, pinnedUseWidth;
import '../theme/brand.dart';
import 'embed_title.dart';

const pinnedEmbedGroup = #pinnedEmbed;

class PinnedUse {
  const PinnedUse({required this.on, required this.start, required this.leave, this.grow});

  final bool on;
  final VoidCallback start;
  final VoidCallback leave;
  final VoidCallback? grow;
}

Widget scaledEmbedBar(Rect bar, Widget child) => FittedBox(
  fit: BoxFit.fill,
  child: SizedBox(width: bar.width * embedBarHeight / bar.height, height: embedBarHeight, child: child),
);

Widget scaledWindow(BuildContext context, {
  required Size shown,
  required double width,
  required double pixelRatio,
  required bool pdf,
  required Widget child,
}) {
  final zoom = pageZoomOf(shown.width, width);
  final height = shown.height / zoom;
  return FittedBox(
    fit: BoxFit.fill,
    child: SizedBox(
      width: width,
      height: zoom == 1 ? height : (height * 100).roundToDouble() / 100,
      child: pdf
          ? MediaQuery(data: MediaQuery.of(context).copyWith(devicePixelRatio: pixelRatio * zoom), child: child)
          : child,
    ),
  );
}

class EmbedBar extends StatelessWidget {
  const EmbedBar({super.key, required this.title, this.leading, this.named = true, this.pinned, this.children = const []});

  final EmbedTitle title;
  final Widget? leading;
  final bool named;
  final PinnedUse? pinned;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      height: embedBarHeight,
      color: t.surface,
      child: Row(mainAxisAlignment: MainAxisAlignment.center, children: [
        ?leading,
        if (named) Expanded(child: title),
        ...children,
        if (pinned case final pinned?) SizedBox(width: pinnedUseWidth, child: _useButton(t, pinned)),
      ]),
    );
  }

  Widget _useButton(BrandTokens t, PinnedUse pinned) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6),
    child: FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: pinned.on ? selectionColor : t.ink,
        foregroundColor: pinned.on ? Colors.white : t.onInk,
        minimumSize: const Size(64, 40),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      onPressed: pinned.on ? pinned.leave : pinned.start,
      child: Text(pinned.on ? 'Done' : 'Use', semanticsLabel: pinned.on ? 'Done using ${title.name}' : 'Use ${title.name}'),
    ),
  );
}
