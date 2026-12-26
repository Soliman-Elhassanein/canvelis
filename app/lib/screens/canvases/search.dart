part of '../canvases.dart';

extension _Search on _CanvasesScreenState {
  PreferredSizeWidget _buildSearchAppBar() {
    return AppBar(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      foregroundColor: BrandTokens.of(context).ink,
      elevation: 0,
      scrolledUnderElevation: 1,
      leading: IconButton(
        tooltip: 'Close search',
        icon: const Icon(Icons.arrow_back, semanticLabel: 'Close search'),
        onPressed: _exitSearch,
      ),
      title: TextField(
        controller: _searchController,
        focusNode: _searchFocusNode,
        autofocus: true,
        textInputAction: TextInputAction.search,
        decoration: const InputDecoration(
          hintText: 'Search canvases and folders',
          border: InputBorder.none,
          isDense: true,
        ),
        onChanged: (_) => unawaited(_runSearch()),
        onSubmitted: (_) => unawaited(_runSearch()),
      ),
      actions: [
        if (_searchController.text.isNotEmpty)
          IconButton(
            tooltip: 'Clear search',
            icon: const Icon(Icons.close, semanticLabel: 'Clear search'),
            onPressed: () {
              _searchController.clear();
              unawaited(_runSearch());
              _searchFocusNode.requestFocus();
            },
          ),
        const SizedBox(width: 4),
      ],
    );
  }

  Widget _buildSearchScopeBar(bool inSubfolder, String currentLabel) {
    final scopeText = !inSubfolder || _searchAll
        ? 'Searching all canvases and folders'
        : 'Searching in $currentLabel';

    return Container(
      width: double.infinity,
      color: BrandTokens.of(context).desk,
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 2),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    scopeText,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(fontSize: 13, color: BrandTokens.of(context).graphite),
                  ),
                ),
                if (inSubfolder)
                  Semantics(
                    toggled: _searchAll,
                    label: 'Search all folders',
                    child: Tooltip(
                      message: 'Search all folders',
                      child: InkWell(
                        onTap: () => _setSearchScope(!_searchAll),
                        borderRadius: BorderRadius.circular(8),
                        child: ConstrainedBox(
                          constraints: const BoxConstraints(minHeight: 48),
                          child: Row(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const SizedBox(width: 8),
                              Text(
                                'Search all',
                                style: TextStyle(
                                  fontSize: 14,
                                  fontWeight: FontWeight.w500,
                                  color: BrandTokens.of(context).ink,
                                ),
                              ),
                              const SizedBox(width: 6),
                              Switch(
                                value: _searchAll,
                                onChanged: _setSearchScope,
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  )
                else
                  const SizedBox(height: 44),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildSearchBody(String currentLabel, bool inSubfolder) {
    final emptyQuery = _searchController.text.trim().isEmpty;
    if (!emptyQuery && _searchLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (emptyQuery || _searchResults.isEmpty) {
      final local = inSubfolder && !_searchAll;
      final heading = emptyQuery
          ? (local ? 'Search inside $currentLabel' : 'Search canvases and folders')
          : (local ? 'No matches in $currentLabel' : 'No matching canvases or folders');
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(emptyQuery ? Icons.search : Icons.search_off, size: 40, color: BrandTokens.of(context).graphite),
              const SizedBox(height: 12),
              Text(
                heading,
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: BrandTokens.of(context).ink,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                emptyQuery
                    ? 'Type part of a folder or canvas name. Items in Trash are not shown.'
                    : 'Check the spelling or clear search to return.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: BrandTokens.of(context).graphite),
              ),
              if (!emptyQuery && local) ...[
                const SizedBox(height: 14),
                OutlinedButton(
                  onPressed: () => _setSearchScope(true),
                  style: OutlinedButton.styleFrom(
                    minimumSize: const Size(96, 48),
                  ),
                  child: const Text('Search all folders'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: _searchResults.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final match = _searchResults[index];
        final entry = FolderEntry(
          name: match.name,
          path: match.path,
          kind: match.isFolder ? FolderEntryKind.folder : FolderEntryKind.canvas,
          modified: match.modified,
        );
        if (match.isFolder) {
          return _FolderRow(
            entry: entry,
            locationSubtitle: match.locationLabel,
            onOpen: () {
              _exitSearch();
              unawaited(_openFolder(entry.path));
            },
            onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
          );
        }
        final preview = _previewByPath[entry.path];
        return _CanvasRow(
          entry: entry,
          preview: preview,
          locationSubtitle: match.locationLabel,
          onTap: () => unawaited(_openCanvasOrShowInfo(entry, preview)),
          onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
        );
      },
    );
  }
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.entry,
    required this.onOpen,
    required this.onMenuAction,
    required this.locationSubtitle,
  });

  final FolderEntry entry;
  final VoidCallback onOpen;
  final ValueChanged<_EntryMenuAction> onMenuAction;
  final String locationSubtitle;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        color: BrandTokens.of(context).desk,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: BrandTokens.of(context).line),
        ),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                label: 'Folder ${entry.name}, $locationSubtitle',
                child: Tooltip(
                  message: 'Open folder ${entry.name}',
                  child: InkWell(
                    onTap: onOpen,
                    borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 56),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(14, 10, 8, 10),
                        child: Row(
                          children: [
                            Icon(Icons.folder_outlined, color: BrandTokens.of(context).ink, size: 24),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    entry.name,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                      color: BrandTokens.of(context).ink,
                                    ),
                                  ),
                                  const SizedBox(height: 2),
                                  Text(
                                    locationSubtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      color: BrandTokens.of(context).graphite,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                            Icon(Icons.chevron_right, color: BrandTokens.of(context).graphite),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _EntryPopupMenu(
                title: entry.name,
                renameLabel: 'Rename folder',
                showOpen: true,
                onSelected: onMenuAction,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _CanvasRow extends StatelessWidget {
  const _CanvasRow({
    required this.entry,
    required this.preview,
    required this.onTap,
    required this.onMenuAction,
    required this.locationSubtitle,
  });

  final FolderEntry entry;
  final PreviewResult? preview;
  final VoidCallback onTap;
  final ValueChanged<_EntryMenuAction> onMenuAction;
  final String locationSubtitle;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final title = CanvasFolder.stripCanvasExtension(entry.name);
    final state = CanvasFileState.of(entry.kind, preview?.status);
    final subtitle = '$locationSubtitle · ${state.subtitle(entry.modified)}';

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        color: t.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: state.isError ? t.danger : t.line,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                label: 'Canvas $title, $subtitle',
                child: Tooltip(
                  message: 'Open $title',
                  child: InkWell(
                    onTap: onTap,
                    borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(minHeight: 84),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                        child: Row(
                          children: [
                            CanvasPreviewTile(kind: entry.kind, preview: preview),
                            const SizedBox(width: 14),
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Text(
                                    title,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                      color: t.ink,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: state.isError ? FontWeight.w600 : FontWeight.w400,
                                      color: state.color(t),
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
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: _EntryPopupMenu(
                title: title,
                renameLabel: 'Rename canvas',
                showOpen: state.canOpen,
                onSelected: onMenuAction,
              ),
            ),
          ],
        ),
      ),
    );
  }
}
