part of '../canvases.dart';

extension _Search on _CanvasesScreenState {
  PreferredSizeWidget _buildSearchAppBar() {
    return AppBar(
      flexibleSpace: DesktopWindow.dragArea(context),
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
      title: Focus(
        onKeyEvent: _searchKey,
        child: TextField(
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
          onSubmitted: (_) {
            if (_searchResults.isNotEmpty) _openHit(_searchResults[_selectedHit]);
          },
        ),
      ),
      actions: [
        SearchFilters(excluded: _excluded, change: _filters),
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
        if (DesktopWindow.present(context)) const DesktopWindowButtons(),
        const SizedBox(width: 4),
      ],
    );
  }

  Widget _buildSearchScopeBar(bool inSubfolder, String currentLabel) {
    final scopeText = !inSubfolder || _searchAll ? 'Searching all canvases and folders' : 'Searching in $currentLabel';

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
                              CompactSwitch(value: _searchAll, onChanged: _setSearchScope),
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
          : (local ? 'No matches in $currentLabel' : 'No matches');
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
                style: TextStyle(fontSize: 17, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
              ),
              const SizedBox(height: 6),
              Text(
                emptyQuery
                    ? 'Search names, bookmarks, text boxes, pages and PDFs. Items in Trash are hidden.'
                    : 'Check the spelling or clear search to return.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: BrandTokens.of(context).graphite),
              ),
              if (!emptyQuery && local) ...[
                const SizedBox(height: 14),
                OutlinedButton(
                  onPressed: () => _setSearchScope(true),
                  style: OutlinedButton.styleFrom(minimumSize: const Size(96, 48)),
                  child: const Text('Search all folders'),
                ),
              ],
            ],
          ),
        ),
      );
    }

    return ListView.builder(
      controller: _scrollHits,
      itemCount: _searchResults.length,
      itemExtent: 76,
      itemBuilder: (context, index) => LibraryRow(
        hit: _searchResults[index],
        selected: index == _selectedHit,
        open: () => _openHit(_searchResults[index]),
      ),
    );
  }
}
