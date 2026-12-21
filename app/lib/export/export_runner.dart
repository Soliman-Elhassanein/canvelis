import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart' show Colors;

import '../canvas/render/flutter_presenter.dart';
import '../canvas/render/vello_screen_ink.dart';
import '../canvas/render/vello_tiles.dart' show VelloInk;
import '../canvas/render/frame_presenter.dart';
import '../canvas/adapters/local_store.dart';
import '../screens/image_import.dart';
import '../canvas/render/paper_painter.dart';
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' as core;
import '../src/rust/export.dart' as geo;
import '../src/rust/scene.dart' show StyleRun;
import 'export_choice.dart';
import 'pdf_writer.dart';
import 'save_target.dart';
import 'svg_writer.dart';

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
  if (Platform.isAndroid) {
    return androidExportChannel.invokeMethod<String?>('createDocument', {
      'suggestedName': suggestedName,
      'mimeType': format.mimeType,
    });
  }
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
Future<Uint8List> screenPng(
  FramePresenter presenter,
  core.FrameOut frame,
  ui.Size viewport, {
  HighlighterOverlap? overlap,
  ui.Color? deskColor,
}) async {
  if (presenter is! TilePictures) {
    return _encodeScreen(viewport, (canvas) => presenter.paint(canvas, frame, selectionChrome: false));
  }
  final isolated = presenter.createExportPresenter();
  final styleAssets = <int, ui.Image>{};
  try {
    isolated.viewport = viewport;
    isolated.pixelRatio = 2;
    if (overlap != null) isolated.overlap = overlap;
    if (deskColor != null) isolated.deskColor = deskColor;
    isolated.update(frame);
    for (final page in frame.pages) {
      final id = page.paper.imageAssetId;
      if (id == null || styleAssets.containsKey(id)) continue;
      final bytes = core.imageAssetBytes(assetId: id);
      if (bytes != null) {
        final image = await decodeUiImage(bytes);
        if (image != null) styleAssets[id] = image;
      }
    }
    isolated.assets = styleAssets;
    final sizes = <int, double>{};
    for (final embed in [...frame.pinnedEmbeds, for (final page in frame.pages) ...page.pinnedEmbeds]) {
      if (embed.damaged) continue;
      final side = math.max(embed.rect[2], embed.rect[3]);
      sizes[embed.assetId] = math.max(sizes[embed.assetId] ?? 0, side);
    }
    for (final entry in sizes.entries) {
      final ready = Completer<void>();
      isolated.embeds.onChanged = ready.complete;
      if (isolated.embeds.lookup(entry.key, entry.value, 2) == null) {
        await ready.future.timeout(const Duration(seconds: 15));
      }
      isolated.embeds.onChanged = null;
    }
    return await _encodeScreen(viewport, (canvas) {
      canvas.drawRect(ui.Offset.zero & viewport, ui.Paint()..color = isolated.deskColor);
      isolated.paintExportScreen(canvas, frame);
    });
  } finally {
    isolated.dispose();
    for (final image in styleAssets.values) {
      image.dispose();
    }
  }
}

Future<Uint8List> _encodeScreen(ui.Size viewport, void Function(ui.Canvas) paint) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)
    ..scale(2)
    ..clipRect(ui.Offset.zero & viewport);
  try {
    paint(canvas);
  } catch (_) {
    recorder.endRecording().dispose();
    rethrow;
  }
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

(int, int) screenPngSize(ui.Size viewport) =>
    ((viewport.width * 2).ceil(), (viewport.height * 2).ceil());

/// The most pixels an exported image may hold on this device: 64 megapixels on Android, which
/// cannot hold a full 16,384 px square image in memory, and that square elsewhere.
int get pngPixelCap => Platform.isAndroid ? 8192 * 8192 : 16384 * 16384;

/// The canvas as it was when the Export sheet opened. It answers the sheet's questions for each
/// choice and makes the file for the one picked.
class CanvasExport {
  CanvasExport({
    required this.snapshot,
    required this.pages,
    required this.overlap,
    required this.screenPng,
    int? pixelCap,
  }) : pixelCap = pixelCap ?? pngPixelCap;

  final geo.ExportSnapshotHandle snapshot;
  final bool pages;
  final HighlighterOverlap overlap;

  /// The screen image of an infinite canvas, painted from the frame on screen.
  final Future<Uint8List> Function()? screenPng;
  final int pixelCap;

  Future<ExportSummary> summary(ExportChoice choice) async {
    final survey = await core.exportSurvey(
      snapshot: snapshot,
      range: _range(choice.range),
      pageFrom: choice.range == ExportRange.pageRange ? choice.pageFrom : null,
      pageTo: choice.range == ExportRange.pageRange ? choice.pageTo : null,
      format: _format(choice.format),
      pngCapPx: pixelCap,
    );
    return ExportSummary(
      hasInk: survey.hasInk,
      deepInk: survey.deepInkCount,
      hasDeepEmbed: survey.hasDeepEmbed,
      floatingLeftOut: survey.floatingLeftOut,
      pngSize: (survey.pngWidth, survey.pngHeight),
      pngLimited: survey.pngLimited,
    );
  }

  Future<Uint8List> bytes(ExportChoice choice) => switch (choice.format) {
    ExportFormat.png when !pages && choice.range == ExportRange.screen && screenPng != null => screenPng!(),
    ExportFormat.png => _png(choice),
    ExportFormat.pdf => _pdf(choice),
    ExportFormat.svg => _svg(choice),
    ExportFormat.canvelis => canvelisCopy(),
  };

  Future<Uint8List> _png(ExportChoice choice) async {
    final survey = await summary(choice);
    final geometry = await core.exportGeometry(
      snapshot: snapshot,
      range: _range(choice.range),
      pageFrom: choice.range == ExportRange.pageRange ? choice.pageFrom : null,
      pageTo: choice.range == ExportRange.pageRange ? choice.pageTo : null,
      unit: geo.ExportUnit.px,
    );
    return geometryPng(geometry, survey.pngSize, overlap);
  }

  Future<Uint8List> _pdf(ExportChoice choice) async {
    final geometry = await core.exportGeometry(
      snapshot: snapshot,
      range: _range(choice.range),
      pageFrom: choice.range == ExportRange.pageRange ? choice.pageFrom : null,
      pageTo: choice.range == ExportRange.pageRange ? choice.pageTo : null,
      unit: geo.ExportUnit.pt,
    );
    final images = await pdfImages(geometry.images);
    final overlap = this.overlap;
    return Isolate.run(() => writePdf(geometry, overlap: overlap, images: images));
  }

  Future<Uint8List> _svg(ExportChoice choice) async {
    final geometry = await core.exportGeometry(
      snapshot: snapshot,
      range: _range(choice.range),
      pageFrom: choice.range == ExportRange.pageRange ? choice.pageFrom : null,
      pageTo: choice.range == ExportRange.pageRange ? choice.pageTo : null,
      unit: geo.ExportUnit.px,
    );
    final overlap = this.overlap;
    return Isolate.run(() => writeSvg(geometry, overlap: overlap));
  }

  static geo.ExportRange _range(ExportRange range) => switch (range) {
    ExportRange.screen => geo.ExportRange.screen,
    ExportRange.allPages => geo.ExportRange.allPages,
    ExportRange.pageRange => geo.ExportRange.pageRange,
    ExportRange.wholeCanvas => geo.ExportRange.wholeCanvas,
  };

  static geo.ExportFormat _format(ExportFormat format) => switch (format) {
    ExportFormat.png => geo.ExportFormat.png,
    ExportFormat.pdf => geo.ExportFormat.pdf,
    ExportFormat.svg => geo.ExportFormat.svg,
    ExportFormat.canvelis => geo.ExportFormat.canvelis,
  };
}

/// Background images ready for a PDF: gray and RGB JPEGs as they are, the rest decoded to pixels.
Future<Map<int, PdfImage>> pdfImages(List<geo.ExportImage> images) async {
  final out = <int, PdfImage>{};
  for (final image in images) {
    if (image.jpeg && jpegFitsPdf(image.bytes)) {
      out[image.assetId] = PdfImage.jpeg(image.bytes, image.widthPx, image.heightPx,
        components: jpegComponents(image.bytes)!);
      continue;
    }
    final decoded = await decodeUiImage(image.bytes);
    if (decoded == null) continue;
    try {
      final data = await decoded.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
      if (data == null) continue;
      out[image.assetId] = PdfImage.rgba(data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes),
        decoded.width, decoded.height);
    } finally {
      decoded.dispose();
    }
  }
  return out;
}

/// [geometry] painted offscreen as one PNG of [size] pixels: every page where it sits on one
/// image, on white, with no controls.
Future<Uint8List> geometryPng(geo.ExportGeometry geometry, (int, int) size, HighlighterOverlap overlap) async {
  final (width, height) = size;
  if (width <= 0 || height <= 0 || geometry.stackWidth <= 0) throw StateError('Nothing to paint');
  final images = <int, ui.Image>{};
  final recorder = ui.PictureRecorder();
  final ratio = width / geometry.stackWidth;
  final ink = ScreenInk(
    ui.Size(geometry.stackWidth, geometry.stackHeight),
    ratio,
    maxPixels: width * height * 64,
    maxRuns: 1 << 26,
  );
  try {
    for (final image in geometry.images) {
      final decoded = await decodeUiImage(image.bytes);
      if (decoded != null) images[image.assetId] = decoded;
    }
    final canvas = ui.Canvas(recorder)..scale(width / geometry.stackWidth);
    canvas.drawRect(ui.Rect.fromLTWH(0, 0, geometry.stackWidth, geometry.stackHeight),
      ui.Paint()..color = Colors.white);
    for (final page in geometry.pages) {
      canvas
        ..save()
        ..translate(page.left, page.top)
        ..clipRect(ui.Rect.fromLTWH(0, 0, page.width, page.height));
      paintExportPage(canvas, page, geometry.unitPerPx, overlap, images, ink);
      canvas.restore();
    }
    final picture = recorder.endRecording();
    try {
      final image = await picture.toImage(width, height);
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
  } finally {
    for (final image in images.values) {
      image.dispose();
    }
  }
}

/// Paints one export page as the screen paints a canvas, with a plain white desk, no page
/// shadows and no controls. Units are the page's; paper is drawn in screen pixels.
void paintExportPage(
  ui.Canvas canvas,
  geo.ExportPage page,
  double unitPerPx,
  HighlighterOverlap overlap,
  Map<int, ui.Image> images,
  ScreenInk screenInk,
) {
  final pageRect = ui.Rect.fromLTWH(0, 0, page.width, page.height);
  ui.Rect px(ui.Rect r) => ui.Rect.fromLTRB(r.left / unitPerPx, r.top / unitPerPx, r.right / unitPerPx,
    r.bottom / unitPerPx);
  bool dark(int? sheet) {
    final paper = sheet == null ? page.infinitePaper?.paper : page.sheets[sheet].paper;
    return paper != null && isDarkPaper(paper.paperColor);
  }

  void ink(bool Function(geo.ExportStroke run) which, {required bool darkPaper}) {
    final runs = [
      for (final run in page.strokes)
        if (which(run))
          StyleRun(
            color: run.color,
            isHighlighter: run.highlighter,
            indexStart: run.indexStart,
            indexCount: run.indexCount,
            outlineStart: run.outlineStart,
            outlineCount: run.outlineCount,
            outlinePointStart: run.outlinePointStart,
            bounds: run.bounds,
          ),
    ];
    if (runs.isEmpty) return;
    final content = VelloInk.of(
      page.mesh,
      runs,
      overlap: overlap,
      darkPaper: darkPaper,
      frame: true,
    );
    if (content == null) throw StateError('Vello refused export ink');
    screenInk.add(canvas, content, (a: 1, b: 0, c: 0, d: 1, x: 0, y: 0));
    screenInk.flush(canvas);
  }

  void embeds(int? sheet, {bool overflow = false}) {
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;
    for (final embed in page.embeds) {
      if (embed.sheet != sheet || (overflow && !embed.overflow)) continue;
      final rect = ui.Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom);
      final image = embed.damaged ? null : images[embed.assetId];
      if (image == null) {
        canvas.drawRect(rect, paint..color = Colors.grey.shade400);
      } else {
        canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
          rect, paint);
      }
    }
  }

  if (page.desk case final color?) canvas.drawRect(pageRect, ui.Paint()..color = ui.Color(color));
  if (page.infinitePaper case final paper?) {
    canvas
      ..save()
      ..scale(unitPerPx);
    paintInfinitePaper(canvas, px(pageRect).size, paper.paper, paper.pattern);
    canvas.restore();
  }
  for (var i = 0; i < page.sheets.length; i++) {
    if (!page.strokes.any((run) => run.overflow && run.sheet == i) &&
        !page.embeds.any((embed) => embed.overflow && embed.sheet == i)) {
      continue;
    }
    canvas.saveLayer(pageRect, ui.Paint()..color = Colors.white.withValues(alpha: 0.32));
    embeds(i, overflow: true);
    ink((run) => run.overflow && run.sheet == i, darkPaper: dark(i));
    canvas.restore();
  }
  for (var i = 0; i < page.sheets.length; i++) {
    final sheet = page.sheets[i];
    final rect = ui.Rect.fromLTRB(sheet.left, sheet.top, sheet.right, sheet.bottom);
    if (!rect.overlaps(pageRect)) continue;
    canvas
      ..save()
      ..clipRect(rect)
      ..save()
      ..scale(unitPerPx);
    final id = sheet.paper.imageAssetId;
    paintPagePaper(
      canvas,
      px(rect),
      sheet.paper,
      pageWidthMm: sheet.widthMm,
      pageHeightMm: sheet.heightMm,
      backgroundImage: id == null ? null : images[id],
      cullRect: px(pageRect),
    );
    canvas.restore();
    embeds(i);
    ink((run) => run.sheet == i, darkPaper: dark(i));
    canvas.restore();
    if (sheet.edge) {
      canvas.drawRect(
        rect,
        ui.Paint()
          ..color = pageEdgeColor(darkPaper: dark(i))
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = unitPerPx,
      );
    }
  }
  embeds(null);
  ink((run) => run.sheet == null, darkPaper: dark(null));
}

/// The open canvas as a separate Canvelis file with its own canvas ID.
Future<Uint8List> canvelisCopy() => core.saveDocument(canvasId: LocalStore.newCanvasId());

/// The file name shown in messages: the last part of the path the user picked, or
/// [fallback] when the platform returns an opaque document URI.
String exportFileName(String path, {String? fallback}) {
  if (isContentUri(path)) return fallback ?? 'Canvas';
  return path.split(RegExp(r'[/\\]')).last;
}

/// Writes [job] to [path] once its content is ready. When [cancel] completes before the final
/// commit, nothing is left behind; once the write has committed it finishes and its real result
/// is returned.
Future<ExportResult> writeExport(ExportJob job, String path, {Future<void>? cancel}) async {
  final fileName = exportFileName(path, fallback: job.suggestedName);
  var cancelled = false;
  cancel?.then((_) => cancelled = true);
  final bytes = await Future.any<Uint8List?>([
    job.bytes,
    if (cancel != null) cancel.then((_) => _cancelled),
  ]);
  if (cancelled || identical(bytes, _cancelled)) {
    await deleteAndroidExport(path);
    return const ExportCancelled();
  }
  if (bytes == null) {
    await deleteAndroidExport(path);
    return ExportFailed(fileName, ExportFailReason.other);
  }
  final outcome = await saveExportCancellable(
    path,
    bytes,
    openCanvasPath: job.openCanvasPath,
    isCancelled: () => cancelled,
  );
  if (outcome.cancelled) return const ExportCancelled();
  if (outcome.fail case final reason?) return ExportFailed(fileName, reason);
  return ExportSaved(fileName, path);
}

final _cancelled = Uint8List(0);
