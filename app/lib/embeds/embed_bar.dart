import 'package:flutter/material.dart';

import '../canvas/render/pinned_card.dart' show embedBarHeight;
import '../theme/brand.dart';
import 'embed_title.dart';

const pinnedEmbedGroup = #pinnedEmbed;

class PinnedUse {
  const PinnedUse({required this.on, required this.start, required this.leave, this.zoom = 1, this.barShown = true});

  final bool on;
  final Future<void> Function([String? address]) start;
  final VoidCallback leave;
  final double zoom;
  final bool barShown;
}

Widget scaledEmbedBar(Rect bar, Widget child) => FittedBox(
  fit: BoxFit.fill,
  child: SizedBox(width: bar.width * embedBarHeight / bar.height, height: embedBarHeight, child: child),
);

class EmbedBar extends StatelessWidget {
  const EmbedBar({super.key, required this.title, this.named = true, this.pinned, this.children = const []});

  final EmbedTitle title;
  final bool named;
  final PinnedUse? pinned;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      height: embedBarHeight,
      color: t.surface,
      child: Row(children: [if (named) Expanded(child: title), ...children, if (pinned case final pinned?) _useButton(t, pinned)]),
    );
  }

  Widget _useButton(BrandTokens t, PinnedUse pinned) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 6),
    child: FilledButton(
      style: FilledButton.styleFrom(
        backgroundColor: pinned.on ? selectionColor : t.ink,
        foregroundColor: pinned.on ? Colors.white : t.onInk,
        minimumSize: const Size(64, 40),
        padding: const EdgeInsets.symmetric(horizontal: 16),
        textStyle: const TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(9)),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
        visualDensity: VisualDensity.standard,
      ),
      onPressed: pinned.on ? pinned.leave : pinned.start,
      child: Text(pinned.on ? 'Done' : 'Use', semanticsLabel: pinned.on ? 'Done using ${title.name}' : 'Use ${title.name}'),
    ),
  );
}
