import 'dart:convert';
import 'dart:io';

import 'canvas_folder.dart';
import 'library_paths.dart';

enum TrashItemKind { canvas, folder, pdf, sound }

class TrashItem {
  const TrashItem({
    required this.id,
    required this.kind,
    required this.storedName,
    required this.displayName,
    required this.payloadPath,
    required this.originalParentRel,
    required this.deletedAtUtc,
    required this.daysLeft,
    required this.expiryLabel,
  });

  final String id;
  final TrashItemKind kind;
  final String storedName;
  final String displayName;
  final String payloadPath;
  final String originalParentRel;
  final DateTime deletedAtUtc;
  final int daysLeft;
  final String expiryLabel;

  String get originalLocationLabel => originalParentRel.isEmpty
      ? 'Canvases'
      : 'Canvases / ${originalParentRel.replaceAll('/', ' / ')}';
}

class RestoreResult {
  const RestoreResult({
    required this.finalName,
    required this.renamedOnCollision,
  });

  final String finalName;
  final bool renamedOnCollision;
}

class _TrashRecord {
  const _TrashRecord({
    required this.id,
    required this.kind,
    required this.storedName,
    required this.displayName,
    required this.payloadPath,
    required this.containerPath,
    required this.metaPath,
    required this.originalParentRel,
    required this.deletedAtUtc,
  });

  final String id;
  final TrashItemKind kind;
  final String storedName;
  final String displayName;
  final String payloadPath;
  final String containerPath;
  final String metaPath;
  final String originalParentRel;
  final DateTime deletedAtUtc;
}

class TrashStore {
  TrashStore({DateTime Function()? now}) : _now = now ?? (() => DateTime.now().toUtc());

  static const Duration retention = Duration(days: 30);
  static const String folderName = '.canvelis-trash';
  static const int _metaVersion = 1;

  final DateTime Function() _now;

  static String _trashDir(String realRoot) =>
      LibraryPaths.context.join(realRoot, folderName);

  static String _itemsDir(String trashDir) =>
      LibraryPaths.context.join(trashDir, 'items');

  static bool _isValidId(String id) =>
      id.isNotEmpty && RegExp(r'^[A-Za-z0-9-]+$').hasMatch(id);

  static String _normalizeRelParent(String rel) {
    if (rel.isEmpty) return '';
    final segments = rel.split('/');
    for (final seg in segments) {
      if (!LibraryPaths.isSafeSegment(seg) || seg != seg.trim()) {
        throw StateError('invalid relative folder path in Trash metadata');
      }
    }
    return segments.join('/');
  }

  static (int, String) _computeRemaining(DateTime nowUtc, DateTime deletedAtUtc) {
    final age = nowUtc.difference(deletedAtUtc);
    final remaining = age.isNegative ? retention : retention - age;
    if (remaining <= Duration.zero) {
      return (0, 'Expires today');
    }
    final days = ((remaining.inSeconds + 86399) ~/ 86400).clamp(1, 30);
    final label = days == 1 ? '1 day left' : '$days days left';
    return (days, label);
  }

  static _TrashRecord? _parseMetaFile(File file, String trashDir) {
    final ctx = LibraryPaths.context;
    final name = LibraryPaths.basename(file.path);
    if (!name.endsWith('.meta.json')) return null;
    final stemId = name.substring(0, name.length - '.meta.json'.length);
    if (!_isValidId(stemId)) return null;

    final Map<String, dynamic> decoded;
    try {
      final raw = jsonDecode(file.readAsStringSync());
      if (raw is! Map<String, dynamic>) return null;
      decoded = raw;
    } catch (_) {
      return null;
    }

    if (decoded['version'] != _metaVersion) return null;
    final id = decoded['id'];
    final kindRaw = decoded['kind'];
    final storedName = decoded['storedName'];
    final displayName = decoded['displayName'];
    final parentRelRaw = decoded['originalParentRel'];
    final deletedAtRaw = decoded['deletedAtUtc'];
    if (id != stemId ||
        storedName is! String ||
        !LibraryPaths.isSafeSegment(storedName) ||
        displayName is! String ||
        parentRelRaw is! String ||
        deletedAtRaw is! String) {
      return null;
    }

    final TrashItemKind kind;
    if (TrashItemKind.values.asNameMap()[kindRaw] case final known?) {
      kind = known;
    } else {
      return null;
    }

    final DateTime deletedAtUtc;
    final String parentRel;
    try {
      deletedAtUtc = DateTime.parse(deletedAtRaw).toUtc();
      parentRel = _normalizeRelParent(parentRelRaw);
    } catch (_) {
      return null;
    }

    final containerPath = ctx.join(_itemsDir(trashDir), id);
    final payloadPath = ctx.join(containerPath, storedName);
    return _TrashRecord(
      id: id,
      kind: kind,
      storedName: storedName,
      displayName: displayName,
      payloadPath: payloadPath,
      containerPath: containerPath,
      metaPath: file.path,
      originalParentRel: parentRel,
      deletedAtUtc: deletedAtUtc,
    );
  }

  static Future<void> _writeMetaAtomic(String metaPath, _TrashRecord record) async {
    final payload = jsonEncode({
      'version': _metaVersion,
      'id': record.id,
      'kind': record.kind.name,
      'storedName': record.storedName,
      'displayName': record.displayName,
      'originalParentRel': record.originalParentRel,
      'deletedAtUtc': record.deletedAtUtc.toUtc().toIso8601String(),
    });
    final tmp = File('$metaPath.tmp');
    await tmp.writeAsString(payload, flush: true);
    await tmp.rename(metaPath);
  }

  Future<List<_TrashRecord>> _scanRecords(String trashDir) async {
    final ctx = LibraryPaths.context;
    final recordsById = <String, _TrashRecord>{};
    final itemsDir = Directory(_itemsDir(trashDir));

    for (final entity in Directory(trashDir).listSync(followLinks: false)) {
      final base = LibraryPaths.basename(entity.path);
      if (entity is Link) continue;
      if (entity is File && base.endsWith('.meta.json.tmp')) {
        try {
          await entity.delete();
        } catch (_) {}
        continue;
      }
      if (entity is! File || !base.endsWith('.meta.json')) continue;
      final parsed = _parseMetaFile(entity, trashDir);
      if (parsed == null) continue;
      if (FileSystemEntity.typeSync(parsed.payloadPath, followLinks: false) ==
          FileSystemEntityType.notFound) {
        try {
          await entity.delete();
        } catch (_) {}
        if (Directory(parsed.containerPath).existsSync()) {
          await CanvasFolder.safeDeleteInside(trashDir, parsed.containerPath);
        }
        continue;
      }
      recordsById[parsed.id] = parsed;
    }

    if (itemsDir.existsSync()) {
      for (final container in itemsDir.listSync(followLinks: false)) {
        if (container is! Directory) continue;
        final id = LibraryPaths.basename(container.path);
        if (!_isValidId(id) || recordsById.containsKey(id)) continue;

        final children = container.listSync(followLinks: false);
        if (children.isEmpty) {
          try {
            await container.delete(recursive: false);
          } catch (_) {}
          continue;
        }

        final payload = children.first;
        if (payload is Link) continue;
        final storedName = LibraryPaths.basename(payload.path);
        if (!LibraryPaths.isSafeSegment(storedName)) continue;
        final kind = payload is Directory
            ? TrashItemKind.folder
            : storedName.endsWith('.opus')
            ? TrashItemKind.sound
            : storedName.toLowerCase().endsWith('.pdf')
            ? TrashItemKind.pdf
            : TrashItemKind.canvas;
        DateTime deletedAtUtc;
        try {
          deletedAtUtc = payload.statSync().modified.toUtc();
        } catch (_) {
          deletedAtUtc = _now().toUtc();
        }
        final recovered = _TrashRecord(
          id: id,
          kind: kind,
          storedName: storedName,
          displayName: _displayName(kind, storedName),
          payloadPath: payload.path,
          containerPath: container.path,
          metaPath: ctx.join(trashDir, '$id.meta.json'),
          originalParentRel: switch (kind) {
            TrashItemKind.pdf => CanvasFolder.pdfFolderName,
            TrashItemKind.sound => CanvasFolder.soundFolderName,
            _ => '',
          },
          deletedAtUtc: deletedAtUtc,
        );
        try {
          await _writeMetaAtomic(recovered.metaPath, recovered);
        } catch (_) {}
        recordsById[id] = recovered;
      }
    }

    return recordsById.values.toList();
  }

  static String _displayName(TrashItemKind kind, String storedName) => switch (kind) {
    TrashItemKind.canvas => CanvasFolder.stripCanvasExtension(storedName),
    TrashItemKind.folder => storedName,
    TrashItemKind.sound => storedName.replaceFirst(RegExp(r'\.opus$'), ''),
    TrashItemKind.pdf => storedName.replaceFirst(RegExp(r'( [0-9a-f]{8})?\.pdf$', caseSensitive: false), ''),
  };

  Future<void> trashUnusedMedia(String rootPath) async {
    for (final path in await CanvasFolder.unusedMedia(rootPath)) {
      await moveToTrash(rootPath, path);
    }
  }

  Future<TrashItem> moveToTrash(String rootPath, String entryPath) async {
    final ctx = LibraryPaths.context;
    final realRoot = await CanvasFolder.resolveRealDir(rootPath);
    final trashDir = _trashDir(realRoot);
    final cleanEntry = await CanvasFolder.resolveEntryInsideRoot(
      realRoot,
      entryPath,
      trashMessage: 'cannot delete the root canvas folder or Trash',
    );
    final storedName = LibraryPaths.basename(cleanEntry);
    final realParent = ctx.normalize(LibraryPaths.rawParent(cleanEntry)!);
    final originalParentRel = _normalizeRelParent(LibraryPaths.relativePathFrom(realRoot, realParent));

    final type = FileSystemEntity.typeSync(cleanEntry, followLinks: false);
    if (type == FileSystemEntityType.notFound) {
      throw FileSystemException('Item could not be found.', cleanEntry);
    }

    final deletedAtUtc = _now().toUtc();
    final id = '${deletedAtUtc.millisecondsSinceEpoch}-${CanvasFolder.randomToken()}';
    final containerDir = ctx.join(_itemsDir(trashDir), id);
    await Directory(containerDir).create(recursive: true);
    final payloadPath = ctx.join(containerDir, storedName);

    var moved = false;
    try {
      await CanvasFolder.moveNoReplaceWithNumbering(
        cleanEntry,
        containerDir,
        storedName,
        isCanvasFile: false,
      );
      moved = true;
      final kind = type == FileSystemEntityType.directory
          ? TrashItemKind.folder
          : CanvasFolder.isSoundCopy(realRoot, cleanEntry)
          ? TrashItemKind.sound
          : CanvasFolder.isPdfCopy(realRoot, cleanEntry)
          ? TrashItemKind.pdf
          : TrashItemKind.canvas;
      final displayName = _displayName(kind, storedName);
      final record = _TrashRecord(
        id: id,
        kind: kind,
        storedName: storedName,
        displayName: displayName,
        payloadPath: payloadPath,
        containerPath: containerDir,
        metaPath: ctx.join(trashDir, '$id.meta.json'),
        originalParentRel: originalParentRel,
        deletedAtUtc: deletedAtUtc,
      );
      await _writeMetaAtomic(record.metaPath, record);
      final (daysLeft, expiryLabel) = _computeRemaining(deletedAtUtc, deletedAtUtc);
      return TrashItem(
        id: id,
        kind: kind,
        storedName: storedName,
        displayName: displayName,
        payloadPath: payloadPath,
        originalParentRel: originalParentRel,
        deletedAtUtc: deletedAtUtc,
        daysLeft: daysLeft,
        expiryLabel: expiryLabel,
      );
    } catch (_) {
      if (!moved) {
        try {
          if (Directory(containerDir).existsSync()) {
            await Directory(containerDir).delete(recursive: false);
          }
        } catch (_) {}
      }
      rethrow;
    }
  }

  Future<List<_TrashRecord>> _loadAndPurge(String trashDir) async {
    final nowUtc = _now().toUtc();
    final records = await _scanRecords(trashDir);
    final surviving = <_TrashRecord>[];
    for (final record in records) {
      if (nowUtc.difference(record.deletedAtUtc) > retention) {
        await CanvasFolder.safeDeleteInside(trashDir, record.containerPath);
        final metaFile = File(record.metaPath);
        if (metaFile.existsSync()) await metaFile.delete();
      } else {
        surviving.add(record);
      }
    }
    return surviving;
  }

  Future<List<TrashItem>> list(String rootPath) async {
    final realRoot = await CanvasFolder.resolveRealDir(rootPath);
    final trashDir = _trashDir(realRoot);
    if (!Directory(trashDir).existsSync()) return const [];

    final nowUtc = _now().toUtc();
    final records = await _loadAndPurge(trashDir);
    records.sort((a, b) => b.deletedAtUtc.compareTo(a.deletedAtUtc));

    return records.map((record) {
      final (daysLeft, expiryLabel) = _computeRemaining(nowUtc, record.deletedAtUtc);
      return TrashItem(
        id: record.id,
        kind: record.kind,
        storedName: record.storedName,
        displayName: record.displayName,
        payloadPath: record.payloadPath,
        originalParentRel: record.originalParentRel,
        deletedAtUtc: record.deletedAtUtc,
        daysLeft: daysLeft,
        expiryLabel: expiryLabel,
      );
    }).toList();
  }

  Future<int> count(String rootPath) async => (await list(rootPath)).length;

  Future<RestoreResult> restore(String rootPath, String trashId) async {
    if (!_isValidId(trashId)) {
      throw const FormatException('Invalid Trash item id.');
    }
    final ctx = LibraryPaths.context;
    final realRoot = await CanvasFolder.resolveRealDir(rootPath);
    final trashDir = _trashDir(realRoot);
    if (!Directory(trashDir).existsSync()) {
      throw const FileSystemException('Trash item could not be found.');
    }

    final records = await _scanRecords(trashDir);
    final match = records.where((r) => r.id == trashId).firstOrNull;
    if (match == null) {
      throw const FileSystemException('Trash item could not be found.');
    }

    var currentDir = realRoot;
    if (match.originalParentRel.isNotEmpty) {
      for (final segment in match.originalParentRel.split('/')) {
        if (!LibraryPaths.isSafeSegment(segment)) {
          throw StateError('invalid parent folder name in Trash metadata');
        }
        final next = ctx.join(currentDir, segment);
        final type = FileSystemEntity.typeSync(next, followLinks: false);
        if (type == FileSystemEntityType.link) {
          throw StateError('cannot restore across a symbolic link');
        }
        if (type == FileSystemEntityType.file) {
          throw FileSystemException('A file blocks recreating folder "$segment".', next);
        }
        if (type == FileSystemEntityType.notFound) {
          await Directory(next).create();
        }
        currentDir = next;
      }
    }

    final realDest = await CanvasFolder.resolveRealDir(currentDir);
    if (!LibraryPaths.isInsideOrSame(realRoot, realDest) ||
        LibraryPaths.isInsideOrSame(trashDir, realDest)) {
      throw StateError('restore destination is outside the canvas folder');
    }

    final moved = await CanvasFolder.moveNoReplaceWithNumbering(
      match.payloadPath,
      realDest,
      match.storedName,
      isCanvasFile: match.kind == TrashItemKind.canvas,
    );

    if (match.kind == TrashItemKind.pdf || match.kind == TrashItemKind.sound) await File(moved.path).setLastModified(_now());

    final metaFile = File(match.metaPath);
    if (metaFile.existsSync()) await metaFile.delete();
    if (Directory(match.containerPath).existsSync()) {
      try {
        await Directory(match.containerPath).delete(recursive: false);
      } catch (_) {}
    }

    return RestoreResult(
      finalName: moved.finalName,
      renamedOnCollision: moved.renamed,
    );
  }

  Future<void> deletePermanently(String rootPath, String trashId) async {
    if (!_isValidId(trashId)) {
      throw const FormatException('Invalid Trash item id.');
    }
    final realRoot = await CanvasFolder.resolveRealDir(rootPath);
    final trashDir = _trashDir(realRoot);
    if (!Directory(trashDir).existsSync()) return;

    final records = await _scanRecords(trashDir);
    final match = records.where((r) => r.id == trashId).firstOrNull;
    if (match == null) return;

    await CanvasFolder.safeDeleteInside(trashDir, match.containerPath);
    final metaFile = File(match.metaPath);
    if (metaFile.existsSync()) await metaFile.delete();
  }

  Future<int> emptyTrash(String rootPath) async {
    final realRoot = await CanvasFolder.resolveRealDir(rootPath);
    final trashDir = _trashDir(realRoot);
    if (!Directory(trashDir).existsSync()) return 0;

    final records = await _scanRecords(trashDir);
    var removed = 0;
    for (final record in records) {
      await CanvasFolder.safeDeleteInside(trashDir, record.containerPath);
      final metaFile = File(record.metaPath);
      if (metaFile.existsSync()) await metaFile.delete();
      removed++;
    }
    return removed;
  }
}
