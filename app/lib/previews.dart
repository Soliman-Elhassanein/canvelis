import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'canvas.dart' show highlighterInk;
import 'canvas_folder.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'screens/cover_painter.dart';
import 'screens/image_import.dart';
import 'screens/paper_painter.dart';
import 'settings.dart';
import 'src/rust/api.dart' as core;
import 'src/rust/preview.dart' as preview_api;
import 'src/rust/scene.dart' as scene_api;

enum PreviewStatus { ready, blank, corrupt, cantAccess, newerVersion }

class PreviewResult {
  const PreviewResult({
    required this.status,
    this.pngBytes,
    this.spaceKind = core.SpaceKind.infinite,
    this.pageCount = 0,
    this.hasCover = false,
  });

  final PreviewStatus status;
  final Uint8List? pngBytes;
  final core.SpaceKind spaceKind;
  final int pageCount;
  final bool hasCover;
}

class PreviewCache {
  PreviewCache({String? cacheDirectory})
    : _cacheDirectory = cacheDirectory ?? _defaultCacheDirectory();

  static const int widthPx = 96;
  static const int heightPx = 124;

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
        'v3_${overlap.name}_${_fnv64('$canvasPath\n$resolvedTitle')}_${stat.modified.microsecondsSinceEpoch}_${stat.size}';
    final cacheDir = _cacheDirectory;
    final cacheFile = cacheDir == null ? null : File('$cacheDir/$key.png');
    final metaFile = cacheDir == null ? null : File('$cacheDir/$key.meta');
    if (cacheFile != null &&
        metaFile != null &&
        await cacheFile.exists() &&
        await metaFile.exists()) {
      try {
        final parts = (await metaFile.readAsString()).trim().split(':');
        if (parts.length == 3) {
          final kind = core.SpaceKind.values.asNameMap()[parts[0]];
          final pageCount = int.tryParse(parts[1]);
          final hasCover = parts[2] == '1';
          if (kind != null && pageCount != null) {
            return PreviewResult(
              status: PreviewStatus.ready,
              pngBytes: await cacheFile.readAsBytes(),
              spaceKind: kind,
              pageCount: pageCount,
              hasCover: hasCover,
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

    final preview = await core.previewStrokes(bytes: bytes, maxPoints: maxPoints);
    if (preview.newerVersion) {
      return const PreviewResult(status: PreviewStatus.newerVersion);
    }
    if (!preview.ok) {
      return const PreviewResult(status: PreviewStatus.corrupt);
    }

    final isPlainBlankInfinite = preview.spaceKind == core.SpaceKind.infinite &&
        preview.strokes.isEmpty &&
        preview.paper.pattern == core.PaperPattern.blank &&
        preview.paper.paperColor == 0xFFFFFFFF;
    if (isPlainBlankInfinite) {
      return PreviewResult(
        status: PreviewStatus.blank,
        spaceKind: preview.spaceKind,
        pageCount: preview.pageCount,
        hasCover: preview.cover.hasCover,
      );
    }

    final pngBytes = await _renderPng(preview, overlap, resolvedTitle);
    if (cacheFile != null && metaFile != null) {
      try {
        await Directory(cacheDir!).create(recursive: true);
        final tmpMeta = File('${metaFile.path}.tmp');
        await tmpMeta.writeAsString(
          '${preview.spaceKind.name}:${preview.pageCount}:${preview.cover.hasCover ? 1 : 0}',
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
    );
  }

  Future<Uint8List> _renderPng(
    preview_api.PreviewOut preview,
    HighlighterOverlap overlap,
    String title,
  ) async {
    final rect = ui.Rect.fromLTWH(0, 0, widthPx.toDouble(), heightPx.toDouble());
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder, rect);

    if (preview.spaceKind == core.SpaceKind.pages && preview.cover.hasCover) {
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
      if (preview.spaceKind == core.SpaceKind.pages && preview.paperImageBytes != null) {
        paperImg = await decodeUiImage(preview.paperImageBytes!);
      }
      try {
        if (preview.spaceKind == core.SpaceKind.pages) {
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
            const scene_api.InfinitePatternFrame(
              coarseSpacingPx: 24,
              fineSpacingPx: 6,
              fineAlpha: 0.35,
              phaseXPx: 4,
              phaseYPx: 4,
            ),
          );
        }
        _paintPreviewStrokes(
          canvas,
          preview.strokes,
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
    List<preview_api.PreviewStroke> strokes, {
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
