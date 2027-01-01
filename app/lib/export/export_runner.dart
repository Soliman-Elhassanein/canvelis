import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/material.dart' show Colors;

import '../canvas/adapters/failure_log.dart';
import '../canvas/render/flutter_presenter.dart';
import '../canvas/render/mind_map.dart';
import '../canvas/render/vello_screen_ink.dart';
import '../canvas/render/vello_tiles.dart' show VelloInk;
import '../canvas/render/frame_presenter.dart';
import '../canvas/adapters/local_store.dart';
import '../screens/image_import.dart';
import '../canvas/render/paper_painter.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/recorder_rest.dart';
import '../canvas/render/typed_page_layout.dart';
import '../settings.dart' show HighlighterOverlap;
import '../src/rust/api.dart' as core;
import '../src/rust/export.dart' as geo;
import '../src/rust/scene.dart' show StyleRun;
import 'export_choice.dart';
import 'pdf_writer.dart';
import 'save_target.dart';
import 'svg_writer.dart';
import 'text_export.dart';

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

class ExportPickerCancelled extends ExportResult {
  const ExportPickerCancelled();
}

class ExportCancelled extends ExportResult {
  const ExportCancelled();
}

typedef PickSaveLocation = Future<String?> Function(
  String suggestedName,
  ExportFormat format, {
  String? initialDirectory,
});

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

class ExportJob {
  ExportJob(this.format, this.suggestedName, Future<Uint8List> bytes, {this.openCanvasPath})
    : bytes = bytes.then<Uint8List?>((value) => value, onError: (Object error, StackTrace stack) {
        logFailure('Making the export failed', error, stack);
        return null;
      });

  final ExportFormat format;
  final String suggestedName;
  final Future<Uint8List?> bytes;

  final String? openCanvasPath;
}

Future<Uint8List> screenPng(
  FramePresenter presenter,
  core.FrameOut frame,
  ui.Size viewport, {
  HighlighterOverlap? overlap,
  ui.Color? deskColor,
}) async {
  if (presenter is! FlutterPresenter) {
    return _encodeScreen(viewport, (canvas) => presenter.paint(canvas, frame, selectionChrome: false));
  }
  final isolated = presenter.createExportPresenter();
  final styleAssets = <int, ui.Image>{};
  try {
    if (!isolated.embeds.prepareMaps(frame, null, pixelRatio: 2)) throw StateError('Missing map snapshot');
    isolated.viewport = viewport;
    isolated.pixelRatio = 2;
    isolated.roundEmbeds = false;
    if (overlap != null) isolated.overlap = overlap;
    if (deskColor != null) isolated.deskColor = deskColor;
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
      if (embed.damaged || embed.text || embed.kind == core.EmbedKind.sound || embed.kind == core.EmbedKind.visual && embed.assetId == 0) continue;
      final side = math.max(embed.rect[2], embed.rect[3]);
      if (embed.mindMap) {
        for (final photo in mapPhotos(isolated.embeds.mapOf(embed)!)) {
          final shown = mapRect(photo.rect).longestSide * embed.pageZoom;
          sizes[photo.assetId] = math.max(sizes[photo.assetId] ?? 0, shown);
        }
        continue;
      }
      if (embed.page) {
        final typed = core.typedPage(id: embed.id);
        if (typed != null) {
          for (final assetId in typed.images) {
            if (assetId != 0) sizes[assetId] = math.max(sizes[assetId] ?? 0, side);
          }
        }
        continue;
      }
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

int get pngPixelCap => Platform.isAndroid ? 8192 * 8192 : 16384 * 16384;

typedef DrawPdf = Stream<(ui.Rect, ui.Image)> Function(int id, ui.Rect rect, ui.Rect frame, double density, bool column);

class CanvasExport {
  CanvasExport({
    required this.snapshot,
    required this.pages,
    required this.overlap,
    required this.screenPng,
    this.drawPdf,
    int? pixelCap,
  }) : pixelCap = pixelCap ?? pngPixelCap;

  final geo.ExportSnapshotHandle snapshot;
  final bool pages;
  final HighlighterOverlap overlap;

  final Future<Uint8List> Function()? screenPng;
  final DrawPdf? drawPdf;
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

  static const _pdfSharpness = 3;

  Future<geo.ExportGeometry> _geometry(ExportChoice choice, geo.ExportUnit unit, {Map<int, PdfImage>? pdfImages}) async {
    final geometry = await core.exportGeometry(
      snapshot: snapshot,
      range: _range(choice.range),
      pageFrom: choice.range == ExportRange.pageRange ? choice.pageFrom : null,
      pageTo: choice.range == ExportRange.pageRange ? choice.pageTo : null,
      unit: unit,
    );
    final draw = drawPdf;
    if (draw == null || choice.format == ExportFormat.png) return geometry;
    final images = [...geometry.images];
    final pages = <geo.ExportPage>[];
    var key = 0;
    for (final page in geometry.pages) {
      final embeds = <geo.ExportEmbed>[];
      final frame = ui.Rect.fromLTWH(0, 0, page.width, page.height);
      for (final embed in page.embeds) {
        final id = embed.pdf;
        if (id == null || embed.damaged) {
          embeds.add(embed);
          continue;
        }
        final column = embed.pdfWindowHeight != null && choice.range == ExportRange.screen;
        final rect = ui.Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom);
        final start = embeds.length;
        await for (final (area, picture) in draw(id, rect, frame, _pdfSharpness / geometry.unitPerPx, column)) {
          try {
            key--;
            if (pdfImages == null) {
              final data = await picture.toByteData(format: ui.ImageByteFormat.png);
              if (data == null) throw StateError('PNG encoding gave no bytes');
              images.add(geo.ExportImage(assetId: key, jpeg: false, widthPx: picture.width,
                  heightPx: picture.height, bytes: Uint8List.sublistView(data)));
            } else {
              final data = await picture.toByteData();
              if (data == null) throw StateError('PDF page gave no pixels');
              pdfImages[key] = await _pdfRgb(Uint8List.sublistView(data), picture.width, picture.height);
            }
            embeds.add(geo.ExportEmbed(assetId: key, pageWidth: embed.pageWidth, left: area.left, top: area.top,
                right: area.right, bottom: area.bottom, sheet: embed.sheet, overflow: embed.overflow,
                damaged: false, inkFrom: embed.inkFrom));
          } finally {
            picture.dispose();
          }
        }
        if (embeds.length == start) embeds.add(embed);
      }
      pages.add(geo.ExportPage(width: page.width, height: page.height, left: page.left, top: page.top,
          desk: page.desk, infinitePaper: page.infinitePaper, sheets: page.sheets, embeds: embeds,
          mesh: page.mesh, strokes: page.strokes));
    }
    return geo.ExportGeometry(
      pages: pages,
      droppedDeepInk: geometry.droppedDeepInk,
      unitPerPx: geometry.unitPerPx,
      stackWidth: geometry.stackWidth,
      stackHeight: geometry.stackHeight,
      images: images,
    );
  }

  Future<Uint8List> _png(ExportChoice choice) async {
    final survey = await summary(choice);
    final geometry = await _geometry(choice, geo.ExportUnit.px);
    return geometryPng(geometry, survey.pngSize, overlap, drawPdf, choice.range == ExportRange.screen);
  }

  Future<Uint8List> _pdf(ExportChoice choice) async {
    final images = <int, PdfImage>{};
    final geometry = await _geometry(choice, geo.ExportUnit.pt, pdfImages: images);
    final texts = await exportTexts(geometry, outlines: false);
    images.addAll(await pdfImages([...geometry.images, ...texts.pictures]));
    final overlap = this.overlap;
    return Isolate.run(() => writePdf(geometry, overlap: overlap, images: images, texts: texts));
  }

  Future<Uint8List> _svg(ExportChoice choice) async {
    final geometry = await _geometry(choice, geo.ExportUnit.px);
    final texts = await exportTexts(geometry, outlines: true);
    final overlap = this.overlap;
    return Isolate.run(() => writeSvg(geometry, overlap: overlap, texts: texts));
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

Future<PdfImage> _pdfRgb(Uint8List rgba, int width, int height) =>
    Isolate.run(() => PdfImage.opaque(rgba, width, height));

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

class AreaTooLarge implements Exception {}

Future<Uint8List> areaPng(geo.ExportSnapshotHandle snapshot, ui.Rect area, HighlighterOverlap overlap,
    DrawPdf drawPdf, Map<int, Uint8List> websites) async {
  final size = screenPngSize(area.size);
  if (area.isEmpty || size.$1 * size.$2 > pngPixelCap) throw AreaTooLarge();
  final geometry = await core.exportGeometry(snapshot: snapshot, range: geo.ExportRange.screen, unit: geo.ExportUnit.px);
  if (geometry.droppedDeepInk != 0) throw StateError('Ink unavailable');
  return geometryPng(geometry, size, overlap, drawPdf, true, area: area, websites: websites);
}

Future<Uint8List> geometryPng(geo.ExportGeometry geometry, (int, int) size, HighlighterOverlap overlap,
    DrawPdf? drawPdf, bool screen, {ui.Rect? area, Map<int, Uint8List> websites = const {}}) async {
  final (width, height) = size;
  if (width <= 0 || height <= 0 || geometry.stackWidth <= 0) throw StateError('Nothing to paint');
  final images = <int, ui.Image>{};
  var recorder = ui.PictureRecorder();
  final ratio = area == null ? width / geometry.stackWidth : 2.0;
  final origin = area?.topLeft ?? ui.Offset.zero;
  final needed = <int>{};
  if (area != null) {
    final page = geometry.pages.single;
    for (final embed in page.embeds) {
      if (ui.Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom).overlaps(area)) {
        if (embed.mindMap case final map?) {
          needed.addAll(mapPhotos(map).map((photo) => photo.assetId));
          continue;
        }
        needed.add(embed.assetId);
        if (embed.page case final typed?) needed.addAll(typed.images);
      }
    }
    for (final sheet in page.sheets) {
      if (sheet.paper.imageAssetId case final id?) {
        if (ui.Rect.fromLTRB(sheet.left, sheet.top, sheet.right, sheet.bottom).overlaps(area)) needed.add(id);
      }
    }
  }
  final ink = ScreenInk(
    ui.Size(geometry.stackWidth, geometry.stackHeight),
    ratio,
    region: area == null ? null : (origin * ratio) & (area.size * ratio),
    maxPixels: width * height * 64,
    maxRuns: 1 << 26,
  );
  try {
    for (final image in geometry.images) {
      if (area != null && !needed.contains(image.assetId)) continue;
      final decoded = await decodeUiImage(websites[image.assetId] ?? image.bytes);
      if (decoded != null) images[image.assetId] = decoded;
    }
    var canvas = ui.Canvas(recorder)..scale(ratio);
    canvas.drawRect(ui.Rect.fromLTWH(0, 0, geometry.stackWidth, geometry.stackHeight),
      ui.Paint()..color = Colors.white);
    for (final page in geometry.pages) {
      void beginPage() {
        canvas
          ..save()
          ..translate(page.left - origin.dx, page.top - origin.dy)
          ..clipRect(ui.Rect.fromLTWH(0, 0, page.width, page.height));
      }

      Future<ui.Canvas> flatten() async {
        final picture = recorder.endRecording();
        try {
          final image = await picture.toImage(width, height);
          try {
            recorder = ui.PictureRecorder();
            canvas = ui.Canvas(recorder)
              ..drawImage(image, ui.Offset.zero, ui.Paint())
              ..scale(ratio);
            beginPage();
            return canvas;
          } finally {
            image.dispose();
          }
        } finally {
          picture.dispose();
        }
      }

      beginPage();
      await paintExportPage(canvas, page, geometry.unitPerPx, overlap, images, ink, drawPdf, screen, ratio, flatten, area);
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

Future<void> paintExportPage(
  ui.Canvas canvas,
  geo.ExportPage page,
  double unitPerPx,
  HighlighterOverlap overlap,
  Map<int, ui.Image> images,
  ScreenInk screenInk,
  DrawPdf? drawPdf,
  bool screen,
  double ratio,
  Future<ui.Canvas> Function() flatten,
  ui.Rect? crop,
) async {
  final pageRect = ui.Rect.fromLTWH(0, 0, page.width, page.height);
  ui.Rect px(ui.Rect r) => ui.Rect.fromLTRB(r.left / unitPerPx, r.top / unitPerPx, r.right / unitPerPx,
    r.bottom / unitPerPx);
  bool dark(int? sheet) {
    final paper = sheet == null ? page.infinitePaper?.paper : page.sheets[sheet].paper;
    return paper != null && isDarkPaper(paper.paperColor);
  }

  final reach = crop?.inflate(2 / ratio);
  bool outsideCrop(geo.ExportStroke run) {
    if (reach == null || run.highlighter) return false;
    final b = run.bounds;
    if (b.length != 4) return false;
    final left = b[2] < reach.left, right = b[0] > reach.right;
    final above = b[3] < reach.top, below = b[1] > reach.bottom;
    if (!left && !right && !above && !below) return false;
    if (run.outlineCount == 0) return true;
    final horizontal = left || right;
    final before = horizontal ? left : above;
    final limit = horizontal
        ? (left ? reach.left : reach.right)
        : (above ? reach.top : reach.bottom);
    final points = page.mesh.outlinePoints;
    var at = run.outlinePointStart + (horizontal ? 0 : 1);
    for (var i = 0; i < run.outlineCount; i++) {
      final end = at + 2 * page.mesh.outlineCounts[run.outlineStart + i];
      for (; at < end; at += 2) {
        final value = points[at];
        if (!value.isFinite || (before ? value >= limit : value <= limit)) return false;
      }
    }
    return true;
  }

  void inkRange(int from, int to, int? sheet, {required bool overflow, required bool darkPaper}) {
    final runs = [
      for (var i = from; i < to; i++)
        if (page.strokes[i].sheet == sheet && (!overflow || page.strokes[i].overflow) &&
            !outsideCrop(page.strokes[i]))
          StyleRun(
            color: page.strokes[i].color,
            isHighlighter: page.strokes[i].highlighter,
            indexStart: page.strokes[i].indexStart,
            indexCount: page.strokes[i].indexCount,
            outlineStart: page.strokes[i].outlineStart,
            outlineCount: page.strokes[i].outlineCount,
            outlinePointStart: page.strokes[i].outlinePointStart,
            bounds: page.strokes[i].bounds,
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

  Future<void> paintEmbed(geo.ExportEmbed embed, ui.Paint paint) async {
    final rect = ui.Rect.fromLTRB(embed.left, embed.top, embed.right, embed.bottom);
    if (crop != null && !rect.overlaps(crop)) return;
    if (embed.mindMap case final map?) {
      paintMindMap(canvas, rect, map, overlap: overlap, image: (id, _) => images[id]);
      return;
    }
    if (embed.sound case final sound?) {
      paintRecorderRest(canvas, sound, rect);
      return;
    }
    if (embed.text case final text?) {
      paintTextEmbed(canvas, text, rect, embed.pageWidth);
      return;
    }
    if (embed.page case final page?) {
      final layout = TypedPageLayout.light(
        page,
        embed.pageWidth,
        imageInfo: (id) => images[id] == null ? null : (images[id]!.width, images[id]!.height),
      );
      final scale = rect.width / embed.pageWidth;
      canvas
        ..save()
        ..translate(rect.left, rect.top)
        ..scale(scale);
      layout.paint(canvas, imageOf: (id, _) => images[id]);
      canvas.restore();
      layout.dispose();
      return;
    }
    final id = embed.pdf;
    if (id != null && !embed.damaged && drawPdf != null) {
      var drawn = false;
      final column = screen && embed.pdfWindowHeight != null;
      await for (final (area, picture) in drawPdf(id, rect, crop ?? pageRect, ratio, column)) {
        try {
          canvas.drawImageRect(picture, ui.Rect.fromLTWH(0, 0, picture.width.toDouble(), picture.height.toDouble()),
              area, paint);
          if (column) canvas = await flatten();
          drawn = true;
        } finally {
          picture.dispose();
        }
      }
      if (drawn) return;
      if (crop != null) throw StateError('PDF unavailable');
    }
    final image = embed.damaged ? null : images[embed.assetId];
    if (image == null) {
      if (crop != null) throw StateError('Picture unavailable');
      canvas.drawRect(rect, paint..color = Colors.grey.shade400);
    } else {
      canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
        rect, paint);
    }
  }

  Future<void> layer(int? sheet, {bool overflow = false}) async {
    final paint = ui.Paint()..filterQuality = ui.FilterQuality.medium;
    final darkPaper = dark(sheet);
    var next = 0;
    for (final embed in page.embeds) {
      if (embed.sheet != sheet || (overflow && !embed.overflow)) continue;
      final stop = embed.inkFrom.clamp(next, page.strokes.length);
      inkRange(next, stop, sheet, overflow: overflow, darkPaper: darkPaper);
      next = stop;
      await paintEmbed(embed, paint);
    }
    inkRange(next, page.strokes.length, sheet, overflow: overflow, darkPaper: darkPaper);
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
    await layer(i, overflow: true);
    canvas.restore();
  }
  for (var i = 0; i < page.sheets.length; i++) {
    final sheet = page.sheets[i];
    final rect = ui.Rect.fromLTRB(sheet.left, sheet.top, sheet.right, sheet.bottom);
    if (!rect.overlaps(crop ?? pageRect)) continue;
    canvas
      ..save()
      ..clipRect(rect)
      ..save()
      ..scale(unitPerPx);
    final id = sheet.paper.imageAssetId;
    if (crop != null && id != null && images[id] == null) throw StateError('Paper unavailable');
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
    await layer(i);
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
  await layer(null);
}

Future<Uint8List> canvelisCopy() => core.exportDocumentCopy(canvasId: LocalStore.newCanvasId());

String exportFileName(String path, {String? fallback}) {
  if (isContentUri(path)) return fallback ?? 'Canvas';
  return path.split(RegExp(r'[/\\]')).last;
}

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
