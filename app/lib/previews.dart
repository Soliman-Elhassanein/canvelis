import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show Colors;

import 'canvas/render/flutter_presenter.dart' show highlighterInk;
import 'canvas/adapters/file_store.dart';
import 'canvas_folder.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'screens/cover_painter.dart';
import 'screens/image_import.dart';
import 'canvas/render/paper_painter.dart';
import 'settings.dart';
import 'src/rust/api.dart' show PaperPattern, SpaceKind;
import 'src/rust/preview.dart' show PreviewOut, PreviewStroke;
import 'src/rust/scene.dart' show InfinitePatternFrame;

enum PreviewStatus { ready, blank, corrupt, cantAccess, newerVersion }

class PreviewResult {
  const PreviewResult({
    required this.status,
    this.pngBytes,
    this.spaceKind = SpaceKind.infinite,
    this.pageCount = 0,
    this.hasCover = false,
    this.aspect = PreviewCache.infiniteAspect,
  });

  final PreviewStatus status;

  /// Width over height of the preview image: the page's shape, or the saved view's on Infinite.
  final double aspect;
  final Uint8List? pngBytes;
  final SpaceKind spaceKind;
  final int pageCount;
  final bool hasCover;
}

class PreviewCache {
  PreviewCache({String? cacheDirectory})
    : _cacheDirectory = cacheDirectory ?? _defaultCacheDirectory();

  /// The long side of a rendered preview, enough for a 180 px sheet at 2× density.
  static const int longSidePx = 360;

  /// The saved view the core projects Infinite canvases into (its REF_WIDTH × REF_HEIGHT).
  static const double infiniteAspect = 96 / 124;

  /// Pixel size of a preview with this width-over-height [aspect].
  static (int, int) sizeFor(double aspect) => aspect >= 1
      ? (longSidePx, (longSidePx / aspect).round().clamp(1, longSidePx))
      : ((longSidePx * aspect).round().clamp(1, longSidePx), longSidePx);

  final String? _cacheDirectory;

  static String? _defaultCacheDirectory() {
    final base = platform.cacheDirectory();
    return base == null ? null : '$base/previews';
  }

  static String _fnv64(String text) {
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    final mask = (BigInt.one << 64) - BigInt.one;
    for (final unit in text.codeUnits) {
      hash ^= BigInt.from(unit);
      hash = (hash * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  Future<PreviewResult> getPreview(
    String canvasPath, {
    int maxPoints = 600,
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    String? title,
  }) async {
    final FileStat stat;
    try {
      stat = await File(canvasPath).stat();
    } catch (_) {
      return const PreviewResult(status: PreviewStatus.cantAccess);
    }
    if (stat.type == FileSystemEntityType.notFound) {
      return const PreviewResult(status: PreviewStatus.cantAccess);
    }

    final resolvedTitle =
        title ?? CanvasFolder.stripCanvasExtension(canvasPath.split(Platform.pathSeparator).last);
    final key =
        'v4_${overlap.name}_${_fnv64('$canvasPath\n$resolvedTitle')}_${stat.modified.microsecondsSinceEpoch}_${stat.size}';
    final cacheDir = _cacheDirectory;
    final cacheFile = cacheDir == null ? null : File('$cacheDir/$key.png');
    final metaFile = cacheDir == null ? null : File('$cacheDir/$key.meta');
    if (cacheFile != null &&
        metaFile != null &&
        await cacheFile.exists() &&
        await metaFile.exists()) {
      try {
        final parts = (await metaFile.readAsString()).trim().split(':');
        if (parts.length == 4) {
          final kind = SpaceKind.values.asNameMap()[parts[0]];
          final pageCount = int.tryParse(parts[1]);
          final hasCover = parts[2] == '1';
          final aspect = double.tryParse(parts[3]);
          if (kind != null && pageCount != null && aspect != null && aspect > 0) {
            return PreviewResult(
              status: PreviewStatus.ready,
              pngBytes: await cacheFile.readAsBytes(),
              spaceKind: kind,
              pageCount: pageCount,
              hasCover: hasCover,
              aspect: aspect,
            );
          }
        }
      } catch (_) {}
    }

    final Uint8List bytes;
    try {
      bytes = await File(canvasPath).readAsBytes();
    } catch (_) {
      return const PreviewResult(status: PreviewStatus.cantAccess);
    }

    final preview = await FileStore.preview(bytes, maxPoints: maxPoints);
    if (preview.newerVersion) {
      return const PreviewResult(status: PreviewStatus.newerVersion);
    }
    if (!preview.ok) {
      return const PreviewResult(status: PreviewStatus.corrupt);
    }

    final aspect = preview.spaceKind == SpaceKind.pages && preview.pageWidthMm > 0 && preview.pageHeightMm > 0
        ? preview.pageWidthMm / preview.pageHeightMm
        : infiniteAspect;
    final isPlainBlankInfinite = preview.spaceKind == SpaceKind.infinite &&
        preview.strokes.isEmpty &&
        preview.embeds.isEmpty &&
        preview.paper.pattern == PaperPattern.blank &&
        preview.paper.paperColor == 0xFFFFFFFF;
    if (isPlainBlankInfinite) {
      return PreviewResult(
        status: PreviewStatus.blank,
        spaceKind: preview.spaceKind,
        pageCount: preview.pageCount,
        hasCover: preview.cover.hasCover,
        aspect: aspect,
      );
    }

    final pngBytes = await _renderPng(preview, overlap, resolvedTitle, aspect);
    if (cacheFile != null && metaFile != null) {
      try {
        await Directory(cacheDir!).create(recursive: true);
        final tmpMeta = File('${metaFile.path}.tmp');
        await tmpMeta.writeAsString(
          '${preview.spaceKind.name}:${preview.pageCount}:${preview.cover.hasCover ? 1 : 0}:$aspect',
          flush: true,
        );
        await tmpMeta.rename(metaFile.path);
        final tmpPng = File('${cacheFile.path}.tmp');
        await tmpPng.writeAsBytes(pngBytes, flush: true);
        await tmpPng.rename(cacheFile.path);
      } catch (_) {}
    }
    return PreviewResult(
      status: PreviewStatus.ready,
      pngBytes: pngBytes,
      spaceKind: preview.spaceKind,
      pageCount: preview.pageCount,
      hasCover: preview.cover.hasCover,
      aspect: aspect,
    );
  }

  Future<Uint8List> _renderPng(
    PreviewOut preview,
    HighlighterOverlap overlap,
    String title,
    double aspect,
  ) async {
    final (widthPx, heightPx) = sizeFor(aspect);
    final rect = ui.Rect.fromLTWH(0, 0, widthPx.toDouble(), heightPx.toDouble());
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder, rect)..clipRect(rect);

    if (preview.spaceKind == SpaceKind.pages && preview.cover.hasCover) {
      ui.Image? coverImg;
      if (preview.coverImageBytes case final raw?) {
        coverImg = await decodeUiImage(raw);
      }
      try {
        paintCover(canvas, rect, preview.cover, title: title, coverImage: coverImg);
      } finally {
        coverImg?.dispose();
      }
    } else {
      ui.Image? paperImg;
      if (preview.spaceKind == SpaceKind.pages && preview.paperImageBytes != null) {
        paperImg = await decodeUiImage(preview.paperImageBytes!);
      }
      try {
        if (preview.spaceKind == SpaceKind.pages) {
          paintPagePaper(
            canvas,
            rect,
            preview.paper,
            pageWidthMm: preview.pageWidthMm,
            pageHeightMm: preview.pageHeightMm,
            backgroundImage: paperImg,
          );
        } else {
          paintInfinitePaper(
            canvas,
            rect.size,
            preview.paper,
            InfinitePatternFrame(
              coarseSpacingPx: 24 * widthPx / 96,
              fineSpacingPx: 6 * widthPx / 96,
              fineAlpha: 0.35,
              phaseXPx: 4,
              phaseYPx: 4,
            ),
          );
        }
        for (final embed in preview.embeds) {
          final rect = ui.Rect.fromLTRB(
            embed.left * widthPx, embed.top * heightPx,
            embed.right * widthPx, embed.bottom * heightPx,
          );
          final index = embed.image;
          final image = index == null ? null : await decodeUiImage(preview.embedImages[index], targetWidth: 256);
          if (image == null) {
            canvas.drawRect(rect, ui.Paint()..color = Colors.grey.shade400);
          } else {
            try {
              canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
                rect, ui.Paint()..filterQuality = ui.FilterQuality.medium);
            } finally {
              image.dispose();
            }
          }
        }
        _paintPreviewStrokes(
          canvas,
          preview.strokes,
          widthPx: widthPx,
          heightPx: heightPx,
          overlap: overlap,
          darkPaper: isDarkPaper(preview.paper.paperColor),
        );
      } finally {
        paperImg?.dispose();
      }
    }

    final picture = recorder.endRecording();
    final image = await picture.toImage(widthPx, heightPx);
    picture.dispose();
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return byteData!.buffer.asUint8List();
  }

  void _paintPreviewStrokes(
    ui.Canvas canvas,
    List<PreviewStroke> strokes, {
    required int widthPx,
    required int heightPx,
    required HighlighterOverlap overlap,
    required bool darkPaper,
  }) {
    int? layerGroup;
    void closeLayer() {
      if (layerGroup != null) canvas.restore();
      layerGroup = null;
    }

    for (final stroke in strokes) {
      final pts = stroke.points;
      if (pts.length < 2) continue;
      final width = (stroke.widthNorm * widthPx).clamp(1.0, widthPx.toDouble());
      final path = ui.Path()..moveTo(pts[0] * widthPx, pts[1] * heightPx);
      for (var i = 2; i + 1 < pts.length; i += 2) {
        path.lineTo(pts[i] * widthPx, pts[i + 1] * heightPx);
      }
      if (pts.length == 2) path.lineTo(pts[0] * widthPx, pts[1] * heightPx);
      void draw(ui.Paint paint) => canvas.drawPath(
        path,
        paint
          ..style = ui.PaintingStyle.stroke
          ..strokeWidth = width
          ..strokeCap = ui.StrokeCap.round
          ..strokeJoin = ui.StrokeJoin.round,
      );

      if (stroke.isHighlighter && darkPaper) {
        closeLayer();
        canvas.saveLayer(
          ui.Rect.fromLTWH(0, 0, widthPx.toDouble(), heightPx.toDouble()),
          ui.Paint()..color = ui.Color.fromARGB(overlap == HighlighterOverlap.blend ? 96 : 112, 255, 255, 255),
        );
        draw(ui.Paint()..color = ui.Color(stroke.color));
        canvas.restore();
        continue;
      }

      final stacks = stroke.isHighlighter && overlap == HighlighterOverlap.darken;
      if (!stacks || layerGroup != stroke.group) closeLayer();
      if (stacks && layerGroup == null) {
        canvas.saveLayer(null, ui.Paint()..blendMode = ui.BlendMode.multiply);
        layerGroup = stroke.group;
      }
      if (stroke.isHighlighter) {
        draw(
          ui.Paint()
            ..color = highlighterInk(stroke.color)
            ..blendMode = stacks ? ui.BlendMode.srcOver : ui.BlendMode.darken,
        );
      } else {
        draw(ui.Paint()..color = ui.Color(stroke.color));
      }
    }
    closeLayer();
  }
}
