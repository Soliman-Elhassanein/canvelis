import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/painting.dart' show BoxShadow;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' as frb show PlatformInt64Util;

import '../../src/rust/api.dart' show velloCompose, velloImageDrop, velloImagePut, velloTrim;
import 'frame_owner.dart';
import 'picture_memory.dart';
import 'vello_tiles.dart' show VelloInk;

class VelloScene {
  VelloScene._(this.width, this.height, this.words, this.values, this.points, this.counts, this.images);

  final int width;
  final int height;
  int get outputBytes => width * height * 4;
  final Uint32List words;
  final Float64List values;
  final Float32List points;
  final Uint32List counts;
  final Map<int, ui.Image> images;

  final _revision = Object();
  Object? _compared;
  bool _matched = false;

  bool same(VelloScene? other) {
    if (identical(this, other)) return true;
    if (other == null) return false;
    if (other is! _RecordedScene) return _matches(other);
    if (identical(_compared, other._revision)) return _matched;
    if (identical(other._compared, _revision)) return other._matched;
    _matched = _matches(other);
    _compared = other._revision;
    return _matched;
  }

  bool _matches(VelloScene other) {
    if (width != other.width || height != other.height || words.length != other.words.length ||
        values.length != other.values.length || counts.length != other.counts.length ||
        points.length != other.points.length || images.length != other.images.length) {
      return false;
    }
    for (final entry in images.entries) {
      if (!identical(entry.value, other.images[entry.key])) return false;
    }
    final transformEnd = math.min(6, values.length);
    for (var i = 0; i < transformEnd; i++) {
      if (values[i] != other.values[i]) return false;
    }
    for (var i = words.length - 1; i >= 0; i--) {
      if (words[i] != other.words[i]) return false;
    }
    for (var i = transformEnd; i < values.length; i++) {
      if (values[i] != other.values[i]) return false;
    }
    for (var i = 0; i < counts.length; i++) {
      if (counts[i] != other.counts[i]) return false;
    }
    for (var i = 0; i < points.length; i++) {
      if (points[i] != other.points[i]) return false;
    }
    return true;
  }
}

final class _RecordedScene extends VelloScene {
  _RecordedScene(super.width, super.height, super.words, super.values, super.points, super.counts, super.images)
      : super._();
}

const _fill = 0, _image = 1, _clip = 2, _opacity = 3, _darken = 4, _multiply = 5, _pop = 6, _roundClip = 8, _shadow = 9;

typedef _PaperPart = ({VelloScene scene, int words, int values, int points, int counts});

class VelloCanvas implements ui.Canvas {
  VelloCanvas(ui.Size size, this.pixelRatio, this._idOf, {this.completeFrame = false})
      : width = (size.width * pixelRatio).ceil(),
        height = (size.height * pixelRatio).ceil(),
        _matrix = [pixelRatio, 0, 0, pixelRatio, 0, 0];

  final int width;
  final int height;
  final bool completeFrame;
  final double pixelRatio;
  final int Function(ui.Image) _idOf;
  List<double> _matrix;
  final _saves = <(List<double>, int)>[];
  int _pushed = 0;
  final _words = <int>[];
  final _values = <double>[];
  final _points = <double>[];
  final _counts = <int>[];
  final _images = <int, ui.Image>{};

  String? refused;

  void _refuse(String what) => refused ??= what;

  bool get canAppendPaper => refused == null && _matrix[0] == pixelRatio && _matrix[3] == pixelRatio &&
      _axisAligned && _matrix[4] == 0 && _matrix[5] == 0;

  List<_PaperPart>? _papers;
  bool get hasPackedPaper => _papers != null;

  void appendPaper(VelloScene paper) {
    assert(canAppendPaper && paper.width == width && paper.height == height && paper.images.isEmpty);
    (_papers ??= []).add((scene: paper, words: _words.length, values: _values.length,
        points: _points.length, counts: _counts.length));
  }

  VelloScene? finish({VelloScene? paper}) {
    if (refused != null || _saves.isNotEmpty) return null;
    if (paper == null && _papers == null) {
      return _RecordedScene(
        width,
        height,
        Uint32List.fromList(_words).asUnmodifiableView(),
        Float64List.fromList(_values).asUnmodifiableView(),
        Float32List.fromList(_points).asUnmodifiableView(),
        Uint32List.fromList(_counts).asUnmodifiableView(),
        Map.unmodifiable(_images),
      );
    }
    if (paper != null) {
      assert(paper.width == width && paper.height == height && paper.images.isEmpty);
      if (_words.isEmpty && _papers == null) return paper;
    }
    final parts = <_PaperPart>[
      if (paper != null) (scene: paper, words: 0, values: 0, points: 0, counts: 0),
      ...?_papers,
    ];
    return _RecordedScene(
      width,
      height,
      _pack(_words, parts, (p) => p.words, (s) => s.words, Uint32List.new).asUnmodifiableView(),
      _pack(_values, parts, (p) => p.values, (s) => s.values, Float64List.new).asUnmodifiableView(),
      _pack(_points, parts, (p) => p.points, (s) => s.points, Float32List.new).asUnmodifiableView(),
      _pack(_counts, parts, (p) => p.counts, (s) => s.counts, Uint32List.new).asUnmodifiableView(),
      Map.unmodifiable(_images),
    );
  }

  static L _pack<T, L extends List<T>>(List<T> data, List<_PaperPart> parts, int Function(_PaperPart) offset,
      L Function(VelloScene) buffer, L Function(int) allocate) {
    var length = data.length;
    for (final part in parts) {
      length += buffer(part.scene).length;
    }
    final result = allocate(length);
    var read = 0, written = 0;
    for (final part in parts) {
      final end = offset(part);
      final chunk = buffer(part.scene);
      result.setRange(written, written + end - read, data, read);
      written += end - read;
      read = end;
      result.setRange(written, written + chunk.length, chunk);
      written += chunk.length;
    }
    result.setRange(written, length, data, read);
    return result;
  }

  bool get _axisAligned => _matrix[1] == 0 && _matrix[2] == 0;

  ui.Offset _map(ui.Offset p) =>
      ui.Offset(_matrix[0] * p.dx + _matrix[2] * p.dy + _matrix[4], _matrix[1] * p.dx + _matrix[3] * p.dy + _matrix[5]);

  double get _unit => math.min(math.sqrt(_matrix[0] * _matrix[0] + _matrix[1] * _matrix[1]),
      math.sqrt(_matrix[2] * _matrix[2] + _matrix[3] * _matrix[3]));

  void _multiplyBy(List<double> m) {
    final [a, b, c, d, e, f] = _matrix;
    _matrix = [
      a * m[0] + c * m[1], b * m[0] + d * m[1],
      a * m[2] + c * m[3], b * m[2] + d * m[3],
      a * m[4] + c * m[5] + e, b * m[4] + d * m[5] + f,
    ];
  }

  int? _color(ui.Paint paint) {
    if (paint.shader != null || paint.colorFilter != null || paint.maskFilter != null || paint.imageFilter != null ||
        paint.blendMode != ui.BlendMode.srcOver || paint.invertColors || !paint.isAntiAlias) {
      _refuse('paint effects');
      return null;
    }
    return paint.color.toARGB32();
  }

  void _contours(int color, List<List<double>> contours, [List<double>? transform]) {
    if (refused != null || color >>> 24 == 0) return;
    final shown = [for (final c in contours) if (c.length >= 6) c];
    if (shown.isEmpty) return;
    _words.addAll([_fill, color, shown.length]);
    _values.addAll(transform ?? _matrix);
    for (final c in shown) {
      _points.addAll(c);
      _counts.add(c.length ~/ 2);
    }
  }

  static List<double> _rect(ui.Rect r, {bool reversed = false}) => reversed
      ? [r.left, r.top, r.left, r.bottom, r.right, r.bottom, r.right, r.top]
      : [r.left, r.top, r.right, r.top, r.right, r.bottom, r.left, r.bottom];

  static int _circleSides(double device) =>
      device <= 0.05 ? 4 : (math.pi / math.acos(1 - 0.05 / device)).ceil().clamp(8, 256);

  static int dotBytes(double diameter, double ratio) {
    final width = Float32List(1)..[0] = diameter;
    return 4 + 8 * _circleSides(width[0] / 2 * math.sqrt(ratio * ratio));
  }

  List<double> _circle(ui.Offset c, double radius) {
    final sides = _circleSides(radius * _unit);
    return [
      for (var i = 0; i < sides; i++) ...[
        c.dx + radius * math.cos(2 * math.pi * i / sides),
        c.dy + radius * math.sin(2 * math.pi * i / sides),
      ],
    ];
  }

  void fillPolygon(Iterable<ui.Offset> points, ui.Color color) =>
      _contours(color.toARGB32(), [[for (final p in points) ...[p.dx, p.dy]]]);

  void roundStroke(Iterable<List<ui.Offset>> strokes, double width, ui.Color color) {
    final contours = <List<double>>[];
    for (final stroke in strokes) {
      ui.Offset? previous;
      for (final point in stroke) {
        contours.add(_circle(point, width / 2));
        if (previous != null && previous != point) {
          contours.add(_segment(previous, point, width / 2));
        }
        previous = point;
      }
    }
    _contours(color.toARGB32(), contours);
  }

  void drawInk(VelloInk ink) {
    if (refused != null) return;
    var contour = 0;
    for (final layer in ink.layers) {
      final group = switch (layer.blend) {
        ui.BlendMode.srcOver => null,
        ui.BlendMode.darken => _darken,
        ui.BlendMode.multiply => _multiply,
        _ => -1,
      };
      if (group == -1) return _refuse('ink blend ${layer.blend}');
      if (group != null) _words.add(group);
      for (var f = layer.fillStart; f < layer.fillEnd; f++) {
        final n = ink.fillCounts[f];
        _words.addAll([_fill, ink.colors[f], n]);
        _values.addAll(_matrix);
        for (var i = 0; i < n; i++, contour++) {
          _counts.add(ink.counts[contour]);
        }
      }
      if (group != null) _words.add(_pop);
    }
    _points.addAll(ink.points);
  }

  void drawCardShadow(ui.RRect card, BoxShadow shadow) {
    if (!_axisAligned) return _refuse('turned shadow');
    final unit = _unit;
    _words.addAll([_shadow, shadow.color.toARGB32()]);
    final shape = ui.Rect.fromPoints(_map(card.outerRect.topLeft), _map(card.outerRect.bottomRight));
    _values.addAll([
      shape.left, shape.top, shape.right, shape.bottom, card.tlRadiusX * unit,
      shadow.offset.dx * unit, shadow.offset.dy * unit, shadow.spreadRadius * unit, shadow.blurSigma * unit,
    ]);
  }

  @override
  void save() => _saves.add((_matrix, _pushed));

  @override
  void saveLayer(ui.Rect? bounds, ui.Paint paint) {
    save();
    if (bounds != null) clipRect(bounds);
    if (paint.shader != null || paint.colorFilter != null || paint.maskFilter != null || paint.imageFilter != null) {
      return _refuse('layer effects');
    }
    final alpha = paint.color.a;
    switch (paint.blendMode) {
      case ui.BlendMode.srcOver when alpha < 1:
        _words.add(_opacity);
        _values.add(alpha);
      case ui.BlendMode.srcOver:
        return;
      case ui.BlendMode.multiply when alpha == 1:
        _words.add(_multiply);
      case ui.BlendMode.darken when alpha == 1:
        _words.add(_darken);
      default:
        return _refuse('layer blend ${paint.blendMode}');
    }
    _pushed++;
  }

  @override
  void restore() {
    if (_saves.isEmpty) return;
    final (matrix, pushed) = _saves.removeLast();
    for (; _pushed > pushed; _pushed--) {
      _words.add(_pop);
    }
    _matrix = matrix;
  }

  @override
  void restoreToCount(int count) {
    while (_saves.length >= math.max(count, 1)) {
      restore();
    }
  }

  @override
  int getSaveCount() => _saves.length + 1;

  @override
  void translate(double dx, double dy) => _multiplyBy([1, 0, 0, 1, dx, dy]);

  @override
  void scale(double sx, [double? sy]) => _multiplyBy([sx, 0, 0, sy ?? sx, 0, 0]);

  @override
  void rotate(double radians) {
    final (s, c) = (math.sin(radians), math.cos(radians));
    _multiplyBy([c, s, -s, c, 0, 0]);
  }

  @override
  void skew(double sx, double sy) => _multiplyBy([1, sy, sx, 1, 0, 0]);

  @override
  void transform(Float64List m) {
    final flat = m[2] == 0 && m[3] == 0 && m[6] == 0 && m[7] == 0 && m[8] == 0 && m[9] == 0 && m[10] == 1 &&
        m[11] == 0 && m[14] == 0 && m[15] == 1;
    if (!flat) return _refuse('3D transform');
    _multiplyBy([m[0], m[1], m[4], m[5], m[12], m[13]]);
  }

  @override
  Float64List getTransform() {
    final [a, b, c, d, e, f] = _matrix;
    return Float64List.fromList([a, b, 0, 0, c, d, 0, 0, 0, 0, 1, 0, e, f, 0, 1]);
  }

  @override
  void clipRect(ui.Rect rect, {ui.ClipOp clipOp = ui.ClipOp.intersect, bool doAntiAlias = true}) {
    if (clipOp != ui.ClipOp.intersect || !_axisAligned) return _refuse('clip');
    var device = ui.Rect.fromPoints(_map(rect.topLeft), _map(rect.bottomRight));
    if (!doAntiAlias) {
      device = ui.Rect.fromLTRB(device.left.roundToDouble(), device.top.roundToDouble(),
          device.right.roundToDouble(), device.bottom.roundToDouble());
    }
    if (completeFrame) {
      device = device.intersect(ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()));
      if (device.isEmpty) device = ui.Rect.zero;
    }
    _words.add(_clip);
    _values.addAll([device.left, device.top, device.right, device.bottom]);
    _pushed++;
  }

  @override
  void drawRect(ui.Rect rect, ui.Paint paint) {
    final color = _color(paint);
    if (color == null) return;
    if (paint.style == ui.PaintingStyle.fill) return _contours(color, [_rect(rect)]);
    final half = paint.strokeWidth / 2;
    if (half <= 0 || paint.strokeJoin != ui.StrokeJoin.miter) return _refuse('hairline or rounded rectangle');
    final inner = rect.deflate(half);
    _contours(color, [
      _rect(rect.inflate(half)),
      if (inner.width > 0 && inner.height > 0) _rect(inner, reversed: true),
    ]);
  }

  @override
  void drawLine(ui.Offset p1, ui.Offset p2, ui.Paint paint) {
    final color = _color(paint);
    if (color == null) return;
    final half = paint.strokeWidth / 2;
    if (half <= 0 || paint.strokeCap != ui.StrokeCap.butt) return _refuse('hairline or capped line');
    if (p1 == p2) return;
    _contours(color, [_segment(p1, p2, half)]);
  }

  static List<double> _segment(ui.Offset p1, ui.Offset p2, double half) {
    final along = (p2 - p1) / (p2 - p1).distance;
    final across = ui.Offset(-along.dy, along.dx) * half;
    final (a, b, c, d) = (p1 + across, p2 + across, p2 - across, p1 - across);
    return [a.dx, a.dy, d.dx, d.dy, c.dx, c.dy, b.dx, b.dy];
  }

  @override
  void drawCircle(ui.Offset c, double radius, ui.Paint paint) {
    final color = _color(paint);
    if (color == null) return;
    if (paint.style != ui.PaintingStyle.fill) return _refuse('stroked circle');
    if (radius > 0) _contours(color, [_circle(c, radius)]);
  }

  @override
  void drawPoints(ui.PointMode pointMode, List<ui.Offset> points, ui.Paint paint) {
    final color = _color(paint);
    if (color == null) return;
    final radius = paint.strokeWidth / 2;
    if (pointMode != ui.PointMode.points || paint.strokeCap != ui.StrokeCap.round || radius <= 0) {
      return _refuse('points other than round dots');
    }
    if (points.isEmpty || color >>> 24 == 0 || refused != null) return;
    final ring = _circle(ui.Offset.zero, radius);
    _words.addAll([_fill, color, points.length]);
    _values.addAll(_matrix);
    for (final point in points) {
      _counts.add(ring.length ~/ 2);
      for (var i = 0; i < ring.length; i += 2) {
        _points.add(point.dx + ring[i]);
        _points.add(point.dy + ring[i + 1]);
      }
    }
  }

  @override
  void drawRawPoints(ui.PointMode pointMode, Float32List points, ui.Paint paint) => drawPoints(
      pointMode, [for (var i = 0; i + 1 < points.length; i += 2) ui.Offset(points[i], points[i + 1])], paint);

  @override
  void drawImageRect(ui.Image image, ui.Rect src, ui.Rect dst, ui.Paint paint) {
    if (_color(paint) case final color? when color >>> 24 == 0xff) {
      if (refused != null || src.isEmpty || dst.isEmpty) return;
      final id = _idOf(image);
      _images[id] = image;
      final sx = dst.width / src.width, sy = dst.height / src.height;
      final [a, b, c, d, e, f] = _matrix;
      final tx = dst.left - src.left * sx, ty = dst.top - src.top * sy;
      _words.addAll([_image, id & 0xffffffff, id >>> 32]);
      _values.addAll([
        src.left, src.top, src.right, src.bottom,
        a * sx, b * sx, c * sy, d * sy, a * tx + c * ty + e, b * tx + d * ty + f,
      ]);
    } else {
      _refuse('translucent image');
    }
  }

  @override
  void drawImage(ui.Image image, ui.Offset offset, ui.Paint paint) => drawImageRect(
      image,
      ui.Rect.fromLTWH(0, 0, image.width.toDouble(), image.height.toDouble()),
      offset & ui.Size(image.width.toDouble(), image.height.toDouble()),
      paint);

  @override
  void clipRRect(ui.RRect rrect, {bool doAntiAlias = true}) {
    final corners = {rrect.tlRadius, rrect.trRadius, rrect.brRadius, rrect.blRadius};
    if (corners.length != 1 || rrect.tlRadiusX != rrect.tlRadiusY || !_axisAligned || !doAntiAlias) {
      return _refuse('clipRRect');
    }
    final radius = rrect.tlRadiusX * _unit;
    var device = ui.Rect.fromPoints(_map(rrect.outerRect.topLeft), _map(rrect.outerRect.bottomRight));
    if (completeFrame) {
      device = device.intersect(ui.Rect.fromLTWH(0, 0, width.toDouble(), height.toDouble()).inflate(radius));
      if (device.isEmpty) device = ui.Rect.zero;
    }
    _words.add(_roundClip);
    _values.addAll([device.left, device.top, device.right, device.bottom, radius]);
    _pushed++;
  }

  @override
  void clipRSuperellipse(ui.RSuperellipse rsuperellipse, {bool doAntiAlias = true}) => _refuse('clipRSuperellipse');

  @override
  void clipPath(ui.Path path, {bool doAntiAlias = true}) => _refuse('clipPath');

  @override
  ui.Rect getLocalClipBounds() => ui.Rect.largest;

  @override
  ui.Rect getDestinationClipBounds() => ui.Rect.largest;

  @override
  void drawColor(ui.Color color, ui.BlendMode blendMode) => _refuse('drawColor');

  @override
  void drawPaint(ui.Paint paint) => _refuse('drawPaint');

  @override
  void drawRRect(ui.RRect rrect, ui.Paint paint) => _refuse('drawRRect');

  @override
  void drawDRRect(ui.RRect outer, ui.RRect inner, ui.Paint paint) => _refuse('drawDRRect');

  @override
  void drawRSuperellipse(ui.RSuperellipse rsuperellipse, ui.Paint paint) => _refuse('drawRSuperellipse');

  @override
  void drawOval(ui.Rect rect, ui.Paint paint) => _refuse('drawOval');

  @override
  void drawArc(ui.Rect rect, double startAngle, double sweepAngle, bool useCenter, ui.Paint paint) =>
      _refuse('drawArc');

  @override
  void drawPath(ui.Path path, ui.Paint paint) => _refuse('drawPath');

  @override
  void drawImageNine(ui.Image image, ui.Rect center, ui.Rect dst, ui.Paint paint) => _refuse('drawImageNine');

  @override
  void drawPicture(ui.Picture picture) => _refuse('drawPicture');

  @override
  void drawParagraph(ui.Paragraph paragraph, ui.Offset offset) => _refuse('text');

  @override
  void drawVertices(ui.Vertices vertices, ui.BlendMode blendMode, ui.Paint paint) => _refuse('drawVertices');

  @override
  void drawAtlas(ui.Image atlas, List<ui.RSTransform> transforms, List<ui.Rect> rects, List<ui.Color>? colors,
          ui.BlendMode? blendMode, ui.Rect? cullRect, ui.Paint paint) =>
      _refuse('drawAtlas');

  @override
  void drawRawAtlas(ui.Image atlas, Float32List rstTransforms, Float32List rects, Int32List? colors,
          ui.BlendMode? blendMode, ui.Rect? cullRect, ui.Paint paint) =>
      _refuse('drawRawAtlas');

  @override
  void drawShadow(ui.Path path, ui.Color color, double elevation, bool transparentOccluder) => _refuse('drawShadow');
}

typedef Composed = ({ui.Image image, bool gpu});

abstract interface class VelloCompositor {
  Future<bool> put(int id, ui.Image image);

  void drop(int id);

  Future<Composed?> compose(VelloScene scene);

  Future<void> trim();
}

class BridgeCompositor implements VelloCompositor {
  const BridgeCompositor({this.preferGpu = true});

  final bool preferGpu;

  @override
  Future<bool> put(int id, ui.Image image) async {
    final copy = image.clone();
    try {
      final data = await copy.toByteData(format: ui.ImageByteFormat.rawRgba);
      if (data == null) return false;
      return velloImagePut(
          id: frb.PlatformInt64Util.from(id),
          width: copy.width,
          height: copy.height,
          pixels: data.buffer.asUint8List());
    } finally {
      copy.dispose();
    }
  }

  @override
  void drop(int id) => velloImageDrop(id: frb.PlatformInt64Util.from(id));

  @override
  Future<Composed?> compose(VelloScene scene) async {
    final raster = await velloCompose(width: scene.width, height: scene.height, words: scene.words,
        values: scene.values, points: scene.points, counts: scene.counts, preferGpu: preferGpu);
    if (raster == null) return null;
    final buffer = await ui.ImmutableBuffer.fromUint8List(raster.pixels);
    ui.ImageDescriptor? descriptor;
    ui.Codec? codec;
    try {
      descriptor = ui.ImageDescriptor.raw(buffer, width: raster.width, height: raster.height,
          pixelFormat: ui.PixelFormat.rgba8888);
      codec = await descriptor.instantiateCodec();
      return (image: (await codec.getNextFrame()).image, gpu: raster.gpu);
    } finally {
      codec?.dispose();
      descriptor?.dispose();
      buffer.dispose();
    }
  }

  @override
  Future<void> trim() => velloTrim();
}

class VelloImageIds {
  static var _next = 1;
  final _ids = Expando<int>();

  int idOf(ui.Image image) => _ids[image] ??= _next++;
}

class _View {
  VelloScene? wanted;
  VelloScene? failed;
  VelloScene? shownScene;
  ui.Image? shown;
  bool shownGpu = false;

  bool needed({required bool knownMismatch}) =>
      wanted != null && (knownMismatch || !wanted!.same(shownScene)) && !wanted!.same(failed);
}

class _Screen {
  const _Screen();
}

class VelloComposer implements PictureHolder {
  VelloComposer(this.frames, {VelloCompositor? compositor, bool preferGpu = true,
      this.keepFor = 120, PictureMemory? memory})
      : memory = memory ?? PictureMemory(),
        compositor = compositor ?? BridgeCompositor(preferGpu: preferGpu) {
    this.memory.join(this, onWarning: relieve);
  }

  static const Object screen = _Screen();

  final FrameOwner frames;
  final VelloCompositor compositor;
  final int keepFor;
  final PictureMemory memory;

  final _ids = VelloImageIds();
  final _held = <int, ({int bytes, int used})>{};
  int _heldBytes = 0;
  int _making = 0;
  int _shownBytes = 0;

  final _views = <Object, _View>{screen: _View()};
  (Object, VelloScene)? _busy;
  int _clock = 0;
  bool _disposed = false;

  int composedFrames = 0;
  int gpuFrames = 0;
  int fallbackFrames = 0;

  int windowFrames = 0;
  int windowGpuFrames = 0;

  int jobs = 0;
  int stale = 0;
  int cancelled = 0;

  String? refusal;

  int get heldImages => _held.length;
  int get heldBytes => _heldBytes;

  @override
  int get bytes => _heldBytes + _making + _shownBytes;

  @override
  void letGo(Kept rank, int bytes) => _forget(
    keep: rank == Kept.spare ? _wantedImages : {...?_busy?.$2.images.keys},
    limit: _heldBytes - bytes,
  );

  Set<int> get _wantedImages => {
    for (final view in _views.values) ...?view.wanted?.images.keys,
    ...?_busy?.$2.images.keys,
  };

  bool get writing => _writing;
  bool _writing = false;
  set writing(bool value) {
    if (value == _writing) return;
    _writing = value;
    if (!value) _start();
  }

  int get windows => _views.length - 1;

  bool get pending => _busy != null;

  bool show(ui.Canvas canvas, VelloScene scene, double pixelRatio, {Object slot = screen}) {
    if (_disposed) return false;
    if (slot == screen) refusal = null;
    final view = _views.putIfAbsent(slot, _View.new);
    view.wanted = scene;
    final image = view.shown;
    if (image != null && scene.same(view.shownScene)) {
      if (slot == screen) {
        recordScreenPresentation(gpu: view.shownGpu);
      } else {
        windowFrames++;
        if (view.shownGpu) windowGpuFrames++;
      }
      canvas.save();
      canvas.scale(1 / pixelRatio);
      canvas.drawImage(image, ui.Offset.zero, ui.Paint()..filterQuality = ui.FilterQuality.low);
      canvas.restore();
      return true;
    }
    if (slot == screen) fallbackFrames++;
    _start(knownMismatch: view);
    return false;
  }

  void recordScreenPresentation({required bool gpu}) {
    refusal = null;
    composedFrames++;
    if (gpu) gpuFrames++;
  }

  void refused(String why, {Object slot = screen}) {
    if (slot == screen) {
      refusal = why;
      fallbackFrames++;
    }
    _views[slot]?.wanted = null;
  }

  void _clear(_View view) {
    _shownBytes -= view.shownScene?.outputBytes ?? 0;
    view.shown?.dispose();
    view.shown = null;
    view.shownScene = null;
  }

  void keepOnly(Set<Object> slots) {
    _views.removeWhere((slot, view) {
      if (slot == screen || slots.contains(slot)) return false;
      _clear(view);
      return true;
    });
  }

  int _idOf(ui.Image image) => _ids.idOf(image);

  int Function(ui.Image) get idOf => _idOf;

  void _start({_View? knownMismatch}) {
    if (_busy != null || _disposed || memory.hidden) return;
    for (final MapEntry(key: slot, value: view) in _views.entries) {
      if (!view.needed(knownMismatch: identical(view, knownMismatch)) || (_writing && slot != screen)) continue;
      final scene = view.wanted!;
      _busy = (slot, scene);
      unawaited(_run(slot, scene));
      return;
    }
  }

  bool _wants(Object slot, VelloScene scene) {
    final wanted = _views[slot]?.wanted;
    return identical(wanted, scene) || scene.same(wanted);
  }

  Future<void> _run(Object slot, VelloScene scene) async {
    Composed? result;
    var left = false;
    final copies = <int, ui.Image>{};
    try {
      _clock++;
      var need = scene.outputBytes;
      for (final MapEntry(key: id, value: image) in scene.images.entries) {
        if (_held.containsKey(id)) continue;
        need += image.width * image.height * 4;
        copies[id] = image.clone();
      }
      if (!memory.room(need, Kept.near)) {
        letGo(Kept.near, memory.used + need - memory.limit);
        if (!memory.room(need, Kept.near)) throw StateError('no room for the images');
      }
      _making = need;
      for (final id in scene.images.keys) {
        final held = _held[id];
        final copy = copies.remove(id);
        if (held != null) {
          _held[id] = (bytes: held.bytes, used: _clock);
        } else if (copy != null) {
          final bytes = copy.width * copy.height * 4;
          final put = compositor.put(id, copy);
          final ok = await put.whenComplete(copy.dispose);
          if (!ok) throw StateError('image $id unreadable');
          _making -= bytes;
          _heldBytes += bytes;
          _held[id] = (bytes: bytes, used: _clock);
        }
        if (_disposed) break;
        if (!_wants(slot, scene)) {
          left = true;
          break;
        }
      }
      if (!_disposed && !left) {
        jobs++;
        result = await compositor.compose(scene);
      }
    } on Object {
      result = null;
    } finally {
      for (final copy in copies.values) {
        copy.dispose();
      }
      _making = 0;
    }
    if (_disposed) {
      _busy = null;
      result?.image.dispose();
      _leave();
      return;
    }
    _forget(keep: memory.hidden ? const {} : _wantedImages, olderThan: _clock - keepFor, limit: memory.hidden ? 0 : null);
    _busy = null;
    final view = _views[slot];
    final current = view != null && _wants(slot, scene);
    if (left) {
      cancelled++;
    } else if (result == null) {
      if (current) view.failed = scene;
    } else if (current) {
      _clear(view);
      _shownBytes += scene.outputBytes;
      view
        ..shown = result.image
        ..shownGpu = result.gpu
        ..shownScene = scene;
      frames.changed(FrameReason.texture);
    } else {
      stale++;
      result.image.dispose();
    }
    _start();
  }

  void _forget({Set<int> keep = const {}, int olderThan = 0, int? limit}) {
    final most = limit ?? _heldBytes;
    final ids = _held.keys.where((id) => !keep.contains(id)).toList()
      ..sort((a, b) => _held[a]!.used.compareTo(_held[b]!.used));
    for (final id in ids) {
      if (_held[id]!.used >= olderThan && _heldBytes <= most) break;
      _heldBytes -= _held.remove(id)!.bytes;
      compositor.drop(id);
    }
  }

  void relieve() {
    if (_disposed) return;
    for (final MapEntry(key: slot, value: view) in _views.entries) {
      if (memory.hidden) view.wanted = null;
      if (memory.hidden || slot != screen) _clear(view);
    }
    _forget(keep: {...?_views[screen]?.wanted?.images.keys, ...?_busy?.$2.images.keys}, limit: 0);
    unawaited(compositor.trim().catchError((Object _) {}));
    frames.changed(FrameReason.texture);
  }

  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final view in _views.values) {
      _clear(view);
    }
    _views.clear();
    if (_busy == null) _leave();
  }

  void _leave() {
    _forget(olderThan: _clock + 1);
    memory.leave(this);
  }
}
