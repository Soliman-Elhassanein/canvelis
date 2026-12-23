import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'canvas/adapters/local_store.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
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

class MoveResult {
  const MoveResult({
    required this.path,
    required this.finalName,
    required this.renamedOnCollision,
    this.noOp = false,
  });

  final String path;
  final String finalName;
  final bool renamedOnCollision;
  final bool noOp;
}

class CopyResult {
  const CopyResult({
    required this.path,
    required this.finalName,
    required this.renamedOnCollision,
    required this.canvasesCopied,
  });

  final String path;
  final String finalName;
  final bool renamedOnCollision;
  final int canvasesCopied;
}

class SearchMatch {
  const SearchMatch({
    required this.name,
    required this.path,
    required this.relativeParent,
    required this.isFolder,
    required this.modified,
  });

  final String name;
  final String path;
  final String relativeParent;
  final bool isFolder;
  final DateTime modified;

  String get locationLabel =>
      relativeParent.isEmpty ? 'Canvases' : 'Canvases / ${relativeParent.replaceAll('/', ' / ')}';
}

class _CopiedFile {
  const _CopiedFile({required this.relPath, required this.sourcePath, required this.isCanvas});

  final String relPath;
  final String sourcePath;
  final bool isCanvas;
}

class CanvasFolder {
  static final math.Random _random = math.Random.secure();

  static String randomToken([int bytes = 4]) {
    final buf = StringBuffer();
    for (var i = 0; i < bytes; i++) {
      buf.write(_random.nextInt(256).toRadixString(16).padLeft(2, '0'));
    }
    return buf.toString();
  }

  static String normalizeDir(String path) {
    final clean = path.replaceAll(RegExp(r'/+$'), '');
    return clean.isEmpty ? '/' : clean;
  }

  static String resolveDir(String path) => _resolveDir(path);

  static String _resolveDir(String path) {
    try {
      return normalizeDir(Directory(path).resolveSymbolicLinksSync());
    } on FileSystemException {
      return normalizeDir(path);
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

  static const cannotSaveMessage = "Canvelis isn't allowed to save in that folder. Choose another folder.";

  static bool canSaveIn(String path) {
    final probe = File('${normalizeDir(path)}/.canvelis-${randomToken()}.tmp');
    try {
      probe.createSync(exclusive: true);
      probe.deleteSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static bool isInsideOrSameDir(String root, String candidate) => _isInsideOrSame(root, candidate);

  static bool _isInsideOrSame(String root, String candidate) {
    final r = normalizeDir(root);
    final c = normalizeDir(candidate);
    if (r == '/') return c.startsWith('/');
    return c == r || c.startsWith('$r/');
  }

  static bool _isSameOrAncestor(String candidate, String current) {
    final cand = normalizeDir(candidate);
    final curr = normalizeDir(current);
    if (cand == '/') return true;
    return curr == cand || curr.startsWith('$cand/');
  }

  static String basename(String path) {
    final clean = normalizeDir(path);
    final idx = clean.lastIndexOf('/');
    return idx < 0 ? clean : clean.substring(idx + 1);
  }

  static String? rawParent(String path) {
    final clean = normalizeDir(path);
    if (clean == '/') return null;
    final idx = clean.lastIndexOf('/');
    return idx <= 0 ? '/' : clean.substring(0, idx);
  }

  static String relativePathFrom(String realRoot, String realTarget) {
    final r = normalizeDir(realRoot);
    final t = normalizeDir(realTarget);
    if (r == t) return '';
    if (r == '/') return t.substring(1);
    return t.startsWith('$r/') ? t.substring(r.length + 1) : '';
  }

  static bool isCanvasFileName(String name) => name.toLowerCase().endsWith('.cnvl');

  static String withCanvasExtension(String name) => isCanvasFileName(name) ? name : '$name.cnvl';

  static String stripCanvasExtension(String name) =>
      isCanvasFileName(name) ? name.substring(0, name.length - 5) : name;

  static (String, String) _splitName(String storedName, {required bool isCanvasFile}) {
    if (isCanvasFile && isCanvasFileName(storedName)) {
      return (
        storedName.substring(0, storedName.length - 5),
        storedName.substring(storedName.length - 5),
      );
    }
    return (storedName, '');
  }

  static int _firstFreeIndex(
    Iterable<String> existingNames,
    String baseName,
    String extension,
  ) {
    final taken = existingNames.map((n) => n.toLowerCase()).toSet();
    var n = 1;
    while (taken.contains((n == 1 ? '$baseName$extension' : '$baseName $n$extension').toLowerCase())) {
      n++;
    }
    return n;
  }

  static String nextAvailableName(
    Iterable<String> existingNames,
    String baseName, {
    String extension = '',
  }) {
    final n = _firstFreeIndex(existingNames, baseName, extension);
    return n == 1 ? '$baseName$extension' : '$baseName $n$extension';
  }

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

  static Future<String> _resolveEntryRealParent(
    String realRoot,
    String entryPath, {
    bool rejectRoot = true,
  }) async {
    final parent = rawParent(entryPath);
    if (parent == null) {
      throw StateError('item is outside the canvas folder');
    }
    final realParent = normalizeDir(await Directory(parent).resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realParent)) {
      throw StateError('item is outside the canvas folder');
    }
    final base = basename(entryPath);
    if (base.isEmpty || base == '.' || base == '..') {
      throw StateError('invalid item path');
    }
    final cleanEntry = '${realParent == '/' ? '' : realParent}/$base';
    if (rejectRoot && cleanEntry == realRoot) {
      throw StateError('cannot operate on the canvas root folder');
    }
    if (FileSystemEntity.isLinkSync(cleanEntry)) {
      final resolved = _tryResolveLinkTarget(cleanEntry);
      if (resolved == null || !_isInsideOrSame(realRoot, resolved)) {
        throw StateError('symbolic links outside the canvas folder are not allowed');
      }
    }
    return cleanEntry;
  }

  static String? _tryResolveLinkTarget(String linkPath) {
    try {
      return normalizeDir(File(linkPath).resolveSymbolicLinksSync());
    } on FileSystemException {
      return null;
    }
  }

  static String _trashRoot(String realRoot) =>
      '${realRoot == '/' ? '' : realRoot}/.canvelis-trash';

  static const pdfFolderName = 'PDFs';

  static String pdfFolder(String rootPath) {
    final root = normalizeDir(rootPath);
    return '${root == '/' ? '' : root}/$pdfFolderName';
  }

  static Future<List<String>> unusedPdfs(String rootPath) async {
    final folder = pdfFolder(rootPath);
    if (!Directory(folder).existsSync()) return const [];
    return [for (final name in await core.unusedPdfs(root: rootPath, folder: folder)) '$folder/$name'];
  }

  static bool isPdfCopy(String realRoot, String path) =>
      rawParent(path) == pdfFolder(realRoot) && path.toLowerCase().endsWith('.pdf');

  static bool _holdsOnlyPdfs(String realRoot, String path) {
    if (path != pdfFolder(realRoot)) return false;
    try {
      final names = [
        for (final entity in Directory(path).listSync(followLinks: false))
          if (basename(entity.path) case final name when !name.startsWith('.')) name.toLowerCase(),
      ];
      return names.isNotEmpty && names.every((name) => name.endsWith('.pdf'));
    } on FileSystemException {
      return false;
    }
  }

  static Future<(List<FolderEntry>, List<(String, String)>)> _visibleChildren(
    String rootPath,
    String currentPath,
  ) async {
    final rootDir = Directory(rootPath);
    final currentDir = Directory(currentPath);
    final realRoot = normalizeDir(await rootDir.resolveSymbolicLinks());
    final realCurrent = normalizeDir(await currentDir.resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realCurrent)) {
      throw StateError('folder is outside the canvas folder');
    }

    final folders = <FolderEntry>[];
    final canvasFiles = <(String, String)>[];

    await for (final entity in Directory(realCurrent).list(followLinks: false)) {
      final base = basename(entity.path);
      if (base.isEmpty || base.startsWith('.')) continue;

      if (entity is Link) {
        final String resolved;
        try {
          resolved = normalizeDir(await File(entity.path).resolveSymbolicLinks());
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
        } else if (targetType == FileSystemEntityType.file && isCanvasFileName(base)) {
          canvasFiles.add((entity.path, base));
        }
        continue;
      }

      if (entity is Directory) {
        if (_holdsOnlyPdfs(realRoot, entity.path)) continue;
        final stat = await entity.stat();
        folders.add(FolderEntry(
          name: base,
          path: entity.path,
          kind: FolderEntryKind.folder,
          modified: stat.modified,
        ));
      } else if (entity is File && isCanvasFileName(base)) {
        canvasFiles.add((entity.path, base));
      }
    }

    return (folders, canvasFiles);
  }

  static Future<({int folders, int canvases, List<String> samples})> previewFolder(
    String rootPath,
    String folderPath,
  ) async {
    final (folders, canvases) = await _visibleChildren(rootPath, folderPath);
    canvases.sort((a, b) => a.$2.compareTo(b.$2));
    return (
      folders: folders.length,
      canvases: canvases.length,
      samples: [for (final (path, _) in canvases.take(3)) path],
    );
  }

  static Future<List<FolderEntry>> list(String rootPath, String currentPath) async {
    final (folders, canvasFiles) = await _visibleChildren(rootPath, currentPath);
    final files = await _inspectInBatches(canvasFiles);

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

  static Future<List<FolderEntry>> listSubfolders(String rootPath, String currentPath) async {
    final realRoot = normalizeDir(await Directory(rootPath).resolveSymbolicLinks());
    final realCurrent = normalizeDir(await Directory(currentPath).resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realCurrent)) {
      throw StateError('folder is outside the canvas folder');
    }

    final folders = <FolderEntry>[];
    await for (final entity in Directory(realCurrent).list(followLinks: false)) {
      final base = basename(entity.path);
      if (base.isEmpty || base.startsWith('.')) continue;
      if (entity is Directory && !_holdsOnlyPdfs(realRoot, entity.path)) {
        folders.add(FolderEntry(
          name: base,
          path: entity.path,
          kind: FolderEntryKind.folder,
          modified: DateTime.fromMillisecondsSinceEpoch(0),
        ));
      }
    }
    folders.sort((a, b) {
      final ci = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      return ci != 0 ? ci : a.name.compareTo(b.name);
    });
    return folders;
  }

  static const _maxConcurrentInspects = 32;

  static Future<List<FolderEntry>> _inspectInBatches(List<(String, String)> canvasFiles) async {
    final files = <FolderEntry>[];
    for (var i = 0; i < canvasFiles.length; i += _maxConcurrentInspects) {
      files.addAll(await Future.wait([
        for (final (path, base) in canvasFiles.skip(i).take(_maxConcurrentInspects)) _inspectFile(path, base),
      ]));
    }
    return files;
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
    final dir = normalizeDir(folderPath);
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

  static bool isValidEntryName(String name) {
    final trimmed = name.trim();
    return trimmed.isNotEmpty &&
        trimmed != '.' &&
        trimmed != '..' &&
        !trimmed.startsWith('.') &&
        !name.contains('/') &&
        !name.contains(r'\') &&
        !name.contains('\x00');
  }

  static Future<String> createFolder(String rootPath, String currentPath, String name) async {
    if (!isValidEntryName(name)) {
      throw const FormatException('Enter a valid folder name');
    }
    final realRoot = normalizeDir(await Directory(rootPath).resolveSymbolicLinks());
    final realCurrent = normalizeDir(await Directory(currentPath).resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realCurrent)) {
      throw StateError('folder is outside the canvas folder');
    }
    final dest = '$realCurrent/${name.trim()}';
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
    final fileName = withCanvasExtension(newBaseName.trim());
    if (!platform.isLinuxCanvasFileSupported) {
      return const core.RenameFileOut(status: core.RenameStatus.unsupported);
    }
    return core.canvasFileRenamePath(path: path, newName: fileName);
  }

  static Future<String> renameFolder(String rootPath, String folderPath, String newName) async {
    if (!isValidEntryName(newName)) {
      throw const FormatException('Use a valid name without / or \\.');
    }
    final realRoot = normalizeDir(await Directory(rootPath).resolveSymbolicLinks());
    final normalizedTarget = await _resolveEntryRealParent(realRoot, folderPath);
    if (_isInsideOrSame(_trashRoot(realRoot), normalizedTarget)) {
      throw StateError('cannot rename Trash');
    }
    final type = FileSystemEntity.typeSync(normalizedTarget, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      throw const FileSystemException('Folder could not be found');
    }
    final trimmed = newName.trim();
    if (trimmed == basename(normalizedTarget)) return normalizedTarget;

    final dest = '${normalizeDir(rawParent(normalizedTarget)!)}/$trimmed';
    if (platform.isLinuxCanvasFileSupported) {
      final result = await core.canvasFileRenamePath(path: normalizedTarget, newName: trimmed);
      switch (result.status) {
        case core.RenameStatus.ok:
          return result.handle?.path ?? dest;
        case core.RenameStatus.taken:
          throw FileSystemException('A folder or file named "$trimmed" already exists here.', dest);
        case core.RenameStatus.invalid:
          throw const FormatException('Use a valid name without / or \\.');
        case core.RenameStatus.failed:
          throw FileSystemException(result.message ?? 'Could not rename folder.', dest);
        case core.RenameStatus.unsupported:
          break;
      }
    }

    if (FileSystemEntity.typeSync(dest, followLinks: false) != FileSystemEntityType.notFound) {
      throw FileSystemException('A folder or file named "$trimmed" already exists here.', dest);
    }
    await Directory(normalizedTarget).rename(dest);
    return dest;
  }

  static Future<({String path, String finalName, bool renamed})> moveNoReplaceWithNumbering(
    String sourcePath,
    String destDirReal,
    String storedName, {
    required bool isCanvasFile,
  }) async {
    final cleanDestDir = normalizeDir(destDirReal);
    final existingNames = <String>[];
    for (final entity in Directory(cleanDestDir).listSync(followLinks: false)) {
      final name = basename(entity.path);
      if (name.isNotEmpty) existingNames.add(name);
    }
    final (base, ext) = _splitName(storedName, isCanvasFile: isCanvasFile);
    var n = _firstFreeIndex(existingNames, base, ext);

    for (var attempts = 0; attempts < 10000; attempts++) {
      final candidateName = n == 1 ? '$base$ext' : '$base $n$ext';
      final destPath = '${cleanDestDir == '/' ? '' : cleanDestDir}/$candidateName';
      if (platform.isLinuxCanvasFileSupported) {
        final out = await core.canvasFileMoveNoreplace(from: sourcePath, to: destPath);
        switch (out.status) {
          case core.MovePathStatus.ok:
            return (
              path: destPath,
              finalName: candidateName,
              renamed: candidateName != storedName,
            );
          case core.MovePathStatus.exists:
            n = n < 2 ? 2 : n + 1;
            continue;
          case core.MovePathStatus.notFound:
            throw FileSystemException('Item could not be found.', sourcePath);
          case core.MovePathStatus.failed:
            throw FileSystemException(out.message ?? 'Could not move item.', destPath);
          case core.MovePathStatus.unsupported:
            break;
        }
      }

      if (FileSystemEntity.typeSync(destPath, followLinks: false) != FileSystemEntityType.notFound) {
        n = n < 2 ? 2 : n + 1;
        continue;
      }
      final sourceType = FileSystemEntity.typeSync(sourcePath, followLinks: false);
      if (sourceType == FileSystemEntityType.directory) {
        await Directory(sourcePath).rename(destPath);
      } else {
        await File(sourcePath).rename(destPath);
      }
      return (
        path: destPath,
        finalName: candidateName,
        renamed: candidateName != storedName,
      );
    }
    throw FileSystemException('Could not find an available destination name.', cleanDestDir);
  }

  static Future<MoveResult> moveEntry(
    String rootPath,
    String sourcePath,
    String destinationFolderPath,
  ) async {
    final realRoot = normalizeDir(await Directory(rootPath).resolveSymbolicLinks());
    final cleanSource = await _resolveEntryRealParent(realRoot, sourcePath);
    if (_isInsideOrSame(_trashRoot(realRoot), cleanSource)) {
      throw StateError('cannot move Trash directly');
    }

    final sourceType = FileSystemEntity.typeSync(cleanSource, followLinks: false);
    if (sourceType == FileSystemEntityType.notFound) {
      throw FileSystemException('Item could not be found.', sourcePath);
    }

    final realDest = normalizeDir(await Directory(destinationFolderPath).resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realDest) || _isInsideOrSame(_trashRoot(realRoot), realDest)) {
      throw StateError('destination folder is outside the canvas folder');
    }

    if (sourceType == FileSystemEntityType.directory) {
      final realSource = normalizeDir(await Directory(cleanSource).resolveSymbolicLinks());
      if (_isInsideOrSame(realSource, realDest)) {
        throw const FormatException("You can't move a folder into itself.");
      }
    }

    final sourceBase = basename(cleanSource);
    final sourceParentReal = normalizeDir(rawParent(cleanSource)!);
    if (sourceParentReal == realDest) {
      return MoveResult(
        path: cleanSource,
        finalName: sourceBase,
        renamedOnCollision: false,
        noOp: true,
      );
    }

    final moved = await moveNoReplaceWithNumbering(
      cleanSource,
      realDest,
      sourceBase,
      isCanvasFile: sourceType == FileSystemEntityType.file,
    );
    return MoveResult(
      path: moved.path,
      finalName: moved.finalName,
      renamedOnCollision: moved.renamed,
    );
  }

  static Future<(Uint8List bytes, bool reIdentified)> _prepareCopyBytes(
    String sourceFilePath,
    bool isCanvas,
  ) async {
    final rawBytes = await File(sourceFilePath).readAsBytes();
    if (!isCanvas) return (rawBytes, false);
    final updated = await core.replaceCanvasId(
      bytes: rawBytes,
      newId: LocalStore.newCanvasId(),
    );
    return updated != null ? (updated, true) : (rawBytes, false);
  }

  static Future<CopyResult> copyEntry(
    String rootPath,
    String sourcePath,
    String destinationFolderPath,
  ) async {
    final realRoot = normalizeDir(await Directory(rootPath).resolveSymbolicLinks());
    final cleanSource = await _resolveEntryRealParent(realRoot, sourcePath);
    if (_isInsideOrSame(_trashRoot(realRoot), cleanSource)) {
      throw StateError('cannot copy Trash');
    }

    final sourceType = FileSystemEntity.typeSync(cleanSource, followLinks: false);
    if (sourceType == FileSystemEntityType.notFound) {
      throw FileSystemException('Item could not be found.', sourcePath);
    }

    final realDest = normalizeDir(await Directory(destinationFolderPath).resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realDest) || _isInsideOrSame(_trashRoot(realRoot), realDest)) {
      throw StateError('destination folder is outside the canvas folder');
    }

    final sourceBase = basename(cleanSource);
    final token = '${DateTime.now().microsecondsSinceEpoch}-${randomToken()}';
    final isDir =
        FileSystemEntity.typeSync(cleanSource, followLinks: true) == FileSystemEntityType.directory;

    if (!isDir) {
      final (_, ext) = _splitName(sourceBase, isCanvasFile: true);
      final stagePath = '${realDest == '/' ? '' : realDest}/.canvelis-copy-$token$ext';
      try {
        final (outBytes, reIdentified) = await _prepareCopyBytes(
          cleanSource,
          isCanvasFileName(sourceBase),
        );
        await File(stagePath).writeAsBytes(outBytes, flush: true);
        final placed = await moveNoReplaceWithNumbering(
          stagePath,
          realDest,
          sourceBase,
          isCanvasFile: true,
        );
        return CopyResult(
          path: placed.path,
          finalName: placed.finalName,
          renamedOnCollision: placed.renamed,
          canvasesCopied: reIdentified ? 1 : 0,
        );
      } finally {
        if (FileSystemEntity.typeSync(stagePath, followLinks: false) != FileSystemEntityType.notFound) {
          await safeDeleteInside(realRoot, stagePath);
        }
      }
    }

    final relDirs = <String>[];
    final files = <_CopiedFile>[];
    final queue = <(String dirPath, String relPrefix)>[(cleanSource, '')];
    while (queue.isNotEmpty) {
      final (dirPath, relPrefix) = queue.removeAt(0);
      await for (final entity in Directory(dirPath).list(followLinks: false)) {
        final base = basename(entity.path);
        if (base.isEmpty || base.startsWith('.')) continue;
        if (entity is Link) continue;
        final rel = relPrefix.isEmpty ? base : '$relPrefix/$base';
        if (entity is Directory) {
          relDirs.add(rel);
          queue.add((entity.path, rel));
        } else if (entity is File) {
          files.add(_CopiedFile(
            relPath: rel,
            sourcePath: entity.path,
            isCanvas: isCanvasFileName(base),
          ));
        }
      }
    }

    final stageRoot = '${realDest == '/' ? '' : realDest}/.canvelis-copy-$token';
    var copiedCanvases = 0;
    try {
      await Directory(stageRoot).create();
      for (final relDir in relDirs) {
        await Directory('$stageRoot/$relDir').create(recursive: true);
      }
      for (final file in files) {
        final (outBytes, reIdentified) = await _prepareCopyBytes(file.sourcePath, file.isCanvas);
        if (reIdentified) copiedCanvases++;
        await File('$stageRoot/${file.relPath}').writeAsBytes(outBytes, flush: true);
      }
      final placed = await moveNoReplaceWithNumbering(
        stageRoot,
        realDest,
        sourceBase,
        isCanvasFile: false,
      );
      return CopyResult(
        path: placed.path,
        finalName: placed.finalName,
        renamedOnCollision: placed.renamed,
        canvasesCopied: copiedCanvases,
      );
    } finally {
      if (FileSystemEntity.typeSync(stageRoot, followLinks: false) != FileSystemEntityType.notFound) {
        await safeDeleteInside(realRoot, stageRoot);
      }
    }
  }

  static Future<void> safeDeleteInside(String boundaryRealPath, String targetPath) async {
    final realBoundary = _resolveDir(boundaryRealPath);
    final cleanTarget = normalizeDir(targetPath);
    if (!_isInsideOrSame(realBoundary, cleanTarget) || cleanTarget == realBoundary) {
      throw StateError('target is outside the allowed folder');
    }
    final parent = rawParent(cleanTarget);
    if (parent == null || !_isInsideOrSame(realBoundary, _resolveDir(parent))) {
      throw StateError('target parent is outside the allowed folder');
    }

    final type = FileSystemEntity.typeSync(cleanTarget, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.link) {
      await Link(cleanTarget).delete();
      return;
    }
    if (type == FileSystemEntityType.file) {
      await File(cleanTarget).delete();
      return;
    }
    if (type == FileSystemEntityType.directory) {
      final realTargetDir = _resolveDir(cleanTarget);
      if (!_isInsideOrSame(realBoundary, realTargetDir) || realTargetDir == realBoundary) {
        throw StateError('target resolves outside the allowed folder');
      }
      await for (final child in Directory(cleanTarget).list(followLinks: false)) {
        await safeDeleteInside(realBoundary, child.path);
      }
      await Directory(cleanTarget).delete(recursive: false);
    }
  }

  static Future<List<SearchMatch>> search(
    String rootPath,
    String scopePath,
    String query, {
    bool searchAll = false,
  }) async {
    final trimmedQuery = query.trim();
    if (trimmedQuery.isEmpty) return const [];
    final needle = trimmedQuery.toLowerCase();

    final realRoot = normalizeDir(await Directory(rootPath).resolveSymbolicLinks());
    final startPath = searchAll ? rootPath : scopePath;
    final realStart = normalizeDir(await Directory(startPath).resolveSymbolicLinks());
    if (!_isInsideOrSame(realRoot, realStart)) {
      throw StateError('folder is outside the canvas folder');
    }
    final trashRoot = _trashRoot(realRoot);
    if (_isInsideOrSame(trashRoot, realStart)) return const [];

    final matches = <SearchMatch>[];
    final visitedDirs = <String>{realStart};
    final queue = <({String realDir, String relParent})>[
      (realDir: realStart, relParent: relativePathFrom(realRoot, realStart)),
    ];

    void addMatchIfMatched({
      required String displayName,
      required String fullPath,
      required String relParent,
      required bool isFolder,
      required FileSystemEntity entity,
    }) {
      if (!displayName.toLowerCase().contains(needle)) return;
      DateTime modified;
      try {
        modified = entity.statSync().modified;
      } catch (_) {
        modified = DateTime.fromMillisecondsSinceEpoch(0);
      }
      matches.add(SearchMatch(
        name: displayName,
        path: fullPath,
        relativeParent: relParent,
        isFolder: isFolder,
        modified: modified,
      ));
    }

    while (queue.isNotEmpty) {
      final current = queue.removeAt(0);
      List<FileSystemEntity> children;
      try {
        children = Directory(current.realDir).listSync(followLinks: false);
      } on FileSystemException {
        continue;
      }

      for (final entity in children) {
        final base = basename(entity.path);
        if (base.isEmpty || base.startsWith('.')) continue;

        if (entity is Link) {
          final resolved = _tryResolveLinkTarget(entity.path);
          if (resolved == null ||
              !_isInsideOrSame(realRoot, resolved) ||
              _isInsideOrSame(trashRoot, resolved)) {
            continue;
          }
          final targetType = FileSystemEntity.typeSync(resolved, followLinks: true);
          if (targetType == FileSystemEntityType.directory) {
            addMatchIfMatched(
              displayName: base,
              fullPath: entity.path,
              relParent: current.relParent,
              isFolder: true,
              entity: Directory(resolved),
            );
            if (visitedDirs.add(resolved)) {
              final nextRel = current.relParent.isEmpty ? base : '${current.relParent}/$base';
              queue.add((realDir: resolved, relParent: nextRel));
            }
          } else if (targetType == FileSystemEntityType.file && isCanvasFileName(base)) {
            addMatchIfMatched(
              displayName: stripCanvasExtension(base),
              fullPath: entity.path,
              relParent: current.relParent,
              isFolder: false,
              entity: File(resolved),
            );
          }
          continue;
        }

        if (entity is Directory) {
          if (_holdsOnlyPdfs(realRoot, entity.path)) continue;
          addMatchIfMatched(
            displayName: base,
            fullPath: entity.path,
            relParent: current.relParent,
            isFolder: true,
            entity: entity,
          );
          final realSub = _resolveDir(entity.path);
          if (_isInsideOrSame(realRoot, realSub) &&
              !_isInsideOrSame(trashRoot, realSub) &&
              visitedDirs.add(realSub)) {
            final nextRel = current.relParent.isEmpty ? base : '${current.relParent}/$base';
            queue.add((realDir: realSub, relParent: nextRel));
          }
        } else if (entity is File && isCanvasFileName(base)) {
          addMatchIfMatched(
            displayName: stripCanvasExtension(base),
            fullPath: entity.path,
            relParent: current.relParent,
            isFolder: false,
            entity: entity,
          );
        }
      }
    }

    matches.sort((a, b) {
      if (a.isFolder != b.isFolder) return a.isFolder ? -1 : 1;
      final aLower = a.name.toLowerCase();
      final bLower = b.name.toLowerCase();
      final aPrefix = aLower.startsWith(needle);
      final bPrefix = bLower.startsWith(needle);
      if (aPrefix != bPrefix) return aPrefix ? -1 : 1;
      final byName = aLower.compareTo(bLower);
      if (byName != 0) return byName;
      return a.relativeParent.toLowerCase().compareTo(b.relativeParent.toLowerCase());
    });

    return matches;
  }
}
