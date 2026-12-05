import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'canvas.dart' show highlighterInk;
import 'settings.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'src/rust/api.dart' as core;
import 'src/rust/preview.dart' as preview_api;

enum PreviewStatus { ready, blank, corrupt, cantAccess, newerVersion }

class PreviewResult {
  const PreviewResult({required this.status, this.pngBytes});

  final PreviewStatus status;
  final Uint8List? pngBytes;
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

  Future<PreviewResult> getPreview(String canvasPath,
      {int maxPoints = 600, HighlighterOverlap overlap = HighlighterOverlap.blend}) async {
    final FileStat stat;
    try {
      stat = await File(canvasPath).stat();
    } catch (_) {
      return const PreviewResult(status: PreviewStatus.cantAccess);
    }
    if (stat.type == FileSystemEntityType.notFound) {
      return const PreviewResult(status: PreviewStatus.cantAccess);
    }

    final key = 'v2_${overlap.name}_${_fnv64(canvasPath)}_${stat.modified.microsecondsSinceEpoch}_${stat.size}';
    final cacheDir = _cacheDirectory;
    final cacheFile = cacheDir == null ? null : File('$cacheDir/$key.png');
    if (cacheFile != null && await cacheFile.exists()) {
      try {
        return PreviewResult(
          status: PreviewStatus.ready,
          pngBytes: await cacheFile.readAsBytes(),
        );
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
    if (preview.strokes.isEmpty) {
      return const PreviewResult(status: PreviewStatus.blank);
    }

    final pngBytes = await _renderPng(preview.strokes, overlap);
    if (cacheFile != null) {
      try {
        await Directory(cacheDir!).create(recursive: true);
        final tmp = File('${cacheFile.path}.tmp');
        await tmp.writeAsBytes(pngBytes, flush: true);
        await tmp.rename(cacheFile.path);
      } catch (_) {}
    }
    return PreviewResult(status: PreviewStatus.ready, pngBytes: pngBytes);
  }

  Future<Uint8List> _renderPng(List<preview_api.PreviewStroke> strokes, HighlighterOverlap overlap) async {
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(
      recorder,
      ui.Rect.fromLTWH(0, 0, widthPx.toDouble(), heightPx.toDouble()),
    );
    canvas.drawRect(
      ui.Rect.fromLTWH(0, 0, widthPx.toDouble(), heightPx.toDouble()),
      ui.Paint()..color = const ui.Color(0xffffffff),
    );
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
      void draw(ui.Paint paint) => canvas.drawPath(path, paint
        ..style = ui.PaintingStyle.stroke
        ..strokeWidth = width
        ..strokeCap = ui.StrokeCap.round
        ..strokeJoin = ui.StrokeJoin.round);
      final stacks = stroke.isHighlighter && overlap == HighlighterOverlap.darken;
      if (!stacks || layerGroup != stroke.group) closeLayer();
      if (stacks && layerGroup == null) {
        canvas.saveLayer(null, ui.Paint()..blendMode = ui.BlendMode.multiply);
        layerGroup = stroke.group;
      }
      if (stroke.isHighlighter) {
        draw(ui.Paint()
          ..color = highlighterInk(stroke.color)
          ..blendMode = stacks ? ui.BlendMode.srcOver : ui.BlendMode.darken);
      } else {
        draw(ui.Paint()..color = ui.Color(stroke.color));
      }
    }
    closeLayer();

    final picture = recorder.endRecording();
    final image = await picture.toImage(widthPx, heightPx);
    picture.dispose();
    final byteData = await image.toByteData(format: ui.ImageByteFormat.png);
    image.dispose();
    return byteData!.buffer.asUint8List();
  }
}
