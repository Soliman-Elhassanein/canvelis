import 'dart:io';

import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'src/rust/api.dart' as core;

enum FolderEntryKind { folder, canvas, corrupt, cantAccess, newerVersion }

class FolderEntry {
  const FolderEntry({
    required this.name,
    required this.path,
    required this.kind,
    required this.modified,
    this.reason,
  });

  final String name;
  final String path;
  final FolderEntryKind kind;
  final DateTime modified;
  final String? reason;
}

class Breadcrumb {
  const Breadcrumb({required this.label, required this.path});

  final String label;
  final String path;
}

class CanvasFolder {
  static String _normalizeDir(String path) {
    var clean = path.replaceAll(RegExp(r'/+$'), '');
    return clean.isEmpty ? '/' : clean;
  }

  static String _resolveDir(String path) {
    try {
      return _normalizeDir(Directory(path).resolveSymbolicLinksSync());
    } on FileSystemException {
      return _normalizeDir(path);
    }
  }

  static bool isInsideRoot(String rootPath, String candidatePath) =>
      _isInsideOrSame(_resolveDir(rootPath), _resolveDir(candidatePath));

  static bool isReadable(String path) {
    try {
      final dir = Directory(path);
      if (!dir.existsSync()) return false;
      dir.listSync(followLinks: false);
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static bool _isInsideOrSame(String root, String candidate) {
    final r = _normalizeDir(root);
    final c = _normalizeDir(candidate);
    if (r == '/') return c.startsWith('/');
    return c == r || c.startsWith('$r/');
  }

  static bool _isSameOrAncestor(String candidate, String current) {
    final cand = _normalizeDir(candidate);
    final curr = _normalizeDir(current);
    if (cand == '/') return true;
    return curr == cand || curr.startsWith('$cand/');
  }

  static String _basename(String path) {
    final clean = _normalizeDir(path);
    final idx = clean.lastIndexOf('/');
    return idx < 0 ? clean : clean.substring(idx + 1);
  }

  static bool _isCanvasFile(String name) => name.toLowerCase().endsWith('.cnvl');

  static String stripCanvasExtension(String name) =>
      _isCanvasFile(name) ? name.substring(0, name.length - 5) : name;

  static String _accessReason(Object error) {
    if (error is FileSystemException) {
      final code = error.osError?.errorCode;
      if (code == 13 || code == 1) return 'no permission';
      if (code == 2) return 'not found';
      if (code == 11 || code == 16) return 'locked';
      if (error.message.isNotEmpty) return error.message;
    }
    return 'unreadable';
  }

  static Future<List<FolderEntry>> list(String rootPath, String currentPath) async {
    final rootDir = Directory(rootPath);
    final currentDir = Directory(currentPath);
    final realRoot = await rootDir.resolveSymbolicLinks();
    final realCurrent = await currentDir.resolveSymbolicLinks();
    if (!_isInsideOrSame(realRoot, realCurrent)) {
      throw StateError('folder is outside the canvas folder');
    }

    final folders = <FolderEntry>[];
    final files = <FolderEntry>[];

    await for (final entity in Directory(realCurrent).list(followLinks: false)) {
      final base = _basename(entity.path);
      if (base.isEmpty || base.startsWith('.')) continue;

      if (entity is Link) {
        final String resolved;
        try {
          resolved = await File(entity.path).resolveSymbolicLinks();
        } catch (_) {
          continue;
        }
        if (!_isInsideOrSame(realRoot, resolved)) continue;
        final targetType = FileSystemEntity.typeSync(resolved, followLinks: true);
        if (targetType == FileSystemEntityType.directory) {
          if (_isSameOrAncestor(resolved, realCurrent)) continue;
          final stat = await Directory(resolved).stat();
          folders.add(FolderEntry(
            name: base,
            path: entity.path,
            kind: FolderEntryKind.folder,
            modified: stat.modified,
          ));
        } else if (targetType == FileSystemEntityType.file && _isCanvasFile(base)) {
          files.add(await _inspectFile(entity.path, base));
        }
        continue;
      }

      if (entity is Directory) {
        final stat = await entity.stat();
        folders.add(FolderEntry(
          name: base,
          path: entity.path,
          kind: FolderEntryKind.folder,
          modified: stat.modified,
        ));
      } else if (entity is File && _isCanvasFile(base)) {
        files.add(await _inspectFile(entity.path, base));
      }
    }

    folders.sort((a, b) {
      final ci = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return ci != 0 ? ci : a.name.compareTo(b.name);
    });
    files.sort((a, b) {
      final byTime = b.modified.compareTo(a.modified);
      if (byTime != 0) return byTime;
      final ci = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return ci != 0 ? ci : a.name.compareTo(b.name);
    });
    return [...folders, ...files];
  }

  static Future<FolderEntry> _inspectFile(String path, String base) async {
    final name = stripCanvasExtension(base);
    DateTime modified;
    try {
      modified = (await File(path).stat()).modified;
    } catch (_) {
      modified = DateTime.fromMillisecondsSinceEpoch(0);
    }
    try {
      final bytes = await File(path).readAsBytes();
      final kind = switch (await core.inspectCanvasBytes(bytes: bytes)) {
        core.FileClass.readable => FolderEntryKind.canvas,
        core.FileClass.corrupt => FolderEntryKind.corrupt,
        core.FileClass.newerVersion => FolderEntryKind.newerVersion,
      };
      return FolderEntry(
        name: name,
        path: path,
        kind: kind,
        modified: modified,
        reason: kind == FolderEntryKind.newerVersion ? "Can't open: made by a newer version" : null,
      );
    } catch (error) {
      return FolderEntry(
        name: name,
        path: path,
        kind: FolderEntryKind.cantAccess,
        modified: modified,
        reason: _accessReason(error),
      );
    }
  }

  static List<Breadcrumb> breadcrumbs(String rootPath, String currentPath) {
    final root = _resolveDir(rootPath);
    final curr = _resolveDir(currentPath);
    final crumbs = [Breadcrumb(label: 'Canvases', path: root)];
    if (!_isInsideOrSame(root, curr) || root == curr) return crumbs;

    final rel = root == '/' ? curr.substring(1) : curr.substring(root.length + 1);
    var built = root == '/' ? '' : root;
    for (final part in rel.split('/')) {
      if (part.isEmpty) continue;
      built = '$built/$part';
      crumbs.add(Breadcrumb(label: part, path: built));
    }
    return crumbs;
  }

  static String? parentPath(String rootPath, String currentPath) {
    final root = _resolveDir(rootPath);
    final curr = _resolveDir(currentPath);
    if (curr == root || !_isInsideOrSame(root, curr)) return null;
    final idx = curr.lastIndexOf('/');
    if (idx <= 0) return root;
    final parent = curr.substring(0, idx);
    return _isInsideOrSame(root, parent) ? parent : root;
  }

  static Future<String> nextCanvasPath(String folderPath, {String base = 'Untitled canvas'}) async {
    final dir = _normalizeDir(folderPath);
    var candidate = '$dir/$base.cnvl';
    if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
      return candidate;
    }
    for (var n = 2; ; n++) {
      candidate = '$dir/$base $n.cnvl';
      if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
        return candidate;
      }
    }
  }

  static bool isValidEntryName(String name) =>
      name.trim().isNotEmpty &&
      name != '.' &&
      name != '..' &&
      !name.startsWith('.') &&
      !name.contains('/') &&
      !name.contains('\x00');

  static Future<String> createFolder(String rootPath, String currentPath, String name) async {
    if (!isValidEntryName(name)) {
      throw const FormatException('Enter a valid folder name');
    }
    final realRoot = await Directory(rootPath).resolveSymbolicLinks();
    final realCurrent = await Directory(currentPath).resolveSymbolicLinks();
    if (!_isInsideOrSame(realRoot, realCurrent)) {
      throw StateError('folder is outside the canvas folder');
    }
    final dest = '${_normalizeDir(realCurrent)}/${name.trim()}';
    if (FileSystemEntity.typeSync(dest, followLinks: false) != FileSystemEntityType.notFound) {
      throw const FileSystemException('A folder or file with that name already exists');
    }
    await Directory(dest).create();
    return dest;
  }

  static Future<core.RenameFileOut> renameCanvas(String path, String newBaseName) async {
    if (!isValidEntryName(newBaseName)) {
      return const core.RenameFileOut(status: core.RenameStatus.invalid);
    }
    final trimmed = newBaseName.trim();
    final fileName = _isCanvasFile(trimmed) ? trimmed : '$trimmed.cnvl';
    if (!platform.isLinuxCanvasFileSupported) {
      return const core.RenameFileOut(status: core.RenameStatus.unsupported);
    }
    return core.canvasFileRenamePath(path: path, newName: fileName);
  }
}
