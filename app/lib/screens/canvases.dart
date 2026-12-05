import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import '../previews.dart';
import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'settings_sheet.dart';

/// Lists folders and canvases inside the chosen canvas folder.
class CanvasesScreen extends StatefulWidget {
  const CanvasesScreen({
    super.key,
    required this.rootPath,
    required this.settings,
    required this.onOpenCanvas,
    required this.onNewCanvas,
    required this.onOpenFile,
    required this.onSettingsChanged,
    required this.onPickFolder,
    required this.onRootMissing,
    this.previewCache,
    this.initialFolder,
    this.refreshToken = 0,
  });

  final String rootPath;
  final DeviceSettings settings;
  final Future<void> Function(String path) onOpenCanvas;
  final Future<void> Function(String folderPath) onNewCanvas;
  final Future<void> Function() onOpenFile;
  final Future<DeviceSettings> Function(DeviceSettings updated) onSettingsChanged;
  final Future<String?> Function() onPickFolder;
  final VoidCallback onRootMissing;
  final PreviewCache? previewCache;
  final String? initialFolder;
  final int refreshToken;

  @override
  State<CanvasesScreen> createState() => _CanvasesScreenState();
}

class _CanvasesScreenState extends State<CanvasesScreen> {
  late final PreviewCache _previews = widget.previewCache ?? PreviewCache();
  late String _currentPath = widget.initialFolder ?? widget.rootPath;
  List<FolderEntry> _entries = const [];
  final Map<String, PreviewResult> _previewByPath = {};
  bool _loading = true;
  bool _busyAction = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadCurrentFolder());
  }

  @override
  void didUpdateWidget(CanvasesScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.rootPath != widget.rootPath) {
      _currentPath = widget.rootPath;
      _previewByPath.clear();
      unawaited(_loadCurrentFolder());
    } else if (oldWidget.refreshToken != widget.refreshToken) {
      unawaited(_loadCurrentFolder());
    }
  }

  Future<void> _loadCurrentFolder() async {
    final gen = ++_generation;
    if (mounted) setState(() => _loading = true);

    if (!Directory(widget.rootPath).existsSync()) {
      if (mounted && gen == _generation) widget.onRootMissing();
      return;
    }
    if (!Directory(_currentPath).existsSync()) {
      _currentPath = widget.rootPath;
    }

    try {
      final entries = await CanvasFolder.list(widget.rootPath, _currentPath);
      if (!mounted || gen != _generation) return;
      setState(() {
        _entries = entries;
        _loading = false;
      });
      unawaited(_loadPreviews(entries, gen));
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

  Future<void> _loadPreviews(List<FolderEntry> entries, int gen) async {
    for (final entry in entries) {
      if (!mounted || gen != _generation) return;
      if (entry.kind == FolderEntryKind.folder) continue;
      if (entry.kind == FolderEntryKind.corrupt ||
          entry.kind == FolderEntryKind.cantAccess ||
          entry.kind == FolderEntryKind.newerVersion) {
        continue;
      }
      final result = await _previews.getPreview(entry.path, overlap: widget.settings.highlighterOverlap);
      if (!mounted || gen != _generation) return;
      setState(() => _previewByPath[entry.path] = result);
    }
  }

  Future<void> _openFolder(String path) async {
    _currentPath = path;
    await _loadCurrentFolder();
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
    final initial = CanvasFolder.stripCanvasExtension(entry.name);
    final updated = await showDialog<String>(
      context: context,
      builder: (ctx) => _NamePromptDialog(
        title: 'Rename canvas',
        initialValue: initial,
        hintText: 'Canvas name',
        confirmLabel: 'Rename',
        onSubmit: (value) async {
          if (value == initial) return null;
          final result = await CanvasFolder.renameCanvas(entry.path, value);
          return switch (result.status) {
            core.RenameStatus.ok => null,
            core.RenameStatus.taken => 'A canvas named "$value" already exists here.',
            core.RenameStatus.invalid => 'Use a valid name without / or \\.',
            _ => (result.message?.isNotEmpty ?? false)
                ? result.message!
                : 'Could not rename that canvas.',
          };
        },
      ),
    );
    if (updated != null && mounted) {
      await _loadCurrentFolder();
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
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        title: Text(heading),
        content: Text(message),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFF3F51B5),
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

    return Scaffold(
      backgroundColor: Colors.white,
      appBar: AppBar(
        backgroundColor: Colors.white,
        surfaceTintColor: Colors.white,
        foregroundColor: const Color(0xFF1D1D1F),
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
        title: Text(
          currentLabel,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 20, fontWeight: FontWeight.w600),
        ),
        actions: [
          _HeaderAction(
            icon: Icons.file_open_outlined,
            label: 'Open file',
            compact: width < 760,
            onPressed: widget.onOpenFile,
          ),
          _HeaderAction(
            icon: Icons.create_new_folder_outlined,
            label: 'New folder',
            compact: width < 760,
            onPressed: _promptNewFolder,
          ),
          IconButton(
            tooltip: 'Settings',
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
            icon: const Icon(Icons.settings_outlined, semanticLabel: 'Settings'),
            onPressed: () => showSettingsSheet(
              context: context,
              initialSettings: widget.settings,
              viewportWidth: width,
              onSettingsChanged: widget.onSettingsChanged,
              onPickFolder: widget.onPickFolder,
            ),
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: SafeArea(
        top: false,
        child: Column(
          children: [
            const Divider(height: 1, color: Color(0xFFE3E3E6)),
            _BreadcrumbBar(
              breadcrumbs: breadcrumbs,
              onTapBreadcrumb: _openFolder,
            ),
            const Divider(height: 1, color: Color(0xFFE3E3E6)),
            Expanded(
              child: Center(
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 960),
                  child: _buildBody(),
                ),
              ),
            ),
          ],
        ),
      ),
      floatingActionButton: Semantics(
        button: true,
        label: 'New canvas',
        child: Tooltip(
          message: 'New canvas',
          child: FloatingActionButton.extended(
            onPressed: _busyAction ? null : _createCanvas,
            backgroundColor: const Color(0xFF3F51B5),
            foregroundColor: Colors.white,
            icon: const Icon(Icons.add),
            label: const Text('New canvas'),
          ),
        ),
      ),
    );
  }

  Widget _buildBody() {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_entries.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: const [
              Icon(Icons.draw_outlined, size: 40, color: Color(0xFF5F6368)),
              SizedBox(height: 12),
              Text(
                'No canvases here yet',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: Color(0xFF1D1D1F),
                ),
              ),
              SizedBox(height: 6),
              Text(
                'Tap New canvas to start drawing.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: Color(0xFF5F6368)),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
      itemCount: _entries.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final entry = _entries[index];
        if (entry.kind == FolderEntryKind.folder) {
          return _FolderRow(entry: entry, onOpen: () => _openFolder(entry.path));
        }
        final preview = _previewByPath[entry.path];
        return _CanvasRow(
          entry: entry,
          preview: preview,
          onTap: () {
            final status = preview?.status;
            if (entry.kind == FolderEntryKind.canvas &&
                status != PreviewStatus.corrupt &&
                status != PreviewStatus.cantAccess &&
                status != PreviewStatus.newerVersion) {
              unawaited(widget.onOpenCanvas(entry.path));
            } else {
              unawaited(_showUnreadableInfo(entry, status));
            }
          },
          onRename: entry.kind == FolderEntryKind.canvas ? () => _promptRename(entry) : null,
        );
      },
    );
  }
}

class _HeaderAction extends StatelessWidget {
  const _HeaderAction({
    required this.icon,
    required this.label,
    required this.compact,
    required this.onPressed,
  });

  final IconData icon;
  final String label;
  final bool compact;
  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) {
    if (compact) {
      return IconButton(
        tooltip: label,
        style: IconButton.styleFrom(
          visualDensity: VisualDensity.standard,
          minimumSize: const Size(48, 48),
        ),
        icon: Icon(icon, semanticLabel: label),
        onPressed: onPressed,
      );
    }
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 4),
      child: Semantics(
        button: true,
        label: label,
        child: Tooltip(
          message: label,
          child: TextButton.icon(
            onPressed: onPressed,
            style: TextButton.styleFrom(
              foregroundColor: const Color(0xFF1D1D1F),
              minimumSize: const Size(48, 48),
            ),
            icon: Icon(icon, size: 18),
            label: Text(label),
          ),
        ),
      ),
    );
  }
}

class _BreadcrumbBar extends StatelessWidget {
  const _BreadcrumbBar({
    required this.breadcrumbs,
    required this.onTapBreadcrumb,
  });

  final List<Breadcrumb> breadcrumbs;
  final ValueChanged<String> onTapBreadcrumb;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      color: const Color(0xFFF4F4F6),
      child: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 960),
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            padding: const EdgeInsets.symmetric(horizontal: 12),
            child: Row(
              children: [
                for (var i = 0; i < breadcrumbs.length; i++) ...[
                  if (i > 0)
                    const Icon(Icons.chevron_right, size: 18, color: Color(0xFF5F6368)),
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
                                  ? const Color(0xFF1D1D1F)
                                  : const Color(0xFF3F51B5),
                            ),
                          ),
                        ),
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class _FolderRow extends StatelessWidget {
  const _FolderRow({
    required this.entry,
    required this.onOpen,
  });

  final FolderEntry entry;
  final VoidCallback onOpen;

  @override
  Widget build(BuildContext context) {
    return Semantics(
      button: true,
      label: 'Folder ${entry.name}',
      child: Tooltip(
        message: 'Open folder ${entry.name}',
        child: Material(
          color: const Color(0xFFF4F4F6),
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(10),
            side: const BorderSide(color: Color(0xFFE3E3E6)),
          ),
          child: InkWell(
            onTap: onOpen,
            borderRadius: BorderRadius.circular(10),
            child: ConstrainedBox(
              constraints: const BoxConstraints(minHeight: 56),
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
                child: Row(
                  children: [
                    const Icon(Icons.folder_outlined, color: Color(0xFF3F51B5), size: 24),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Text(
                        entry.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF1D1D1F),
                        ),
                      ),
                    ),
                    const Icon(Icons.chevron_right, color: Color(0xFF5F6368)),
                  ],
                ),
              ),
            ),
          ),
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
    this.onRename,
  });

  final FolderEntry entry;
  final PreviewResult? preview;
  final VoidCallback onTap;
  final VoidCallback? onRename;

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
    final (subtitle, isError) = switch ((entry.kind, status)) {
      (FolderEntryKind.corrupt, _) || (_, PreviewStatus.corrupt) => ('Corrupt', true),
      (FolderEntryKind.cantAccess, _) || (_, PreviewStatus.cantAccess) => ("Can't access", true),
      (FolderEntryKind.newerVersion, _) || (_, PreviewStatus.newerVersion) => (
        'Newer version',
        false,
      ),
      _ => (_formatModified(entry.modified), false),
    };

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        color: Colors.white,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(
            color: isError ? const Color(0xFFEBC3C0) : const Color(0xFFE3E3E6),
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
                            _PreviewTile(kind: entry.kind, preview: preview),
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
                                    style: const TextStyle(
                                      fontSize: 15,
                                      fontWeight: FontWeight.w600,
                                      color: Color(0xFF1D1D1F),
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
                                          ? const Color(0xFF8C1D18)
                                          : const Color(0xFF5F6368),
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
            if (entry.kind == FolderEntryKind.canvas)
              Padding(
                padding: const EdgeInsets.only(right: 6),
                child: PopupMenuButton<String>(
                  tooltip: 'More actions for $title',
                  color: Colors.white,
                  surfaceTintColor: Colors.white,
                  icon: Icon(
                    Icons.more_vert,
                    color: const Color(0xFF5F6368),
                    semanticLabel: 'More actions for $title',
                  ),
                  constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                  onSelected: (value) {
                    if (value == 'open') onTap();
                    if (value == 'rename' && onRename != null) onRename!();
                  },
                  itemBuilder: (_) => [
                    const PopupMenuItem(value: 'open', child: Text('Open')),
                    if (onRename != null)
                      const PopupMenuItem(value: 'rename', child: Text('Rename canvas')),
                  ],
                ),
              ),
          ],
        ),
      ),
    );
  }
}

class _PreviewTile extends StatelessWidget {
  const _PreviewTile({required this.kind, required this.preview});

  final FolderEntryKind kind;
  final PreviewResult? preview;

  @override
  Widget build(BuildContext context) {
    final status = preview?.status;
    final Color bg;
    final Widget child;
    if (kind == FolderEntryKind.corrupt || status == PreviewStatus.corrupt) {
      bg = const Color(0xFFFCEEEE);
      child = const Icon(Icons.broken_image_outlined, size: 22, color: Color(0xFFB3261E));
    } else if (kind == FolderEntryKind.cantAccess || status == PreviewStatus.cantAccess) {
      bg = const Color(0xFFFCEEEE);
      child = const Icon(Icons.lock_outline, size: 22, color: Color(0xFFB3261E));
    } else if (kind == FolderEntryKind.newerVersion || status == PreviewStatus.newerVersion) {
      bg = const Color(0xFFF4F4F6);
      child = const Icon(Icons.update, size: 22, color: Color(0xFF5F6368));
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

    return Container(
      width: 50,
      height: 64,
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(6),
        border: Border.all(color: const Color(0xFFE3E3E6)),
      ),
      clipBehavior: Clip.antiAlias,
      alignment: Alignment.center,
      child: child,
    );
  }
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
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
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
          style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          style: FilledButton.styleFrom(
            backgroundColor: const Color(0xFF3F51B5),
            minimumSize: const Size(76, 48),
          ),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
