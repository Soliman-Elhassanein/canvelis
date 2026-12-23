import 'dart:async';

import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import '../previews.dart';
import '../settings.dart';
import '../trash_store.dart';
import 'canvases.dart';
import '../theme/brand.dart';

class TrashScreen extends StatefulWidget {
  const TrashScreen({
    super.key,
    required this.rootPath,
    required this.trashStore,
    this.previewCache,
    this.highlighterOverlap = HighlighterOverlap.blend,
  });

  final String rootPath;
  final TrashStore trashStore;
  final PreviewCache? previewCache;
  final HighlighterOverlap highlighterOverlap;

  @override
  State<TrashScreen> createState() => _TrashScreenState();
}

enum _RowTapChoice { restore, deleteForever }

class _TrashScreenState extends State<TrashScreen> {
  late final PreviewCache _previews = widget.previewCache ?? PreviewCache();
  List<TrashItem> _items = const [];
  final Map<String, PreviewResult> _previewById = {};
  bool _loading = true;
  bool _busy = false;
  bool _changed = false;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_loadTrash(showSpinner: true));
  }

  Future<void> _loadTrash({bool showSpinner = false}) async {
    final gen = ++_generation;
    if (mounted && (showSpinner || _items.isEmpty)) {
      setState(() => _loading = true);
    }
    try {
      final items = await widget.trashStore.list(widget.rootPath);
      if (!mounted || gen != _generation) return;
      setState(() {
        _items = items;
        _loading = false;
      });
      unawaited(_loadPreviews(items, gen));
    } catch (error) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _items = const [];
        _loading = false;
      });
      _showMessage("Couldn't read Trash: $error");
    }
  }

  Future<void> _loadPreviews(List<TrashItem> items, int gen) async {
    for (final item in items) {
      if (!mounted || gen != _generation) return;
      if (item.kind != TrashItemKind.canvas) continue;
      final preview = await _previews.getPreview(
        item.payloadPath,
        overlap: widget.highlighterOverlap,
      );
      if (!mounted || gen != _generation) return;
      setState(() => _previewById[item.id] = preview);
    }
  }

  void _showMessage(String text) {
    ScaffoldMessenger.maybeOf(context)
      ?..removeCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _restoreItem(TrashItem item) async {
    if (_busy) return;
    setState(() => _busy = true);
    try {
      final res = await widget.trashStore.restore(widget.rootPath, item.id);
      _changed = true;
      _previewById.remove(item.id);
      await _loadTrash();
      if (!mounted) return;
      final display = item.kind == TrashItemKind.canvas
          ? CanvasFolder.stripCanvasExtension(res.finalName)
          : res.finalName;
      _showMessage(res.renamedOnCollision
          ? 'Restored "$display" to ${item.originalLocationLabel}.'
          : 'Restored "${item.displayName}".');
    } catch (error) {
      if (mounted) _showMessage("Couldn't restore \"${item.displayName}\": $error");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmDeleteItem(TrashItem item) async {
    if (_busy) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _PermanentDeleteDialog(
        title: 'Delete permanently?',
        body: '"${item.displayName}" will be permanently deleted from your device. '
            'This cannot be undone.',
        confirmLabel: 'Delete permanently',
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.trashStore.deletePermanently(widget.rootPath, item.id);
      _changed = true;
      _previewById.remove(item.id);
      await _loadTrash();
    } catch (error) {
      if (mounted) _showMessage("Couldn't permanently delete \"${item.displayName}\": $error");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _confirmEmptyTrash() async {
    if (_busy || _items.isEmpty) return;
    final count = _items.length;
    final body = count == 1
        ? '1 item in Trash will be permanently deleted from your device. This cannot be undone.'
        : 'All $count items in Trash will be permanently deleted from your device. This cannot be undone.';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => _PermanentDeleteDialog(
        title: 'Empty Trash?',
        body: body,
        confirmLabel: 'Empty Trash',
      ),
    );
    if (confirmed != true || !mounted) return;
    setState(() => _busy = true);
    try {
      await widget.trashStore.emptyTrash(widget.rootPath);
      _changed = true;
      _previewById.clear();
      await _loadTrash();
    } catch (error) {
      if (mounted) _showMessage("Couldn't empty Trash: $error");
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _onTapRow(TrashItem item) async {
    if (_busy) return;
    final choice = await showDialog<_RowTapChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: BrandTokens.of(ctx).surface,
        surfaceTintColor: Colors.transparent,
        title: Text(item.displayName, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: Text(
          switch (item.kind) {
            TrashItemKind.canvas => 'Canvases in Trash cannot be opened for drawing. Restore it to open it again.',
            TrashItemKind.folder => 'Folders in Trash cannot be browsed here. Restore it to open it again.',
            TrashItemKind.pdf => 'No canvas uses this PDF any more. Restore it to use it in a canvas again.',
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(64, 48),
            ),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(_RowTapChoice.deleteForever),
            style: TextButton.styleFrom(
              foregroundColor: BrandTokens.of(ctx).danger,
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(80, 48),
            ),
            child: const Text('Delete permanently'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(_RowTapChoice.restore),
            style: FilledButton.styleFrom(
              backgroundColor: BrandTokens.of(ctx).ink,
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(80, 48),
            ),
            child: const Text('Restore'),
          ),
        ],
      ),
    );
    if (!mounted || choice == null) return;
    if (choice == _RowTapChoice.restore) {
      await _restoreItem(item);
    } else {
      await _confirmDeleteItem(item);
    }
  }

  @override
  Widget build(BuildContext context) {
    final width = MediaQuery.sizeOf(context).width;
    final compact = width < 600;

    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) Navigator.of(context).pop(_changed);
      },
      child: Scaffold(
        backgroundColor: BrandTokens.of(context).surface,
        appBar: AppBar(
          backgroundColor: BrandTokens.of(context).surface,
          surfaceTintColor: Colors.transparent,
          foregroundColor: BrandTokens.of(context).ink,
          elevation: 0,
          scrolledUnderElevation: 1,
          leading: IconButton(
            tooltip: 'Back',
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
            icon: const Icon(Icons.arrow_back, semanticLabel: 'Back to canvases'),
            onPressed: () => Navigator.of(context).pop(_changed),
          ),
          title: const Text('Trash', style: TextStyle(fontSize: 20, fontWeight: FontWeight.w600)),
          actions: [
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Tooltip(
                message: 'Empty Trash',
                child: Semantics(
                  button: true,
                  label: 'Empty Trash',
                  child: OutlinedButton.icon(
                    onPressed: _items.isEmpty || _busy ? null : _confirmEmptyTrash,
                    style: OutlinedButton.styleFrom(
                      foregroundColor: BrandTokens.of(context).danger,
                      side: BorderSide(
                        color: _items.isEmpty
                            ? BrandTokens.of(context).line
                            : BrandTokens.of(context).danger,
                      ),
                      visualDensity: VisualDensity.standard,
                      minimumSize: const Size(48, 48),
                    ),
                    icon: const Icon(Icons.delete_forever_outlined, size: 18),
                    label: Text(compact ? 'Empty' : 'Empty Trash'),
                  ),
                ),
              ),
            ),
          ],
        ),
        body: SafeArea(
          top: false,
          child: Column(
            children: [
              Divider(height: 1, color: BrandTokens.of(context).line),
              Expanded(
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 960),
                    child: _buildBody(compact),
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBody(bool compact) {
    if (_loading) {
      return const Center(child: CircularProgressIndicator());
    }
    if (_items.isEmpty) {
      return Center(
        child: Padding(
          padding: EdgeInsets.all(24),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.delete_outline, size: 42, color: BrandTokens.of(context).graphite),
              SizedBox(height: 12),
              Text(
                'Trash is empty',
                style: TextStyle(
                  fontSize: 17,
                  fontWeight: FontWeight.w600,
                  color: BrandTokens.of(context).ink,
                ),
              ),
              SizedBox(height: 6),
              Text(
                'Deleted folders and canvases stay here for 30 days before permanent removal.',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: 14, color: BrandTokens.of(context).graphite),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
      itemCount: _items.length + 1,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        if (index == 0) {
          return Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: BrandTokens.of(context).desk,
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: BrandTokens.of(context).line),
            ),
            child: Text(
              'Items in Trash stay here for 30 days, then are removed permanently.',
              style: TextStyle(fontSize: 13, color: BrandTokens.of(context).graphite),
            ),
          );
        }
        final item = _items[index - 1];
        return _TrashRow(
          item: item,
          preview: _previewById[item.id],
          compact: compact,
          disabled: _busy,
          onTap: () => _onTapRow(item),
          onRestore: () => _restoreItem(item),
          onDeleteForever: () => _confirmDeleteItem(item),
        );
      },
    );
  }
}

class _TrashRow extends StatelessWidget {
  const _TrashRow({
    required this.item,
    required this.preview,
    required this.compact,
    required this.disabled,
    required this.onTap,
    required this.onRestore,
    required this.onDeleteForever,
  });

  final TrashItem item;
  final PreviewResult? preview;
  final bool compact;
  final bool disabled;
  final VoidCallback onTap;
  final VoidCallback onRestore;
  final VoidCallback onDeleteForever;

  @override
  Widget build(BuildContext context) {
    final (kindLabel, icon) = switch (item.kind) {
      TrashItemKind.canvas => ('Canvas', null),
      TrashItemKind.folder => ('Folder', Icons.folder_outlined),
      TrashItemKind.pdf => ('PDF', Icons.picture_as_pdf_outlined),
    };
    final expiresSoon = item.daysLeft <= 1;

    return Semantics(
      container: true,
      explicitChildNodes: true,
      child: Material(
        color: BrandTokens.of(context).surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: BrandTokens.of(context).line),
        ),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                button: true,
                label: 'Trashed $kindLabel ${item.displayName}, '
                    'from ${item.originalLocationLabel}, ${item.expiryLabel}',
                child: InkWell(
                  onTap: disabled ? null : onTap,
                  borderRadius: const BorderRadius.horizontal(left: Radius.circular(10)),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 84),
                    child: Padding(
                      padding: const EdgeInsets.fromLTRB(12, 10, 8, 10),
                      child: Row(
                        children: [
                          if (icon != null)
                            Container(
                              width: 50,
                              height: 64,
                              decoration: BoxDecoration(
                                color: BrandTokens.of(context).desk,
                                borderRadius: BorderRadius.circular(6),
                                border: Border.all(color: BrandTokens.of(context).line),
                              ),
                              alignment: Alignment.center,
                              child: Icon(
                                icon,
                                size: 24,
                                color: BrandTokens.of(context).ink,
                              ),
                            )
                          else
                            CanvasPreviewTile(kind: FolderEntryKind.canvas, preview: preview),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  item.displayName,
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
                                  '$kindLabel · From ${item.originalLocationLabel}',
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    color: BrandTokens.of(context).graphite,
                                  ),
                                ),
                                const SizedBox(height: 2),
                                Text(
                                  item.expiryLabel,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 13,
                                    fontWeight: expiresSoon ? FontWeight.w600 : FontWeight.w400,
                                    color: expiresSoon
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
            if (compact)
              IconButton(
                tooltip: 'Restore ${item.displayName}',
                style: IconButton.styleFrom(
                  foregroundColor: BrandTokens.of(context).ink,
                  visualDensity: VisualDensity.standard,
                  minimumSize: const Size(48, 48),
                ),
                icon: Icon(Icons.restore, semanticLabel: 'Restore ${item.displayName}'),
                onPressed: disabled ? null : onRestore,
              )
            else
              Padding(
                padding: const EdgeInsets.only(right: 4),
                child: Tooltip(
                  message: 'Restore ${item.displayName}',
                  child: Semantics(
                    button: true,
                    label: 'Restore ${item.displayName}',
                    child: OutlinedButton.icon(
                      onPressed: disabled ? null : onRestore,
                      style: OutlinedButton.styleFrom(
                        foregroundColor: BrandTokens.of(context).ink,
                        side: BorderSide(color: BrandTokens.of(context).line),
                        visualDensity: VisualDensity.standard,
                        minimumSize: const Size(48, 48),
                      ),
                      icon: const Icon(Icons.restore, size: 18),
                      label: const Text('Restore'),
                    ),
                  ),
                ),
              ),
            Padding(
              padding: const EdgeInsets.only(right: 6),
              child: IconButton(
                tooltip: 'Delete ${item.displayName} permanently',
                style: IconButton.styleFrom(
                  foregroundColor: BrandTokens.of(context).danger,
                  visualDensity: VisualDensity.standard,
                  minimumSize: const Size(48, 48),
                ),
                icon: Icon(
                  Icons.delete_forever_outlined,
                  semanticLabel: 'Delete ${item.displayName} permanently',
                ),
                onPressed: disabled ? null : onDeleteForever,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _PermanentDeleteDialog extends StatelessWidget {
  const _PermanentDeleteDialog({
    required this.title,
    required this.body,
    required this.confirmLabel,
  });

  final String title;
  final String body;
  final String confirmLabel;

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(68, 48),
          ),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: BrandTokens.of(context).danger,
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(96, 48),
          ),
          child: Text(confirmLabel),
        ),
      ],
    );
  }
}
