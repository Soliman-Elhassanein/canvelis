part of '../canvases.dart';

extension _EntryActions on _CanvasesScreenState {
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
    final state = CanvasFileState.of(entry.kind, preview?.status);
    if (state.canOpen) {
      await widget.onOpenCanvas(entry.path, origin: origin);
    } else {
      await _showUnreadableInfo(entry, state);
    }
  }

  Future<void> _showUnreadableInfo(FolderEntry entry, CanvasFileState state) async {
    await showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(state.dialogHeading),
        content: Text(state.dialogMessage(entry.reason)),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(),
            style: FilledButton.styleFrom(
              backgroundColor: BrandTokens.of(ctx).ink,
              minimumSize: const Size(80, 48),
            ),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  Future<void> _createCanvas({bool setup = false}) async {
    if (_busyAction) return;
    _setBusy(true);
    try {
      final create = setup ? (widget.onSetupNewCanvas ?? widget.onNewCanvas) : widget.onNewCanvas;
      await create(_currentPath);
    } finally {
      _setBusy(false);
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
    final parent = LibraryPaths.rawParent(entry.path) ?? _currentPath;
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

    _setBusy(true);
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
      _setBusy(false);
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

    _setBusy(true);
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
      _setBusy(false);
    }
  }

  Future<void> _deleteToTrash(FolderEntry entry) async {
    if (_busyAction) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    _setBusy(true);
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
      _setBusy(false);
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
}

enum _EntryMenuAction { open, rename, move, copy, delete }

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
            minimumSize: const Size(64, 48),
          ),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          style: FilledButton.styleFrom(
            backgroundColor: BrandTokens.of(context).ink,
            minimumSize: const Size(76, 48),
          ),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }
}
