import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

enum ExportFailReason { noSpace, noPermission, placeGone, tooLarge, isOpenCanvas, other }

/// Writes an export to the place the user picked. The bytes go to a temporary
/// sibling first and are renamed over [target] only once flushed, so a failure
/// leaves no partial file and an existing file at [target] stays as it was.
/// Returns null once saved. [openCanvasPath] is never written: exporting over the
/// open canvas would destroy the canvas being exported. A link to it is safe, since
/// the rename replaces the link and not the canvas.
Future<ExportFailReason?> saveExport(
  String target,
  Uint8List bytes, {
  String? openCanvasPath,
}) async {
  if (openCanvasPath != null && _sameFile(target, openCanvasPath)) {
    return ExportFailReason.isOpenCanvas;
  }
  final temporary = File('$target.canvelis-export-${_randomSuffix()}');
  try {
    await temporary.create(exclusive: true);
  } on FileSystemException catch (error) {
    return exportFailReason(error);
  }
  try {
    await temporary.writeAsBytes(bytes, flush: true);
    await temporary.rename(target);
    return null;
  } on FileSystemException catch (error) {
    await _deleteQuietly(temporary);
    return exportFailReason(error);
  }
}

/// The plain reason for a failed write, from the Linux error number.
ExportFailReason exportFailReason(FileSystemException error) {
  return switch (error.osError?.errorCode) {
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

Future<void> _deleteQuietly(File file) async {
  try {
    await file.delete();
  } on FileSystemException {
    return;
  }
}
