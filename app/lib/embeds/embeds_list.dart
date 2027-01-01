import 'package:flutter/material.dart';

import '../src/rust/api.dart' show EmbedKind, EmbedListItem, FloatingState;
import '../theme/brand.dart';
import '../canvas/render/embed_images.dart';

enum _EmbedSort {
  front('Front to back'),
  back('Back to front'),
  name('Name A–Z'),
  type('Type');

  const _EmbedSort(this.label);
  final String label;

  Iterable<EmbedListItem> ordered(List<EmbedListItem> items) {
    if (this == front) return items;
    if (this == back) return items.reversed;
    final rows = [
      for (final (index, item) in items.indexed)
        (
          key: (this == name ? item.name : item.kind.title).toLowerCase(),
          index: index,
          item: item,
        ),
    ];
    rows.sort((a, b) {
      final order = a.key.compareTo(b.key);
      return order == 0 ? a.index.compareTo(b.index) : order;
    });
    return rows.map((row) => row.item);
  }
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

class EmbedsList extends StatefulWidget {
  const EmbedsList({
    super.key,
    this.onOpenMarkdown,
    required this.items,
    required this.images,
    required this.onGoTo,
    required this.onState,
    required this.onSwitch,
    required this.onLayer,
    required this.onDelete,
  });

  final VoidCallback? onOpenMarkdown;
  final List<EmbedListItem> items;
  final EmbedImages images;
  final ValueChanged<EmbedListItem> onGoTo;
  final void Function(int id, FloatingState state) onState;
  final ValueChanged<EmbedListItem> onSwitch;
  final void Function(int id, BuildContext anchor) onLayer;
  final ValueChanged<int> onDelete;

  @override
  State<EmbedsList> createState() => _EmbedsListState();

  Widget _row(BuildContext context, EmbedListItem item) {
    final t = BrandTokens.of(context);
    final mode = item.floating ? 'Floating' : 'Pinned';
    final place =
        item.state?.name ??
        (item.pageIndex == null
            ? 'on the canvas'
            : 'page ${item.pageIndex! + 1}');
    final visible = item.state == FloatingState.open;
    final minimized = item.state == FloatingState.minimized;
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
                            icon: item.kind == EmbedKind.text || item.kind == EmbedKind.page || item.kind == EmbedKind.sound || item.kind == EmbedKind.mindMap ? item.kind.icon : null,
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
          if (item.kind == EmbedKind.sound)
            action(
              minimized ? Icons.visibility_off_outlined : Icons.visibility_outlined,
              '${minimized ? 'Show' : 'Hide'} ${item.name}',
              () => onState(item.id, minimized ? FloatingState.open : FloatingState.minimized),
            )
          else if (item.floating)
            action(
              visible
                  ? Icons.visibility_outlined
                  : Icons.visibility_off_outlined,
              '${visible ? 'Hide' : 'Show'} ${item.name}',
              () => onState(
                item.id,
                visible ? FloatingState.closed : FloatingState.open,
              ),
            ),
          if (item.kind != EmbedKind.sound && item.kind != EmbedKind.mindMap)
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
}

class _EmbedsListState extends State<EmbedsList> {
  _EmbedSort _sort = _EmbedSort.front;

  Widget _sortButton(BuildContext context) {
    final t = BrandTokens.of(context);
    return PopupMenuButton<_EmbedSort>(
      popUpAnimationStyle: AnimationStyle.noAnimation,
      tooltip: 'Sort embeds: ${_sort.label}',
      position: PopupMenuPosition.under,
      color: t.surface,
      borderRadius: BorderRadius.circular(12),
      onSelected: (choice) => setState(() => _sort = choice),
      itemBuilder: (_) => [
        for (final choice in _EmbedSort.values)
          PopupMenuItem(
            value: choice,
            padding: const EdgeInsets.symmetric(horizontal: 6),
            child: MenuChoice(
              selected: choice == _sort,
              child: Row(
                children: [
                  Expanded(child: Text(choice.label)),
                  if (choice == _sort)
                    Icon(Icons.check, size: 18, color: t.accent),
                ],
              ),
            ),
          ),
      ],
      child: Semantics(
        button: true,
        child: Container(
          constraints: const BoxConstraints(minHeight: 48),
          padding: const EdgeInsets.symmetric(horizontal: 10),
          decoration: BoxDecoration(
            border: Border.all(color: t.line),
            borderRadius: BorderRadius.circular(12),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.sort, size: 18, color: t.accent),
              const SizedBox(width: 6),
              Text('Sort', style: TextStyle(color: t.ink, fontSize: 13)),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => FocusTraversalGroup(
    policy: WidgetOrderTraversalPolicy(),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (widget.onOpenMarkdown case final open?)
          ListTile(
            key: const ValueKey('embeds-open-md'),
            leading: const Icon(Icons.folder_open_outlined),
            title: const Text('Open .md'),
            onTap: open,
          ),
        Padding(
          padding: const EdgeInsets.fromLTRB(20, 12, 20, 8),
          child: widget.items.isEmpty
              ? const Text('No pictures yet. Add one with More options → Add image.')
              : Row(
                  children: [
                    const Expanded(child: Text('Tap one to go to it.')),
                    const SizedBox(width: 8),
                    _sortButton(context),
                  ],
                ),
        ),
        for (final item in _sort.ordered(widget.items)) widget._row(context, item),
      ],
    ),
  );
}
