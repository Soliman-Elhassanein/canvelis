import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'canvas/adapters/local_store.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'embeds/pdf_finder.dart';
import 'library_paths.dart';
import 'pdf_links.dart';
import 'src/rust/api.dart' as core;
import 'storage_access.dart' show storageAccessChannel;

part 'library_search.dart';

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
  });

  final String path;
  final String finalName;
  final bool renamedOnCollision;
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
  const _CopiedFile({required this.relParts, required this.sourcePath, required this.isCanvas});

  final List<String> relParts;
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

  static String resolveDir(String path) => _resolveDir(path);

  static String _resolveDir(String path) {
    if (path.isEmpty) return '';
    final ctx = LibraryPaths.context;
    try {
      return ctx.normalize(Directory(path).resolveSymbolicLinksSync());
    } on FileSystemException {
      return ctx.normalize(path);
    }
  }

  static Future<String> resolveRealDir(String path) async =>
      LibraryPaths.context.normalize(await Directory(path).resolveSymbolicLinks());

  static Future<({String realRoot, String realDir})> _resolveDirInsideRoot(
    String rootPath,
    String dirPath, {
    String outsideMessage = 'folder is outside the canvas folder',
  }) async {
    if (!LibraryPaths.isFullAbsolute(rootPath) || !LibraryPaths.isFullAbsolute(dirPath)) {
      throw StateError(outsideMessage);
    }
    final realRoot = await resolveRealDir(rootPath);
    final realDir = await resolveRealDir(dirPath);
    if (!LibraryPaths.isInsideOrSame(realRoot, realDir)) {
      throw StateError(outsideMessage);
    }
    return (realRoot: realRoot, realDir: realDir);
  }

  static bool isInsideRoot(String rootPath, String candidatePath) =>
      LibraryPaths.isFullAbsolute(rootPath) &&
      LibraryPaths.isFullAbsolute(candidatePath) &&
      LibraryPaths.isInsideOrSame(_resolveDir(rootPath), _resolveDir(candidatePath));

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
    final ctx = LibraryPaths.context;
    final probe = File(ctx.join(ctx.normalize(path), '.canvelis-${randomToken()}.tmp'));
    try {
      probe.createSync(exclusive: true);
      probe.deleteSync();
      return true;
    } on FileSystemException {
      return false;
    }
  }

  static String titleFromPath(String path) =>
      stripCanvasExtension(LibraryPaths.basename(path));

  static String relativePathInRoot(String rootPath, String candidatePath) {
    final direct = LibraryPaths.relativePathFrom(rootPath, candidatePath);
    if (direct.isNotEmpty || LibraryPaths.equals(rootPath, candidatePath)) return direct;
    return LibraryPaths.relativePathFrom(_resolveDir(rootPath), _resolveDir(candidatePath));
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

  static Future<String> resolveEntryInsideRoot(
    String realRoot,
    String entryPath, {
    bool rejectRoot = true,
    String? trashMessage,
  }) async {
    if (!LibraryPaths.isFullAbsolute(realRoot) || !LibraryPaths.isFullAbsolute(entryPath)) {
      throw StateError('item is outside the canvas folder');
    }
    final ctx = LibraryPaths.context;
    final parent = LibraryPaths.rawParent(entryPath);
    if (parent == null) {
      throw StateError('item is outside the canvas folder');
    }
    final realParent = await resolveRealDir(parent);
    if (!LibraryPaths.isInsideOrSame(realRoot, realParent)) {
      throw StateError('item is outside the canvas folder');
    }
    final base = LibraryPaths.basename(entryPath);
    if (base.isEmpty || base == '.' || base == '..') {
      throw StateError('invalid item path');
    }
    final cleanEntry = ctx.join(realParent, base);
    if (rejectRoot && LibraryPaths.equals(cleanEntry, realRoot)) {
      throw StateError('cannot operate on the canvas root folder');
    }
    if (trashMessage != null && LibraryPaths.isInsideOrSame(_trashRoot(realRoot), cleanEntry)) {
      throw StateError(trashMessage);
    }
    if (FileSystemEntity.isLinkSync(cleanEntry)) {
      final resolved = _tryResolveLinkTarget(cleanEntry);
      if (resolved == null || !LibraryPaths.isInsideOrSame(realRoot, resolved)) {
        throw StateError('symbolic links outside the canvas folder are not allowed');
      }
    }
    return cleanEntry;
  }

  static Future<({String realRoot, String cleanSource, FileSystemEntityType sourceType, String realDest})>
      _resolveTransfer(
    String rootPath,
    String sourcePath,
    String destinationFolderPath, {
    required String trashMessage,
  }) async {
    final realRoot = await resolveRealDir(rootPath);
    final cleanSource = await resolveEntryInsideRoot(
      realRoot,
      sourcePath,
      trashMessage: trashMessage,
    );
    final sourceType = FileSystemEntity.typeSync(cleanSource, followLinks: false);
    if (sourceType == FileSystemEntityType.notFound) {
      throw FileSystemException('Item could not be found.', sourcePath);
    }
    final (realRoot: _, realDir: realDest) = await _resolveDirInsideRoot(
      realRoot,
      destinationFolderPath,
      outsideMessage: 'destination folder is outside the canvas folder',
    );
    if (LibraryPaths.isInsideOrSame(_trashRoot(realRoot), realDest)) {
      throw StateError('destination folder is outside the canvas folder');
    }
    return (realRoot: realRoot, cleanSource: cleanSource, sourceType: sourceType, realDest: realDest);
  }

  static String? _tryResolveLinkTarget(String linkPath) {
    try {
      return LibraryPaths.context.normalize(File(linkPath).resolveSymbolicLinksSync());
    } on FileSystemException {
      return null;
    }
  }

  static String _trashRoot(String realRoot) =>
      LibraryPaths.context.join(LibraryPaths.context.normalize(realRoot), '.canvelis-trash');

  static const pdfFolderName = 'PDFs';
  static const soundFolderName = 'Sounds';

  static String soundFolder(String rootPath) =>
      LibraryPaths.context.join(LibraryPaths.context.normalize(rootPath), soundFolderName);

  static String pdfFolder(String rootPath) =>
      LibraryPaths.context.join(LibraryPaths.context.normalize(rootPath), pdfFolderName);

  static Future<List<String>> unusedMedia(String rootPath) async {
    final ctx = LibraryPaths.context;
    final unused = <String>[];
    for (final (folder, extension) in [(pdfFolder(rootPath), '.pdf'), (soundFolder(rootPath), '.opus')]) {
      if (!Directory(folder).existsSync()) continue;
      for (final name in await core.unusedMedia(root: rootPath, folder: folder)) {
        if (name.endsWith(extension)) unused.add(ctx.join(folder, name));
      }
    }
    return unused;
  }

  static bool isPdfCopy(String realRoot, String path) {
    final parent = LibraryPaths.rawParent(path);
    return parent != null &&
        LibraryPaths.equals(parent, pdfFolder(realRoot)) &&
        path.toLowerCase().endsWith('.pdf');
  }

  static bool isSoundCopy(String realRoot, String path) {
    final parent = LibraryPaths.rawParent(path);
    return parent != null && LibraryPaths.equals(parent, soundFolder(realRoot)) && path.endsWith('.opus');
  }

  static bool _holdsOnlyMedia(String realRoot, String path) {
    final sounds = LibraryPaths.equals(path, soundFolder(realRoot));
    if (!sounds && !LibraryPaths.equals(path, pdfFolder(realRoot))) return false;
    try {
      final names = [
        for (final entity in Directory(path).listSync(followLinks: false))
          if (LibraryPaths.basename(entity.path) case final name when !name.startsWith('.')) name.toLowerCase(),
      ];
      return names.isNotEmpty && names.every((name) => name.endsWith(sounds ? '.opus' : '.pdf'));
    } on FileSystemException {
      return false;
    }
  }

  static Future<(List<FolderEntry>, List<(String, String)>)> _visibleChildren(
    String rootPath,
    String currentPath,
  ) async {
    final ctx = LibraryPaths.context;
    final (:realRoot, realDir: realCurrent) = await _resolveDirInsideRoot(rootPath, currentPath);

    final folders = <FolderEntry>[];
    final canvasFiles = <(String, String)>[];

    await for (final entity in Directory(realCurrent).list(followLinks: false)) {
      final base = LibraryPaths.basename(entity.path);
      if (base.isEmpty || base.startsWith('.')) continue;

      if (entity is Link) {
        final String resolved;
        try {
          resolved = ctx.normalize(await File(entity.path).resolveSymbolicLinks());
        } catch (_) {
          continue;
        }
        if (!LibraryPaths.isInsideOrSame(realRoot, resolved)) continue;
        final targetType = FileSystemEntity.typeSync(resolved, followLinks: true);
        if (targetType == FileSystemEntityType.directory) {
          if (LibraryPaths.isInsideOrSame(resolved, realCurrent)) continue;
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
        if (_holdsOnlyMedia(realRoot, entity.path)) continue;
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

  static Future<({int folders, int canvases})> previewFolder(
    String rootPath,
    String folderPath,
  ) async {
    final (folders, canvases) = await _visibleChildren(rootPath, folderPath);
    return (
      folders: folders.length,
      canvases: canvases.length,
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
    final (:realRoot, realDir: realCurrent) = await _resolveDirInsideRoot(rootPath, currentPath);

    final folders = <FolderEntry>[];
    await for (final entity in Directory(realCurrent).list(followLinks: false)) {
      final base = LibraryPaths.basename(entity.path);
      if (base.isEmpty || base.startsWith('.')) continue;
      if (entity is Directory && !_holdsOnlyMedia(realRoot, entity.path)) {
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
    final crumbs = [Breadcrumb(label: 'Canvases', path: root)];
    if (!LibraryPaths.isFullAbsolute(rootPath) || !LibraryPaths.isFullAbsolute(currentPath)) {
      return crumbs;
    }
    final ctx = LibraryPaths.context;
    final curr = _resolveDir(currentPath);
    final parts = LibraryPaths.relativeSegments(root, curr);
    if (parts == null || parts.isEmpty) return crumbs;

    var built = root;
    for (final part in parts) {
      built = ctx.join(built, part);
      crumbs.add(Breadcrumb(label: part, path: built));
    }
    return crumbs;
  }

  static String? parentPath(String rootPath, String currentPath) {
    if (!LibraryPaths.isFullAbsolute(rootPath) || !LibraryPaths.isFullAbsolute(currentPath)) {
      return null;
    }
    final root = _resolveDir(rootPath);
    final curr = _resolveDir(currentPath);
    if (LibraryPaths.equals(curr, root) || !LibraryPaths.isInsideOrSame(root, curr)) return null;
    final parent = LibraryPaths.rawParent(curr);
    if (parent == null) return root;
    return LibraryPaths.isInsideOrSame(root, parent) ? parent : root;
  }

  static Future<String> nextCanvasPath(String folderPath, {String base = 'Untitled canvas'}) async {
    final ctx = LibraryPaths.context;
    final cleanFolder = ctx.normalize(folderPath);
    var candidate = ctx.join(cleanFolder, '$base.cnvl');
    if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
      return candidate;
    }
    for (var n = 2; ; n++) {
      candidate = ctx.join(cleanFolder, '$base $n.cnvl');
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
    final (realRoot: _, realDir: realCurrent) = await _resolveDirInsideRoot(rootPath, currentPath);
    final dest = LibraryPaths.context.join(realCurrent, name.trim());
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
    final realRoot = await resolveRealDir(rootPath);
    final normalizedTarget = await resolveEntryInsideRoot(
      realRoot,
      folderPath,
      trashMessage: 'cannot rename Trash',
    );
    final type = FileSystemEntity.typeSync(normalizedTarget, followLinks: false);
    if (type != FileSystemEntityType.directory) {
      throw const FileSystemException('Folder could not be found');
    }
    final trimmed = newName.trim();
    if (trimmed == LibraryPaths.basename(normalizedTarget)) return normalizedTarget;

    final dest = LibraryPaths.context.join(LibraryPaths.rawParent(normalizedTarget)!, trimmed);
    if (!LibraryPaths.isWindows && platform.isLinuxCanvasFileSupported) {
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
    final ctx = LibraryPaths.context;
    final cleanDestDir = ctx.normalize(destDirReal);
    final existingNames = <String>[];
    for (final entity in Directory(cleanDestDir).listSync(followLinks: false)) {
      final name = LibraryPaths.basename(entity.path);
      if (name.isNotEmpty) existingNames.add(name);
    }
    final (base, ext) = _splitName(storedName, isCanvasFile: isCanvasFile);
    var n = _firstFreeIndex(existingNames, base, ext);

    for (var attempts = 0; attempts < 10000; attempts++) {
      final candidateName = n == 1 ? '$base$ext' : '$base $n$ext';
      final destPath = ctx.join(cleanDestDir, candidateName);
      if (!LibraryPaths.isWindows && platform.isLinuxCanvasFileSupported) {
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
    final (:realRoot, :cleanSource, :sourceType, :realDest) = await _resolveTransfer(
      rootPath,
      sourcePath,
      destinationFolderPath,
      trashMessage: 'cannot move Trash directly',
    );

    if (sourceType == FileSystemEntityType.directory) {
      final realSource = await resolveRealDir(cleanSource);
      if (LibraryPaths.isInsideOrSame(realSource, realDest)) {
        throw const FormatException("You can't move a folder into itself.");
      }
    }

    final sourceBase = LibraryPaths.basename(cleanSource);
    final sourceParentReal = LibraryPaths.context.normalize(LibraryPaths.rawParent(cleanSource)!);
    if (LibraryPaths.equals(sourceParentReal, realDest)) {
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

  static Future<Uint8List> _prepareCopyBytes(
    String sourceFilePath,
    bool isCanvas,
  ) async {
    final rawBytes = await File(sourceFilePath).readAsBytes();
    if (!isCanvas) return rawBytes;
    final updated = await core.replaceCanvasId(
      bytes: rawBytes,
      newId: LocalStore.newCanvasId(),
    );
    return updated ?? rawBytes;
  }

  static Future<CopyResult> copyEntry(
    String rootPath,
    String sourcePath,
    String destinationFolderPath,
  ) async {
    final ctx = LibraryPaths.context;
    final (:realRoot, :cleanSource, sourceType: _, :realDest) = await _resolveTransfer(
      rootPath,
      sourcePath,
      destinationFolderPath,
      trashMessage: 'cannot copy Trash',
    );

    final sourceBase = LibraryPaths.basename(cleanSource);
    final token = '${DateTime.now().microsecondsSinceEpoch}-${randomToken()}';
    final isDir =
        FileSystemEntity.typeSync(cleanSource, followLinks: true) == FileSystemEntityType.directory;

    if (!isDir) {
      final (_, ext) = _splitName(sourceBase, isCanvasFile: true);
      final stagePath = ctx.join(realDest, '.canvelis-copy-$token$ext');
      try {
        final outBytes = await _prepareCopyBytes(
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
        );
      } finally {
        if (FileSystemEntity.typeSync(stagePath, followLinks: false) != FileSystemEntityType.notFound) {
          await safeDeleteInside(realRoot, stagePath);
        }
      }
    }

    final relDirs = <List<String>>[];
    final files = <_CopiedFile>[];
    final queue = <(String dirPath, List<String> relParts)>[(cleanSource, const [])];
    while (queue.isNotEmpty) {
      final (dirPath, relParts) = queue.removeAt(0);
      await for (final entity in Directory(dirPath).list(followLinks: false)) {
        final base = LibraryPaths.basename(entity.path);
        if (base.isEmpty || base.startsWith('.')) continue;
        if (entity is Link) continue;
        final rel = [...relParts, base];
        if (entity is Directory) {
          relDirs.add(rel);
          queue.add((entity.path, rel));
        } else if (entity is File) {
          files.add(_CopiedFile(
            relParts: rel,
            sourcePath: entity.path,
            isCanvas: isCanvasFileName(base),
          ));
        }
      }
    }

    final stageRoot = ctx.join(realDest, '.canvelis-copy-$token');
    try {
      await Directory(stageRoot).create();
      for (final relDir in relDirs) {
        await Directory(ctx.joinAll([stageRoot, ...relDir])).create(recursive: true);
      }
      for (final file in files) {
        final outBytes = await _prepareCopyBytes(file.sourcePath, file.isCanvas);
        await File(ctx.joinAll([stageRoot, ...file.relParts])).writeAsBytes(outBytes, flush: true);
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
      );
    } finally {
      if (FileSystemEntity.typeSync(stageRoot, followLinks: false) != FileSystemEntityType.notFound) {
        await safeDeleteInside(realRoot, stageRoot);
      }
    }
  }

  static Future<void> safeDeleteInside(String boundaryRealPath, String targetPath) async {
    if (!LibraryPaths.isFullAbsolute(boundaryRealPath) ||
        !LibraryPaths.isFullAbsolute(targetPath) ||
        LibraryPaths.hasParentTraversal(targetPath)) {
      throw StateError('target is outside the allowed folder');
    }
    final ctx = LibraryPaths.context;
    final realBoundary = _resolveDir(boundaryRealPath);
    final cleanTarget = ctx.normalize(targetPath);
    if (!LibraryPaths.isInsideOrSame(realBoundary, cleanTarget) ||
        LibraryPaths.equals(cleanTarget, realBoundary)) {
      throw StateError('target is outside the allowed folder');
    }
    final parent = LibraryPaths.rawParent(targetPath);
    if (parent == null) {
      throw StateError('target parent is outside the allowed folder');
    }
    final String realParent;
    try {
      realParent = ctx.normalize(Directory(parent).resolveSymbolicLinksSync());
    } on FileSystemException {
      if (!LibraryPaths.isInsideOrSame(realBoundary, parent)) {
        throw StateError('target parent is outside the allowed folder');
      }
      return;
    }
    if (!LibraryPaths.isInsideOrSame(realBoundary, realParent)) {
      throw StateError('target parent is outside the allowed folder');
    }
    final base = LibraryPaths.basename(targetPath);
    if (base.isEmpty || base == '.' || base == '..') {
      throw StateError('target is outside the allowed folder');
    }
    final verifiedTarget = ctx.join(realParent, base);
    if (!LibraryPaths.isInsideOrSame(realBoundary, verifiedTarget) ||
        LibraryPaths.equals(verifiedTarget, realBoundary)) {
      throw StateError('target is outside the allowed folder');
    }

    final type = FileSystemEntity.typeSync(verifiedTarget, followLinks: false);
    if (type == FileSystemEntityType.notFound) return;
    if (type == FileSystemEntityType.link) {
      await Link(verifiedTarget).delete();
      return;
    }
    if (type == FileSystemEntityType.file) {
      await File(verifiedTarget).delete();
      return;
    }
    if (type == FileSystemEntityType.directory) {
      final realTargetDir = _resolveDir(verifiedTarget);
      if (!LibraryPaths.isInsideOrSame(realBoundary, realTargetDir) ||
          LibraryPaths.equals(realTargetDir, realBoundary)) {
        throw StateError('target resolves outside the allowed folder');
      }
      await for (final child in Directory(verifiedTarget).list(followLinks: false)) {
        await safeDeleteInside(realBoundary, child.path);
      }
      await Directory(verifiedTarget).delete(recursive: false);
    }
  }

  static Future<List<SearchMatch>> search(
    String rootPath,
    String scopePath,
    String query, {
    bool searchAll = false,
  }) async {
    if (query.trim().isEmpty) return const [];
    return _entries(rootPath, scopePath, query.trim(), searchAll);
  }

  static Future<List<SearchMatch>> _entries(
    String rootPath, String scopePath, String trimmedQuery, bool searchAll,
  ) async {
    final needle = trimmedQuery.toLowerCase();

    final ctx = LibraryPaths.context;
    final startPath = searchAll ? rootPath : scopePath;
    final (:realRoot, realDir: realStart) = await _resolveDirInsideRoot(rootPath, startPath);
    final trashRoot = _trashRoot(realRoot);
    if (LibraryPaths.isInsideOrSame(trashRoot, realStart)) return const [];

    final matches = <SearchMatch>[];
    final visitedDirs = <String>{ctx.canonicalize(realStart)};
    final queue = <({String realDir, String relParent})>[
      (realDir: realStart, relParent: LibraryPaths.relativePathFrom(realRoot, realStart)),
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
        final base = LibraryPaths.basename(entity.path);
        if (base.isEmpty || base.startsWith('.')) continue;

        if (entity is Link) {
          final resolved = _tryResolveLinkTarget(entity.path);
          if (resolved == null ||
              !LibraryPaths.isInsideOrSame(realRoot, resolved) ||
              LibraryPaths.isInsideOrSame(trashRoot, resolved)) {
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
            if (visitedDirs.add(ctx.canonicalize(resolved))) {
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
          if (_holdsOnlyMedia(realRoot, entity.path)) continue;
          addMatchIfMatched(
            displayName: base,
            fullPath: entity.path,
            relParent: current.relParent,
            isFolder: true,
            entity: entity,
          );
          final realSub = _resolveDir(entity.path);
          if (LibraryPaths.isInsideOrSame(realRoot, realSub) &&
              !LibraryPaths.isInsideOrSame(trashRoot, realSub) &&
              visitedDirs.add(ctx.canonicalize(realSub))) {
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
