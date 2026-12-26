import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import '../library_paths.dart';
import '../previews.dart';
import '../keyboard_shortcuts.dart';
import '../settings.dart';
import '../src/rust/api.dart' show RenameFileOut, RenameStatus;
import '../trash_store.dart';
import '../updates/app_updates.dart';
import '../updates/update_platform.dart';
import '../updates/update_service.dart';
import 'canvases/breadcrumbs.dart';
import 'canvases/preview.dart';
import 'command_bar.dart';
import 'folder_picker.dart';
import 'settings_sheet.dart';
import 'trash.dart';
import '../theme/brand.dart';
import '../theme/endless_sheet.dart';
import '../theme/wordmark.dart';

export 'canvases/breadcrumbs.dart' show CanvasBreadcrumbBar;
export 'canvases/preview.dart' show CanvasPreviewTile;

part 'canvases/desk.dart';
part 'canvases/entry_actions.dart';
part 'canvases/search.dart';
part 'canvases/toolbar.dart';

class CanvasesScreen extends StatefulWidget {
  const CanvasesScreen({
    super.key,
    required this.rootPath,
    required this.settings,
    required this.onOpenCanvas,
    required this.onNewCanvas,
    this.onSetupNewCanvas,
    required this.onOpenFile,
    required this.onSettingsChanged,
    required this.onPickFolder,
    required this.onRootMissing,
    this.updates,
    this.previewCache,
    this.trashStore,
    this.initialFolder,
    this.refreshToken = 0,
  });

  final String rootPath;
  final DeviceSettings settings;
  final Future<void> Function(String path, {Rect? origin}) onOpenCanvas;
  final Future<void> Function(String folderPath) onNewCanvas;
  final Future<void> Function(String folderPath)? onSetupNewCanvas;
  final Future<void> Function() onOpenFile;
  final Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged;
  final Future<String?> Function() onPickFolder;
  final VoidCallback onRootMissing;
  final AppUpdates? updates;
  final PreviewCache? previewCache;
  final TrashStore? trashStore;
  final String? initialFolder;
  final int refreshToken;

  @override
  State<CanvasesScreen> createState() => _CanvasesScreenState();
}

class _CanvasesScreenState extends State<CanvasesScreen> {
  final _deskFocus = FocusScopeNode(debugLabel: 'desk');
  late final PreviewCache _previews = widget.previewCache ?? PreviewCache();
  late final TrashStore _trash = widget.trashStore ?? TrashStore();
  late String _currentPath = widget.initialFolder ?? widget.rootPath;

  List<FolderEntry> _entries = const [];
  List<FolderEntry> _recent = const [];
  final Map<String, PreviewResult> _previewByPath = {};
  bool _loading = true;
  bool _busyAction = false;
  int _generation = 0;
  int _trashCount = 0;
  bool _pdfsTidied = false;

  bool _searching = false;
  bool _searchAll = false;
  bool _searchLoading = false;
  List<SearchMatch> _searchResults = const [];
  int _searchGeneration = 0;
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
    _searchController.dispose();
    _searchFocusNode.dispose();
    _deskFocus.dispose();
    super.dispose();
  }

  @override
  void didUpdateWidget(CanvasesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rootPath != widget.rootPath) {
      _currentPath = widget.rootPath;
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

  void _showMessage(String message) {
    ScaffoldMessenger.maybeOf(context)
      ?..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _loadCurrentFolder({bool showSpinner = false}) async {
    final gen = ++_generation;
    if (mounted && (showSpinner || _entries.isEmpty)) {
      setState(() => _loading = true);
    }

    if (!Directory(widget.rootPath).existsSync()) {
      if (mounted && gen == _generation) widget.onRootMissing();
      return;
    }
    if (!Directory(_currentPath).existsSync()) {
      _currentPath = widget.rootPath;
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
      await _trash.trashUnusedPdfs(widget.rootPath);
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

  Future<void> _loadPreviews(Iterable<String> canvasPaths, int gen, {bool searchMode = false}) async {
    for (final path in canvasPaths) {
      if (!mounted) return;
      if (searchMode ? !_searching : gen != _generation) return;
      final title = CanvasFolder.titleFromPath(path);
      final result = await _previews.getPreview(
        path,
        overlap: widget.settings.highlighterOverlap,
        title: title,
      );
      if (!mounted) return;
      if (searchMode ? (!_searching || gen != _searchGeneration) : gen != _generation) return;
      setState(() => _previewByPath[path] = result);
    }
  }

  Future<void> _openFolder(String path) async {
    _currentPath = path;
    await _loadCurrentFolder(showSpinner: true);
  }

  void _setBusy(bool busy) {
    if (mounted) setState(() => _busyAction = busy);
  }

  void _showUpdateNotice() {
    final updates = widget.updates;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (updates == null || messenger == null || ModalRoute.of(context)?.isCurrent != true) return;
    final version = updates.takeUpdatedVersion();
    if (version != null) {
      messenger.showSnackBar(SnackBar(
        key: const Key('update-done-note'),
        content: Text('Updated to $version'),
        action: SnackBarAction(
          label: "What's new",
          onPressed: () => openUpdateTarget(releaseNotes(version).toString()),
        ),
      ));
    }
    final status = updates.status.value;
    if (status is UpdateAvailable && updates.takeAvailabilityNotice(status)) {
      messenger.showSnackBar(SnackBar(
        key: const Key('update-available-note'),
        content: Text('Canvelis ${status.version} is available'),
        action: SnackBarAction(
          label: 'Update',
          onPressed: () => updates.installAvailable(),
        ),
      ));
    }
  }

  void _enterSearch() {
    if (_searching) {
      _searchFocusNode.requestFocus();
      return;
    }
    setState(() {
      _searching = true;
      _searchAll = false;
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
    if (mounted) setState(() => _searchLoading = true);
    try {
      final results = await CanvasFolder.search(
        widget.rootPath,
        _currentPath,
        query,
        searchAll: _searchAll,
      );
      if (!mounted || gen != _searchGeneration || !_searching) return;
      setState(() {
        _searchResults = results;
        _searchLoading = false;
      });
      unawaited(_loadPreviews(
        results.where((m) => !m.isFolder).map((m) => m.path),
        gen,
        searchMode: true,
      ));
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
              : _buildBrowseAppBar(width, parent, currentLabel),
          body: SafeArea(
            top: false,
            child: Column(
              children: [
                Divider(height: 1, color: BrandTokens.of(context).line),
                if (_searching)
                  _buildSearchScopeBar(parent != null, currentLabel)
                else
                  CanvasBreadcrumbBar(
                    breadcrumbs: breadcrumbs,
                    onTapBreadcrumb: _openFolder,
                  ),
                Divider(height: 1, color: BrandTokens.of(context).line),
                Expanded(
                  child: Center(
                    child: ConstrainedBox(
                      constraints: BoxConstraints(maxWidth: _searching ? 960 : 1600),
                      child: _searching ? _buildSearchBody(currentLabel, parent != null) : _buildBody(),
                    ),
                  ),
                ),
              ],
            ),
          ),
          floatingActionButton: _searching
              ? null
              : _SplitCreateFab(
                  summary: widget.settings.setupDefaults.shortSummary(),
                  disabled: _busyAction,
                  onQuickCreate: _createCanvas,
                  onSetup: () => _createCanvas(setup: true),
                ),
        ),
      ),
    );
  }
}
