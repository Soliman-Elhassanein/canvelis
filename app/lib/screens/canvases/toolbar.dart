part of '../canvases.dart';

extension _Toolbar on _CanvasesScreenState {
  PreferredSizeWidget _buildBrowseAppBar(double width, String? parent, String currentLabel) {
    final compact = width < 960;
    final phone = width < 600;
    final trashSemantic = _trashCount > 0 ? 'Trash ($_trashCount)' : 'Trash';

    return AppBar(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      foregroundColor: BrandTokens.of(context).ink,
      elevation: 0,
      scrolledUnderElevation: 1,
      leading: parent == null
          ? null
          : IconButton(
              tooltip: 'Back',
              icon: const Icon(Icons.arrow_back, semanticLabel: 'Back to parent folder'),
              onPressed: () => _openFolder(parent),
            ),
      titleSpacing: parent == null ? 20 : null,
      title: parent == null
          ? const Row(mainAxisSize: MainAxisSize.min, children: [
              EndlessSheet(size: 30),
              SizedBox(width: 10),
              Flexible(child: FittedBox(fit: BoxFit.scaleDown, alignment: Alignment.centerLeft, child: Wordmark(size: 28))),
            ])
          : Text(
              currentLabel,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontFamily: 'InstrumentSerif', fontSize: 26, color: BrandTokens.of(context).ink),
            ),
      actions: [
        _HeaderAction(
          icon: Icons.search,
          label: 'Search',
          compact: compact,
          onPressed: _enterSearch,
        ),
        _HeaderAction(
          icon: Icons.delete_outline,
          label: 'Trash',
          semanticLabel: trashSemantic,
          badgeCount: _trashCount,
          compact: compact,
          onPressed: _openTrash,
        ),
        if (!phone) ...[
          _HeaderAction(
            icon: Icons.file_open_outlined,
            label: 'Open file',
            compact: compact,
            onPressed: widget.onOpenFile,
          ),
          _HeaderAction(
            icon: Icons.create_new_folder_outlined,
            label: 'New folder',
            compact: compact,
            onPressed: _promptNewFolder,
          ),
          IconButton(
            tooltip: 'Settings',
            icon: const Icon(Icons.settings_outlined, semanticLabel: 'Settings'),
            onPressed: () => _openSettings(width),
          ),
        ] else
          PopupMenuButton<_PhoneOverflowAction>(
            tooltip: 'More options',
            popUpAnimationStyle: AnimationStyle.noAnimation,
            icon: const Icon(Icons.more_vert, semanticLabel: 'More options'),
            constraints: const BoxConstraints(minWidth: 160),
            onSelected: (action) {
              switch (action) {
                case _PhoneOverflowAction.newFolder:
                  unawaited(_promptNewFolder());
                case _PhoneOverflowAction.openFile:
                  unawaited(widget.onOpenFile());
                case _PhoneOverflowAction.settings:
                  unawaited(_openSettings(width));
              }
            },
            itemBuilder: (_) => const [
              PopupMenuItem(
                value: _PhoneOverflowAction.newFolder,
                child: Text('New folder'),
              ),
              PopupMenuItem(
                value: _PhoneOverflowAction.openFile,
                child: Text('Open file'),
              ),
              PopupMenuItem(
                value: _PhoneOverflowAction.settings,
                child: Text('Settings'),
              ),
            ],
          ),
        const SizedBox(width: 4),
      ],
    );
  }

  void _openCommandBar() {
    final width = MediaQuery.sizeOf(context).width;
    final recentPaths = [for (final r in _recent) r.path];
    unawaited(showCommandBar(
      context: context,
      items: [
        CommandItem(kind: CommandKind.command, label: 'New canvas', keywords: const ['create'],
          detail: widget.settings.setupDefaults.shortSummary(), run: () => unawaited(_createCanvas())),
        CommandItem(kind: CommandKind.command, label: 'New canvas setup', keywords: const ['paper', 'setup'],
          run: () => unawaited(_createCanvas(setup: true))),
        CommandItem(kind: CommandKind.command, label: 'New folder', keywords: const ['folder'],
          run: () => unawaited(_promptNewFolder())),
        CommandItem(kind: CommandKind.command, label: 'Open file', keywords: const ['import'],
          run: () => unawaited(widget.onOpenFile())),
        CommandItem(kind: CommandKind.command, label: 'Trash', keywords: const ['deleted'],
          run: () => unawaited(_openTrash())),
        CommandItem(kind: CommandKind.command, label: 'Settings', keywords: const ['preferences', 'theme'],
          run: () => unawaited(_openSettings(width))),
      ],
      search: (query) async {
        final matches = await CanvasFolder.search(widget.rootPath, widget.rootPath, query, searchAll: true);
        return [
          for (final m in matches)
            CommandItem(
              kind: m.isFolder ? CommandKind.folder : CommandKind.canvas,
              label: m.isFolder ? m.name : CanvasFolder.stripCanvasExtension(m.name),
              detail: m.relativeParent.isEmpty ? null : m.relativeParent,
              recencyIndex: recentPaths.contains(m.path) ? recentPaths.indexOf(m.path) : null,
              run: () {
                if (m.isFolder) {
                  unawaited(_openFolder(m.path));
                } else {
                  final entry = FolderEntry(name: m.name, path: m.path, kind: FolderEntryKind.canvas, modified: m.modified);
                  unawaited(_openCanvasOrShowInfo(entry, _previewByPath[m.path]));
                }
              },
            ),
        ];
      },
    ));
  }

  Future<void> _openSettings(double width) async {
    await showSettingsSheet(
      context: context,
      initialSettings: widget.settings,
      viewportWidth: width,
      onSettingsChanged: widget.onSettingsChanged,
      onPickFolder: widget.onPickFolder,
      updates: widget.updates,
    );
    if (mounted) _showUpdateNotice();
  }
}

enum _PhoneOverflowAction { newFolder, openFile, settings }

class _HeaderAction extends StatelessWidget {
  const _HeaderAction({
    required this.icon,
    required this.label,
    required this.compact,
    required this.onPressed,
    this.semanticLabel,
    this.badgeCount = 0,
  });

  final IconData icon;
  final String label;
  final String? semanticLabel;
  final int badgeCount;
  final bool compact;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    final effectiveSemantic = semanticLabel ?? label;
    if (compact) {
      final iconWidget = Icon(icon, semanticLabel: effectiveSemantic);
      return IconButton(
        tooltip: label,
        icon: badgeCount > 0
            ? Badge.count(count: badgeCount, child: iconWidget)
            : iconWidget,
        onPressed: onPressed,
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 2),
      child: Semantics(
        button: true,
        label: effectiveSemantic,
        child: Tooltip(
          message: label,
          child: TextButton.icon(
            onPressed: onPressed,
            style: TextButton.styleFrom(
              foregroundColor: BrandTokens.of(context).ink,
              minimumSize: const Size(48, 48),
            ),
            icon: Icon(icon, size: 18),
            label: badgeCount > 0 ? Text('$label ($badgeCount)') : Text(label),
          ),
        ),
      ),
    );
  }
}

class _SplitCreateFab extends StatelessWidget {
  const _SplitCreateFab({
    required this.summary,
    required this.disabled,
    required this.onQuickCreate,
    required this.onSetup,
  });

  final String summary;
  final bool disabled;
  final VoidCallback onQuickCreate;
  final VoidCallback onSetup;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: BrandTokens.of(context).ink,
      elevation: 4,
      shape: const StadiumBorder(),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: math.max(0.0, MediaQuery.sizeOf(context).width - 32),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Tooltip(
                message: 'New canvas',
                child: Semantics(
                  button: true,
                  label: 'New canvas',
                  excludeSemantics: true,
                  child: InkWell(
                    onTap: disabled ? null : onQuickCreate,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 52, minWidth: 112),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 6, 12, 6),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.add, color: BrandTokens.of(context).onInk, size: 20),
                            const SizedBox(width: 8),
                            Flexible(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    'New canvas',
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: BrandTokens.of(context).onInk,
                                      fontSize: 14,
                                      fontWeight: FontWeight.w600,
                                      height: 1.15,
                                    ),
                                  ),
                                  Text(
                                    summary,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      color: BrandTokens.of(context).onInk.withValues(alpha: 0.9),
                                      fontSize: 11,
                                      height: 1.15,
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
            Container(width: 1, height: 30, color: BrandTokens.of(context).onInk.withValues(alpha: 0.28)),
            Tooltip(
              message: 'New canvas setup',
              child: Semantics(
                button: true,
                label: 'New canvas setup',
                excludeSemantics: true,
                child: InkWell(
                  key: const ValueKey('new-canvas-setup-button'),
                  onTap: disabled ? null : onSetup,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minWidth: 68, minHeight: 52),
                    child: Padding(
                      padding: EdgeInsets.symmetric(horizontal: 12),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            'Paper…',
                            style: TextStyle(
                              color: BrandTokens.of(context).onInk,
                              fontSize: 13,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          SizedBox(width: 2),
                          Icon(Icons.chevron_right, color: BrandTokens.of(context).onInk, size: 18),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
