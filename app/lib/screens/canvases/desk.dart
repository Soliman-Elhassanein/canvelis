part of '../canvases.dart';

extension _Desk on _CanvasesScreenState {
  void _openSheet(BuildContext tileContext, FolderEntry entry, PreviewResult? preview) {
    final box = tileContext.findRenderObject() as RenderBox?;
    final navigatorBox = Navigator.maybeOf(tileContext)?.context.findRenderObject() as RenderBox?;
    final origin = box != null && box.hasSize
        ? box.localToGlobal(
              Offset.zero,
              ancestor: navigatorBox != null && navigatorBox.hasSize ? navigatorBox : null,
            ) &
            box.size
        : null;
    unawaited(_openCanvasOrShowInfo(entry, preview, origin: origin));
  }

  String? _nextVisiblePreview(Set<String> waiting) {
    final cards = _cardsKey.currentContext?.findRenderObject();
    final grid = cards is RenderSliverPadding ? cards.child : null;
    if (grid is! RenderSliverGrid || grid.geometry == null) return null;
    final trash = _tab == _LibraryTab.trash;
    final shown = trash ? _trashed.length : _shownCanvases.length;
    String? nearby;
    for (var card = grid.firstChild; card != null; card = grid.childAfter(card)) {
      final index = grid.indexOf(card);
      if (index >= shown) break;
      final path = trash ? _trashed[index].payloadPath : _shownCanvases[index].path;
      if (!waiting.contains(path)) continue;
      final top = grid.childMainAxisPosition(card);
      if (top + card.size.height > 0 && top < grid.constraints.remainingPaintExtent) return path;
      nearby ??= path;
    }
    return nearby;
  }

  Widget _buildBody(String currentLabel) {
    final t = BrandTokens.of(context);
    final atTop = CanvasFolder.parentPath(widget.rootPath, _currentPath) == null;
    final recent = atTop && _tab == _LibraryTab.recent;
    final trash = _tab == _LibraryTab.trash;
    final (:folders, :canvases) = _listing.resolve(
      entries: _entries,
      recentEntries: _recent,
      loading: _loading,
      recent: recent,
      trash: trash,
      byName: _byName,
    );
    _shownCanvases = canvases;
    return LayoutBuilder(builder: (context, box) {
      final phone = box.maxWidth < 670;
      final tablet = box.maxWidth < 990;
      final inset = box.maxWidth * (tablet ? .04 : .055);
      final available = box.maxWidth - 2 * inset;
      final gap = phone ? 10.0 : 18.0;
      final columns = _listView || phone ? 1 : tablet ? 2 : 4;
      final cell = (available - (columns - 1) * gap) / columns;
      final padding = EdgeInsets.symmetric(horizontal: inset);
      final title = Text(currentLabel, maxLines: 1, overflow: TextOverflow.ellipsis,
        style: TextStyle(fontFamily: 'InstrumentSerif', color: t.ink, fontSize: (box.maxWidth * .031).clamp(35, 46)));
      final actions = trash ? OutlinedButton.icon(
        onPressed: _busyAction || _loading || _trashed.isEmpty ? null : _confirmEmptyTrash,
        style: OutlinedButton.styleFrom(minimumSize: const Size(48, 48), foregroundColor: t.danger),
        icon: const Icon(Icons.delete_forever_outlined, size: 19),
        label: const Text('Empty Trash'),
      ) : Wrap(spacing: 10, runSpacing: 8, crossAxisAlignment: WrapCrossAlignment.center, children: [
        Tooltip(message: 'New folder', child: OutlinedButton.icon(
          style: OutlinedButton.styleFrom(backgroundColor: t.surface, foregroundColor: t.ink,
            minimumSize: const Size(48, 48), padding: const EdgeInsets.symmetric(horizontal: 12),
            side: BorderSide(color: t.line), shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12))),
          onPressed: _busyAction ? null : _promptNewFolder,
          icon: const Icon(Icons.create_new_folder_outlined, size: 18), label: const Text('New folder'),
        )),
        _CreateButton(create: _busyAction ? null : _createCanvas,
          setup: _busyAction ? null : () => _createCanvas(setup: true)),
      ]);
      return CustomScrollView(
        key: const ValueKey('desk'),
        slivers: [
          SliverPadding(padding: padding, sliver: SliverToBoxAdapter(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(height: phone ? 16 : (box.maxHeight * .05).clamp(28, 68)),
              if (phone) ...[title, const SizedBox(height: 10), actions]
              else Row(children: [Expanded(child: title), actions]),
              if (atTop && !recent && !trash && widget.onPaperShortcut != null) ...[
                SizedBox(height: phone ? 18 : 27),
                GridView.count(
                  shrinkWrap: true, primary: false, physics: const NeverScrollableScrollPhysics(),
                  padding: EdgeInsets.zero, crossAxisCount: tablet ? 2 : 4,
                  crossAxisSpacing: gap, mainAxisSpacing: gap, mainAxisExtent: phone ? 96 : tablet ? 106 : 126,
                  children: [
                    for (final starter in _Starter.values)
                      _PaperShortcut(starter, _busyAction ? null : () => _createCanvas(paper: starter.paper)),
                  ],
                ),
              ],
              SizedBox(height: phone ? 12 : 32),
              _libraryBar(atTop, phone),
              SizedBox(height: phone ? 14 : 24),
            ],
          ))),
          if (folders.isNotEmpty && !recent && !trash) ...[
            SliverPadding(padding: padding, sliver: SliverToBoxAdapter(child: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text('Folders', style: TextStyle(color: t.graphite, fontSize: 13, fontWeight: FontWeight.w600)),
            ))),
            SliverPadding(padding: padding.copyWith(bottom: 22), sliver: SliverGrid.builder(
              gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(crossAxisCount: columns,
                mainAxisExtent: 80, crossAxisSpacing: 12, mainAxisSpacing: 12),
              itemCount: folders.length,
              itemBuilder: (context, index) {
                final entry = folders[index];
                return _DeskFolder(
                  key: ValueKey('desk-folder-${entry.name}'),
                  entry: entry, rootPath: widget.rootPath, generation: _generation,
                  onOpen: () => _openFolder(entry.path),
                  onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
                );
              },
            )),
          ],
          if (_loading)
            const SliverToBoxAdapter(child: Center(child: CircularProgressIndicator()))
          else if (trash && _trashed.isEmpty)
            SliverToBoxAdapter(child: Center(child: Text('Trash is empty', style: TextStyle(color: t.graphite))))
          else if (!trash && canvases.isEmpty && (recent || _listView || folders.isEmpty))
            SliverToBoxAdapter(child: Padding(padding: const EdgeInsets.symmetric(vertical: 18),
              child: Center(child: Text(recent ? 'No recent canvases' : 'No canvases here yet',
                style: TextStyle(color: t.graphite))))),
          SliverPadding(key: _cardsKey, padding: padding.copyWith(bottom: 40), sliver: SliverGrid.builder(
            key: trash ? const ValueKey('desk-trash') : recent ? const ValueKey('desk-recent-row') : null,
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columns, mainAxisExtent: (_listView ? 80 : cell / 1.56 + 74) + (trash ? 20 : 0),
              mainAxisSpacing: _listView ? 9 : gap, crossAxisSpacing: gap),
            itemCount: _loading ? 0 : trash ? _trashed.length : canvases.length + (recent || _listView ? 0 : 1),
            itemBuilder: (context, index) {
              if (trash) return _trashCard(_trashed[index], cell);
              if (index == canvases.length) {
                return CustomPaint(painter: _PaperOutline(t.grip), child: TextButton(
                  style: TextButton.styleFrom(foregroundColor: t.graphite,
                    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16))),
                  onPressed: _busyAction ? null : () => _createCanvas(setup: true),
                  child: const Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                    Icon(Icons.add, size: 26), SizedBox(height: 8), Text('Custom paper'),
                  ]),
                ));
              }
              final entry = canvases[index];
              final preview = _previewByPath[entry.path];
              final state = CanvasFileState.of(entry.kind, preview?.status);
              final title = CanvasFolder.stripCanvasExtension(entry.name);
              return _DeskCard(
                key: ValueKey('desk-${recent ? 'recent' : 'sheet'}-${entry.path}'),
                title: title, subtitle: state.subtitle(entry.modified), isError: state.isError,
                horizontal: _listView, canOpen: state.canOpen,
                onOpen: (tile) => _openSheet(tile, entry, preview),
                actions: _EntryPopupMenu(title: title, renameLabel: 'Rename canvas', showOpen: state.canOpen,
                  onSelected: (action) => unawaited(_handleEntryMenuAction(entry, action))),
                preview: _canvasPreview(state, preview, cell),
              );
            },
          )),
        ],
      );
    });
  }

  Widget _canvasPreview(CanvasFileState state, PreviewResult? preview, double cell) {
    final t = BrandTokens.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(color: t.sheetPlain, border: Border(bottom: BorderSide(color: t.line))),
      child: Stack(fit: StackFit.expand, children: [
        if (state.icon case final icon?)
          Icon(icon, size: 28, color: state.color(t))
        else if (preview?.status == PreviewStatus.ready && preview?.pngBytes != null)
          Image.memory(preview!.pngBytes!, fit: BoxFit.contain, gaplessPlayback: true,
            cacheWidth: ((_listView ? 85 : cell) * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(1, PreviewCache.longSidePx)),
        if (!_listView && state.showsBadge(preview))
          Positioned(right: 10, bottom: 10, child: SpaceBadge(preview: preview!)),
      ]),
    );
  }

  Widget _libraryBar(bool atTop, bool phone) {
    final t = BrandTokens.of(context);
    Widget tab(String name, IconData icon, bool active, VoidCallback select) {
      final color = active ? t.actionFill : t.graphite;
      return Tooltip(message: name, child: Semantics(selected: active, button: true, child: InkWell(
        onTap: select,
        child: Container(
          height: 48, alignment: Alignment.center,
          decoration: BoxDecoration(border: Border(bottom: BorderSide(width: 2, color: active ? color : Colors.transparent))),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            Icon(icon, size: 17, color: color),
            SizedBox(width: phone ? 5 : 9),
            Text(name == 'Trash' && _trashCount > 0 ? 'Trash ($_trashCount)' : name,
              style: TextStyle(fontSize: phone ? 13 : 14, color: color, fontWeight: FontWeight.w600)),
          ]),
        ),
      )));
    }
    final tabs = SingleChildScrollView(scrollDirection: Axis.horizontal, child: Row(children: [
      tab('All canvases', Icons.grid_view_outlined, _tab == _LibraryTab.all, () => _switchTab(_LibraryTab.all)),
      if (atTop) ...[
        SizedBox(width: phone ? 14 : 24),
        tab('Recent', Icons.history, _tab == _LibraryTab.recent, () => _switchTab(_LibraryTab.recent)),
      ],
      SizedBox(width: phone ? 14 : 24),
      tab('Trash', Icons.delete_outline, _tab == _LibraryTab.trash, () => _switchTab(_LibraryTab.trash)),
    ]));
    final sort = InstantDropdown<bool>(
      value: _byName,
      isExpanded: phone,
      items: const [
        DropdownMenuItem(value: false, child: Text('Last edited')),
        DropdownMenuItem(value: true, child: Text('Name A–Z')),
      ],
      onChanged: (value) => _setView(byName: value),
    );
    final controls = Row(mainAxisSize: phone ? MainAxisSize.max : MainAxisSize.min,
      mainAxisAlignment: MainAxisAlignment.spaceBetween, children: [
      if (_tab == _LibraryTab.all)
        phone ? Flexible(child: sort) : sort,
      const SizedBox(width: 10),
      Container(
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(11), border: Border.all(color: t.line)),
        child: Row(children: [
          for (final list in [false, true])
            IconButton(
              tooltip: list ? 'List view' : 'Grid view',
              isSelected: _listView == list,
              padding: EdgeInsets.zero,
              onPressed: () => _setView(list: list),
              icon: Icon(list ? Icons.view_list_outlined : Icons.grid_view, size: 18),
            ),
        ]),
      ),
    ]);
    return Column(children: [
      if (phone) Align(alignment: Alignment.centerLeft, child: tabs) else Row(children: [Expanded(child: tabs), controls]),
      Divider(height: 1, color: t.line),
      if (phone) ...[const SizedBox(height: 8), controls],
    ]);
  }
}

class _DeskFolder extends StatefulWidget {
  const _DeskFolder({super.key, required this.entry, required this.rootPath, required this.generation,
    required this.onOpen, required this.onMenuAction});

  final FolderEntry entry;
  final String rootPath;
  final int generation;
  final VoidCallback onOpen;
  final ValueChanged<_EntryMenuAction> onMenuAction;

  @override
  State<_DeskFolder> createState() => _DeskFolderState();
}

class _DeskFolderState extends State<_DeskFolder> {
  late var _contents = CanvasFolder.previewFolder(widget.rootPath, widget.entry.path);

  @override
  void didUpdateWidget(_DeskFolder oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.generation != widget.generation || oldWidget.entry.path != widget.entry.path) {
      _contents = CanvasFolder.previewFolder(widget.rootPath, widget.entry.path);
    }
  }

  @override
  Widget build(BuildContext context) => FutureBuilder(future: _contents, builder: (context, snapshot) {
    final contents = snapshot.data;
    final counts = contents == null ? '' : [
      if (contents.canvases > 0) '${contents.canvases} ${contents.canvases == 1 ? 'canvas' : 'canvases'}',
      if (contents.folders > 0) '${contents.folders} ${contents.folders == 1 ? 'folder' : 'folders'}',
      if (contents.folders == 0 && contents.canvases == 0) 'Empty folder',
    ].join(' · ');
    return _DeskCard(title: widget.entry.name, subtitle: counts, horizontal: true, canOpen: true,
      onOpen: (_) => widget.onOpen(), actions: _EntryPopupMenu(title: widget.entry.name,
        renameLabel: 'Rename folder', showOpen: true, onSelected: widget.onMenuAction));
  });
}

class _DeskCard extends StatefulWidget {
  const _DeskCard({super.key, required this.title, required this.subtitle, required this.horizontal,
    required this.onOpen, required this.actions, this.canOpen = true, this.preview, this.isError = false, this.expiry});

  final String title;
  final String subtitle;
  final bool horizontal;
  final bool canOpen;
  final bool isError;
  final Widget? preview;
  final ValueChanged<BuildContext> onOpen;
  final Widget actions;
  final String? expiry;

  @override
  State<_DeskCard> createState() => _DeskCardState();
}

class _DeskCardState extends State<_DeskCard> {
  bool _hover = false;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final folder = widget.preview == null;
    final info = Row(children: [
      Expanded(child: Semantics(
        label: widget.expiry != null ? 'Trashed ${widget.title}, ${widget.subtitle}, ${widget.expiry}' : folder ? 'Folder ${widget.title}' : 'Canvas ${widget.title}, ${widget.subtitle}',
        excludeSemantics: true,
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(widget.title, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink)),
        const SizedBox(height: 3),
        Text(widget.subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
          style: TextStyle(fontSize: 12.5, fontWeight: widget.isError ? FontWeight.w600 : FontWeight.w400,
            color: widget.isError ? t.danger : t.graphite)),
        if (widget.expiry case final expiry?)
          Text(expiry, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(fontSize: 12, color: t.graphite)),
      ]))),
      widget.actions,
    ]);
    return Material(
      color: t.surface,
      elevation: _hover ? 4 : 1,
      animationDuration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : const Duration(milliseconds: 160),
      shadowColor: t.shadow.withValues(alpha: .12),
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: widget.isError ? t.danger : _hover ? Color.lerp(t.line, t.accent, .4)! : t.line)),
      clipBehavior: Clip.antiAlias,
      child: Tooltip(
        message: widget.expiry != null ? widget.title : folder ? 'Open folder ${widget.title}' : 'Open ${widget.title}',
        child: InkWell(
          onHover: (hover) => setState(() => _hover = hover),
          hoverColor: Colors.transparent,
          onTap: () => widget.onOpen(context),
          child: widget.horizontal ? Padding(
            padding: const EdgeInsets.only(left: 14, right: 6),
            child: Row(children: [
              if (folder)
                CustomPaint(size: const Size.square(31), painter: _FolderIcon(t.accent, t.selected))
              else
                ClipRRect(borderRadius: BorderRadius.circular(8), child: SizedBox(width: 85, height: 55, child: widget.preview)),
              const SizedBox(width: 15),
              Expanded(child: info),
            ]),
          ) : Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
            Expanded(child: widget.preview!),
            SizedBox(height: widget.expiry == null ? 74 : 94, child: Padding(padding: const EdgeInsets.only(left: 16, right: 6), child: info)),
          ]),
        ),
      ),
    );
  }
}

class _FolderIcon extends CustomPainter {
  const _FolderIcon(this.stroke, this.fill);
  final Color stroke;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.scale(size.width / 24);
    final path = Path()..moveTo(3, 6)..quadraticBezierTo(3, 4, 5, 4)..lineTo(10, 4)..lineTo(12, 7)
      ..lineTo(20, 7)..quadraticBezierTo(21, 7, 21, 9)..lineTo(21, 19)..quadraticBezierTo(21, 20, 20, 20)
      ..lineTo(4, 20)..quadraticBezierTo(3, 20, 3, 19)..close();
    canvas.drawPath(path, Paint()..color = fill);
    path..moveTo(3, 10)..lineTo(21, 10);
    canvas.drawPath(path, Paint()..color = stroke..style = PaintingStyle.stroke..strokeJoin = StrokeJoin.round..strokeWidth = 1.5);
  }

  @override
  bool shouldRepaint(_FolderIcon old) => old.stroke != stroke || old.fill != fill;
}

class _PaperOutline extends CustomPainter {
  const _PaperOutline(this.color);
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final border = Path()..addRRect(RRect.fromRectAndRadius(Offset.zero & size, const Radius.circular(16)));
    final metric = border.computeMetrics().first;
    final stroke = Paint()..color = color..style = PaintingStyle.stroke..strokeWidth = 1.2;
    for (double x = 0; x < metric.length; x += 9) {
      canvas.drawPath(metric.extractPath(x, x + 5), stroke);
    }
  }

  @override
  bool shouldRepaint(_PaperOutline old) => old.color != color;
}

@visibleForTesting
class DeskListing {
  List<FolderEntry>? _source;
  List<FolderEntry> _folders = const [];
  List<FolderEntry> _canvases = const [];
  List<FolderEntry>? _canvasesByName;

  ({List<FolderEntry> folders, List<FolderEntry> canvases}) resolve({
    required List<FolderEntry> entries,
    required List<FolderEntry> recentEntries,
    required bool loading,
    required bool recent,
    required bool trash,
    required bool byName,
  }) {
    if (loading || trash) {
      return (folders: const [], canvases: recent ? recentEntries : const []);
    }
    if (recent) {
      return (folders: const [], canvases: recentEntries);
    }
    final source = _source;
    if (!identical(entries, source)) {
      if (source == null || !_sameEntries(entries, source)) {
        _source = entries;
        if (entries.isEmpty) {
          _folders = const [];
          _canvases = const [];
        } else {
          final folders = <FolderEntry>[];
          final canvases = <FolderEntry>[];
          for (final entry in entries) {
            if (entry.kind == FolderEntryKind.folder) {
              folders.add(entry);
            } else {
              canvases.add(entry);
            }
          }
          _folders = List<FolderEntry>.unmodifiable(folders);
          _canvases = List<FolderEntry>.unmodifiable(canvases);
        }
        _canvasesByName = null;
      } else {
        _source = entries;
      }
    }

    if (!byName || _canvases.length < 2) {
      return (folders: _folders, canvases: _canvases);
    }
    return (folders: _folders, canvases: _canvasesByName ??= _sortByName(_canvases));
  }

  static List<FolderEntry> _sortByName(List<FolderEntry> canvases) {
    final keyed = [for (final entry in canvases) (entry: entry, lower: entry.name.toLowerCase())];
    keyed.sort(_compareByName);
    return List<FolderEntry>.unmodifiable([for (final item in keyed) item.entry]);
  }

  static bool _sameEntry(FolderEntry a, FolderEntry b) =>
      identical(a, b) ||
      (a.path == b.path &&
          a.name == b.name &&
          a.kind == b.kind &&
          a.modified == b.modified &&
          a.reason == b.reason);

  static bool _sameEntries(List<FolderEntry> a, List<FolderEntry> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      if (!_sameEntry(a[i], b[i])) return false;
    }
    return true;
  }

  static int _compareByName(
    ({FolderEntry entry, String lower}) a,
    ({FolderEntry entry, String lower}) b,
  ) {
    final ci = a.lower.compareTo(b.lower);
    if (ci != 0) return ci;
    final byTime = b.entry.modified.compareTo(a.entry.modified);
    if (byTime != 0) return byTime;
    final exact = a.entry.name.compareTo(b.entry.name);
    if (exact != 0) return exact;
    return a.entry.path.compareTo(b.entry.path);
  }
}
