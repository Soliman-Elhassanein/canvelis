import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import '../theme/brand.dart';

typedef LibraryQuery = Stream<List<LibraryHit>> Function(String query, Set<SearchKind> kinds, bool Function() wanted);

Set<SearchKind> includedKinds(Set<String> excluded) => {
  for (final kind in SearchKind.values)
    if (!excluded.contains(kind.name)) kind,
};

class SearchFilters extends StatelessWidget {
  const SearchFilters({super.key, this.canvasOnly = false, required this.excluded, required this.change});
  final bool canvasOnly;
  final Set<String> excluded;
  final ValueChanged<Set<String>> change;

  @override
  Widget build(BuildContext context) => PopupMenuButton<SearchKind>(
    popUpAnimationStyle: AnimationStyle.noAnimation,
    tooltip: 'Search filters',
    icon: const Icon(Icons.tune),
    onSelected: (kind) {
      final next = {...excluded};
      if (!next.remove(kind.name)) next.add(kind.name);
      change(next);
    },
    itemBuilder: (_) => [
      for (final kind in SearchKind.values)
        if (canvasOnly ? kind != SearchKind.canvas && kind != SearchKind.folder : !kind.itemName)
          PopupMenuItem(
            height: 32,
            value: kind,
            padding: const EdgeInsets.symmetric(horizontal: 3),
            child: MenuChoice(
              selected: !excluded.contains(kind.name),
              child: Text(switch (kind) {
                SearchKind.canvas => 'Include canvas names',
                SearchKind.folder => 'Include folder names',
                SearchKind.bookmark => 'Include bookmarks',
                SearchKind.text => 'Include text boxes',
                SearchKind.page => 'Include pages',
                SearchKind.pdf => canvasOnly ? 'Include PDF text' : 'Include PDFs',
                SearchKind.pdfName => 'Include PDF names',
                SearchKind.image => 'Include picture names',
                SearchKind.web => 'Include website names',
                SearchKind.visual => 'Include visual names',
              }),
            ),
          ),
    ],
  );
}

class LibraryRow extends StatelessWidget {
  const LibraryRow({super.key, this.canvasOnly = false, required this.hit, required this.selected, required this.open, this.hover});
  final bool canvasOnly;
  final LibraryHit hit;
  final bool selected;
  final VoidCallback open;
  final ValueChanged<bool>? hover;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final canvas = canvasOnly ? '' : '${hit.entry.name} · ';
    final folder = hit.entry.relativeParent;
    final (icon, label) = switch (hit.kind) {
      SearchKind.pdfName => (Icons.picture_as_pdf_outlined, 'PDF'),
      SearchKind.image => (Icons.image_outlined, 'Picture'),
      SearchKind.web => (Icons.language, 'Website'),
      SearchKind.visual => (Icons.auto_awesome, 'Visual'),
      SearchKind.canvas => (Icons.description_outlined, 'Canvas'),
      SearchKind.folder => (Icons.folder_outlined, 'Folder'),
      SearchKind.bookmark => (Icons.bookmark_outline, '${canvas}Bookmark'),
      SearchKind.pdf => (
        Icons.picture_as_pdf_outlined,
        '${canvas}PDF · ${hit.pdf!.name}, p. ${hit.pdf!.page + 1}',
      ),
      SearchKind.text => (Icons.text_fields, '${canvas}Text box'),
      SearchKind.page => (Icons.article_outlined, '${canvas}Page'),
    };
    final named = hit.kind == SearchKind.canvas || hit.kind == SearchKind.folder;
    final before = hit.source.substring(0, hit.start);
    final after = hit.source.substring(hit.end);
    final prefix = before.length > 36 ? '…${before.substring(before.length - 36)}' : before;
    final suffix = after.length > 55 ? '${after.substring(0, 55)}…' : after;
    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: selected ? t.selected : t.surface,
        child: InkWell(
          onTap: open,
          onHover: hover,
          child: Container(
            constraints: const BoxConstraints(minHeight: 64),
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 8),
            child: Row(
              children: [
                Icon(icon, color: t.graphite, size: 20),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        named && folder.isNotEmpty ? '$label · $folder' : label,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontWeight: FontWeight.w600, color: t.ink, fontSize: 14),
                      ),
                      Text.rich(
                        TextSpan(
                          children: [
                            TextSpan(text: prefix.replaceAll(RegExp(r'\s+'), ' ')),
                            TextSpan(
                              text: hit.source.substring(hit.start, hit.end),
                              style: TextStyle(
                                backgroundColor: t.accent,
                                color: t.onAccent,
                              ),
                            ),
                            TextSpan(text: suffix.replaceAll(RegExp(r'\s+'), ' ')),
                          ],
                        ),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(fontSize: 14, color: t.ink),
                      ),
                    ],
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
