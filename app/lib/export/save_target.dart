import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:flutter/services.dart' show MethodChannel, PlatformException;

import '../canvas/adapters/failure_log.dart';

enum ExportFailReason { noSpace, noPermission, placeGone, tooLarge, isOpenCanvas, other }

const androidExportChannel = MethodChannel('canvelis/export');

bool isContentUri(String path) => path.startsWith('content://');

Future<ExportFailReason?> saveExport(
  String target,
  Uint8List bytes, {
  String? openCanvasPath,
}) async {
  final result = await saveExportCancellable(target, bytes, openCanvasPath: openCanvasPath);
  return result.fail;
}

Future<({bool cancelled, ExportFailReason? fail})> saveExportCancellable(
  String target,
  Uint8List bytes, {
  String? openCanvasPath,
  bool Function()? isCancelled,
}) async {
  if (isContentUri(target)) {
    return _saveContentUri(target, bytes, isCancelled: isCancelled);
  }
  if (openCanvasPath != null && _sameFile(target, openCanvasPath)) {
    return (cancelled: false, fail: ExportFailReason.isOpenCanvas);
  }
  if (isCancelled?.call() == true) {
    return (cancelled: true, fail: null);
  }
  final temporary = File('$target.canvelis-export-${_randomSuffix()}');
  try {
    await temporary.create(exclusive: true);
  } on FileSystemException catch (error, stack) {
    logFailure('Writing the export failed', error, stack);
    return (cancelled: false, fail: exportFailReason(error));
  }
  RandomAccessFile? handle;
  Future<({bool cancelled, ExportFailReason? fail})> abort() async {
    await _closeQuietly(handle);
    handle = null;
    await _deleteQuietly(temporary);
    return (cancelled: true, fail: null);
  }

  try {
    final openFile = await temporary.open(mode: FileMode.writeOnly);
    handle = openFile;
    const chunkSize = 256 * 1024;
    for (var offset = 0; offset < bytes.length; offset += chunkSize) {
      if (isCancelled?.call() == true) return await abort();
      final end = math.min(offset + chunkSize, bytes.length);
      await openFile.writeFrom(bytes, offset, end);
    }
    if (isCancelled?.call() == true) return await abort();
    await openFile.flush();
    await openFile.close();
    handle = null;
    if (isCancelled?.call() == true) return await abort();
    await temporary.rename(target);
    return (cancelled: false, fail: null);
  } on FileSystemException catch (error, stack) {
    logFailure('Writing the export failed', error, stack);
    await abort();
    return (cancelled: false, fail: exportFailReason(error));
  }
}

Future<({bool cancelled, ExportFailReason? fail})> _saveContentUri(
  String uri,
  Uint8List bytes, {
  bool Function()? isCancelled,
}) async {
  if (isCancelled?.call() == true) {
    await deleteAndroidExport(uri);
    return (cancelled: true, fail: null);
  }
  ExportFailReason? fail;
  try {
    final reason = await androidExportChannel.invokeMethod<String?>('writeDocument', {
      'uri': uri,
      'bytes': bytes,
    });
    fail = _reasonFromName(reason);
  } on PlatformException catch (error) {
    fail = _reasonFromName(error.code);
  }
  if (isCancelled?.call() == true) {
    if (fail == null) await deleteAndroidExport(uri);
    return (cancelled: true, fail: null);
  }
  if (fail != null) logFailure('Writing the export failed', fail);
  return (cancelled: false, fail: fail);
}

ExportFailReason? _reasonFromName(String? name) => switch (name) {
  null || '' => null,
  'noSpace' => ExportFailReason.noSpace,
  'noPermission' => ExportFailReason.noPermission,
  'placeGone' => ExportFailReason.placeGone,
  'tooLarge' => ExportFailReason.tooLarge,
  'isOpenCanvas' => ExportFailReason.isOpenCanvas,
  _ => ExportFailReason.other,
};

Future<void> deleteAndroidExport(String uri) async {
  if (!isContentUri(uri)) return;
  try {
    await androidExportChannel.invokeMethod<void>('deleteDocument', {'uri': uri});
  } catch (_) {
    return;
  }
}

Future<bool> _selectInLinuxFileManager(File file) async {
  try {
    final result = await Process.run('dbus-send', [
      '--session',
      '--dest=org.freedesktop.FileManager1',
      '--type=method_call',
      '--print-reply',
      '--reply-timeout=1500',
      '/org/freedesktop/FileManager1',
      'org.freedesktop.FileManager1.ShowItems',
      'array:string:${file.uri}',
      'string:',
    ]);
    return result.exitCode == 0;
  } on ProcessException {
    return false;
  }
}

Future<bool> showExportInFolder(String path) async {
  if (path.isEmpty || isContentUri(path)) return false;
  final file = File(path).absolute;
  if (Platform.isLinux) {
    if (await _selectInLinuxFileManager(file)) return true;
    try {
      await Process.start('xdg-open', [file.parent.path], mode: ProcessStartMode.detached);
      return true;
    } on ProcessException {
      return false;
    }
  }
  if (Platform.isWindows) {
    try {
      await Process.start('explorer.exe', ['/select,${file.path}'], mode: ProcessStartMode.detached);
      return true;
    } on ProcessException {
      return false;
    }
  }
  if (Platform.isMacOS) {
    try {
      final result = await Process.run('open', ['-R', file.path]);
      return result.exitCode == 0;
    } on ProcessException {
      return false;
    }
  }
  return false;
}

ExportFailReason exportFailReason(
  FileSystemException error, {
  bool? isWindows,
  bool? isMacOS,
}) {
  final code = error.osError?.errorCode;
  final win = isWindows ?? (isMacOS == true ? false : Platform.isWindows);
  if (win) {
    return switch (code) {
      39 || 112 || 1295 => ExportFailReason.noSpace,
      5 || 19 || 32 || 33 => ExportFailReason.noPermission,
      2 || 3 || 15 || 21 || 55 || 1117 || 1167 => ExportFailReason.placeGone,
      223 => ExportFailReason.tooLarge,
      _ => ExportFailReason.other,
    };
  }
  final mac = isMacOS ?? Platform.isMacOS;
  if (mac) {
    return switch (code) {
      28 || 69 => ExportFailReason.noSpace,
      1 || 13 || 30 => ExportFailReason.noPermission,
      2 || 5 || 6 || 19 || 20 => ExportFailReason.placeGone,
      27 => ExportFailReason.tooLarge,
      _ => ExportFailReason.other,
    };
  }
  return switch (code) {
    28 || 122 => ExportFailReason.noSpace,
    1 || 13 || 30 => ExportFailReason.noPermission,
    2 || 5 || 6 || 19 || 20 => ExportFailReason.placeGone,
    27 => ExportFailReason.tooLarge,
    _ => ExportFailReason.other,
  };
}

bool _sameFile(String a, String b) {
  if (File(a).absolute.path == File(b).absolute.path) return true;
  try {
    return FileSystemEntity.identicalSync(a, b);
  } on FileSystemException {
    return false;
  }
}

String _randomSuffix() {
  final random = math.Random.secure();
  return List.generate(8, (_) => random.nextInt(16).toRadixString(16)).join();
}

Future<void> _closeQuietly(RandomAccessFile? handle) async {
  try {
    await handle?.close();
  } on FileSystemException {
    return;
  }
}

Future<void> _deleteQuietly(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    return;
  }
}
