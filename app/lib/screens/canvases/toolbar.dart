part of '../canvases.dart';

extension _Toolbar on _CanvasesScreenState {
  PreferredSizeWidget _buildBrowseAppBar(double width, String? parent) {
    final t = BrandTokens.of(context);
    final desktop = DesktopWindow.present(context);
    final available = width - (desktop ? DesktopWindowButtons.width : 0);
    final phone = available < 600;
    final inset = phone ? 12.0 : (width * .033).clamp(16.0, 52.0);
    final shortcut = AppShortcuts.effective(AppShortcuts.search, widget.settings.shortcutOverrides);
    final apple = [TargetPlatform.macOS, TargetPlatform.iOS].contains(Theme.of(context).platform);
    final keys = AppShortcuts.display(shortcut, apple: apple).firstOrNull;
    final search = Tooltip(
      message: 'Search',
      child: Material(
        color: t.desk,
        borderRadius: BorderRadius.circular(14),
        child: InkWell(
          onTap: _enterSearch,
          borderRadius: BorderRadius.circular(14),
          child: SizedBox(height: 42, child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 13),
            child: Row(children: [
              Icon(Icons.search, color: t.graphite, size: 20),
              const SizedBox(width: 10),
              Expanded(child: Text('Search canvases and folders', maxLines: 1, overflow: TextOverflow.ellipsis,
                style: TextStyle(color: t.graphite, fontSize: 14))),
              if (available >= 740 && keys != null) Container(
                decoration: BoxDecoration(color: t.surface, border: Border.all(color: t.line), borderRadius: BorderRadius.circular(6)),
                padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 1),
                child: Text(keys.join('+'), style: TextStyle(fontSize: 12, color: t.graphite)),
              ),
            ]),
          )),
        ),
      ),
    );
    return AppBar(
      toolbarHeight: phone ? 58 : 72,
      flexibleSpace: DesktopWindow.dragArea(context),
      backgroundColor: t.surface,
      surfaceTintColor: Colors.transparent,
      foregroundColor: t.ink,
      elevation: 0,
      automaticallyImplyLeading: false,
      titleSpacing: inset,
      title: Row(children: [
        if (parent != null)
          IconButton(tooltip: 'Back', icon: const Icon(Icons.arrow_back, semanticLabel: 'Back to parent folder'),
            onPressed: () => _openFolder(parent))
        else
          EndlessSheet.header,
        if (available >= 250) ...[
          const SizedBox(width: 10),
          const Flexible(child: FittedBox(fit: BoxFit.scaleDown, child: Wordmark(size: 28))),
        ],
      ]),
      bottom: phone ? PreferredSize(
        preferredSize: const Size.fromHeight(52),
        child: Padding(padding: EdgeInsets.fromLTRB(inset, 0, inset, 10), child: search),
      ) : null,
      actions: [
        if (!phone) ...[
          SizedBox(width: math.min(460, available - 2 * inset - 360), child: search),
          SizedBox(width: math.max(18, (available - 460) / 2 - 192 - inset)),
        ],
        if (available < 820)
          IconButton(tooltip: 'Open file', icon: const Icon(Icons.file_open_outlined), onPressed: widget.onOpenFile)
        else
          Tooltip(message: 'Open file', child: TextButton.icon(
            style: TextButton.styleFrom(foregroundColor: t.ink),
            onPressed: widget.onOpenFile, icon: const Icon(Icons.file_open_outlined, size: 18), label: const Text('Open file'),
          )),
        SizedBox(height: 22, child: VerticalDivider(width: 16, color: t.line)),
        IconButton(tooltip: 'Settings', icon: const Icon(Icons.settings_outlined, semanticLabel: 'Settings'),
          onPressed: () => _openSettings(width)),
        if (desktop) const DesktopWindowButtons(),
        SizedBox(width: desktop ? 4 : inset),
      ],
    );
  }

  void _openCommandBar() {
    final width = MediaQuery.sizeOf(context).width;
    final library = LibrarySearch(widget.rootPath);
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
          run: () => _switchTab(_LibraryTab.trash)),
        CommandItem(kind: CommandKind.command, label: 'Settings', keywords: const ['preferences', 'theme'],
          run: () => unawaited(_openSettings(width))),
      ],
      search: (query, kinds, wanted) => library.query(query, include: kinds, wanted: wanted),
      excluded: _excluded,
      change: _filters,
      open: _openHit,
    ));
  }

  Future<void> _openSettings(double width) async {
    await showSettingsSheet(
      context: context,
      initialSettings: widget.settings,
      viewportWidth: width,
      onSettingsChanged: widget.onSettingsChanged,
      onPickFolder: widget.onPickFolder,
      pickImagePath: widget.pickImagePath,
      updates: widget.updates,
    );
    if (mounted) _showUpdateNotice();
  }
}

class _CreateButton extends StatelessWidget {
  const _CreateButton({required this.create, required this.setup});

  final VoidCallback? create;
  final VoidCallback? setup;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(
      color: t.actionFill,
      borderRadius: BorderRadius.circular(12),
      clipBehavior: Clip.antiAlias,
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Tooltip(message: 'New canvas', child: InkWell(
          onTap: create, overlayColor: t.actionOverlay,
          child: Padding(padding: const EdgeInsets.symmetric(horizontal: 14),
            child: SizedBox(height: 48, child: Row(mainAxisSize: MainAxisSize.min, children: [
              Icon(Icons.add, color: t.onAction, size: 19),
              const SizedBox(width: 7),
              Text('New canvas', style: TextStyle(color: t.onAction, fontSize: 14, fontWeight: FontWeight.w600)),
            ]))),
        )),
        Container(width: 1, height: 48, color: t.onAction.withValues(alpha: .3)),
        IconButton(
          key: const ValueKey('new-canvas-setup-button'),
          tooltip: 'New canvas setup',
          color: t.onAction,
          constraints: const BoxConstraints.tightFor(width: 48, height: 48),
          icon: const Icon(Icons.keyboard_arrow_down, size: 20),
          onPressed: setup,
        ),
      ]),
    );
  }
}
