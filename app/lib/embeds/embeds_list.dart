import 'package:flutter/material.dart';

import '../src/rust/api.dart' show EmbedKind, EmbedListItem, FloatingState;
import '../theme/brand.dart';
import '../canvas/render/embed_images.dart';

String embedCount(Iterable<EmbedKind> kinds) {
  String? count(EmbedKind kind, String noun) => switch (kinds.where((each) => each == kind).length) {
    0 => null,
    1 => '1 $noun',
    final many => '$many $noun${noun.endsWith('x') ? 'es' : 's'}',
  };
  final counts = [
    ?count(EmbedKind.image, 'picture'),
    ?count(EmbedKind.pdf, 'PDF'),
    ?count(EmbedKind.web, 'website'),
    ?count(EmbedKind.visual, 'visual'),
    ?count(EmbedKind.text, 'text box'),
    ?count(EmbedKind.page, 'page'),
    ?count(EmbedKind.sound, 'audio recorder'),
  ];
  if (counts.length < 2) return counts.join();
  return '${counts.take(counts.length - 1).join(', ')} and ${counts.last}';
}

class EmbedThumbnail extends StatelessWidget {
  const EmbedThumbnail({
    super.key,
    required this.images,
    required this.id,
    required this.damaged,
    this.icon,
  });

  final EmbedImages images;
  final int id;
  final bool damaged;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final unavailable = damaged || images.failed(id);
    final image = unavailable || id == 0
        ? null
        : images.lookup(id, 40, MediaQuery.devicePixelRatioOf(context));
    return ClipRRect(
      borderRadius: BorderRadius.circular(5),
      child: ColoredBox(
        color: t.desk,
        child: SizedBox(
          width: 40,
          height: 40,
          child: image == null
              ? Icon(
                  unavailable
                      ? Icons.broken_image_outlined
                      : icon ?? (id < 0 ? Icons.picture_as_pdf_outlined : id == 0 ? Icons.language : Icons.image_outlined),
                  size: 18,
                  color: t.graphite,
                )
              : RawImage(image: image, fit: BoxFit.cover),
        ),
      ),
    );
  }
}

class EmbedsList extends StatelessWidget {
  const EmbedsList({
    super.key,
    required this.items,
    required this.images,
    required this.onGoTo,
    required this.onState,
    required this.onSwitch,
    required this.onLayer,
    required this.onDelete,
  });

  final List<EmbedListItem> items;
  final EmbedImages images;
  final ValueChanged<EmbedListItem> onGoTo;
  final void Function(int id, FloatingState state) onState;
  final ValueChanged<EmbedListItem> onSwitch;
  final void Function(int id, BuildContext anchor) onLayer;
  final ValueChanged<int> onDelete;

  Widget _row(BuildContext context, EmbedListItem item) {
    final t = BrandTokens.of(context);
    final mode = item.floating ? 'Floating' : 'Pinned';
    final place =
        item.state?.name ??
        (item.pageIndex == null
            ? 'on the canvas'
            : 'page ${item.pageIndex! + 1}');
    final closed = item.state == FloatingState.closed;
    Widget action(
      IconData icon,
      String label,
      VoidCallback run, {
      Color? color,
    }) => IconButton(
      tooltip: label,
      constraints: const BoxConstraints.tightFor(width: 48, height: 48),
      padding: EdgeInsets.zero,
      icon: Icon(icon, size: 20, color: color ?? t.ink),
      onPressed: run,
    );
    return Padding(
      key: ValueKey('embed-list-row-${item.id}'),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      child: Row(
        children: [
          Expanded(
            child: Semantics(
              button: true,
              enabled: true,
              label: '${item.kind.title}, ${item.name}, ${mode.toLowerCase()}, $place',
              hint: 'Go to ${item.name}',
              onTap: () => onGoTo(item),
              child: Tooltip(
                message: 'Go to ${item.name}',
                excludeFromSemantics: true,
                child: InkWell(
                  onTap: () => onGoTo(item),
                  excludeFromSemantics: true,
                  child: ExcludeSemantics(
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 48),
                      child: Row(
                        children: [
                          EmbedThumbnail(
                            images: images,
                            id: item.picture,
                            damaged: item.damaged,
                            icon: item.kind == EmbedKind.text || item.kind == EmbedKind.page || item.kind == EmbedKind.sound ? item.kind.icon : null,
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  item.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                ),
                                Text(
                                  '$mode · $place${item.layerCount > 1 ? ' · ${item.layerIndex + 1} of ${item.layerCount}' : ''}',
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: t.graphite,
                                  ),
                                ),
                              ],
                            ),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
          if (item.floating)
            action(
              closed
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              '${closed ? 'Open' : 'Close'} ${item.name}',
              () => onState(
                item.id,
                closed ? FloatingState.open : FloatingState.closed,
              ),
            ),
          if (item.kind != EmbedKind.sound)
            action(
              item.floating ? Icons.push_pin : Icons.open_in_new,
              item.floating ? 'Pin to canvas' : 'Float on screen',
              () => onSwitch(item),
            ),
          Builder(
            builder: (anchor) => action(
              Icons.layers,
              'Layer of ${item.name}',
              () => onLayer(item.id, anchor),
            ),
          ),
          action(
            Icons.delete_outline,
            'Delete ${item.name}',
            () => onDelete(item.id),
            color: Theme.of(context).colorScheme.error,
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FocusTraversalGroup(
    policy: WidgetOrderTraversalPolicy(),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
          child: Text(
            items.isEmpty
                ? 'No pictures yet. Add one with More options → Add image.'
                : '${embedCount(items.map((item) => item.kind))}, front to back. Tap one to go to it.',
          ),
        ),
        for (final item in items) _row(context, item),
      ],
    ),
  );
}
