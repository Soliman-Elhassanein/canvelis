import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals, visibleForTesting;
import 'package:flutter/material.dart' show Colors;

import 'canvas/render/mind_map.dart';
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
import 'src/rust/api.dart' show PaperPattern, PaperSpecOut, SpaceKind;
import 'src/rust/preview.dart' show PreviewOut;
import 'src/rust/scene.dart' show InfinitePatternFrame;

enum PreviewStatus { ready, blank, corrupt, cantAccess, newerVersion }

class PreviewResult {
  const PreviewResult({
    required this.status,
    this.pngBytes,
    this.infinitePaper,
    this.spaceKind = SpaceKind.infinite,
    this.pageCount = 0,
    this.hasCover = false,
    this.aspect = PreviewCache.infiniteAspect,
  });

  final PreviewStatus status;

  final double aspect;
  final Uint8List? pngBytes;
  final PaperSpecOut? infinitePaper;
  final SpaceKind spaceKind;
  final int pageCount;
  final bool hasCover;
}

class _DecodeKey {
  _DecodeKey(this.bytes, this.targetWidth) : hash = Object.hash(
    targetWidth, bytes.length, bytes.isEmpty ? null : bytes[bytes.length ~/ 2],
  );

  _DecodeKey._(this.bytes, this.targetWidth, this.hash);

  final Uint8List bytes;
  final int? targetWidth;
  final int hash;

  _DecodeKey copy() => _DecodeKey._(Uint8List.fromList(bytes), targetWidth, hash);

  @override
  int get hashCode => hash;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is _DecodeKey &&
          targetWidth == other.targetWidth &&
          hash == other.hash &&
          listEquals(bytes, other.bytes);
}

class _DecodeEntry {
  _DecodeEntry(this.key, this.image, this.bytes);

  final _DecodeKey key;
  final ui.Image image;
  final int bytes;
  int active = 0;
  bool evicted = false;

  void retain() => active++;

  void release() {
    active--;
    if (evicted && active == 0) image.dispose();
  }

  void evict() {
    if (evicted) return;
    evicted = true;
    if (active == 0) image.dispose();
  }
}

class _InFlightDecode {
  late Future<_DecodeEntry?> future;
  int waiters = 1;
}

class PreviewCache {
  PreviewCache({
    String? cacheDirectory,
    this._maxDecodedImages = defaultMaxDecodedImages,
    this._maxDecodedBytes = defaultMaxDecodedBytes,
    Future<ui.Image?> Function(Uint8List bytes, {int? targetWidth})? decodeImage,
  }) : _cacheDirectory = cacheDirectory ?? _defaultCacheDirectory(),
       _decodeImage = decodeImage ?? decodeUiImage;

  static const int longSidePx = 360;

  static const int defaultMaxDecodedImages = 24;

  static const int defaultMaxDecodedBytes = 32 * 1024 * 1024;

  static const double infiniteAspect = 96 / 124;

  static (int, int) sizeFor(double aspect) => aspect >= 1
      ? (longSidePx, (longSidePx / aspect).round().clamp(1, longSidePx))
      : ((longSidePx * aspect).round().clamp(1, longSidePx), longSidePx);

  final String? _cacheDirectory;
  final int _maxDecodedImages;
  final int _maxDecodedBytes;
  final Future<ui.Image?> Function(Uint8List bytes, {int? targetWidth}) _decodeImage;
  final Map<_DecodeKey, _DecodeEntry> _decoded = {};
  final Map<_DecodeKey, _InFlightDecode> _inFlight = {};
  int _decodedBytes = 0;
  int _decodeGeneration = 0;
  int _activeBatches = 0;

  @visibleForTesting
  int get debugDecodedImageCount => _decoded.length;

  @visibleForTesting
  int get debugDecodedBytes => _decodedBytes;

  void clearDecodeCache() {
    _decodeGeneration++;
    _inFlight.clear();
    final entries = _decoded.values.toList();
    _decoded.clear();
    _decodedBytes = 0;
    for (final entry in entries) {
      entry.evict();
    }
  }

  Future<T> runBatch<T>(Future<T> Function() action) async {
    _activeBatches++;
    try {
      return await action();
    } finally {
      _activeBatches--;
      if (_activeBatches == 0) clearDecodeCache();
    }
  }

  void _evictFor(int incomingBytes) {
    while (_decoded.isNotEmpty &&
        (_decoded.length >= _maxDecodedImages || _decodedBytes + incomingBytes > _maxDecodedBytes)) {
      final oldestKey = _decoded.keys.first;
      final oldest = _decoded.remove(oldestKey)!;
      _decodedBytes -= oldest.bytes;
      oldest.evict();
    }
  }

  Future<_DecodeEntry?> _acquireImage(Uint8List bytes, {int? targetWidth}) {
    final lookup = _DecodeKey(bytes, targetWidth);
    final cached = _decoded.remove(lookup);
    if (cached != null) {
      _decoded[cached.key] = cached;
      cached.retain();
      return Future.value(cached);
    }
    final pending = _inFlight[lookup];
    if (pending != null) {
      pending.waiters++;
      return pending.future;
    }
    final key = lookup.copy();
    final generation = _decodeGeneration;
    final flight = _InFlightDecode();
    _inFlight[key] = flight;
    flight.future = _decodeAndCache(key, targetWidth, generation, flight);
    return flight.future;
  }

  Future<_DecodeEntry?> _decodeAndCache(
    _DecodeKey key,
    int? targetWidth,
    int generation,
    _InFlightDecode flight,
  ) async {
    try {
      final image = await _decodeImage(key.bytes, targetWidth: targetWidth);
      if (image == null) return null;
      final entryBytes = image.width * image.height * 4 + key.bytes.length;
      final entry = _DecodeEntry(key, image, entryBytes)..active = flight.waiters;
      final canCache = generation == _decodeGeneration &&
          _maxDecodedImages > 0 &&
          entryBytes <= _maxDecodedBytes;
      if (canCache) {
        final existing = _decoded.remove(key);
        if (existing != null) {
          _decodedBytes -= existing.bytes;
          existing.evict();
        }
        _evictFor(entryBytes);
        _decoded[key] = entry;
        _decodedBytes += entryBytes;
      } else {
        entry.evicted = true;
      }
      return entry;
    } finally {
      if (identical(_inFlight[key], flight)) _inFlight.remove(key);
    }
  }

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
        'v6_${overlap.name}_${_fnv64('$canvasPath\n$resolvedTitle')}_${stat.modified.microsecondsSinceEpoch}_${stat.size}';
    final cacheDir = _cacheDirectory;
    final cacheFile = cacheDir == null ? null : File(ctx.join(cacheDir, '$key.png'));
    final metaFile = cacheDir == null ? null : File(ctx.join(cacheDir, '$key.meta'));
    if (cacheFile != null &&
        metaFile != null &&
        await cacheFile.exists() &&
        await metaFile.exists()) {
      try {
        final parts = (await metaFile.readAsString()).trim().split(':');
        final kind = SpaceKind.values.asNameMap()[parts.first];
        if (kind != null && parts.length == (kind == SpaceKind.infinite ? 9 : 4)) {
          final pageCount = int.tryParse(parts[1]);
          final hasCover = parts[2] == '1';
          final aspect = double.tryParse(parts[3]);
          if (pageCount != null && aspect != null && aspect.isFinite && aspect > 0 &&
              (kind == SpaceKind.pages || aspect == infiniteAspect)) {
            return PreviewResult(
              status: PreviewStatus.ready,
              infinitePaper: kind == SpaceKind.infinite ? _readPaper(parts) : null,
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
    final paper = preview.spaceKind == SpaceKind.infinite ? preview.paper : null;
    if (cacheFile != null && metaFile != null) {
      try {
        await Directory(cacheDir!).create(recursive: true);
        final tmpMeta = File('${metaFile.path}.tmp');
        await tmpMeta.writeAsString(
          [
            preview.spaceKind.name, preview.pageCount, preview.cover.hasCover ? 1 : 0, aspect,
            if (paper != null) ...[
              paper.pattern.name, paper.paperColor, paper.basePattern.name, paper.spacingMm, paper.lineColor,
            ],
          ].join(':'),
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
      infinitePaper: paper,
      spaceKind: preview.spaceKind,
      pageCount: preview.pageCount,
      hasCover: preview.cover.hasCover,
      aspect: aspect,
    );
  }

  static PaperSpecOut _readPaper(List<String> parts) {
    final spacing = double.parse(parts[7]);
    if (!spacing.isFinite || spacing < PaperPalette.minSpacingMm || spacing > PaperPalette.maxSpacingMm) {
      throw const FormatException();
    }
    return PaperSpecOut(
      pattern: PaperPattern.values.byName(parts[4]),
      paperColor: int.parse(parts[5]),
      basePattern: PaperPattern.values.byName(parts[6]),
      spacingMm: spacing,
      lineColor: int.parse(parts[8]),
      marginEnabled: false,
      marginMm: PaperPalette.defaultPaperSpec.marginMm,
      imageCoverFit: false,
    );
  }

  static void paintPaper(ui.Canvas canvas, ui.Size size, PaperSpecOut paper) {
    final (width, height) = sizeFor(infiniteAspect);
    final scale = math.min(size.width / width, size.height / height);
    if (scale == 0) return;
    final viewport = size / scale;
    canvas
      ..save()
      ..clipRect(ui.Offset.zero & size)
      ..scale(scale);
    paintInfinitePaper(
      canvas,
      viewport,
      paper,
      InfinitePatternFrame(
        coarseSpacingPx: 24 * width / 96,
        fineSpacingPx: 6 * width / 96,
        fineAlpha: 0.35,
        phaseXPx: 4 + (viewport.width - width) / 2,
        phaseYPx: 4 + (viewport.height - height) / 2,
      ),
    );
    canvas.restore();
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
    ui.Picture? picture;
    ui.Image? rendered;
    try {
      final canvas = ui.Canvas(recorder, rect)..clipRect(rect);

      if (preview.spaceKind == SpaceKind.pages && preview.cover.hasCover) {
        _DecodeEntry? coverLease;
        try {
          if (preview.coverImageBytes case final raw?) {
            coverLease = await _acquireImage(raw);
          }
          paintCover(canvas, rect, preview.cover, title: title, coverImage: coverLease?.image);
        } finally {
          coverLease?.release();
        }
      } else {
        _DecodeEntry? paperLease;
        try {
          if (preview.spaceKind == SpaceKind.pages && preview.paperImageBytes != null) {
            paperLease = await _acquireImage(preview.paperImageBytes!);
          }
          if (preview.spaceKind == SpaceKind.pages) {
            paintPagePaper(
              canvas,
              rect,
              preview.paper,
              pageWidthMm: preview.pageWidthMm,
              pageHeightMm: preview.pageHeightMm,
              backgroundImage: paperLease?.image,
            );
          } else {
            paintPaper(canvas, rect.size, preview.paper);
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
                fill: stroke.isFill,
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
            if (embed.page != null || embed.mindMap != null) {
              final pageImgs = <int, ui.Image>{};
              final leases = <_DecodeEntry>[];
              TypedPageLayout? layout;
              try {
                for (final (assetId, idx) in embed.pageImages) {
                  if (idx < 0 || idx >= preview.embedImages.length) continue;
                  final lease = await _acquireImage(preview.embedImages[idx], targetWidth: 256);
                  if (lease != null) {
                    leases.add(lease);
                    pageImgs[assetId] = lease.image;
                  }
                }
                if (embed.mindMap case final map?) {
                  paintMindMap(canvas, box, map, overlap: overlap, image: (id, _) => pageImgs[id]);
                  continue;
                }
                layout = TypedPageLayout.light(
                  embed.page!,
                  embed.pageWidth,
                  imageInfo: (id) => pageImgs[id] == null ? null : (pageImgs[id]!.width, pageImgs[id]!.height),
                );
                final scale = box.width / embed.pageWidth;
                canvas
                  ..save()
                  ..translate(box.left, box.top)
                  ..scale(scale);
                try {
                  layout.paint(canvas, imageOf: (id, _) => pageImgs[id]);
                } finally {
                  canvas.restore();
                }
              } finally {
                layout?.dispose();
                for (final lease in leases) {
                  lease.release();
                }
              }
              continue;
            }
            final index = embed.image;
            final lease = index == null || index < 0 || index >= preview.embedImages.length
                ? null
                : await _acquireImage(preview.embedImages[index], targetWidth: 256);
            if (lease == null) {
              canvas.drawRect(box, ui.Paint()..color = Colors.grey.shade400);
            } else {
              try {
                final image = lease.image;
                canvas.drawImageRect(
                  image,
                  ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
                  box,
                  ui.Paint()..filterQuality = ui.FilterQuality.medium,
                );
              } finally {
                lease.release();
              }
            }
          }
          paintInk(next, preview.strokes.length);
        } finally {
          paperLease?.release();
        }
      }

      picture = recorder.endRecording();
      rendered = await picture.toImage(widthPx, heightPx);
      picture.dispose();
      picture = null;
      final byteData = await rendered.toByteData(format: ui.ImageByteFormat.png);
      return byteData!.buffer.asUint8List();
    } catch (_) {
      clearDecodeCache();
      rethrow;
    } finally {
      rendered?.dispose();
      picture?.dispose();
      if (recorder.isRecording) recorder.endRecording().dispose();
    }
  }

}
