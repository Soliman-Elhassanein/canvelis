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

  Widget _buildSheet(FolderEntry entry, String keyPrefix) {
    final preview = _previewByPath[entry.path];
    return Builder(
      builder: (context) => _DeskSheet(
        key: ValueKey('$keyPrefix-${entry.path}'),
        entry: entry,
        preview: preview,
        onTap: () => _openSheet(context, entry, preview),
        onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    final t = BrandTokens.of(context);
    final atTop = CanvasFolder.parentPath(widget.rootPath, _currentPath) == null;
    final recent = atTop ? _recent : const <FolderEntry>[];
    final folders = _entries.where((e) => e.kind == FolderEntryKind.folder).toList();
    final canvases = _entries.where((e) => e.kind != FolderEntryKind.folder).toList();
    if (_entries.isEmpty && recent.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.draw_outlined, size: 40, color: t.graphite),
              const SizedBox(height: 12),
              Text(
                'No canvases here yet',
                style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: t.ink),
              ),
              const SizedBox(height: 6),
              Text(
                'Tap New canvas to start drawing.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: t.graphite),
              ),
            ],
          ),
        ),
      );
    }
    Widget label(String text) => Padding(
      padding: const EdgeInsets.fromLTRB(4, 18, 4, 10),
      child: Text(
        text.toUpperCase(),
        style: TextStyle(fontSize: 11.5, fontWeight: FontWeight.w600, letterSpacing: 1.0, color: t.graphite),
      ),
    );
    const grid = SliverGridDelegateWithMaxCrossAxisExtent(
      maxCrossAxisExtent: _DeskSheet.maxExtent,
      childAspectRatio: _DeskSheet.cellAspect,
      mainAxisSpacing: 20,
      crossAxisSpacing: 20,
    );
    return CustomScrollView(
      key: const ValueKey('desk'),
      slivers: [
        if (recent.isNotEmpty)
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverToBoxAdapter(
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                label('Recent'),
                SizedBox(
                  key: const ValueKey('desk-recent-row'),
                  height: _DeskSheet.recentHeight,
                  child: ListView.separated(
                    scrollDirection: Axis.horizontal,
                    itemCount: recent.length,
                    separatorBuilder: (_, _) => const SizedBox(width: 20),
                    itemBuilder: (context, index) => SizedBox(
                      width: _DeskSheet.recentHeight * _DeskSheet.cellAspect,
                      child: _buildSheet(recent[index], 'desk-recent'),
                    ),
                  ),
                ),
              ]),
            ),
          ),
        if (folders.isNotEmpty) ...[
          SliverPadding(padding: const EdgeInsets.symmetric(horizontal: 16), sliver: SliverToBoxAdapter(child: label('Folders'))),
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverGrid(
              gridDelegate: const SliverGridDelegateWithMaxCrossAxisExtent(
                maxCrossAxisExtent: _DeskSheet.maxExtent,
                childAspectRatio: _DeskStack.cellAspect,
                mainAxisSpacing: 20,
                crossAxisSpacing: 20,
              ),
              delegate: SliverChildBuilderDelegate(
                childCount: folders.length,
                (context, index) {
                  final entry = folders[index];
                  return _DeskStack(
                    key: ValueKey('desk-folder-${entry.name}'),
                    entry: entry,
                    rootPath: widget.rootPath,
                    generation: _generation,
                    previews: _previews,
                    overlap: widget.settings.highlighterOverlap,
                    onOpen: () => _openFolder(entry.path),
                    onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
                  );
                },
              ),
            ),
          ),
        ],
        if (canvases.isNotEmpty) ...[
          SliverPadding(
            padding: const EdgeInsets.symmetric(horizontal: 16),
            sliver: SliverToBoxAdapter(child: label(atTop ? 'All canvases' : 'Canvases')),
          ),
          SliverPadding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 112),
            sliver: SliverGrid(
              gridDelegate: grid,
              delegate: SliverChildBuilderDelegate(
                childCount: canvases.length,
                (context, index) => _buildSheet(canvases[index], 'desk-sheet'),
              ),
            ),
          ),
        ] else
          const SliverToBoxAdapter(child: SizedBox(height: 112)),
      ],
    );
  }
}

class _DeskSheet extends StatelessWidget {
  const _DeskSheet({
    super.key,
    required this.entry,
    required this.preview,
    required this.onTap,
    required this.onMenuAction,
  });

  final FolderEntry entry;
  final PreviewResult? preview;
  final VoidCallback onTap;
  final ValueChanged<_EntryMenuAction> onMenuAction;

  static const maxExtent = 200.0;

  static const cellAspect = 0.62;

  static const recentHeight = 236.0;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final title = CanvasFolder.stripCanvasExtension(entry.name);
    final status = preview?.status;
    final state = CanvasFileState.of(entry.kind, status);
    final subtitle = state.subtitle(entry.modified);
    final aspect = preview?.aspect ?? PreviewCache.infiniteAspect;
    final cover = preview?.hasCover ?? false;
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
        Expanded(
          child: Stack(clipBehavior: Clip.none, children: [
            Positioned.fill(
              child: Align(
                alignment: Alignment.bottomCenter,
                child: AspectRatio(
                  aspectRatio: aspect,
                  child: Semantics(
                    button: true,
                    label: 'Canvas $title, $subtitle',
                    child: Tooltip(
                      message: 'Open $title',
                      child: Material(
                        color: status == PreviewStatus.ready || status == PreviewStatus.blank
                            ? t.sheetPlain
                            : t.surface,
                        elevation: 3,
                        shadowColor: Colors.black.withValues(alpha: 0.35),
                        shape: RoundedRectangleBorder(
                          borderRadius: cover
                              ? const BorderRadius.only(
                                  topLeft: Radius.circular(3),
                                  bottomLeft: Radius.circular(3),
                                  topRight: Radius.circular(8),
                                  bottomRight: Radius.circular(8),
                                )
                              : BorderRadius.circular(3),
                          side: state.isError ? BorderSide(color: t.danger) : BorderSide.none,
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: onTap,
                          child: Stack(fit: StackFit.expand, children: [
                            _DeskSheetFace(kind: entry.kind, preview: preview),
                            if (state.showsBadge(preview))
                              Positioned(right: 6, bottom: 6, child: SpaceBadge(preview: preview!)),
                          ]),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Positioned(
              top: -6,
              right: -6,
              child: Material(
                color: t.surface.withValues(alpha: 0.92),
                shape: const CircleBorder(),
                elevation: 1,
                child: _EntryPopupMenu(
                  title: title,
                  renameLabel: 'Rename canvas',
                  showOpen: state.canOpen,
                  onSelected: onMenuAction,
                ),
              ),
            ),
          ]),
        ),
        const SizedBox(height: 8),
        ExcludeSemantics(
          child: GestureDetector(
            behavior: HitTestBehavior.opaque,
            onTap: onTap,
            child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
              Text(
                title,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 13.5, fontWeight: FontWeight.w600, color: t.ink),
              ),
              Text(
                subtitle,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(
                  fontSize: 11.5,
                  fontWeight: state.isError ? FontWeight.w600 : FontWeight.w400,
                  color: state.color(t),
                ),
              ),
            ]),
          ),
        ),
      ]),
    );
  }
}

class _DeskSheetFace extends StatelessWidget {
  const _DeskSheetFace({required this.kind, required this.preview});

  final FolderEntryKind kind;
  final PreviewResult? preview;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final state = CanvasFileState.of(kind, preview?.status);
    if (state.icon case final icon?) {
      return Center(child: Icon(icon, size: 28, color: state.color(t)));
    }
    if (preview?.status == PreviewStatus.ready && preview?.pngBytes != null) {
      return LayoutBuilder(
        builder: (context, box) => Image.memory(
          preview!.pngBytes!,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          filterQuality: FilterQuality.medium,
          cacheWidth: (box.maxWidth * MediaQuery.devicePixelRatioOf(context)).ceil().clamp(1, PreviewCache.longSidePx),
        ),
      );
    }
    return const SizedBox.expand();
  }
}

class _DeskStack extends StatefulWidget {
  const _DeskStack({
    super.key,
    required this.entry,
    required this.rootPath,
    required this.generation,
    required this.previews,
    required this.overlap,
    required this.onOpen,
    required this.onMenuAction,
  });

  final FolderEntry entry;
  final String rootPath;
  final int generation;
  final PreviewCache previews;
  final HighlighterOverlap overlap;
  final VoidCallback onOpen;
  final ValueChanged<_EntryMenuAction> onMenuAction;

  static const cellAspect = 0.9;

  @override
  State<_DeskStack> createState() => _DeskStackState();
}

typedef _FolderCardContents = ({int folders, int canvases, List<PreviewResult> samples});

class _DeskStackState extends State<_DeskStack> {
  late Future<_FolderCardContents> _contents = _loadContents();

  @override
  void didUpdateWidget(covariant _DeskStack oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.entry.path != oldWidget.entry.path ||
        widget.rootPath != oldWidget.rootPath ||
        widget.generation != oldWidget.generation ||
        widget.overlap != oldWidget.overlap) {
      _contents = _loadContents();
    }
  }

  Future<_FolderCardContents> _loadContents() async {
    final previews = widget.previews;
    final overlap = widget.overlap;
    final contents = await CanvasFolder.previewFolder(widget.rootPath, widget.entry.path);
    return (
      folders: contents.folders,
      canvases: contents.canvases,
      samples: [
        for (final path in contents.samples)
          if (mounted) await previews.getPreview(path, overlap: overlap),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    return FutureBuilder(
      future: _contents,
      builder: (context, snapshot) => _buildCard(
        context,
        snapshot.connectionState == ConnectionState.done ? snapshot.data : null,
      ),
    );
  }

  Widget _buildCard(BuildContext context, _FolderCardContents? contents) {
    final entry = widget.entry;
    final counts = contents == null ? null : [
      if (contents.canvases > 0) '${contents.canvases} ${contents.canvases == 1 ? 'canvas' : 'canvases'}',
      if (contents.folders > 0) '${contents.folders} ${contents.folders == 1 ? 'folder' : 'folders'}',
    ].join(' · ');
    final t = BrandTokens.of(context);
    Widget sheet(double turn, Offset shift) => Positioned.fill(
      child: Transform.translate(
        offset: shift,
        child: Transform.rotate(
          angle: turn,
          child: DecoratedBox(
            decoration: BoxDecoration(
              color: t.sheetPlain,
              borderRadius: BorderRadius.circular(3),
              boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.18), blurRadius: 4, offset: const Offset(0, 2))],
            ),
          ),
        ),
      ),
    );
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Stack(clipBehavior: Clip.none, children: [
        Positioned.fill(
          child: Padding(
            padding: const EdgeInsets.fromLTRB(10, 12, 10, 8),
            child: Semantics(
              button: true,
              label: 'Folder ${entry.name}',
              child: Tooltip(
                message: 'Open folder ${entry.name}',
                child: GestureDetector(
                  onTap: widget.onOpen,
                  child: Stack(clipBehavior: Clip.none, children: [
                    sheet(-0.06, const Offset(-4, 3)),
                    sheet(0.045, const Offset(3, 1)),
                    sheet(0, Offset.zero),
                    if (contents != null)
                      Positioned(
                        left: 6,
                        right: 6,
                        top: 34,
                        bottom: 52,
                        child: contents.samples.isEmpty
                            ? Center(
                                child: contents.folders > 0
                                    ? Icon(Icons.folder_outlined, color: t.onSheet)
                                    : Text(
                                        'Empty folder',
                                        style: TextStyle(color: t.onSheet, fontSize: 11),
                                      ),
                              )
                            : Row(
                                crossAxisAlignment: CrossAxisAlignment.stretch,
                                children: [
                                  for (final preview in contents.samples)
                                    Expanded(
                                      child: Padding(
                                        padding: const EdgeInsets.symmetric(horizontal: 2),
                                        child: ClipRRect(
                                          borderRadius: BorderRadius.circular(3),
                                          child: ColoredBox(
                                            color: Colors.white,
                                            child: _DeskSheetFace(
                                              kind: FolderEntryKind.canvas,
                                              preview: preview,
                                            ),
                                          ),
                                        ),
                                      ),
                                    ),
                                ],
                              ),
                      ),
                    Positioned(
                      left: -6,
                      bottom: 12,
                      right: 16,
                      child: Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                        decoration: BoxDecoration(color: t.ink, borderRadius: BorderRadius.circular(6)),
                        child: Row(children: [
                          Icon(Icons.folder_outlined, size: 14, color: t.onInk),
                          const SizedBox(width: 6),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Text(
                                  entry.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: t.onInk),
                                ),
                                if (counts != null && counts.isNotEmpty)
                                  Text(
                                    counts,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(fontSize: 10, color: t.onInk),
                                  ),
                              ],
                            ),
                          ),
                        ]),
                      ),
                    ),
                  ]),
                ),
              ),
            ),
          ),
        ),
        Positioned(
          top: 0,
          right: 0,
          child: Material(
            color: t.surface.withValues(alpha: 0.92),
            shape: const CircleBorder(),
            elevation: 1,
            child: _EntryPopupMenu(
              title: entry.name,
              renameLabel: 'Rename folder',
              showOpen: true,
              onSelected: widget.onMenuAction,
            ),
          ),
        ),
      ]),
    );
  }
}
