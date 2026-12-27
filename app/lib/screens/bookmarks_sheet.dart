import 'package:flutter/material.dart';

import '../src/rust/api.dart' show BookmarkOut;
import '../theme/brand.dart';
import '../theme/zoom_label.dart';

class _NameDialog extends StatefulWidget {
  const _NameDialog(this.initial, this.save);

  final String initial;
  final String? Function(String) save;

  @override
  State<_NameDialog> createState() => _NameDialogState();
}

class _NameDialogState extends State<_NameDialog> {
  late final _controller = TextEditingController(text: widget.initial);
  String? _error;

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _submit() {
    final error = widget.save(_controller.text);
    if (error == null) {
      Navigator.of(context).pop(true);
    } else {
      setState(() => _error = error);
    }
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
    insetPadding: const EdgeInsets.all(20),
    constraints: const BoxConstraints.tightFor(width: 316),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(24)),
    title: const Text('Rename bookmark'),
    content: TextField(
      key: const ValueKey('bookmark-name-field'),
      controller: _controller,
      autofocus: true,
      maxLength: 80,
      decoration: InputDecoration(errorText: _error, errorMaxLines: 3, border: const OutlineInputBorder()),
      onSubmitted: (_) => _submit(),
    ),
    actions: [
      TextButton(onPressed: () => Navigator.of(context).pop(false), child: const Text('Cancel')),
      FilledButton(
        key: const ValueKey('bookmark-save-button'),
        onPressed: _submit,
        style: FilledButton.styleFrom(
          minimumSize: const Size(76, 48),
          shape: const StadiumBorder(),
        ),
        child: const Text('Save'),
      ),
    ],
  );
}

class BookmarksSection extends StatelessWidget {
  const BookmarksSection({
    super.key,
    required this.items,
    required this.onHome,
    required this.onRenameBookmark,
    required this.onDeleteBookmark,
    required this.onJumpBookmark,
  });

  final List<BookmarkOut> items;
  final VoidCallback onHome;
  final String? Function(int index, String newName) onRenameBookmark;
  final ValueChanged<int> onDeleteBookmark;
  final ValueChanged<int> onJumpBookmark;

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 2, 12, 12),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          OutlinedButton.icon(
            onPressed: onHome,
            style: OutlinedButton.styleFrom(
              alignment: AlignmentDirectional.centerStart,
              minimumSize: const Size(0, 40),
              tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              padding: const EdgeInsets.symmetric(horizontal: 12),
              foregroundColor: BrandTokens.of(context).ink,
              side: BorderSide(color: BrandTokens.of(context).line),
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            icon: const Icon(Icons.home_outlined, size: 20),
            label: const Text('Home', style: TextStyle(fontWeight: FontWeight.w600)),
          ),
          for (final item in items)
            Card(
              elevation: 0,
              margin: const EdgeInsets.only(top: 6),
              color: BrandTokens.of(context).surface,
              shape: RoundedRectangleBorder(
                borderRadius: BorderRadius.circular(10),
                side: BorderSide(color: BrandTokens.of(context).line),
              ),
              child: InkWell(
                borderRadius: BorderRadius.circular(10),
                onTap: () => onJumpBookmark(item.index),
                child: ConstrainedBox(
                  constraints: const BoxConstraints(minHeight: 48),
                  child: Padding(
                    padding: const EdgeInsets.only(left: 12, right: 4),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            item.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              fontSize: 14,
                              fontWeight: FontWeight.w600,
                              color: BrandTokens.of(context).ink,
                            ),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Container(
                          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                          decoration: BoxDecoration(
                            color: BrandTokens.of(context).desk,
                            borderRadius: BorderRadius.circular(6),
                          ),
                          child: ZoomLabel(
                            item.zoomLabel,
                            style: TextStyle(
                              fontSize: 11,
                              fontWeight: FontWeight.w600,
                              color: BrandTokens.of(context).ink,
                            ),
                          ),
                        ),
                        IconButton(
                          tooltip: 'Rename ${item.name}',
                          onPressed: () => showDialog<bool>(
                            context: context,
                            builder: (_) => _NameDialog(item.name, (name) => onRenameBookmark(item.index, name)),
                          ),
                          icon: Icon(
                            Icons.edit_outlined,
                            size: 20,
                            color: BrandTokens.of(context).ink,
                            semanticLabel: 'Rename ${item.name}',
                          ),
                        ),
                        IconButton(
                          tooltip: 'Delete ${item.name}',
                          onPressed: () => onDeleteBookmark(item.index),
                          icon: Icon(
                            Icons.delete_outline,
                            size: 20,
                            color: BrandTokens.of(context).ink,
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
      ),
    );
  }
}
