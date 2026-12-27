import 'package:flutter/material.dart';

import '../src/rust/api.dart' show EmbedKind, FloatingEmbedOut;
import '../theme/brand.dart';
import '../canvas/render/embed_images.dart';
import 'embeds_list.dart';

class MinimizedButton extends StatelessWidget {
  const MinimizedButton({
    super.key,
    required this.items,
    required this.images,
    required this.onRestore,
    required this.onAllEmbeds,
  });

  static const height = 56.0;

  final List<FloatingEmbedOut> items;
  final EmbedImages images;
  final ValueChanged<int> onRestore;
  final VoidCallback onAllEmbeds;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final mixed = items.any((item) => item.kind != EmbedKind.image);
    final label = items.length == 1
        ? 'Restore ${items.single.name}'
        : mixed ? '${items.length} minimized embeds' : '${items.length} minimized pictures';
    final icon = Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(items.every((item) => item.kind == items.first.kind) ? items.first.kind.icon : Icons.layers_outlined, size: 20),
        const SizedBox(width: 6),
        DecoratedBox(
          decoration: BoxDecoration(
            color: t.ink,
            borderRadius: BorderRadius.circular(12),
          ),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
            child: Text(
              '${items.length}',
              style: TextStyle(color: t.onInk, fontWeight: FontWeight.w600),
            ),
          ),
        ),
      ],
    );
    final style = OutlinedButton.styleFrom(
      minimumSize: const Size(height, height),
      backgroundColor: t.surface,
      foregroundColor: t.ink,
      side: BorderSide(color: t.graphite, width: 1.5),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(28)),
    );
    Widget button(VoidCallback press) => Tooltip(
      message: label,
      excludeFromSemantics: true,
      child: OutlinedButton(
        style: style,
        onPressed: press,
        child: Semantics(
          label: items.length == 1
              ? '${items.single.kind.title}, ${items.single.name}, floating, minimized. $label'
              : label,
          excludeSemantics: true,
          child: icon,
        ),
      ),
    );
    if (items.length == 1) return button(() => onRestore(items.single.id));

    return MenuAnchor(
      alignmentOffset: const Offset(0, -8),
      style: const MenuStyle(
        alignment: Alignment.topRight,
        maximumSize: WidgetStatePropertyAll(Size(296, 310)),
      ),
      builder: (context, controller, _) => button(() {
        if (controller.isOpen) {
          controller.close();
        } else {
          controller.open();
        }
      }),
      menuChildren: [
        Padding(
          padding: const EdgeInsets.fromLTRB(14, 6, 14, 6),
          child: Text(mixed ? 'Minimized embeds' : 'Minimized pictures'),
        ),
        for (final item in items)
          Tooltip(
            message: 'Restore ${item.name}',
            excludeFromSemantics: true,
            child: MenuItemButton(
              semanticsLabel:
                  '${item.kind.title}, ${item.name}, floating, minimized. Restore',
              style: MenuItemButton.styleFrom(
                minimumSize: const Size(156, 32),
              ),
              leadingIcon: SizedBox.square(dimension: 24, child: EmbedThumbnail(
                images: images,
                id: item.picture,
                icon: item.kind == EmbedKind.text || item.kind == EmbedKind.page ? item.kind.icon : null,
                damaged: item.damaged,
              )),
              onPressed: () => onRestore(item.id),
              child: Text(
                item.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        const Divider(height: 1),
        Tooltip(
          message: 'All embeds',
          excludeFromSemantics: true,
          child: MenuItemButton(
            style: MenuItemButton.styleFrom(
              minimumSize: const Size(156, 32),
            ),
            leadingIcon: const Icon(Icons.image_outlined),
            onPressed: onAllEmbeds,
            child: const Text('All embeds'),
          ),
        ),
      ],
    );
  }
}
