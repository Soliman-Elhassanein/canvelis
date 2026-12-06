import 'package:flutter/material.dart';

import '../src/rust/api.dart' as core;

/// Opens the Bookmarks sheet/dialog with quick navigation actions and named canvas views.
Future<void> showBookmarksSheet({
  required BuildContext context,
  required double viewportWidth,
  required bool canViewBack,
  required List<core.BookmarkOut> Function() loadBookmarks,
  required String? Function(String name) onSaveBookmark,
  required String? Function(int index, String newName) onRenameBookmark,
  required void Function(int index) onDeleteBookmark,
  required void Function(int index) onJumpBookmark,
  required VoidCallback onFitAll,
  required VoidCallback onViewBack,
  required VoidCallback onHome,
}) {
  Widget body(BuildContext sheetContext) => _BookmarksBody(
    initialCanViewBack: canViewBack,
    loadBookmarks: loadBookmarks,
    onSaveBookmark: onSaveBookmark,
    onRenameBookmark: onRenameBookmark,
    onDeleteBookmark: onDeleteBookmark,
    onJumpBookmark: (idx) {
      onJumpBookmark(idx);
      Navigator.of(sheetContext).pop();
    },
    onFitAll: () {
      onFitAll();
      Navigator.of(sheetContext).pop();
    },
    onViewBack: () {
      onViewBack();
      Navigator.of(sheetContext).pop();
    },
    onHome: () {
      onHome();
      Navigator.of(sheetContext).pop();
    },
    onClose: () => Navigator.of(sheetContext).pop(),
  );

  if (viewportWidth < 600) {
    return showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      useSafeArea: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(16)),
      ),
      builder: body,
    );
  }

  return showDialog<void>(
    context: context,
    builder: (dialogContext) => Dialog(
      backgroundColor: Colors.white,
      surfaceTintColor: Colors.white,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420, maxHeight: 620),
        child: body(dialogContext),
      ),
    ),
  );
}

class _BookmarksBody extends StatefulWidget {
  const _BookmarksBody({
    required this.initialCanViewBack,
    required this.loadBookmarks,
    required this.onSaveBookmark,
    required this.onRenameBookmark,
    required this.onDeleteBookmark,
    required this.onJumpBookmark,
    required this.onFitAll,
    required this.onViewBack,
    required this.onHome,
    required this.onClose,
  });

  final bool initialCanViewBack;
  final List<core.BookmarkOut> Function() loadBookmarks;
  final String? Function(String name) onSaveBookmark;
  final String? Function(int index, String newName) onRenameBookmark;
  final void Function(int index) onDeleteBookmark;
  final void Function(int index) onJumpBookmark;
  final VoidCallback onFitAll;
  final VoidCallback onViewBack;
  final VoidCallback onHome;
  final VoidCallback onClose;

  @override
  State<_BookmarksBody> createState() => _BookmarksBodyState();
}

class _BookmarksBodyState extends State<_BookmarksBody> {
  final _controller = TextEditingController();
  late List<core.BookmarkOut> _items = widget.loadBookmarks();
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _handleSave() {
    final error = widget.onSaveBookmark(_controller.text);
    if (error != null) {
      setState(() => _error = error);
      return;
    }
    _controller.clear();
    setState(() {
      _error = null;
      _items = widget.loadBookmarks();
    });
  }

  Future<void> _handleRename(core.BookmarkOut item) async {
    final nameController = TextEditingController(text: item.name);
    String? dialogError;
    final renamed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setDialogState) {
          void submit() {
            final error = widget.onRenameBookmark(item.index, nameController.text);
            if (error != null) {
              setDialogState(() => dialogError = error);
              return;
            }
            Navigator.of(dialogContext).pop(true);
          }

          return AlertDialog(
            backgroundColor: Colors.white,
            surfaceTintColor: Colors.white,
            title: const Text('Rename bookmark'),
            content: TextField(
              controller: nameController,
              autofocus: true,
              maxLength: 80,
              decoration: InputDecoration(
                hintText: 'Bookmark name',
                errorText: dialogError,
                border: const OutlineInputBorder(),
              ),
              onSubmitted: (_) => submit(),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                style: TextButton.styleFrom(minimumSize: const Size(64, 48)),
                child: const Text('Cancel'),
              ),
              FilledButton(
                onPressed: submit,
                style: FilledButton.styleFrom(
                  backgroundColor: const Color(0xFF3F51B5),
                  minimumSize: const Size(64, 48),
                ),
                child: const Text('Save'),
              ),
            ],
          );
        },
      ),
    );
    nameController.dispose();
    if (renamed == true && mounted) {
      setState(() {
        _error = null;
        _items = widget.loadBookmarks();
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final bottomInset = MediaQuery.viewInsetsOf(context).bottom;
    return Padding(
      padding: EdgeInsets.only(bottom: bottomInset),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(20, 12, 8, 8),
            child: Row(
              children: [
                const Expanded(
                  child: Text(
                    'Bookmarks',
                    style: TextStyle(
                      fontSize: 18,
                      fontWeight: FontWeight.w600,
                      color: Color(0xFF1D1D1F),
                    ),
                  ),
                ),
                IconButton(
                  tooltip: 'Close',
                  style: IconButton.styleFrom(
                    visualDensity: VisualDensity.standard,
                    minimumSize: const Size(48, 48),
                  ),
                  icon: const Icon(
                    Icons.close,
                    color: Color(0xFF1D1D1F),
                    semanticLabel: 'Close bookmarks',
                  ),
                  onPressed: widget.onClose,
                ),
              ],
            ),
          ),
          const Divider(height: 1, color: Color(0xFFE3E3E6)),
          Flexible(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      OutlinedButton.icon(
                        onPressed: widget.onFitAll,
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          minimumSize: const Size(88, 48),
                          foregroundColor: const Color(0xFF1D1D1F),
                          side: const BorderSide(color: Color(0xFFE3E3E6)),
                        ),
                        icon: const Icon(Icons.fit_screen_outlined, size: 18),
                        label: const Text('Fit all'),
                      ),
                      OutlinedButton.icon(
                        onPressed: widget.initialCanViewBack ? widget.onViewBack : null,
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          minimumSize: const Size(88, 48),
                          foregroundColor: const Color(0xFF1D1D1F),
                          side: const BorderSide(color: Color(0xFFE3E3E6)),
                        ),
                        icon: const Icon(Icons.u_turn_left, size: 18),
                        label: const Text('Previous'),
                      ),
                      OutlinedButton.icon(
                        onPressed: widget.onHome,
                        style: OutlinedButton.styleFrom(
                          visualDensity: VisualDensity.standard,
                          minimumSize: const Size(80, 48),
                          foregroundColor: const Color(0xFF1D1D1F),
                          side: const BorderSide(color: Color(0xFFE3E3E6)),
                        ),
                        icon: const Icon(Icons.center_focus_strong, size: 18),
                        label: const Text('Home'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 14),
                  Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Expanded(
                        child: TextField(
                          key: const ValueKey('bookmark-name-field'),
                          controller: _controller,
                          maxLength: 80,
                          decoration: InputDecoration(
                            hintText: 'Bookmark name',
                            errorText: _error,
                            isDense: true,
                            border: const OutlineInputBorder(),
                          ),
                          onSubmitted: (_) => _handleSave(),
                        ),
                      ),
                      const SizedBox(width: 8),
                      FilledButton(
                        key: const ValueKey('bookmark-save-button'),
                        onPressed: _handleSave,
                        style: FilledButton.styleFrom(
                          backgroundColor: const Color(0xFF3F51B5),
                          visualDensity: VisualDensity.standard,
                          minimumSize: const Size(76, 48),
                        ),
                        child: const Text('Save'),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  if (_items.isEmpty)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 20),
                      child: Text(
                        'No bookmarks yet.',
                        textAlign: TextAlign.center,
                        style: TextStyle(fontSize: 13, color: Color(0xFF5F6368)),
                      ),
                    )
                  else
                    for (final item in _items) ...[
                      Card(
                        elevation: 0,
                        margin: const EdgeInsets.only(bottom: 8),
                        color: Colors.white,
                        shape: RoundedRectangleBorder(
                          borderRadius: BorderRadius.circular(10),
                          side: const BorderSide(color: Color(0xFFE3E3E6)),
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(10),
                          onTap: () => widget.onJumpBookmark(item.index),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 52),
                            child: Padding(
                              padding: const EdgeInsets.only(left: 12, right: 4),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      item.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: const TextStyle(
                                        fontSize: 14,
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF1D1D1F),
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 8),
                                  Container(
                                    padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                                    decoration: BoxDecoration(
                                      color: const Color(0xFFE8EAF6),
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: Text(
                                      item.zoomLabel,
                                      style: const TextStyle(
                                        fontSize: 11,
                                        fontWeight: FontWeight.w600,
                                        color: Color(0xFF283593),
                                      ),
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Rename ${item.name}',
                                    style: IconButton.styleFrom(
                                      visualDensity: VisualDensity.standard,
                                      minimumSize: const Size(48, 48),
                                    ),
                                    onPressed: () => _handleRename(item),
                                    icon: Icon(
                                      Icons.edit_outlined,
                                      size: 20,
                                      color: const Color(0xFF1D1D1F),
                                      semanticLabel: 'Rename ${item.name}',
                                    ),
                                  ),
                                  IconButton(
                                    tooltip: 'Delete ${item.name}',
                                    style: IconButton.styleFrom(
                                      visualDensity: VisualDensity.standard,
                                      minimumSize: const Size(48, 48),
                                    ),
                                    onPressed: () {
                                      widget.onDeleteBookmark(item.index);
                                      setState(() {
                                        _error = null;
                                        _items = widget.loadBookmarks();
                                      });
                                    },
                                    icon: Icon(
                                      Icons.delete_outline,
                                      size: 20,
                                      color: const Color(0xFF1D1D1F),
                                      semanticLabel: 'Delete ${item.name}',
                                    ),
                                  ),
                                ],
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
        ],
      ),
    );
  }
}
