import 'dart:io';

import 'library_paths.dart';

class PdfLinks {
  PdfLinks(this._root, this._canvas);

  String? _root;
  String? _canvas;
  String? get root => _root;
  String? get canvas => _canvas;
  int _revision = 0;
  int get revision => _revision;
  final _picked = <String>{};
  final _relative = <String>{};

  bool update(String? root, String? canvas, {required bool sameCanvas}) {
    if (sameCanvas && _root == root && _canvas == canvas) return false;
    final directory = _directory;
    final previous = _root;
    _root = root;
    _canvas = canvas;
    _revision++;
    if (sameCanvas && previous == root && directory != null && directory == _directory) return false;
    _picked.clear();
    _relative.clear();
    return true;
  }

  String readerKey(String link) => resolve(link) ?? '\x00original/$link';

  static String missingCopy(String name) => '\x00copy/$name';

  static bool blocked(String key) => key.startsWith('\x00');

  void guardCopy(String path) => _relative.add(path);

  bool isPortable(String path) => _relative.contains(path);

  String? get _directory => canvas == null ? null : LibraryPaths.rawParent(canvas!);

  String picked(String path) {
    final directory = _directory;
    if (directory == null || !LibraryPaths.isFullAbsolute(path)) return path;
    final context = LibraryPaths.context;
    final link = context.split(context.relative(path, from: directory)).join('/');
    if (!_portable(link) || !LibraryPaths.equals(context.join(directory, link), path)) return path;
    _picked.add(context.normalize(path));
    _relative.add(context.normalize(path));
    return link;
  }

  String? resolve(String link) {
    if (link.startsWith('content://') || LibraryPaths.isFullAbsolute(link)) return link;
    final directory = _directory;
    if (directory == null || !_portable(link)) return null;
    final context = LibraryPaths.context;
    final path = context.normalize(context.join(directory, link));
    if (context.split(context.relative(path, from: directory)).join('/') != link) return null;
    final library = root;
    if (!_picked.contains(path) && (library == null || !LibraryPaths.isInsideOrSame(library, directory) ||
        !LibraryPaths.isInsideOrSame(library, path))) {
      return null;
    }
    _relative.add(path);
    return path;
  }

  static bool isCopyName(String name) => !name.contains('/') && _portable(name);

  static bool _portable(String link) {
    if (!link.toLowerCase().endsWith('.pdf') || link.contains(RegExp(r'[:\\\x00]'))) return false;
    var ascending = true;
    for (final part in link.split('/')) {
      if (ascending && part == '..') continue;
      ascending = false;
      if (!LibraryPaths.isSafeSegment(part) || part.endsWith('.') || part.endsWith(' ')) return false;
    }
    return true;
  }

  static bool regularFile(String path) {
    try {
      final file = File(path);
      return LibraryPaths.equals(file.absolute.path, file.resolveSymbolicLinksSync()) &&
          file.statSync().type == FileSystemEntityType.file;
    } on FileSystemException {
      return false;
    }
  }
}

String pdfFileName(String path) {
  if (path.startsWith('content://')) {
    final segments = Uri.tryParse(path)?.pathSegments;
    if (segments != null && segments.isNotEmpty) path = segments.last;
  }
  return path.split(RegExp(r'[/\\]')).last;
}
