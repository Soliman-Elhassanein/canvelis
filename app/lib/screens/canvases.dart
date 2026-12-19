import 'dart:async';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import '../previews.dart';
import '../keyboard_shortcuts.dart';
import '../settings.dart';
import '../src/rust/api.dart' show RenameFileOut, RenameStatus, SpaceKind;
import '../trash_store.dart';
import '../updates/app_updates.dart';
import '../updates/update_platform.dart';
import '../updates/update_service.dart';
import 'command_bar.dart';
import 'folder_picker.dart';
import 'settings_sheet.dart';
import 'trash.dart';
import '../theme/brand.dart';
import '../theme/endless_sheet.dart';
import '../theme/wordmark.dart';

/// Lists folders and canvases inside the chosen canvas folder.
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
  /// Opens a canvas; [origin] is the tapped sheet's place on screen, for the canvas to zoom out of.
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

enum _EntryMenuAction { open, rename, move, copy, delete }

enum _PhoneOverflowAction { newFolder, openFile, settings }

class _CanvasesScreenState extends State<CanvasesScreen> {
  final _deskFocus = FocusScopeNode(debugLabel: 'desk');
  late final PreviewCache _previews = widget.previewCache ?? PreviewCache();
  late final TrashStore _trash = widget.trashStore ?? TrashStore();
  late String _currentPath = widget.initialFolder ?? widget.rootPath;

  List<FolderEntry> _entries = const [];

  /// Recent canvases that still exist, most recent first; refreshed with each folder load.
  List<FolderEntry> _recent = const [];
  final Map<String, PreviewResult> _previewByPath = {};
  bool _loading = true;
  bool _busyAction = false;
  int _generation = 0;
  int _trashCount = 0;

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
    final normalized = CanvasFolder.normalizeDir(targetPath);
    _previewByPath.removeWhere(
      (key, _) => key == targetPath || CanvasFolder.isInsideOrSameDir(normalized, key),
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
        for (final r in recent) if (!entries.any((e) => e.path == r.path)) r.path,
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

  Future<void> _refreshTrashCount([int? gen]) async {
    try {
      final count = await _trash.count(widget.rootPath);
      if (!mounted || (gen != null && gen != _generation)) return;
      setState(() => _trashCount = count);
    } catch (_) {}
  }

  Future<void> _loadPreviews(Iterable<String> canvasPaths, int gen, {bool searchMode = false}) async {
    for (final path in canvasPaths) {
      if (!mounted) return;
      if (searchMode ? !_searching : gen != _generation) return;
      final title = CanvasFolder.stripCanvasExtension(CanvasFolder.basename(path));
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

  Future<void> _createCanvas() async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      await widget.onNewCanvas(_currentPath);
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _setupCanvas() async {
    if (_busyAction) return;
    setState(() => _busyAction = true);
    try {
      await (widget.onSetupNewCanvas ?? widget.onNewCanvas)(_currentPath);
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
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

  Future<void> _promptNewFolder() async {
    final name = await showDialog<String>(
      context: context,
      builder: (ctx) => _NamePromptDialog(
        title: 'New folder',
        initialValue: '',
        hintText: 'Folder name',
        confirmLabel: 'Create',
        onSubmit: (value) async {
          try {
            await CanvasFolder.createFolder(widget.rootPath, _currentPath, value);
            return null;
          } on FormatException catch (error) {
            return error.message;
          } on FileSystemException catch (error) {
            return error.osError?.message ?? error.message;
          } on Exception catch (error) {
            return error.toString();
          }
        },
      ),
    );
    if (name != null && mounted) {
      await _loadCurrentFolder();
    }
  }

  Future<void> _promptRename(FolderEntry entry) async {
    final isFolder = entry.kind == FolderEntryKind.folder;
    final updated = isFolder
        ? await showDialog<String>(
            context: context,
            builder: (ctx) => _NamePromptDialog(
              title: 'Rename folder',
              initialValue: entry.name,
              hintText: 'Folder name',
              confirmLabel: 'Rename',
              onSubmit: (value) async {
                if (value == entry.name) return null;
                try {
                  await CanvasFolder.renameFolder(widget.rootPath, entry.path, value);
                  return null;
                } on FormatException catch (error) {
                  return error.message;
                } on FileSystemException catch (error) {
                  if (error.message.isNotEmpty) return error.message;
                  return error.osError?.message ?? 'Could not rename folder.';
                } catch (error) {
                  return error.toString();
                }
              },
            ),
          )
        : await showRenameCanvasDialog(
            context: context,
            initialName: CanvasFolder.stripCanvasExtension(entry.name),
            onRename: (name) => CanvasFolder.renameCanvas(entry.path, name),
          );
    if (updated != null && mounted) {
      _evictPreviewsUnder(entry.path);
      await _loadCurrentFolder();
    }
  }

  Future<void> _promptMove(FolderEntry entry) async {
    if (_busyAction) return;
    final isFolder = entry.kind == FolderEntryKind.folder;
    final titleName = isFolder ? entry.name : CanvasFolder.stripCanvasExtension(entry.name);
    final parent = CanvasFolder.rawParent(entry.path) ?? _currentPath;
    final dest = await showFolderPickerDialog(
      context: context,
      rootPath: widget.rootPath,
      initialFolderPath: _currentPath,
      title: 'Move "$titleName"',
      confirmLabel: 'Move here',
      isMove: true,
      currentParentPath: parent,
      blockedFolderPath: isFolder ? entry.path : null,
    );
    if (dest == null || !mounted) return;

    setState(() => _busyAction = true);
    try {
      final res = await CanvasFolder.moveEntry(widget.rootPath, entry.path, dest);
      if (!mounted) return;
      if (res.noOp) return;
      _evictPreviewsUnder(entry.path);
      await _loadCurrentFolder();
      if (mounted && res.renamedOnCollision) {
        final shown = isFolder ? res.finalName : CanvasFolder.stripCanvasExtension(res.finalName);
        _showMessage('Moved as "$shown".');
      }
    } on FormatException catch (error) {
      if (mounted) _showMessage(error.message);
    } on FileSystemException catch (error) {
      if (mounted) _showMessage("Couldn't move \"$titleName\": ${error.osError?.message ?? error.message}");
    } catch (error) {
      if (mounted) _showMessage("Couldn't move \"$titleName\": $error");
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _promptCopy(FolderEntry entry) async {
    if (_busyAction) return;
    final isFolder = entry.kind == FolderEntryKind.folder;
    final titleName = isFolder ? entry.name : CanvasFolder.stripCanvasExtension(entry.name);
    final dest = await showFolderPickerDialog(
      context: context,
      rootPath: widget.rootPath,
      initialFolderPath: _currentPath,
      title: 'Copy "$titleName"',
      confirmLabel: 'Copy here',
      isMove: false,
    );
    if (dest == null || !mounted) return;

    setState(() => _busyAction = true);
    try {
      final res = await CanvasFolder.copyEntry(widget.rootPath, entry.path, dest);
      if (!mounted) return;
      await _loadCurrentFolder();
      if (mounted) {
        final shown = isFolder ? res.finalName : CanvasFolder.stripCanvasExtension(res.finalName);
        _showMessage(res.renamedOnCollision ? 'Copied as "$shown".' : 'Copied "$shown".');
      }
    } on FileSystemException catch (error) {
      if (mounted) _showMessage("Couldn't copy \"$titleName\": ${error.osError?.message ?? error.message}");
    } catch (error) {
      if (mounted) _showMessage("Couldn't copy \"$titleName\": $error");
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _deleteToTrash(FolderEntry entry) async {
    if (_busyAction) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    setState(() => _busyAction = true);
    try {
      final trashed = await _trash.moveToTrash(widget.rootPath, entry.path);
      _evictPreviewsUnder(entry.path);
      await _loadCurrentFolder();
      if (!mounted) return;
      messenger
        ?..removeCurrentSnackBar()
        ..showSnackBar(SnackBar(
          behavior: SnackBarBehavior.floating,
          content: Text('Moved "${trashed.displayName}" to Trash'),
          action: SnackBarAction(
            label: 'Undo',
            onPressed: () {
              unawaited(_undoDelete(trashed.id, trashed.displayName));
            },
          ),
        ));
    } catch (error) {
      if (mounted) _showMessage("Couldn't move \"${entry.name}\" to Trash: $error");
    } finally {
      if (mounted) setState(() => _busyAction = false);
    }
  }

  Future<void> _undoDelete(String trashId, String name) async {
    try {
      await _trash.restore(widget.rootPath, trashId);
      if (mounted) await _loadCurrentFolder();
    } catch (error) {
      if (mounted) _showMessage("Couldn't restore \"$name\": $error");
    }
  }

  Future<void> _openTrash() async {
    if (_busyAction) return;
    ScaffoldMessenger.maybeOf(context)?.removeCurrentSnackBar();
    await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(
        builder: (_) => TrashScreen(
          rootPath: widget.rootPath,
          trashStore: _trash,
          previewCache: _previews,
          highlighterOverlap: widget.settings.highlighterOverlap,
        ),
      ),
    );
    if (mounted) {
      await _loadCurrentFolder();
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

  Future<void> _handleEntryMenuAction(FolderEntry entry, _EntryMenuAction action) async {
    switch (action) {
      case _EntryMenuAction.open:
        if (entry.kind == FolderEntryKind.folder) {
          _exitSearch();
          await _openFolder(entry.path);
        } else {
          await _openCanvasOrShowInfo(entry, _previewByPath[entry.path]);
        }
      case _EntryMenuAction.rename:
        await _promptRename(entry);
      case _EntryMenuAction.move:
        await _promptMove(entry);
      case _EntryMenuAction.copy:
        await _promptCopy(entry);
      case _EntryMenuAction.delete:
        await _deleteToTrash(entry);
    }
  }

  Future<void> _openCanvasOrShowInfo(FolderEntry entry, PreviewResult? preview, {Rect? origin}) async {
    ScaffoldMessenger.maybeOf(context)?.removeCurrentSnackBar();
    final status = preview?.status;
    if (entry.kind == FolderEntryKind.canvas &&
        status != PreviewStatus.corrupt &&
        status != PreviewStatus.cantAccess &&
        status != PreviewStatus.newerVersion) {
      await widget.onOpenCanvas(entry.path, origin: origin);
    } else {
      await _showUnreadableInfo(entry, status);
    }
  }

  Future<void> _showUnreadableInfo(FolderEntry entry, PreviewStatus? previewStatus) async {
    final (heading, message) = switch ((entry.kind, previewStatus)) {
      (FolderEntryKind.cantAccess, _) || (_, PreviewStatus.cantAccess) => (
        "Can't access canvas",
        entry.reason ?? 'Canvelis does not have permission to read this file.',
      ),
      (FolderEntryKind.newerVersion, _) || (_, PreviewStatus.newerVersion) => (
        'Made with a newer version',
        'Update Canvelis before opening this canvas. Your file was not modified.',
      ),
      _ => (
        'Corrupt canvas',
        entry.reason ?? 'This .cnvl file could not be read. Your file was not modified.',
      ),
    };
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: BrandTokens.of(ctx).surface,
        surfaceTintColor: Colors.transparent,
        title: Text(heading),
        content: Text(message),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: FilledButton.styleFrom(
              backgroundColor: BrandTokens.of(ctx).ink,
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(80, 48),
            ),
            child: const Text('OK'),
          ),
        ],
      ),
    );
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
                  onSetup: _setupCanvas,
                ),
        ),
      ),
    );
  }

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
              style: IconButton.styleFrom(
                visualDensity: VisualDensity.standard,
                minimumSize: const Size(48, 48),
              ),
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
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
            icon: const Icon(Icons.settings_outlined, semanticLabel: 'Settings'),
            onPressed: () => _openSettings(width),
          ),
        ] else
          PopupMenuButton<_PhoneOverflowAction>(
            tooltip: 'More options',
            popUpAnimationStyle: AnimationStyle.noAnimation,
            color: BrandTokens.of(context).surface,
            surfaceTintColor: Colors.transparent,
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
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

  PreferredSizeWidget _buildSearchAppBar() {
    return AppBar(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      foregroundColor: BrandTokens.of(context).ink,
      elevation: 0,
      scrolledUnderElevation: 1,
      leading: IconButton(
        tooltip: 'Close search',
        style: IconButton.styleFrom(
          visualDensity: VisualDensity.standard,
          minimumSize: const Size(48, 48),
        ),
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
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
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
                        onTap: () {
                          setState(() => _searchAll = !_searchAll);
                          unawaited(_runSearch());
                        },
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
                                onChanged: (val) {
                                  setState(() => _searchAll = val);
                                  unawaited(_runSearch());
                                },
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
    if (_searchController.text.trim().isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.search, size: 40, color: BrandTokens.of(context).graphite),
              const SizedBox(height: 12),
              Text(
                inSubfolder && !_searchAll
                    ? 'Search inside $currentLabel'
                    : 'Search canvases and folders',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: BrandTokens.of(context).ink,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Type part of a folder or canvas name. Items in Trash are not shown.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: BrandTokens.of(context).graphite),
              ),
            ],
          ),
        ),
      );
    }

    if (_searchLoading) {
      return const Center(child: CircularProgressIndicator());
    }

    if (_searchResults.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.search_off, size: 40, color: BrandTokens.of(context).graphite),
              const SizedBox(height: 12),
              Text(
                inSubfolder && !_searchAll
                    ? 'No matches in $currentLabel'
                    : 'No matching canvases or folders',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: BrandTokens.of(context).ink,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                'Check the spelling or clear search to return.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: BrandTokens.of(context).graphite),
              ),
              if (inSubfolder && !_searchAll) ...[
                const SizedBox(height: 14),
                OutlinedButton(
                  onPressed: () {
                    setState(() => _searchAll = true);
                    unawaited(_runSearch());
                  },
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.standard,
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

  void _openCommandBar() {
    final width = MediaQuery.sizeOf(context).width;
    final recentPaths = [for (final r in _recent) r.path];
    unawaited(showCommandBar(
      context: context,
      items: [
        CommandItem(kind: CommandKind.command, label: 'New canvas', keywords: const ['create'],
          detail: widget.settings.setupDefaults.shortSummary(), run: () => unawaited(_createCanvas())),
        CommandItem(kind: CommandKind.command, label: 'New canvas setup', keywords: const ['paper', 'setup'],
          run: () => unawaited(_setupCanvas())),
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

  Future<List<FolderEntry>> _loadRecent() async {
    final out = <FolderEntry>[];
    for (final r in widget.settings.recent) {
      final path = '${widget.rootPath}${Platform.pathSeparator}${r.path}';
      final stat = await File(path).stat();
      if (stat.type != FileSystemEntityType.file) continue;
      out.add(FolderEntry(
        name: CanvasFolder.basename(path),
        path: path,
        kind: FolderEntryKind.canvas,
        modified: stat.modified,
      ));
    }
    return out;
  }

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
                    itemBuilder: (context, index) {
                      final entry = recent[index];
                      final preview = _previewByPath[entry.path];
                      return SizedBox(
                        width: _DeskSheet.recentHeight * _DeskSheet.cellAspect,
                        child: Builder(
                          builder: (context) => _DeskSheet(
                            key: ValueKey('desk-recent-${entry.path}'),
                            entry: entry,
                            preview: preview,
                            onTap: () => _openSheet(context, entry, preview),
                            onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
                          ),
                        ),
                      );
                    },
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
                (context, index) {
                  final entry = canvases[index];
                  final preview = _previewByPath[entry.path];
                  return Builder(
                    builder: (context) => _DeskSheet(
                      key: ValueKey('desk-sheet-${entry.path}'),
                      entry: entry,
                      preview: preview,
                      onTap: () => _openSheet(context, entry, preview),
                      onMenuAction: (action) => unawaited(_handleEntryMenuAction(entry, action)),
                    ),
                  );
                },
              ),
            ),
          ),
        ] else
          const SliverToBoxAdapter(child: SizedBox(height: 112)),
      ],
    );
  }
}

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
        style: IconButton.styleFrom(
          visualDensity: VisualDensity.standard,
          minimumSize: const Size(48, 48),
        ),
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
              visualDensity: VisualDensity.standard,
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

class CanvasBreadcrumbBar extends StatelessWidget {
  const CanvasBreadcrumbBar({
    super.key,
    required this.breadcrumbs,
    required this.onTapBreadcrumb,
    this.constrainedWidth = true,
  });

  final List<Breadcrumb> breadcrumbs;
  final ValueChanged<String> onTapBreadcrumb;
  final bool constrainedWidth;

  @override
  Widget build(BuildContext context) {
    final list = SingleChildScrollView(
      scrollDirection: Axis.horizontal,
      padding: const EdgeInsets.symmetric(horizontal: 12),
      child: Row(
        children: [
          for (var i = 0; i < breadcrumbs.length; i++) ...[
            if (i > 0)
              Icon(Icons.chevron_right, size: 18, color: BrandTokens.of(context).graphite),
            Semantics(
              button: true,
              label: 'Open folder ${breadcrumbs[i].label}',
              child: Tooltip(
                message: 'Open ${breadcrumbs[i].label}',
                child: InkWell(
                  onTap: i == breadcrumbs.length - 1
                      ? null
                      : () => onTapBreadcrumb(breadcrumbs[i].path),
                  borderRadius: BorderRadius.circular(6),
                  child: Container(
                    constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                    padding: const EdgeInsets.symmetric(horizontal: 10),
                    alignment: Alignment.center,
                    child: Text(
                      breadcrumbs[i].label,
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: i == breadcrumbs.length - 1
                            ? FontWeight.w600
                            : FontWeight.w500,
                        color: i == breadcrumbs.length - 1
                            ? BrandTokens.of(context).ink
                            : BrandTokens.of(context).ink,
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ],
        ],
      ),
    );

    return Container(
      width: double.infinity,
      color: BrandTokens.of(context).desk,
      child: constrainedWidth
          ? Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 960),
                child: list,
              ),
            )
          : list,
    );
  }
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.entry,
    required this.onOpen,
    required this.onMenuAction,
    this.locationSubtitle,
  });

  final FolderEntry entry;
  final VoidCallback onOpen;
  final ValueChanged<_EntryMenuAction> onMenuAction;
  final String? locationSubtitle;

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
                label: locationSubtitle == null
                    ? 'Folder ${entry.name}'
                    : 'Folder ${entry.name}, $locationSubtitle',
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
                                  if (locationSubtitle != null) ...[
                                    const SizedBox(height: 2),
                                    Text(
                                      locationSubtitle!,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13,
                                        color: BrandTokens.of(context).graphite,
                                      ),
                                    ),
                                  ],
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
    this.locationSubtitle,
  });

  final FolderEntry entry;
  final PreviewResult? preview;
  final VoidCallback onTap;
  final ValueChanged<_EntryMenuAction> onMenuAction;
  final String? locationSubtitle;

  static String _formatModified(DateTime dt) {
    final local = dt.toLocal();
    final y = local.year.toString().padLeft(4, '0');
    final m = local.month.toString().padLeft(2, '0');
    final d = local.day.toString().padLeft(2, '0');
    final hh = local.hour.toString().padLeft(2, '0');
    final mm = local.minute.toString().padLeft(2, '0');
    return '$y-$m-$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final title = CanvasFolder.stripCanvasExtension(entry.name);
    final status = preview?.status;
    final (baseSubtitle, isError) = switch ((entry.kind, status)) {
      (FolderEntryKind.corrupt, _) || (_, PreviewStatus.corrupt) => ('Corrupt', true),
      (FolderEntryKind.cantAccess, _) || (_, PreviewStatus.cantAccess) => ("Can't access", true),
      (FolderEntryKind.newerVersion, _) || (_, PreviewStatus.newerVersion) => (
        'Newer version',
        false,
      ),
      _ => (_formatModified(entry.modified), false),
    };
    final subtitle = locationSubtitle == null ? baseSubtitle : '$locationSubtitle · $baseSubtitle';
    final canOpen = entry.kind == FolderEntryKind.canvas &&
        status != PreviewStatus.corrupt &&
        status != PreviewStatus.cantAccess &&
        status != PreviewStatus.newerVersion;

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        color: BrandTokens.of(context).surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: isError ? BrandTokens.of(context).danger : BrandTokens.of(context).line,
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
                                      color: BrandTokens.of(context).ink,
                                    ),
                                  ),
                                  const SizedBox(height: 4),
                                  Text(
                                    subtitle,
                                    maxLines: 1,
                                    overflow: TextOverflow.ellipsis,
                                    style: TextStyle(
                                      fontSize: 13,
                                      fontWeight: isError ? FontWeight.w600 : FontWeight.w400,
                                      color: isError
                                          ? BrandTokens.of(context).danger
                                          : BrandTokens.of(context).graphite,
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
                showOpen: canOpen,
                onSelected: onMenuAction,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _EntryPopupMenu extends StatelessWidget {
  const _EntryPopupMenu({
    required this.title,
    required this.renameLabel,
    required this.showOpen,
    required this.onSelected,
  });

  final String title;
  final String renameLabel;
  final bool showOpen;
  final ValueChanged<_EntryMenuAction> onSelected;

  @override
  Widget build(BuildContext context) {
    return PopupMenuButton<_EntryMenuAction>(
      tooltip: 'More actions for $title',
      popUpAnimationStyle: AnimationStyle.noAnimation,
      color: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      style: IconButton.styleFrom(
        visualDensity: VisualDensity.standard,
        minimumSize: const Size(48, 48),
      ),
      icon: Icon(
        Icons.more_vert,
        color: BrandTokens.of(context).graphite,
        semanticLabel: 'More actions for $title',
      ),
      constraints: const BoxConstraints(minWidth: 168),
      onSelected: onSelected,
      itemBuilder: (_) => [
        if (showOpen) const PopupMenuItem(value: _EntryMenuAction.open, child: Text('Open')),
        PopupMenuItem(value: _EntryMenuAction.rename, child: Text(renameLabel)),
        const PopupMenuItem(value: _EntryMenuAction.move, child: Text('Move')),
        const PopupMenuItem(value: _EntryMenuAction.copy, child: Text('Copy')),
        const PopupMenuDivider(),
        PopupMenuItem(
          value: _EntryMenuAction.delete,
          child: Text('Delete', style: TextStyle(color: BrandTokens.of(context).danger)),
        ),
      ],
    );
  }
}

class CanvasPreviewTile extends StatelessWidget {
  const CanvasPreviewTile({super.key, required this.kind, required this.preview});

  final FolderEntryKind kind;
  final PreviewResult? preview;

  @override
  Widget build(BuildContext context) {
    final status = preview?.status;
    final Color bg;
    final Widget child;
    if (kind == FolderEntryKind.corrupt || status == PreviewStatus.corrupt) {
      bg = BrandTokens.of(context).desk;
      child = Icon(Icons.broken_image_outlined, size: 22, color: BrandTokens.of(context).danger);
    } else if (kind == FolderEntryKind.cantAccess || status == PreviewStatus.cantAccess) {
      bg = BrandTokens.of(context).desk;
      child = Icon(Icons.lock_outline, size: 22, color: BrandTokens.of(context).danger);
    } else if (kind == FolderEntryKind.newerVersion || status == PreviewStatus.newerVersion) {
      bg = BrandTokens.of(context).desk;
      child = Icon(Icons.update, size: 22, color: BrandTokens.of(context).graphite);
    } else if (status == PreviewStatus.ready && preview?.pngBytes != null) {
      bg = Colors.white;
      child = Image.memory(
        preview!.pngBytes!,
        fit: BoxFit.contain,
        gaplessPlayback: true,
        filterQuality: FilterQuality.medium,
      );
    } else {
      bg = Colors.white;
      child = const SizedBox.shrink();
    }

    final showSpaceBadge =
        kind == FolderEntryKind.canvas &&
        (status == PreviewStatus.ready || status == PreviewStatus.blank);

    return Container(
      width: 50,
      height: 64,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: BrandTokens.of(context).line),
      ),
      clipBehavior: Clip.antiAlias,
      child: Stack(
        fit: StackFit.expand,
        children: [
          Center(child: child),
          if (showSpaceBadge && preview != null)
            Positioned(
              right: 2,
              bottom: 2,
              child: Container(
                key: ValueKey(
                  preview!.spaceKind == SpaceKind.pages
                      ? 'tile-page-badge'
                      : 'tile-infinite-badge',
                ),
                padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 1),
                decoration: BoxDecoration(
                  color: BrandTokens.of(context).surface.withValues(alpha: 0.9),
                  borderRadius: BorderRadius.circular(999),
                  border: Border.all(color: BrandTokens.of(context).line, width: 0.75),
                ),
                child: preview!.spaceKind == SpaceKind.pages
                    ? Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.description_outlined, size: 9, color: BrandTokens.of(context).ink),
                          const SizedBox(width: 2),
                          Text(
                            '${preview!.pageCount}',
                            style: TextStyle(
                              fontSize: 9.5,
                              fontWeight: FontWeight.w700,
                              color: BrandTokens.of(context).ink,
                              height: 1.1,
                            ),
                          ),
                        ],
                      )
                    : Text(
                        '∞',
                        style: TextStyle(
                          fontSize: 10,
                          fontWeight: FontWeight.w700,
                          color: BrandTokens.of(context).ink,
                          height: 1.0,
                        ),
                      ),
              ),
            ),
        ],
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

Future<String?> showRenameCanvasDialog({
  required BuildContext context,
  required String initialName,
  required Future<RenameFileOut> Function(String name) onRename,
}) {
  return showDialog<String>(
    context: context,
    builder: (context) => _NamePromptDialog(
      title: 'Rename canvas',
      initialValue: initialName,
      hintText: 'Canvas name',
      confirmLabel: 'Rename',
      onSubmit: (value) async {
        if (value == initialName) return null;
        final result = await onRename(value);
        return switch (result.status) {
          RenameStatus.ok => null,
          RenameStatus.taken => 'A canvas named "$value" already exists here.',
          RenameStatus.invalid => r'Use a valid name without / or \.',
          _ => (result.message?.isNotEmpty ?? false)
              ? result.message!
              : 'Could not rename that canvas.',
        };
      },
    ),
  );
}

class _NamePromptDialog extends StatefulWidget {
  const _NamePromptDialog({
    required this.title,
    required this.initialValue,
    required this.hintText,
    required this.confirmLabel,
    required this.onSubmit,
  });

  final String title;
  final String initialValue;
  final String hintText;
  final String confirmLabel;
  final Future<String?> Function(String name) onSubmit;

  @override
  State<_NamePromptDialog> createState() => _NamePromptDialogState();
}

class _NamePromptDialogState extends State<_NamePromptDialog> {
  late final TextEditingController _controller = TextEditingController(text: widget.initialValue);
  String? _error;
  bool _saving = false;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final trimmed = _controller.text.trim();
    if (!CanvasFolder.isValidEntryName(trimmed)) {
      setState(() => _error = 'Enter a valid name without / or \\.');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    final error = await widget.onSubmit(trimmed);
    if (!mounted) return;
    if (error == null) {
      Navigator.of(context).pop(trimmed);
    } else {
      setState(() {
        _saving = false;
        _error = error;
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      title: Text(widget.title),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextField(
            controller: _controller,
            autofocus: true,
            decoration: InputDecoration(
              hintText: widget.hintText,
              border: const OutlineInputBorder(),
              errorText: _error,
            ),
            onSubmitted: (_) => _submit(),
          ),
        ],
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(64, 48),
          ),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          style: FilledButton.styleFrom(
            backgroundColor: BrandTokens.of(context).ink,
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(76, 48),
          ),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}

/// A canvas on the Desk: its real preview as a sheet (or a notebook when it has a cover), with the
/// title and last-edited date under it and a menu at its corner.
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

  /// Widest a grid cell gets; with 20 px gaps this gives 2 columns at 375 px and 5+ at 1440 px.
  static const maxExtent = 200.0;

  /// Cell width over height: the sheet plus two lines of text.
  static const cellAspect = 0.62;

  static const recentHeight = 236.0;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final title = CanvasFolder.stripCanvasExtension(entry.name);
    final status = preview?.status;
    final (subtitle, isError) = switch ((entry.kind, status)) {
      (FolderEntryKind.corrupt, _) || (_, PreviewStatus.corrupt) => ('Corrupt', true),
      (FolderEntryKind.cantAccess, _) || (_, PreviewStatus.cantAccess) => ("Can't access", true),
      (FolderEntryKind.newerVersion, _) || (_, PreviewStatus.newerVersion) => ('Newer version', false),
      _ => (_CanvasRow._formatModified(entry.modified), false),
    };
    final canOpen = entry.kind == FolderEntryKind.canvas &&
        status != PreviewStatus.corrupt &&
        status != PreviewStatus.cantAccess &&
        status != PreviewStatus.newerVersion;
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
                        color: preview?.status == PreviewStatus.ready || preview?.status == PreviewStatus.blank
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
                          side: isError ? BorderSide(color: t.danger) : BorderSide.none,
                        ),
                        clipBehavior: Clip.antiAlias,
                        child: InkWell(
                          onTap: onTap,
                          child: Stack(fit: StackFit.expand, children: [
                            _DeskSheetFace(kind: entry.kind, preview: preview),
                            if (canOpen && preview != null &&
                                (status == PreviewStatus.ready || status == PreviewStatus.blank))
                              Positioned(right: 6, bottom: 6, child: _SpaceBadge(preview: preview!)),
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
                  showOpen: canOpen,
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
                  fontWeight: isError ? FontWeight.w600 : FontWeight.w400,
                  color: isError ? t.danger : t.graphite,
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
    final status = preview?.status;
    Widget icon(IconData data, Color color) => Center(child: Icon(data, size: 28, color: color));
    if (kind == FolderEntryKind.corrupt || status == PreviewStatus.corrupt) {
      return icon(Icons.broken_image_outlined, t.danger);
    }
    if (kind == FolderEntryKind.cantAccess || status == PreviewStatus.cantAccess) {
      return icon(Icons.lock_outline, t.danger);
    }
    if (kind == FolderEntryKind.newerVersion || status == PreviewStatus.newerVersion) {
      return icon(Icons.update, t.graphite);
    }
    if (status == PreviewStatus.ready && preview?.pngBytes != null) {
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

class _SpaceBadge extends StatelessWidget {
  const _SpaceBadge({required this.preview});

  final PreviewResult preview;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final pages = preview.spaceKind == SpaceKind.pages;
    return Container(
      key: ValueKey(pages ? 'tile-page-badge' : 'tile-infinite-badge'),
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 2),
      decoration: BoxDecoration(
        color: t.surface.withValues(alpha: 0.92),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: t.line, width: 0.75),
      ),
      child: Row(mainAxisSize: MainAxisSize.min, children: [
        Icon(pages ? Icons.description_outlined : Icons.all_inclusive, size: 11, color: t.ink,
          semanticLabel: pages ? '${preview.pageCount} pages' : 'Infinite space'),
        if (pages) ...[
          const SizedBox(width: 3),
          Text('${preview.pageCount}', style: TextStyle(fontSize: 10.5, fontWeight: FontWeight.w700, color: t.ink)),
        ],
      ]),
    );
  }
}

/// A folder on the Desk, drawn as a stack of sheets with its name on a tab.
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
