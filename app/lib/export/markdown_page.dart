import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:file_selector/file_selector.dart';
import 'package:path/path.dart' as p;

import '../canvas/adapters/failure_log.dart';
import '../canvas/render/text_marks.dart';
import '../canvas_folder.dart';
import '../embeds/add_images.dart';
import '../embeds/text_typing.dart' show mostTypedLetters, plainLines;
import '../src/rust/api.dart' as core;
import 'export_runner.dart' show existingDirectory;
import 'save_target.dart';

const maxMarkdownBytes = 200000;
const maxMarkdownImages = 200;

final _uriScheme = RegExp(r'^[a-zA-Z][a-zA-Z0-9+.-]*:');
final _badFileChars = RegExp(r'[/\\:*?"<>|()\x00-\x1f]');

sealed class MarkdownSaveTarget {
  const MarkdownSaveTarget();
}

class MarkdownSaveFile extends MarkdownSaveTarget {
  const MarkdownSaveFile(this.path);
  final String path;
}

class MarkdownSaveFolder extends MarkdownSaveTarget {
  const MarkdownSaveFolder(this.directoryPath);
  final String directoryPath;
}

typedef PickedMarkdownFile = ({String? path, String name, Uint8List bytes});
typedef PickMarkdownFile = Future<PickedMarkdownFile?> Function();
typedef PickMarkdownSaveTarget = Future<MarkdownSaveTarget?> Function(
  String suggestedName, {
  required bool hasPictures,
  String? initialDirectory,
});

class MarkdownImportResult {
  const MarkdownImportResult({
    this.name = '',
    this.text = '',
    this.images = const [],
    this.unreadablePictures = 0,
    this.error,
  });

  final String name;
  final String text;
  final List<int> images;
  final int unreadablePictures;
  final String? error;
}

class SavedMarkdown {
  const SavedMarkdown({
    required this.fileName,
    required this.path,
    this.imagesFolder,
  });

  final String fileName;
  final String path;
  final String? imagesFolder;
}

String stripMarkdownExtension(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.markdown')) return name.substring(0, name.length - 9);
  if (lower.endsWith('.md')) return name.substring(0, name.length - 3);
  return name;
}

String _stripImageExtension(String name) {
  final lower = name.toLowerCase();
  if (lower.endsWith('.jpeg')) return name.substring(0, name.length - 5);
  if (lower.endsWith('.png') || lower.endsWith('.jpg')) return name.substring(0, name.length - 4);
  return name;
}

String _safeStem(String name, {String fallback = 'Page'}) {
  final stripped = stripMarkdownExtension(p.basename(name)).trim();
  final cleaned = stripped
      .replaceAll(_badFileChars, '_')
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'^\.+|\.+$'), '')
      .trim();
  if (cleaned.isEmpty || cleaned == '.' || cleaned == '..') return fallback;
  return cleaned;
}

String _ensureMarkdownExtension(String filePath) {
  final lower = filePath.toLowerCase();
  if (lower.endsWith('.md') || lower.endsWith('.markdown')) return filePath;
  return '$filePath.md';
}

bool pageHasExportableImages(String text, {Uint8List? Function(int assetId)? readAsset}) {
  final reader = readAsset ?? ((id) => core.imageAssetBytes(assetId: id));
  for (final line in textLines(text)) {
    if (line.kind != TextLineKind.image) continue;
    final parsed = parseImageLine(text.substring(line.start, line.end));
    final id = parsed?.assetId;
    if (id != null && reader(id) != null) return true;
  }
  return false;
}

String? unreadablePicturesMessage(int count) => switch (count) {
  <= 0 => null,
  1 => "1 picture couldn't be read and was left as written.",
  _ => "$count pictures couldn't be read and were left as written.",
};

Future<PickedMarkdownFile?> pickMarkdownFile() async {
  const group = XTypeGroup(
    label: 'Markdown',
    extensions: ['md', 'markdown'],
    mimeTypes: ['text/markdown', 'text/plain'],
    uniformTypeIdentifiers: ['net.daringfireball.markdown'],
  );
  final file = await openFile(acceptedTypeGroups: [group]);
  if (file == null) return null;
  final bytes = await file.readAsBytes();
  return (path: file.path, name: file.name, bytes: bytes);
}

Future<MarkdownSaveTarget?> pickMarkdownSaveLocation(
  String suggestedName, {
  required bool hasPictures,
  Future<String?> Function()? pickFolder,
  String? initialDirectory,
}) async {
  if (Platform.isAndroid) {
    if (hasPictures) {
      final dir = await pickFolder?.call();
      if (dir == null || dir.isEmpty) return null;
      return MarkdownSaveFolder(dir);
    }
    final uri = await androidExportChannel.invokeMethod<String?>('createDocument', {
      'suggestedName': suggestedName,
      'mimeType': 'text/markdown',
    });
    if (uri == null || uri.isEmpty) return null;
    return MarkdownSaveFile(uri);
  }
  final location = await getSaveLocation(
    suggestedName: suggestedName,
    initialDirectory: existingDirectory(initialDirectory),
    acceptedTypeGroups: const [
      XTypeGroup(
        label: 'Markdown',
        extensions: ['md'],
        mimeTypes: ['text/markdown'],
        uniformTypeIdentifiers: ['net.daringfireball.markdown'],
      ),
    ],
  );
  final path = location?.path;
  if (path == null || path.isEmpty) return null;
  return MarkdownSaveFile(path);
}

String? _realBaseDirectory(String? filePath, {required bool allowSiblingImages}) {
  if (!allowSiblingImages || filePath == null || filePath.isEmpty || isContentUri(filePath)) {
    return null;
  }
  final parent = p.dirname(filePath);
  if (parent.isEmpty) return null;
  try {
    return p.normalize(Directory(parent).resolveSymbolicLinksSync());
  } on FileSystemException {
    return null;
  }
}

bool _isUnsafeTarget(String target) =>
    target.isEmpty ||
    target.contains('\x00') ||
    _uriScheme.hasMatch(target) ||
    target.startsWith('/') ||
    target.startsWith(r'\') ||
    p.isAbsolute(target);

String? _resolveLocalImage(String rawTarget, String? realBase) {
  if (realBase == null) return null;
  var target = rawTarget.trim();
  if (target.length >= 2 && target.startsWith('<') && target.endsWith('>')) {
    target = target.substring(1, target.length - 1).trim();
  }
  if (_isUnsafeTarget(target)) return null;
  final candidates = <String>[target];
  if (target.contains('%')) {
    try {
      final decoded = Uri.decodeFull(target);
      if (decoded != target && !_isUnsafeTarget(decoded)) candidates.add(decoded);
    } on ArgumentError {
      return null;
    }
  }
  for (final candidate in candidates) {
    final normalizedRel = candidate.replaceAll(r'\', '/');
    if (normalizedRel.startsWith('/') || normalizedRel.contains('\x00')) continue;
    final joined = p.normalize(p.join(realBase, normalizedRel));
    try {
      final resolved = p.normalize(File(joined).resolveSymbolicLinksSync());
      if (!p.isWithin(realBase, resolved)) continue;
      if (FileSystemEntity.typeSync(resolved, followLinks: false) == FileSystemEntityType.file) {
        return resolved;
      }
    } on FileSystemException {
      continue;
    }
  }
  return null;
}

Future<int?> _defaultIntakeLocal(String realPath) async {
  final added = await AddImages().takeForPage([ImagePath(realPath)]);
  return added.isEmpty ? null : added.single.$2;
}

Future<MarkdownImportResult> importMarkdownPage({
  required String? filePath,
  required String fileName,
  required Uint8List bytes,
  bool? allowSiblingImages,
  Future<int?> Function(String realPath)? intakeImage,
}) async {
  final String decoded;
  try {
    decoded = plainLines(utf8.decode(bytes));
  } on FormatException {
    return const MarkdownImportResult(error: "This file isn't valid UTF-8 Markdown.");
  }
  if (decoded.length > mostTypedLetters || utf8.encode(decoded).length > maxMarkdownBytes) {
    return const MarkdownImportResult(error: 'This Markdown file is too large for one page.');
  }
  final siblingsAllowed = allowSiblingImages ?? (!Platform.isAndroid && !Platform.isIOS);
  final realBase = _realBaseDirectory(filePath, allowSiblingImages: siblingsAllowed);
  final intake = intakeImage ?? _defaultIntakeLocal;
  final lines = textLines(decoded);
  final resolvedAssets = <String, int?>{};
  final images = <int>[];
  final out = StringBuffer();
  var cursor = 0;
  var unreadable = 0;
  var importedCount = 0;

  for (final line in lines) {
    if (line.kind != TextLineKind.image) continue;
    final raw = decoded.substring(line.start, line.end);
    final parsed = parseImageLine(raw);
    if (parsed == null) continue;
    final localPath = _resolveLocalImage(parsed.target, realBase);
    int? assetId;
    if (localPath != null) {
      if (resolvedAssets.containsKey(localPath)) {
        assetId = resolvedAssets[localPath];
      } else if (importedCount < maxMarkdownImages) {
        try {
          assetId = await intake(localPath);
        } catch (_) {
          assetId = null;
        }
        resolvedAssets[localPath] = assetId;
        if (assetId != null) {
          importedCount++;
          if (!images.contains(assetId)) images.add(assetId);
        }
      }
    }
    if (assetId == null) {
      unreadable++;
      continue;
    }
    out.write(decoded.substring(cursor, line.start));
    out.write('![${parsed.alt}](asset:$assetId)');
    cursor = line.end;
  }
  out.write(decoded.substring(cursor));
  final resultText = out.toString();
  if (resultText.length > mostTypedLetters || utf8.encode(resultText).length > maxMarkdownBytes) {
    return const MarkdownImportResult(error: 'This Markdown file is too large for one page.');
  }
  final name = _safeStem(fileName.isNotEmpty ? fileName : (filePath ?? 'Page'));
  return MarkdownImportResult(
    name: name,
    text: resultText,
    images: images,
    unreadablePictures: unreadable,
  );
}

String _imageExtension(Uint8List bytes) {
  if (bytes.length >= 2 && bytes[0] == 0xFF && bytes[1] == 0xD8) return '.jpg';
  if (bytes.length >= 4 && bytes[0] == 0x89 && bytes[1] == 0x50 && bytes[2] == 0x4E && bytes[3] == 0x47) {
    return '.png';
  }
  return '.png';
}

String _freeFilePath(String dirPath, String stem, String extension) {
  var candidate = p.join(dirPath, '$stem$extension');
  if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
    return candidate;
  }
  for (var n = 2; ; n++) {
    candidate = p.join(dirPath, '$stem-$n$extension');
    if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
      return candidate;
    }
  }
}

String _freeFolderPath(String dirPath, String baseName) {
  var candidate = p.join(dirPath, baseName);
  if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
    return candidate;
  }
  for (var n = 2; ; n++) {
    candidate = p.join(dirPath, '$baseName-$n');
    if (FileSystemEntity.typeSync(candidate, followLinks: false) == FileSystemEntityType.notFound) {
      return candidate;
    }
  }
}

Future<void> _defaultWriteImage(File file, Uint8List bytes) async {
  await file.create(exclusive: true);
  final handle = await file.open(mode: FileMode.writeOnly);
  try {
    await handle.writeFrom(bytes);
    await handle.flush();
  } finally {
    await handle.close();
  }
}

Future<void> _cleanupCreated(List<File> files, Directory? dir) async {
  for (final file in files) {
    try {
      if (file.existsSync()) await file.delete();
    } on FileSystemException {
      continue;
    }
  }
  if (dir != null) {
    try {
      if (dir.existsSync()) await dir.delete();
    } on FileSystemException {
      return;
    }
  }
}

Future<({bool cancelled, SavedMarkdown? saved, ExportFailReason? fail})> saveMarkdownPage({
  required String pageName,
  required String text,
  required MarkdownSaveTarget target,
  String? openCanvasPath,
  Uint8List? Function(int assetId)? readAsset,
  Future<void> Function(File file, Uint8List bytes)? writeImageFile,
  bool Function()? isCancelled,
}) async {
  final reader = readAsset ?? ((id) => core.imageAssetBytes(assetId: id));
  final writeImage = writeImageFile ?? _defaultWriteImage;
  final lines = textLines(text);
  final exportable = <int, ({String alt, Uint8List bytes})>{};
  for (final line in lines) {
    if (line.kind != TextLineKind.image) continue;
    final parsed = parseImageLine(text.substring(line.start, line.end));
    final id = parsed?.assetId;
    if (parsed == null || id == null || exportable.containsKey(id)) continue;
    final bytes = reader(id);
    if (bytes != null) exportable[id] = (alt: parsed.alt, bytes: bytes);
  }

  final stem = _safeStem(pageName);
  final String mdPath;
  final String parentDir;
  final String mdStem;

  switch (target) {
    case MarkdownSaveFile(:final path):
      if (isContentUri(path)) {
        if (exportable.isNotEmpty) {
          return (cancelled: false, saved: null, fail: ExportFailReason.other);
        }
        final result = await saveExportCancellable(
          path,
          Uint8List.fromList(utf8.encode(text)),
          openCanvasPath: openCanvasPath,
          isCancelled: isCancelled,
        );
        if (result.cancelled) return (cancelled: true, saved: null, fail: null);
        if (result.fail != null) return (cancelled: false, saved: null, fail: result.fail);
        return (
          cancelled: false,
          saved: SavedMarkdown(fileName: '$stem.md', path: path),
          fail: null,
        );
      }
      mdPath = _ensureMarkdownExtension(path);
      parentDir = p.dirname(mdPath);
      mdStem = _safeStem(p.basename(mdPath), fallback: stem);
    case MarkdownSaveFolder(:final directoryPath):
      if (!Directory(directoryPath).existsSync()) {
        return (cancelled: false, saved: null, fail: ExportFailReason.placeGone);
      }
      if (!CanvasFolder.canSaveIn(directoryPath)) {
        return (cancelled: false, saved: null, fail: ExportFailReason.noPermission);
      }
      mdPath = _freeFilePath(directoryPath, stem, '.md');
      parentDir = directoryPath;
      mdStem = _safeStem(p.basename(mdPath), fallback: stem);
  }

  if (isCancelled?.call() == true) {
    return (cancelled: true, saved: null, fail: null);
  }

  if (exportable.isEmpty) {
    final result = await saveExportCancellable(
      mdPath,
      Uint8List.fromList(utf8.encode(text)),
      openCanvasPath: openCanvasPath,
      isCancelled: isCancelled,
    );
    if (result.cancelled) return (cancelled: true, saved: null, fail: null);
    if (result.fail != null) return (cancelled: false, saved: null, fail: result.fail);
    return (
      cancelled: false,
      saved: SavedMarkdown(fileName: p.basename(mdPath), path: mdPath),
      fail: null,
    );
  }

  if (!Directory(parentDir).existsSync()) {
    return (cancelled: false, saved: null, fail: ExportFailReason.placeGone);
  }

  final folderPath = _freeFolderPath(parentDir, '${mdStem}_images');
  final folderName = p.basename(folderPath);
  final createdFiles = <File>[];
  Directory? createdDir;
  final links = <int, String>{};
  final takenNames = <String>{};

  try {
    final dir = Directory(folderPath);
    await dir.create();
    createdDir = dir;

    for (final MapEntry(key: assetId, value: (:alt, :bytes)) in exportable.entries) {
      if (isCancelled?.call() == true) {
        await _cleanupCreated(createdFiles, createdDir);
        return (cancelled: true, saved: null, fail: null);
      }
      final base = _safeStem(_stripImageExtension(alt), fallback: 'image');
      final ext = _imageExtension(bytes);
      var fileName = '$base$ext';
      var n = 2;
      while (takenNames.contains(fileName.toLowerCase())) {
        fileName = '$base-$n$ext';
        n++;
      }
      takenNames.add(fileName.toLowerCase());
      final file = File(p.join(folderPath, fileName));
      final existed = FileSystemEntity.typeSync(file.path, followLinks: false) != FileSystemEntityType.notFound;
      if (!existed) createdFiles.add(file);
      await writeImage(file, bytes);
      if (isCancelled?.call() == true) {
        await _cleanupCreated(createdFiles, createdDir);
        return (cancelled: true, saved: null, fail: null);
      }
      links[assetId] = Uri(pathSegments: [folderName, fileName]).toString();
    }
  } on FileSystemException catch (error, stack) {
    logFailure('Writing Markdown pictures failed', error, stack);
    await _cleanupCreated(createdFiles, createdDir);
    return (cancelled: false, saved: null, fail: exportFailReason(error));
  } catch (error, stack) {
    logFailure('Writing Markdown pictures failed', error, stack);
    await _cleanupCreated(createdFiles, createdDir);
    return (cancelled: false, saved: null, fail: ExportFailReason.other);
  }

  final out = StringBuffer();
  var cursor = 0;
  for (final line in lines) {
    if (line.kind != TextLineKind.image) continue;
    final parsed = parseImageLine(text.substring(line.start, line.end));
    final link = parsed?.assetId == null ? null : links[parsed!.assetId!];
    if (link == null || parsed == null) continue;
    out.write(text.substring(cursor, line.start));
    out.write('![${parsed.alt}]($link)');
    cursor = line.end;
  }
  out.write(text.substring(cursor));

  final result = await saveExportCancellable(
    mdPath,
    Uint8List.fromList(utf8.encode(out.toString())),
    openCanvasPath: openCanvasPath,
    isCancelled: isCancelled,
  );
  if (result.cancelled) {
    await _cleanupCreated(createdFiles, createdDir);
    return (cancelled: true, saved: null, fail: null);
  }
  if (result.fail != null) {
    await _cleanupCreated(createdFiles, createdDir);
    return (cancelled: false, saved: null, fail: result.fail);
  }
  return (
    cancelled: false,
    saved: SavedMarkdown(fileName: p.basename(mdPath), path: mdPath, imagesFolder: folderPath),
    fail: null,
  );
}
