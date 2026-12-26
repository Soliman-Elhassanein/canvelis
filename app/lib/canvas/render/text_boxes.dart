import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui';

import '../../src/rust/api.dart' show EmbedFrame, TextEmbed, textEmbed;
import 'picture_memory.dart';
import 'pinned_card.dart';
import 'text_box.dart';

const _mostDrawnDirectly = 100;
const _paintsUntilSharp = 8;
const _paintsKept = 64;
const _longestSide = 8192;

class TextBoxes implements PictureFile {
  TextBoxes({TextEmbed? Function(int)? read, PictureMemory? memory})
      : _read = read ?? _fromCanvas, memory = memory ?? PictureMemory() {
    this.memory.join(this);
  }

  final PictureMemory memory;

  @override
  int get bytes => _layers.fold(0, (sum, layer) => sum + layer.bytes);

  @override
  int get shownBytes => _layers.where((layer) => layer.used == _paints).fold(0, (sum, layer) => sum + layer.bytes);

  @override
  void letGo(Kept rank, int bytes) {
    if (rank == Kept.near) return;
    _layers.removeWhere((layer) {
      if (bytes <= 0 || (layer.used == _paints) != (rank == Kept.shown)) return false;
      bytes -= layer.bytes;
      layer.image.dispose();
      return true;
    });
  }

  static const _most = 10000;

  static TextEmbed? _fromCanvas(int id) => textEmbed(id: id);

  final TextEmbed? Function(int id) _read;
  final _kept = <int, ({int stamp, double width, TextBoxLayout layout})>{};
  final _layers = <_TextLayer>[];
  int _paints = 0;

  int? typed;

  bool get sharp => _layers.every((layer) => layer.sharp);

  TextBoxLayout? of(EmbedFrame frame) {
    final kept = _kept[frame.id];
    if (kept != null && kept.stamp == frame.textStamp && kept.width == frame.pageWidth) return kept.layout;
    final content = _read(frame.id);
    if (content == null) return null;
    _kept.remove(frame.id)?.layout.dispose();
    if (_kept.length >= _most) _kept.remove(_kept.keys.first)!.layout.dispose();
    final layout = TextBoxLayout(content.text, color: Color(content.color), size: content.size, width: frame.pageWidth);
    _kept[frame.id] = (stamp: frame.textStamp, width: frame.pageWidth, layout: layout);
    return layout;
  }

  void paint(Canvas canvas, List<EmbedFrame> frames, Size viewport, double ratio) {
    _paints++;
    _layers.removeWhere((layer) {
      if (_paints - layer.used <= _paintsKept) return false;
      layer.image.dispose();
      return true;
    });
    if (_few(frames)) return _draw(canvas, frames, viewport);
    var layer = _layers.where((layer) => frames.any((frame) => layer.drawn.containsKey(frame.id))).firstOrNull;
    var move = layer?.moveTo(frames, viewport, ratio);
    var others = move == null ? frames : [for (final frame in frames) if (!layer!.drawn.containsKey(frame.id)) frame];
    if (move == null || !_few(others)) {
      final area = _areaOf(frames, viewport, ratio);
      final apart = _few(frames.where((frame) => frame.selected));
      bool fits(EmbedFrame frame) => !(apart && frame.selected) && area.expandToInclude(frame.pictureRect) == area;
      if (move == null || !_few(others.where(fits))) {
        _layers.remove(layer);
        layer?.image.dispose();
        final fine = math.min(ratio, _longestSide / area.longestSide);
        final width = (area.width * fine).round(), height = (area.height * fine).round();
        if (!memory.room(width * height * 4, Kept.shown)) return _draw(canvas, frames, viewport);
        _layers.add(layer = _layerOf(frames.where(fits).toList(), area, fine, width, height));
        move = (scale: 1, shift: Offset.zero);
        others = [for (final frame in frames) if (!layer.drawn.containsKey(frame.id)) frame];
      }
    }
    layer!.used = _paints;
    canvas.drawImageRect(layer.image, Offset.zero & layer.size, (layer.area.topLeft * move.scale + move.shift) & (layer.area.size * move.scale),
        Paint()..filterQuality = FilterQuality.low);
    _draw(canvas, others, viewport);
  }

  Image picture(List<EmbedFrame> frames, Size viewport, int width, int height) {
    final recorder = PictureRecorder();
    _draw(Canvas(recorder)..scale(width / viewport.width, height / viewport.height), frames, viewport);
    return _imageOf(recorder, width, height);
  }

  bool _few(Iterable<EmbedFrame> frames) {
    var blocks = 0;
    return frames.every((frame) => (blocks += of(frame)?.blocks.length ?? 0) <= _mostDrawnDirectly);
  }

  void _draw(Canvas canvas, Iterable<EmbedFrame> frames, Size seen, [Offset from = Offset.zero]) {
    for (final frame in frames) {
      if (of(frame) case final layout?) {
        paintTextBox(canvas, layout, frame.pictureRect.shift(-from), frame.textScale, viewport: seen);
      }
    }
  }

  static Rect _areaOf(List<EmbedFrame> frames, Size viewport, double ratio) {
    final near = Rect.fromLTRB(-viewport.width / 4, -viewport.height / 4, viewport.width * 1.25, viewport.height * 1.25);
    final all = frames.map((frame) => frame.pictureRect).reduce((all, rect) => all.expandToInclude(rect)).intersect(near);
    return Rect.fromLTRB((all.left * ratio).floor() / ratio, (all.top * ratio).floor() / ratio,
        (all.right * ratio).ceil() / ratio, (all.bottom * ratio).ceil() / ratio);
  }

  _TextLayer _layerOf(List<EmbedFrame> frames, Rect area, double fine, int width, int height) {
    final recorder = PictureRecorder();
    _draw(Canvas(recorder)..scale(fine), frames, area.size, area.topLeft);
    final image = _imageOf(recorder, width, height);
    return _TextLayer(image, area, {for (final frame in frames) frame.id: frame});
  }

  static Image _imageOf(PictureRecorder recorder, int width, int height) {
    final picture = recorder.endRecording();
    final image = picture.toImageSync(width, height);
    picture.dispose();
    return image;
  }

  void relieve() {
    for (final layer in _layers) {
      layer.image.dispose();
    }
    _layers.clear();
  }

  void dispose() {
    memory.leave(this);
    relieve();
    for (final kept in _kept.values) {
      kept.layout.dispose();
    }
    _kept.clear();
  }
}

typedef _Move = ({double scale, Offset shift});

class _TextLayer {
  int get bytes => image.width * image.height * 4;
  _TextLayer(this.image, this.area, this.drawn);

  final Image image;
  final Rect area;
  final Map<int, EmbedFrame> drawn;
  int used = 0;
  bool sharp = true;
  int _still = 0;
  _Move? _last;

  Size get size => Size(image.width.toDouble(), image.height.toDouble());

  _Move? moveTo(List<EmbedFrame> frames, Size viewport, double ratio) {
    final first = frames.firstWhere((frame) => drawn.containsKey(frame.id));
    final (from, to) = (drawn[first.id]!.pictureRect, first.pictureRect);
    final scale = to.width / from.width;
    final move = (scale: scale, shift: to.topLeft - from.topLeft * scale);
    if (scale < 0.7 || scale > 1.4) return null;
    final seen = (Offset.zero & viewport).deflate(1);
    var found = 0;
    bool moved(double was, double now, double shift) => (was * scale + shift - now).abs() > 0.1;
    bool visible(Float32List rect) => math.max(rect[2], rect[3]) * scale > 1.01 &&
        seen.overlaps(Rect.fromLTWH(rect[0] * scale + move.shift.dx, rect[1] * scale + move.shift.dy, rect[2] * scale, rect[3] * scale));
    for (final frame in frames) {
      final old = drawn[frame.id];
      if (old == null) continue;
      final (was, now) = (old.rect, frame.rect);
      if (old.textStamp != frame.textStamp || old.pageWidth != frame.pageWidth || old.selected != frame.selected ||
          moved(was[0], now[0], move.shift.dx) || moved(was[1], now[1], move.shift.dy) ||
          moved(was[2], now[2], 0) || moved(was[3], now[3], 0)) {
        return null;
      }
      found++;
    }
    if (found != drawn.length) {
      final ids = {for (final frame in frames) frame.id};
      if (drawn.values.any((frame) => !ids.contains(frame.id) && visible(frame.rect))) return null;
    }
    _still = move == _last ? _still + 1 : 0;
    _last = move;
    double off(double pixels) => (pixels - pixels.roundToDouble()).abs();
    sharp = (scale - 1).abs() * area.longestSide * ratio < 0.05 &&
        off(move.shift.dx * ratio) < 0.05 && off(move.shift.dy * ratio) < 0.05;
    return _still >= _paintsUntilSharp && !sharp ? null : move;
  }
}
