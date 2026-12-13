import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';

import '../canvas.dart';
import '../local_store.dart';
import '../src/rust/api.dart' as core;
import 'export_choice.dart';
import 'save_target.dart';

sealed class ExportResult {
  const ExportResult();
}

class ExportSaved extends ExportResult {
  const ExportSaved(this.fileName, this.path);
  final String fileName;
  final String path;
}

class ExportFailed extends ExportResult {
  const ExportFailed(this.fileName, this.reason);
  final String fileName;
  final ExportFailReason reason;
}

/// The save picker was closed without a place; nothing was written and nothing is said.
class ExportPickerCancelled extends ExportResult {
  const ExportPickerCancelled();
}

/// Cancel was pressed while the file was being made; nothing was written.
class ExportCancelled extends ExportResult {
  const ExportCancelled();
}

/// Asks where to save [suggestedName]; null when the user cancels.
typedef PickSaveLocation = Future<String?> Function(
  String suggestedName,
  ExportFormat format, {
  String? initialDirectory,
});

/// Returns [path] only when it is non-empty and exists on disk as a directory.
String? existingDirectory(String? path) =>
    path != null && path.isNotEmpty && Directory(path).existsSync() ? path : null;

Future<String?> pickSaveLocation(
  String suggestedName,
  ExportFormat format, {
  String? initialDirectory,
}) async {
  final location = await getSaveLocation(
    suggestedName: suggestedName,
    initialDirectory: existingDirectory(initialDirectory),
    acceptedTypeGroups: [
      XTypeGroup(label: format.label, extensions: [format.extension], mimeTypes: [format.mimeType]),
    ],
  );
  return location?.path;
}

/// One export's content, taken when Export is pressed so later edits stay out of it and
/// Try again writes the same file. [bytes] is null when making the file failed.
class ExportJob {
  ExportJob(this.format, this.suggestedName, Future<Uint8List> bytes, {this.openCanvasPath})
    : bytes = bytes.then<Uint8List?>((value) => value, onError: (Object error, StackTrace stack) {
        developer.log('Making the export failed', error: error, stackTrace: stack);
        return null;
      });

  final ExportFormat format;
  final String suggestedName;
  final Future<Uint8List?> bytes;

  /// The canvas file being exported, which no export may write over.
  final String? openCanvasPath;
}

/// The screen as an image at twice its size: the last frame's paper and ink, selected ink
/// included, without the selection box and handles. Recorded at once; encoding finishes later.
Future<Uint8List> screenPng(TilePictures pictures, core.FrameOut frame, ui.Size viewport) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..scale(2)
    ..clipRect(ui.Offset.zero & viewport);
  pictures.paint(canvas, frame, selectionChrome: false);
  final picture = recorder.endRecording();
  try {
    final size = screenPngSize(viewport);
    final image = await picture.toImage(size.$1, size.$2);
    try {
      final data = await image.toByteData(format: ui.ImageByteFormat.png);
      if (data == null) throw StateError('PNG encoding gave no bytes');
      return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

/// Whether [frame] shows any ink: drawn tiles, a stroke in progress or selected ink being moved.
bool frameHasInk(core.FrameOut frame) =>
    frame.tiles.isNotEmpty ||
    frame.activeMesh.indices.isNotEmpty ||
    (frame.selection?.pivot.isNotEmpty ?? false) ||
    frame.pages.any((page) => page.tiles.isNotEmpty || page.activeMesh.indices.isNotEmpty);

(int, int) screenPngSize(ui.Size viewport) =>
    ((viewport.width * 2).ceil(), (viewport.height * 2).ceil());

/// The open canvas as a separate Canvelis file with its own canvas ID.
Future<Uint8List> canvelisCopy() => core.saveDocument(canvasId: LocalStore.newCanvasId());

/// The file name shown in messages: the last part of the path the user picked.
String exportFileName(String path) => path.split(Platform.pathSeparator).last;

/// Writes [job] to [path] once its content is ready. When [cancel] completes first, nothing is
/// written; once the write has begun it finishes and its real result is returned.
Future<ExportResult> writeExport(ExportJob job, String path, {Future<void>? cancel}) async {
  final fileName = exportFileName(path);
  final bytes = await Future.any<Uint8List?>([
    job.bytes,
    if (cancel != null) cancel.then((_) => _cancelled),
  ]);
  if (identical(bytes, _cancelled)) return const ExportCancelled();
  if (bytes == null) return ExportFailed(fileName, ExportFailReason.other);
  final reason = await saveExport(path, bytes, openCanvasPath: job.openCanvasPath);
  return reason == null ? ExportSaved(fileName, path) : ExportFailed(fileName, reason);
}

final _cancelled = Uint8List(0);
