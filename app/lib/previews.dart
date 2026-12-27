import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show Colors;

import 'canvas/render/preview_ink.dart';
import 'canvas/adapters/file_store.dart';
import 'canvas_folder.dart';
import 'library_paths.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'screens/cover_painter.dart';
import 'screens/image_import.dart';
import 'canvas/render/paper_painter.dart';
import 'canvas/render/text_box.dart';
import 'canvas/render/recorder_rest.dart';
import 'canvas/render/typed_page_layout.dart';
import 'settings.dart';
import 'src/rust/api.dart' show PaperPattern, SpaceKind;
import 'src/rust/preview.dart' show PreviewOut;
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

  final double aspect;
  final Uint8List? pngBytes;
  final SpaceKind spaceKind;
  final int pageCount;
  final bool hasCover;
}

class PreviewCache {
  PreviewCache({String? cacheDirectory})
    : _cacheDirectory = cacheDirectory ?? _defaultCacheDirectory();

  static const int longSidePx = 360;

  static const double infiniteAspect = 96 / 124;

  static (int, int) sizeFor(double aspect) => aspect >= 1
      ? (longSidePx, (longSidePx / aspect).round().clamp(1, longSidePx))
      : ((longSidePx * aspect).round().clamp(1, longSidePx), longSidePx);

  final String? _cacheDirectory;

  static String? _defaultCacheDirectory() {
    final base = platform.cacheDirectory();
    return base == null ? null : LibraryPaths.context.join(base, 'previews');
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

    final ctx = LibraryPaths.context;
    final resolvedTitle = title ?? CanvasFolder.titleFromPath(canvasPath);
    final key =
        'v5_${overlap.name}_${_fnv64('$canvasPath\n$resolvedTitle')}_${stat.modified.microsecondsSinceEpoch}_${stat.size}';
    final cacheDir = _cacheDirectory;
    final cacheFile = cacheDir == null ? null : File(ctx.join(cacheDir, '$key.png'));
    final metaFile = cacheDir == null ? null : File(ctx.join(cacheDir, '$key.meta'));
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

    final preview = await FileStore.preview(bytes, maxPoints: 600);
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
        void paintInk(int from, int to) {
          if (from >= to) return;
          paintPreviewInk(
            canvas,
            rect.size,
            preview.strokes.getRange(from, to).map((stroke) => (
              points: stroke.points,
              width: (stroke.widthNorm * widthPx).clamp(1.0, widthPx.toDouble()),
              color: stroke.color,
              highlighter: stroke.isHighlighter,
              group: stroke.group,
            )),
            ratio: 1,
            overlap: overlap,
            darkPaper: (_, _) => isDarkPaper(preview.paper.paperColor),
          );
        }

        var next = 0;
        for (final embed in preview.embeds) {
          final stop = embed.inkFrom.clamp(next, preview.strokes.length);
          paintInk(next, stop);
          next = stop;
          final box = ui.Rect.fromLTRB(
            embed.left * widthPx, embed.top * heightPx,
            embed.right * widthPx, embed.bottom * heightPx,
          );
          if (embed.sound case final sound?) {
            paintRecorderRest(canvas, sound, box);
            continue;
          }
          if (embed.text case final text?) {
            paintTextEmbed(canvas, text, box, embed.pageWidth);
            continue;
          }
          if (embed.page case final page?) {
            final pageImgs = <int, ui.Image>{};
            try {
              for (final (assetId, idx) in embed.pageImages) {
                if (idx >= preview.embedImages.length) continue;
                final decoded = await decodeUiImage(preview.embedImages[idx], targetWidth: 256);
                if (decoded != null) pageImgs[assetId] = decoded;
              }
              final layout = TypedPageLayout.light(
                page,
                embed.pageWidth,
                imageInfo: (id) => pageImgs[id] == null ? null : (pageImgs[id]!.width, pageImgs[id]!.height),
              );
              final scale = box.width / embed.pageWidth;
              canvas
                ..save()
                ..translate(box.left, box.top)
                ..scale(scale);
              layout.paint(canvas, imageOf: (id, _) => pageImgs[id]);
              canvas.restore();
              layout.dispose();
            } finally {
              for (final img in pageImgs.values) {
                img.dispose();
              }
            }
            continue;
          }
          final index = embed.image;
          final image = index == null ? null : await decodeUiImage(preview.embedImages[index], targetWidth: 256);
          if (image == null) {
            canvas.drawRect(box, ui.Paint()..color = Colors.grey.shade400);
          } else {
            try {
              canvas.drawImageRect(image, ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
                box, ui.Paint()..filterQuality = ui.FilterQuality.medium);
            } finally {
              image.dispose();
            }
          }
        }
        paintInk(next, preview.strokes.length);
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

}
