import 'dart:async';

import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import 'canvases.dart';
import '../theme/brand.dart';

Future<String?> showFolderPickerDialog({
  required BuildContext context,
  required String rootPath,
  required String initialFolderPath,
  required String title,
  required String confirmLabel,
  required bool isMove,
  String? currentParentPath,
  String? blockedFolderPath,
}) => showDialog<String>(
  context: context,
  builder: (ctx) => FolderPickerDialog(
    rootPath: rootPath,
    initialFolderPath: initialFolderPath,
    title: title,
    confirmLabel: confirmLabel,
    isMove: isMove,
    currentParentPath: currentParentPath,
    blockedFolderPath: blockedFolderPath,
  ),
);

class FolderPickerDialog extends StatefulWidget {
  const FolderPickerDialog({
    super.key,
    required this.rootPath,
    required this.initialFolderPath,
    required this.title,
    required this.confirmLabel,
    required this.isMove,
    this.currentParentPath,
    this.blockedFolderPath,
  });

  final String rootPath;
  final String initialFolderPath;
  final String title;
  final String confirmLabel;
  final bool isMove;
  final String? currentParentPath;
  final String? blockedFolderPath;

  @override
  State<FolderPickerDialog> createState() => _FolderPickerDialogState();
}

class _FolderPickerDialogState extends State<FolderPickerDialog> {
  late String _browsingPath = CanvasFolder.isInsideRoot(widget.rootPath, widget.initialFolderPath)
      ? widget.initialFolderPath
      : widget.rootPath;
  List<FolderEntry> _subfolders = const [];
  bool _loading = true;
  String? _error;
  int _generation = 0;

  bool get _isSameAsCurrentParent =>
      widget.isMove &&
      widget.currentParentPath != null &&
      CanvasFolder.normalizeDir(_resolvePath(_browsingPath)) ==
          CanvasFolder.normalizeDir(_resolvePath(widget.currentParentPath!));

  bool get _isInsideBlocked {
    final blocked = widget.blockedFolderPath;
    if (!widget.isMove || blocked == null) return false;
    return CanvasFolder.isInsideOrSameDir(_resolvePath(blocked), _resolvePath(_browsingPath));
  }

  static String _resolvePath(String path) => CanvasFolder.resolveDir(path);

  bool _isBlockedCandidate(String candidatePath) {
    final blocked = widget.blockedFolderPath;
    if (!widget.isMove || blocked == null) return false;
    return CanvasFolder.isInsideRoot(blocked, candidatePath);
  }

  @override
  void initState() {
    super.initState();
    if (_isInsideBlocked) {
      _browsingPath = widget.rootPath;
    }
    unawaited(_loadFolders());
  }

  Future<void> _loadFolders() async {
    final gen = ++_generation;
    if (mounted) {
      setState(() {
        _loading = true;
        _error = null;
      });
    }
    try {
      final folders = await CanvasFolder.listSubfolders(widget.rootPath, _browsingPath);
      if (!mounted || gen != _generation) return;
      setState(() {
        _subfolders = folders;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || gen != _generation) return;
      setState(() {
        _subfolders = const [];
        _loading = false;
        _error = "Couldn't read subfolders: $error";
      });
    }
  }

  Future<void> _openFolder(String path) async {
    if (_isBlockedCandidate(path)) return;
    _browsingPath = path;
    await _loadFolders();
  }

  @override
  Widget build(BuildContext context) {
    final breadcrumbs = CanvasFolder.breadcrumbs(widget.rootPath, _browsingPath);
    final confirmDisabled = _isSameAsCurrentParent || _isInsideBlocked;

    return AlertDialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      title: Text(widget.title, maxLines: 2, overflow: TextOverflow.ellipsis),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 500, maxHeight: 420),
        child: SizedBox(
          width: double.maxFinite,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Container(
                decoration: BoxDecoration(
                  color: BrandTokens.of(context).desk,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(color: BrandTokens.of(context).line),
                ),
                clipBehavior: Clip.antiAlias,
                child: CanvasBreadcrumbBar(
                  breadcrumbs: breadcrumbs,
                  onTapBreadcrumb: _openFolder,
                  constrainedWidth: false,
                ),
              ),
              const SizedBox(height: 10),
              Flexible(
                child: _buildList(),
              ),
              if (_isSameAsCurrentParent) ...[
                const SizedBox(height: 8),
                Text(
                  'Already in this folder. Pick another folder or Canvases.',
                  style: TextStyle(fontSize: 13, color: BrandTokens.of(context).graphite),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(68, 48),
          ),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: confirmDisabled ? null : () => Navigator.of(context).pop(_browsingPath),
          style: FilledButton.styleFrom(
            backgroundColor: BrandTokens.of(context).ink,
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(96, 48),
          ),
          child: Text(widget.confirmLabel),
        ),
      ],
    );
  }

  Widget _buildList() {
    if (_loading) {
      return const Padding(
        padding: EdgeInsets.all(24),
        child: Center(child: CircularProgressIndicator()),
      );
    }
    if (_error != null) {
      return Padding(
        padding: const EdgeInsets.all(16),
        child: Text(_error!, style: TextStyle(color: BrandTokens.of(context).danger)),
      );
    }
    if (_subfolders.isEmpty) {
      return Padding(
        padding: EdgeInsets.symmetric(vertical: 24, horizontal: 12),
        child: Text(
          'No subfolders inside this folder.',
          textAlign: TextAlign.center,
          style: TextStyle(fontSize: 14, color: BrandTokens.of(context).graphite),
        ),
      );
    }

    return ListView.separated(
      shrinkWrap: true,
      itemCount: _subfolders.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final folder = _subfolders[index];
        final blocked = _isBlockedCandidate(folder.path);
        return Semantics(
          button: !blocked,
          enabled: !blocked,
          label: blocked ? "${folder.name}, can't move into itself" : 'Open folder ${folder.name}',
          child: Tooltip(
            message: blocked ? "Can't move into itself" : 'Open ${folder.name}',
            child: Opacity(
              opacity: blocked ? 0.52 : 1.0,
              child: Material(
                color: BrandTokens.of(context).desk,
                shape: RoundedRectangleBorder(
                  borderRadius: BorderRadius.circular(10),
                  side: BorderSide(color: BrandTokens.of(context).line),
                ),
                child: InkWell(
                  onTap: blocked ? null : () => _openFolder(folder.path),
                  borderRadius: BorderRadius.circular(10),
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(minHeight: 54),
                    child: Padding(
                      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                      child: Row(
                        children: [
                          Icon(
                            Icons.folder_outlined,
                            color: blocked ? BrandTokens.of(context).graphite : BrandTokens.of(context).ink,
                            size: 22,
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                Text(
                                  folder.name,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    fontSize: 15,
                                    fontWeight: FontWeight.w600,
                                    color: BrandTokens.of(context).ink,
                                  ),
                                ),
                                if (blocked)
                                  Text(
                                    "Can't move into itself",
                                    style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
                                  ),
                              ],
                            ),
                          ),
                          if (!blocked) Icon(Icons.chevron_right, color: BrandTokens.of(context).graphite),
                        ],
                      ),
                    ),
                  ),
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}
