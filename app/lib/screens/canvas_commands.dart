import 'package:flutter/foundation.dart' show VoidCallback;

import '../canvas_folder.dart';
import '../src/rust/api.dart' show BookmarkOut, PaperPattern;
import 'command_bar.dart';

/// What the canvas commands in the command bar do.
class CanvasCommandActions {
  const CanvasCommandActions({
    required this.jumpBookmark,
    required this.paper,
    required this.embeds,
    required this.addImage,
    required this.fitAll,
    required this.fitPage,
    required this.fitWidth,
    required this.addPage,
    required this.previousView,
    required this.home,
    required this.addBookmark,
    required this.toggleMinimap,
    required this.toggleLockZoom,
    required this.toggleLockPan,
    required this.settings,
  });

  final void Function(int index) jumpBookmark;
  final void Function(PaperPattern pattern) paper;
  final VoidCallback embeds;
  final VoidCallback addImage;
  final VoidCallback fitAll;
  final VoidCallback fitPage;
  final VoidCallback fitWidth;
  final VoidCallback addPage;
  final VoidCallback previousView;
  final VoidCallback home;
  final VoidCallback addBookmark;
  final VoidCallback toggleMinimap;
  final VoidCallback toggleLockZoom;
  final VoidCallback toggleLockPan;
  final VoidCallback settings;
}

/// The command bar's items on a canvas: its [bookmarks], paper styles, the image commands
/// [images], and view commands. Page commands show only on a canvas of [pages].
List<CommandItem> canvasCommands({
  required List<BookmarkOut> bookmarks,
  required bool pages,
  required List<CommandItem> images,
  required CanvasCommandActions on,
}) => [
  for (final (i, b) in bookmarks.indexed)
    CommandItem(kind: CommandKind.bookmark, label: b.name, detail: b.zoomLabel, run: () => on.jumpBookmark(i)),
  for (final (pattern, label) in const [
    (PaperPattern.blank, 'Blank'),
    (PaperPattern.lined, 'Lined'),
    (PaperPattern.grid, 'Grid'),
    (PaperPattern.dotted, 'Dotted'),
    (PaperPattern.cornell, 'Cornell'),
    (PaperPattern.music, 'Music'),
  ])
    CommandItem(kind: CommandKind.command, label: 'Paper: $label', keywords: [label, 'paper', 'style'],
      run: () => on.paper(pattern)),
  CommandItem(kind: CommandKind.command, label: 'Embeds', keywords: const ['images', 'pictures'], run: on.embeds),
  CommandItem(kind: CommandKind.command, label: 'Add image', keywords: const ['picture', 'photo', 'embed'],
    run: on.addImage),
  ...images,
  CommandItem(kind: CommandKind.command, label: 'Fit everything', keywords: const ['fit', 'all'], run: on.fitAll),
  if (pages) ...[
    CommandItem(kind: CommandKind.command, label: 'Fit page', keywords: const ['fit'], run: on.fitPage),
    CommandItem(kind: CommandKind.command, label: 'Fit width', keywords: const ['fit'], run: on.fitWidth),
    CommandItem(kind: CommandKind.command, label: 'Add page', keywords: const ['page', 'new'], run: on.addPage),
  ],
  CommandItem(kind: CommandKind.command, label: 'Previous view', keywords: const ['back'], run: on.previousView),
  CommandItem(kind: CommandKind.command, label: 'Home', keywords: const ['reset'], run: on.home),
  CommandItem(kind: CommandKind.command, label: 'Add bookmark', keywords: const ['flag', 'bookmark'], run: on.addBookmark),
  CommandItem(kind: CommandKind.command, label: 'Toggle minimap', keywords: const ['minimap', 'map'],
    run: on.toggleMinimap),
  CommandItem(kind: CommandKind.command, label: 'Lock zoom', keywords: const ['lock'], run: on.toggleLockZoom),
  CommandItem(kind: CommandKind.command, label: 'Lock pan', keywords: const ['lock'], run: on.toggleLockPan),
  CommandItem(kind: CommandKind.command, label: 'Canvas settings', keywords: const ['inspector', 'options'],
    run: on.settings),
];

/// Finds the canvases under [folder] whose names match the query; picking one runs [open] with its
/// path.
Future<List<CommandItem>> Function(String query) canvasSearch(String folder, void Function(String path) open) =>
    (query) async {
      final matches = await CanvasFolder.search(folder, folder, query, searchAll: true);
      return [
        for (final m in matches.where((m) => !m.isFolder))
          CommandItem(
            kind: CommandKind.canvas,
            label: CanvasFolder.stripCanvasExtension(m.name),
            detail: m.relativeParent.isEmpty ? null : m.relativeParent,
            run: () => open(m.path),
          ),
      ];
    };
