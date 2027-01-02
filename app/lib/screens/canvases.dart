import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderSliverGrid, RenderSliverPadding;

import '../canvas_folder.dart';
import '../extensions/host.dart';
import '../kit/buttons.dart';
import '../kit/compact_switch.dart';
import '../kit/dialog.dart';
import '../kit/instant_dropdown.dart';
import '../kit/menus.dart';
import '../library_paths.dart';
import '../previews.dart';
import '../keyboard_shortcuts.dart';
import '../settings.dart';
import '../src/rust/api.dart' show RenameFileOut, RenameStatus, PaperPattern, SpaceKind;
import '../trash_store.dart';
import '../updates/app_updates.dart';
import '../updates/update_platform.dart';
import '../updates/update_service.dart';
import 'canvas_toast.dart';
import 'desktop_window.dart';
import 'canvases/breadcrumbs.dart';
import 'canvases/preview.dart';
import 'command_bar.dart';
import 'library_results.dart';
import 'package:flutter/services.dart';
import 'folder_picker.dart';
import 'settings_sheet.dart';
import '../theme/brand.dart';
import '../theme/endless_sheet.dart';
import '../theme/wordmark.dart';

export 'canvases/breadcrumbs.dart' show CanvasBreadcrumbBar;
export 'canvases/preview.dart' show CanvasPreviewTile;

part 'canvases/desk.dart';
part 'trash.dart';
part 'canvases/paper_shortcuts.dart';
part 'canvases/entry_actions.dart';
part 'canvases/search.dart';
part 'canvases/toolbar.dart';

enum _LibraryTab { all, recent, trash }

class CanvasesScreen extends StatefulWidget {
  const CanvasesScreen({
    super.key,
    required this.rootPath,
    required this.settings,
    required this.onOpenCanvas,
    this.onHit,
    required this.onNewCanvas,
    this.onSetupNewCanvas,
    this.onPaperShortcut,
    required this.onOpenFile,
    required this.onSettingsChanged,
    required this.onPickFolder,
    this.extensions,
    this.pickImagePath,
    required this.onRootMissing,
    this.updates,
    this.toasts,
    this.previewCache,
    this.trashStore,
    this.initialFolder,
    this.refreshToken = 0,
  });

  final ValueChanged<LibraryHit>? onHit;
  final String rootPath;
  final DeviceSettings settings;
  final Future<void> Function(String path, {Rect? origin}) onOpenCanvas;
  final Future<void> Function(String folderPath) onNewCanvas;
  final Future<void> Function(String folderPath)? onSetupNewCanvas;
  final Future<void> Function(String folderPath, CanvasSetupDefaults paper)? onPaperShortcut;
  final Future<void> Function() onOpenFile;
  final Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged;
  final ExtensionHost? extensions;
  final Future<String?> Function() onPickFolder;
  final Future<String?> Function()? pickImagePath;
  final VoidCallback onRootMissing;
  final AppUpdates? updates;
  final CanvasToasts? toasts;
  final PreviewCache? previewCache;
  final TrashStore? trashStore;
  final String? initialFolder;
  final int refreshToken;

  @override
  State<CanvasesScreen> createState() => _CanvasesScreenState();
}

class _CanvasesScreenState extends State<CanvasesScreen> {
  late final _toasts = widget.toasts ?? CanvasToasts();
  final _deskFocus = FocusScopeNode(debugLabel: 'desk');
  late final PreviewCache _previews = widget.previewCache ?? PreviewCache();
  late final TrashStore _trash = widget.trashStore ?? TrashStore();
  late String _currentPath = widget.initialFolder ?? widget.rootPath;

  List<FolderEntry> _entries = const [];
  List<FolderEntry> _recent = const [];
  final _listing = DeskListing();
  final Map<String, PreviewResult> _previewByPath = {};
  static const _maxVisiblePreviewsInARow = 8;
  final _cardsKey = GlobalKey();
  List<FolderEntry> _shownCanvases = const [];
  bool _loading = true;
  bool _listView = false;
  bool _byName = false;
  _LibraryTab _tab = _LibraryTab.all;
  List<TrashItem> _trashed = const [];
  bool _busyAction = false;
  int _generation = 0;
  int _trashCount = 0;
  bool _pdfsTidied = false;

  bool _searching = false;
  bool _searchAll = true;
  bool _searchLoading = false;
  List<LibraryHit> _searchResults = const [];
  int _selectedHit = 0;
  late Set<String> _excluded = widget.settings.excludedSearchKinds;
  final _scrollHits = ScrollController();
  int _searchGeneration = 0;
  LibrarySearch? _library;
  final TextEditingController _searchController = TextEditingController();
  final FocusNode _searchFocusNode = FocusNode();

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _deskFocus.requestFocus();
      scheduleMicrotask(() {
        if (mounted) _showUpdateNotice();
      });
    });
    widget.updates?.status.addListener(_showUpdateNotice);
    unawaited(_loadCurrentFolder(showSpinner: true));
  }

  @override
  void dispose() {
    widget.updates?.status.removeListener(_showUpdateNotice);
    _library?.dispose();
    _scrollHits.dispose();
    _searchController.dispose();
    _searchFocusNode.dispose();
    _deskFocus.dispose();
    if (widget.toasts == null) _toasts.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(CanvasesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rootPath != widget.rootPath) {
      _tab = _LibraryTab.all;
      _currentPath = widget.rootPath;
      _library?.dispose();
      _library = null;
      _searching = false;
      _searchController.clear();
      _searchResults = const [];
      _previewByPath.clear();
      unawaited(_loadCurrentFolder(showSpinner: true));
    } else if (oldWidget.refreshToken != widget.refreshToken) {
      unawaited(_loadCurrentFolder());
    }
  }

  void _evictPreviewsUnder(String targetPath) {
    _previewByPath.removeWhere(
      (key, _) => key == targetPath || LibraryPaths.isInsideOrSame(targetPath, key),
    );
  }

  void _showMessage(String message) => _toasts.show(message);

  Future<void> _loadCurrentFolder({bool showSpinner = false}) async {
    final gen = ++_generation;
    if (mounted && (showSpinner || (_tab == _LibraryTab.trash ? _trashed.isEmpty : _entries.isEmpty))) {
      setState(() => _loading = true);
    }

    if (!Directory(widget.rootPath).existsSync()) {
      if (mounted && gen == _generation) widget.onRootMissing();
      return;
    }
    if (!Directory(_currentPath).existsSync()) {
      _tab = _LibraryTab.all;
      _currentPath = widget.rootPath;
    }

    if (_tab == _LibraryTab.trash) {
      try {
        final items = await _trash.list(widget.rootPath);
        if (!mounted || gen != _generation) return;
        setState(() {
          _trashed = items;
          _trashCount = items.length;
          _loading = false;
        });
        unawaited(_loadPreviews(items.where((item) => item.kind == TrashItemKind.canvas).map((item) => item.payloadPath), gen));
      } catch (error) {
        if (!mounted || gen != _generation) return;
        setState(() {
          _trashed = const [];
          _loading = false;
        });
        _showMessage("Couldn't read Trash: $error");
      }
      return;
    }
    try {
      final entries = await CanvasFolder.list(widget.rootPath, _currentPath);
      final recent = await _loadRecent();
      if (!mounted || gen != _generation) return;
      setState(() {
        _entries = entries;
        _recent = recent;
        _loading = false;
      });
      unawaited(_loadPreviews([
        ...entries.where((e) => e.kind == FolderEntryKind.canvas).map((e) => e.path),
        for (final r in recent)
          if (!entries.any((e) => LibraryPaths.equals(e.path, r.path))) r.path,
      ], gen));
      unawaited(_refreshTrashCount(gen));
      if (_searching) unawaited(_runSearch());
    } on Exception {
      if (!mounted || gen != _generation) return;
      if (!CanvasFolder.isReadable(widget.rootPath)) {
        widget.onRootMissing();
      } else {
        setState(() {
          _entries = const [];
          _loading = false;
        });
      }
    }
  }

  Future<List<FolderEntry>> _loadRecent() async {
    final out = <FolderEntry>[];
    for (final r in widget.settings.recent) {
      final path = LibraryPaths.joinRelative(widget.rootPath, r.path);
      if (!LibraryPaths.isInsideOrSame(widget.rootPath, path)) continue;
      final stat = await File(path).stat();
      if (stat.type != FileSystemEntityType.file) continue;
      out.add(FolderEntry(
        name: LibraryPaths.basename(path),
        path: path,
        kind: FolderEntryKind.canvas,
        modified: stat.modified,
      ));
    }
    return out;
  }

  Future<void> _tidyPdfs() async {
    try {
      await _trash.trashUnusedMedia(widget.rootPath);
    } catch (error, stack) {
      developer.log('Moving unused PDFs to Trash failed', error: error, stackTrace: stack);
    }
  }

  Future<void> _refreshTrashCount(int gen) async {
    if (!_pdfsTidied) {
      _pdfsTidied = true;
      await _tidyPdfs();
    }
    try {
      final count = await _trash.count(widget.rootPath);
      if (!mounted || gen != _generation) return;
      setState(() => _trashCount = count);
    } catch (_) {}
  }

  Future<void> _loadPreviews(Iterable<String> canvasPaths, int gen) => _previews.runBatch(() async {
    final waiting = canvasPaths.toSet();
    if (waiting.isEmpty) return;
    if (gen != 1 || _byName || _tab != _LibraryTab.all) {
      final cardsLaidOut = Completer<void>();
      WidgetsBinding.instance.addPostFrameCallback((_) => cardsLaidOut.complete());
      await cardsLaidOut.future;
    }
    var visibleInARow = 0;
    while (waiting.isNotEmpty) {
      if (!mounted) return;
      if (gen != _generation) return;
      final visible = visibleInARow < _maxVisiblePreviewsInARow ? _nextVisiblePreview(waiting) : null;
      visibleInARow = visible == null ? 0 : visibleInARow + 1;
      final path = visible ?? waiting.first;
      waiting.remove(path);
      final title = CanvasFolder.titleFromPath(path);
      final result = await _previews.getPreview(
        path,
        overlap: widget.settings.highlighterOverlap,
        title: title,
      );
      if (!mounted) return;
      if (gen != _generation) return;
      setState(() => _previewByPath[path] = result);
    }
  });

  Future<void> _openFolder(String path) async {
    _tab = _LibraryTab.all;
    _currentPath = path;
    await _loadCurrentFolder(showSpinner: true);
  }

  void _switchTab(_LibraryTab next) {
    if (_busyAction || _tab == next) return;
    _toasts.hide();
    final reload = _tab == _LibraryTab.trash || next == _LibraryTab.trash;
    setState(() => _tab = next);
    if (reload) unawaited(_loadCurrentFolder(showSpinner: true));
  }

  void _setView({bool? list, bool? byName}) {
    setState(() {
      _listView = list ?? _listView;
      _byName = byName ?? _byName;
    });
  }

  void _setBusy(bool busy) {
    if (mounted) setState(() => _busyAction = busy);
  }

  void _showUpdateNotice() {
    final updates = widget.updates;
    if (updates == null) return;
    final version = updates.takeUpdatedVersion();
    if (version != null) {
      _toasts.show(
        'Updated to $version',
        persistent: true,
        enqueue: true,
        actionLabel: "What's new",
        onAction: () => openUpdateTarget(releaseNotes(version).toString()),
      );
    }
    final status = updates.status.value;
    if (status is UpdateAvailable && updates.takeAvailabilityNotice(status)) {
      _toasts.show(
        'Canvelis ${status.version} is available',
        persistent: true,
        enqueue: true,
        actionLabel: 'Update',
        onAction: () => updates.installAvailable(),
      );
    }
  }

  Stream<List<LibraryHit>> _query(String query, Set<SearchKind> kinds, bool Function() wanted) =>
      _library!.query(query, scope: _searchAll ? null : _currentPath, include: kinds, wanted: wanted);

  void _filters(Set<String> excluded) {
    setState(() => _excluded = excluded);
    unawaited(widget.onSettingsChanged(widget.settings.copyWith(excludedSearchKinds: excluded)));
    if (_searching) unawaited(_runSearch());
  }

  void _openHit(LibraryHit hit) {
    _exitSearch();
    if (hit.entry.isFolder) {
      unawaited(_openFolder(hit.entry.path));
    } else if (widget.onHit != null) {
      widget.onHit!(hit);
    } else {
      unawaited(widget.onOpenCanvas(hit.entry.path));
    }
  }

  KeyEventResult _searchKey(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent || _searchResults.isEmpty) return KeyEventResult.ignored;
    final delta = switch (event.logicalKey) {
      LogicalKeyboardKey.arrowDown => 1,
      LogicalKeyboardKey.arrowUp => -1,
      _ => 0,
    };
    if (delta == 0) return KeyEventResult.ignored;
    setState(() => _selectedHit = (_selectedHit + delta) % _searchResults.length);
    if (_scrollHits.hasClients) {
      _scrollHits.jumpTo((_selectedHit * 76.0).clamp(0.0, _scrollHits.position.maxScrollExtent));
    }
    return KeyEventResult.handled;
  }

  void _enterSearch() {
    if (_searching) {
      _searchFocusNode.requestFocus();
      return;
    }
    setState(() {
      _library = LibrarySearch(widget.rootPath);
      _searching = true;
      _searchAll = true;
      _searchResults = const [];
      _searchLoading = false;
      _searchController.clear();
    });
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && _searching) _searchFocusNode.requestFocus();
    });
  }

  void _exitSearch() {
    if (!_searching) return;
    setState(() {
      _library?.dispose();
      _library = null;
      _searching = false;
      _searchController.clear();
      _searchResults = const [];
      _searchLoading = false;
    });
  }

  void _setSearchScope(bool searchAll) {
    setState(() => _searchAll = searchAll);
    unawaited(_runSearch());
  }

  Future<void> _runSearch() async {
    final gen = ++_searchGeneration;
    final query = _searchController.text;
    if (query.trim().isEmpty) {
      if (mounted) {
        setState(() {
          _searchResults = const [];
          _searchLoading = false;
        });
      }
      return;
    }
    setState(() {
      _searchLoading = true;
      _searchResults = [];
      _selectedHit = 0;
    });
    bool wanted() => mounted && gen == _searchGeneration && _searching;
    try {
      await for (final batch in _query(query, includedKinds(_excluded), wanted)) {
        if (!wanted()) return;
        setState(() {
          _searchResults.addAll(batch);
          _searchLoading = false;
        });
      }
      if (wanted()) setState(() => _searchLoading = false);
    } catch (error) {
      if (!mounted || gen != _searchGeneration) return;
      setState(() {
        _searchResults = const [];
        _searchLoading = false;
      });
      _showMessage("Search failed: $error");
    }
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final parent = CanvasFolder.parentPath(widget.rootPath, _currentPath);
    final breadcrumbs = CanvasFolder.breadcrumbs(widget.rootPath, _currentPath);
    final currentLabel = breadcrumbs.isEmpty ? 'Canvases' : breadcrumbs.last.label;

    Iterable<SingleActivator> keysOf(KeyboardShortcut shortcut) =>
      AppShortcuts.effective(shortcut, widget.settings.shortcutOverrides).keys;
    return CallbackShortcuts(
      bindings: {
        for (final key in keysOf(AppShortcuts.search)) key: _enterSearch,
        for (final key in keysOf(AppShortcuts.commandBar)) key: _openCommandBar,
        if (_searching)
          for (final key in keysOf(AppShortcuts.leaveSearch)) key: _exitSearch,
      },
      child: FocusScope(
        node: _deskFocus,
        autofocus: true,
        child: Scaffold(
          backgroundColor: BrandTokens.of(context).desk,
          appBar: _searching
              ? _buildSearchAppBar()
              : _buildBrowseAppBar(width, parent),
          body: SafeArea(
            top: false,
            child: Column(
              children: [
                Divider(height: 1, color: BrandTokens.of(context).divider),
                if (_searching)
                  _buildSearchScopeBar(parent != null, currentLabel)
                else if (parent != null)
                  CanvasBreadcrumbBar(
                    breadcrumbs: breadcrumbs,
                    onTapBreadcrumb: _openFolder,
                  ),
                if (parent != null || _searching) Divider(height: 1, color: BrandTokens.of(context).divider),
                Expanded(
                  child: PageToastArea(
                    toasts: _toasts,
                    child: Center(
                      child: ConstrainedBox(
                        constraints: BoxConstraints(maxWidth: _searching ? 960 : 1480),
                        child: _searching ? _buildSearchBody(currentLabel, parent != null) : _buildBody(currentLabel),
                      ),
                    ),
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
