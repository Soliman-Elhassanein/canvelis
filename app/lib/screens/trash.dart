part of 'canvases.dart';

enum _RowTapChoice { restore, deleteForever }

extension _Trash on _CanvasesScreenState {
  Widget _trashCard(TrashItem item, double cell) {
    final t = BrandTokens.of(context);
    final preview = _previewByPath[item.payloadPath];
    final (kind, icon) = switch (item.kind) {
      TrashItemKind.canvas => ('Canvas', null),
      TrashItemKind.folder => ('Folder', Icons.folder_outlined),
      TrashItemKind.sound => ('Recording', Icons.mic_none),
      TrashItemKind.pdf => ('PDF', Icons.picture_as_pdf_outlined),
    };
    return _DeskCard(
      key: ValueKey('trashed-${item.id}'),
      title: item.displayName,
      subtitle: '$kind · From ${item.originalLocationLabel}',
      expiry: item.expiryLabel,
      horizontal: _listView,
      preview: icon == null
          ? _canvasPreview(CanvasFileState.of(FolderEntryKind.canvas, preview?.status), preview, cell)
          : ColoredBox(color: t.hover, child: Icon(icon, size: 32, color: t.accent)),
      onOpen: (_) => _onTapRow(item),
      actions: Row(mainAxisSize: MainAxisSize.min, children: [
        IconButton(tooltip: 'Restore ${item.displayName}', icon: const Icon(Icons.restore, size: 20),
          onPressed: _busyAction ? null : () => _restoreItem(item)),
        IconButton(tooltip: 'Delete ${item.displayName} permanently',
          icon: Icon(Icons.delete_forever_outlined, color: t.danger, size: 20),
          onPressed: _busyAction ? null : () => _confirmDeleteItem(item)),
      ]),
    );
  }

  Future<void> _restoreItem(TrashItem item) async {
    if (_busyAction) return;
    _setBusy(true);
    try {
      final res = await _trash.restore(widget.rootPath, item.id);
      _previewByPath.remove(item.payloadPath);
      if (mounted) await _loadCurrentFolder();
      final display = item.kind == TrashItemKind.canvas
          ? CanvasFolder.stripCanvasExtension(res.finalName)
          : res.finalName;
      _toasts.show(res.renamedOnCollision
          ? 'Restored "$display" to ${item.originalLocationLabel}.'
          : 'Restored "${item.displayName}".');
    } catch (error) {
      _toasts.show("Couldn't restore \"${item.displayName}\": $error");
    } finally {
      _setBusy(false);
    }
  }

  Future<void> _confirmDeleteItem(TrashItem item) async {
    if (_busyAction) return;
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
    _setBusy(true);
    try {
      await _trash.deletePermanently(widget.rootPath, item.id);
      _previewByPath.remove(item.payloadPath);
      if (mounted) await _loadCurrentFolder();
    } catch (error) {
      _toasts.show("Couldn't permanently delete \"${item.displayName}\": $error");
    } finally {
      _setBusy(false);
    }
  }

  Future<void> _confirmEmptyTrash() async {
    if (_busyAction || _trashed.isEmpty) return;
    final count = _trashed.length;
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
    _setBusy(true);
    try {
      await _trash.emptyTrash(widget.rootPath);
      for (final item in _trashed) {
        _previewByPath.remove(item.payloadPath);
      }
      if (mounted) await _loadCurrentFolder();
    } catch (error) {
      _toasts.show("Couldn't empty Trash: $error");
    } finally {
      _setBusy(false);
    }
  }

  Future<void> _onTapRow(TrashItem item) async {
    if (_busyAction) return;
    final choice = await showDialog<_RowTapChoice>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(item.displayName, maxLines: 2, overflow: TextOverflow.ellipsis),
        content: Text(
          switch (item.kind) {
            TrashItemKind.canvas => 'Canvases in Trash cannot be opened for drawing. Restore it to open it again.',
            TrashItemKind.folder => 'Folders in Trash cannot be browsed here. Restore it to open it again.',
            TrashItemKind.sound => 'No canvas uses this recording any more.',
            TrashItemKind.pdf => 'No canvas uses this PDF any more. Restore it to use it in a canvas again.',
          },
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: TextButton.styleFrom(
              minimumSize: const Size(64, 48),
            ),
            child: const Text('Cancel'),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(_RowTapChoice.deleteForever),
            style: TextButton.styleFrom(
              foregroundColor: BrandTokens.of(ctx).danger,
              minimumSize: const Size(80, 48),
            ),
            child: const Text('Delete permanently'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(_RowTapChoice.restore),
            style: FilledButton.styleFrom(minimumSize: const Size(80, 48)),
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
      title: Text(title),
      content: Text(body),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          style: TextButton.styleFrom(
            minimumSize: const Size(68, 48),
          ),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          style: FilledButton.styleFrom(
            backgroundColor: BrandTokens.of(context).danger,
            minimumSize: const Size(96, 48),
          ),
          child: Text(confirmLabel),
        ),
      ],
    );
  }
}
