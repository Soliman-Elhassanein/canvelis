import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:flutter_rust_bridge/flutter_rust_bridge.dart' as frb;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';

const regionSize = 512;
// shortcut: a fixed count, not a time budget; switch to µs per frame before slower devices.
const warmTilesPerFrame = 8;
/// Tiles this close to the live pen tip warm first, so a pen lift rarely waits for meshes.
const penWarmRadiusPx = 64.0;
/// Append patches rebake only after this many frames without a commit or live
/// stroke: the bake's synchronous readback then misses the lift and the pen.
// shortcut: a fixed frame count; switch to an idle callback if strokes come faster.
const appendIdleFrames = 12;
/// The opt-in zoom preview ends this long after the last wheel event.
const burstGapUs = 100000;
/// The preview only scales region images within these bounds of the bake scale.
const previewMinScale = 0.5, previewMaxScale = 2.0;

/// Benchmark-only prototype: committed ink baked into a fixed grid of
/// screen-pixel images at one scale, one region per frame, and reused while
/// the camera only pans. Regions not yet baked keep drawing exact vectors,
/// clipped to those regions, so every pixel has exactly one source.
/// Rust meshes stay authoritative: a changed mesh, scale or tile set falls
/// back to the vector path, and live ink is always drawn as vectors.
/// After [load], tiles fully inside loaded regions are deferred: Rust builds no
/// mesh for them until they warm up a few per frame, or at once when the cache
/// cannot draw the frame.
/// A declared edit keeps its regions' images, cuts the edited rectangle out of
/// them and draws it from exact vectors until the region is baked again.
class RasterRegions extends TilePictures {
  RasterRegions({this.exactPanOnly = false, this.appendPatches = false, this.zoomPreview = false, super.embeds});

  final bool exactPanOnly;
  /// Opt-in: when every pending edit only appended ink at the end of the draw
  /// order, patches keep their images whole and draw just the changed tiles
  /// over them, instead of replaying every overlapping tile.
  final bool appendPatches;
  Set<BigInt>? _appendTiles;
  int _quiet = 0;
  /// Opt-in: while a tracked wheel burst runs, a frame the cache cannot draw
  /// exactly draws the region images scaled instead, if they cover every
  /// visible tile. Never at rest: see [wheel] and [endBurst].
  final bool zoomPreview;
  Stopwatch? _burst;

  /// A wheel event arrived: previews may run until [burstGapUs] passes without one.
  void wheel() {
    if (zoomPreview) _burst = Stopwatch()..start();
  }

  /// Any other pointer input, an edit or a resize ends the preview at once.
  void endBurst() => _burst = null;

  /// Scale and offset mapping the bake pose onto [frame] during a wheel burst
  /// when every visible tile is a baked, unchanged tile whose ink lies inside
  /// the regions; otherwise null and vectors draw the frame.
  (double, ui.Offset)? preview(core.FrameOut frame) {
    if (_burst case final burst? when burst.elapsedMicroseconds > burstGapUs) _burst = null;
    if (_burst == null || !useRaster || _committed == null || regions.isEmpty ||
        pending.isNotEmpty || patches.isNotEmpty || frame.activeTransform != null ||
        frame.tiles.isEmpty) {
      return null;
    }
    final grid = _grid;
    final baked = {for (final (id, transform, bounds) in _baked) id: (transform, bounds)};
    double? scale;
    ui.Offset? origin;
    for (final tile in frame.tiles) {
      final entry = baked[tile.id];
      if (entry == null || tile.changedMesh != null) return null;
      final (before, bounds) = entry;
      final ink = bounds.inflate(1);
      if (!grid.contains(ink.topLeft) || !grid.contains(ink.bottomRight)) return null;
      final ratio = tile.transform.scale / before.scale;
      final shift = ui.Offset(tile.transform.translateX - ratio * before.translateX,
        tile.transform.translateY - ratio * before.translateY);
      scale ??= ratio;
      origin ??= shift;
      if ((ratio - scale).abs() > 1e-9 * scale || (shift - origin).distance > 0.01) return null;
    }
    if (scale! < previewMinScale || scale > previewMaxScale) return null;
    return (scale, origin!);
  }
  final regions = <(ui.Offset, ui.Image)>[];
  final pending = <ui.Rect>[];
  /// Edited rectangles per region origin; those regions are baked again later.
  final patches = <ui.Offset, List<ui.Rect>>{};
  Set<BigInt> _patchTiles = const {};
  bool _editFrame = false;
  final tileUs = <int>[];
  core.FrameOut? _committed;
  List<(BigInt, Transform, ui.Rect)> _baked = const [];
  final deferred = <BigInt>{};
  int _generation = 0;
  bool inFlight = false;
  bool useRaster = true;
  bool _loaded = false;
  ui.Rect? _dirty;

  bool get ready => _committed != null && pending.isEmpty && patches.isEmpty;

  int get bytes => regions.fold(0, (total, region) =>
    total + region.$2.width * region.$2.height * 4);

  /// The next changed meshes come from an edit inside [dirty] (screen px) at
  /// the bake pose. Only regions overlapping [dirty] are patched and baked
  /// again; a change at any other pose, or outside the grid, drops the cache.
  void edited(ui.Rect dirty) => _dirty = dirty;

  @override
  void update(core.FrameOut frame) {
    final dirty = _dirty;
    _dirty = null;
    _editFrame = false;
    final firstFrame = _loaded;
    if (frame.tiles.any((tile) => tile.changedMesh != null)) _burst = null;
    if (_loaded) {
      _loaded = false;
      if (!_sameTiles(frame, scaleOnly: true)) {
        _drop();
      } else {
        _committed = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: frame.pinnedEmbeds,
      tiles: frame.tiles,
      activeMesh: _empty,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
      }
    } else if (frame.tiles.any((tile) => tile.changedMesh != null)) {
      if (dirty == null || _committed == null || !_sameTiles(frame, scaleOnly: false) ||
          !_grid.contains(dirty.topLeft) || !_grid.contains(dirty.bottomRight)) {
        _drop();
      } else {
        _patch(frame, dirty);
      }
    }
    _quiet = _editFrame || frame.activeTransform != null ? 0 : _quiet + 1;
    super.update(frame);
    _warm(frame, firstFrame);
    _bakeNext();
  }

  /// Builds pictures for every deferred tile now, so vectors can draw the frame.
  void requireVectors() {
    if (deferred.isEmpty) return;
    deferred.clear();
    _fetchDeferred();
  }

  void _warm(core.FrameOut frame, bool firstFrame) {
    if (deferred.isEmpty) return;
    if (shift(frame) == null) return preview(frame) == null ? requireVectors() : null;
    deferred.removeAll(frame.tiles.where((tile) => tile.changedMesh != null).map((tile) => tile.id));
    if (firstFrame || _editFrame || deferred.isEmpty) return;
    final pen = frame.activeLast;
    final offset = shift(frame)!;
    final nearPen = pen == null ? null
      : ui.Rect.fromCircle(center: ui.Offset(pen.x, pen.y) - offset, radius: penWarmRadiusPx);
    deferred.removeAll([
      if (nearPen != null)
        for (final (id, _, bounds) in _baked)
          if (deferred.contains(id) && bounds.overlaps(nearPen)) id,
      ...deferred,
    ].take(warmTilesPerFrame).toList());
    _fetchDeferred();
  }

  void _fetchDeferred() {
    final tiles = frb.Uint64List(deferred.length);
    for (final (index, id) in deferred.indexed) {
      tiles[index] = id;
    }
    core.deferMeshes(tiles: tiles);
    super.update(core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: core.visibleTiles(),
      activeMesh: _empty,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    ));
  }

  ui.Rect get _grid => [
    for (final (origin, image) in regions)
      origin & ui.Size(image.width.toDouble(), image.height.toDouble()),
    ...pending,
  ].reduce((a, b) => a.expandToInclude(b));

  bool _sameTiles(core.FrameOut frame, {required bool scaleOnly}) {
    if (scaleOnly ? frame.tiles.length != _baked.length : frame.tiles.length < _baked.length) {
      return false;
    }
    for (var i = 0; i < _baked.length; i++) {
      final (id, before, bounds) = _baked[i];
      final now = frame.tiles[i];
      if (now.id != id || (scaleOnly ? now.transform.scale != before.scale : now.transform != before) ||
          (scaleOnly && !_sameInk(_rect(now.bounds).shift(-_origin(now.transform)),
            bounds.shift(-_origin(before))))) {
        return false;
      }
    }
    return true;
  }

  void _patch(core.FrameOut frame, ui.Rect dirty) {
    final fresh = patches.isEmpty;
    final before = {for (final (id, _, _) in _baked) id};
    final last = _baked.lastOrNull?.$1;
    final changed = {for (final tile in frame.tiles) if (tile.changedMesh != null) tile.id};
    final append = appendPatches && (fresh || _appendTiles != null) &&
      changed.every((id) => id == last || before.every((old) => id > old));
    _appendTiles = append ? {if (!fresh) ...?_appendTiles, ...changed} : null;
    _generation++;
    inFlight = false;
    _editFrame = true;
    final rect = ui.Rect.fromLTRB(dirty.left.floorToDouble(), dirty.top.floorToDouble(),
      dirty.right.ceilToDouble(), dirty.bottom.ceilToDouble());
    for (final (origin, _) in regions) {
      final region = _regionAt(origin);
      if (region.overlaps(rect)) (patches[origin] ??= []).add(rect.intersect(region));
    }
    _committed = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: frame.pinnedEmbeds,
      tiles: frame.tiles,
      activeMesh: _empty,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    _baked = [for (final tile in frame.tiles) (tile.id, tile.transform, _rect(tile.bounds))];
    _findPatchTiles();
    final needed = _patchTiles.intersection(deferred);
    if (needed.isEmpty) return;
    deferred.removeAll(needed);
    _fetchDeferred();
  }

  void _findPatchTiles() {
    if (patches.isEmpty) _appendTiles = null;
    final cut = patches.values.expand((rects) => rects).toList();
    _patchTiles = _appendTiles ?? {for (final (id, _, bounds) in _baked) if (cut.any(bounds.inflate(1).overlaps)) id};
  }

  ui.Rect _regionAt(ui.Offset origin) {
    final image = regions.firstWhere((region) => region.$1 == origin).$2;
    return origin & ui.Size(image.width.toDouble(), image.height.toDouble());
  }

  ui.Path _cut(Iterable<ui.Rect> rects, ui.Offset offset) {
    final path = ui.Path();
    for (final rect in rects) {
      path.addRect(rect.shift(offset));
    }
    return path;
  }

  /// Writes each region as raw RGBA plus a manifest holding [key], the bake
  /// pose and a hash per region. Returns the bytes written.
  Future<int> save(Directory dir, String key) async {
    if (!ready) throw StateError('Only a complete cache can be saved');
    var written = 0;
    final entries = <Map<String, Object?>>[];
    for (final (origin, image) in regions) {
      final data = (await image.toByteData())!;
      final name = 'region_${origin.dx.toInt()}_${origin.dy.toInt()}.rgba';
      final bytes = data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
      await File('${dir.path}/$name').writeAsBytes(bytes, flush: true);
      entries.add({'file': name, 'rect': [origin.dx, origin.dy, image.width, image.height],
        'hash': _hash(bytes)});
      written += bytes.length;
    }
    final manifest = utf8.encode(jsonEncode({'key': key, 'regions': entries,
      'tiles': [for (final (id, t, b) in _baked)
        [id.toString(), t.scale, t.translateX, t.translateY, b.left, b.top, b.right, b.bottom]]}));
    final temporary = File('${dir.path}/manifest.json.tmp');
    await temporary.writeAsBytes(manifest, flush: true);
    await temporary.rename('${dir.path}/manifest.json');
    return written + manifest.length;
  }

  /// Loads a cache saved under the same [key]. A missing, stale or unreadable
  /// manifest leaves the cache empty (vectors). A region whose file is missing,
  /// the wrong size or fails its hash stays pending: vectors draw it and it is
  /// baked again. The first frame then rejects the whole cache unless its tile
  /// ids, scales and ink bounds match the saved bake pose. Tiles whose ink lies
  /// wholly inside loaded regions are deferred until that frame accepts the cache.
  Future<String> load(Directory dir, String key) async {
    _drop();
    requireVectors();
    final Object? manifest;
    try {
      manifest = jsonDecode(await File('${dir.path}/manifest.json').readAsString());
    } on FileSystemException {
      return 'missing';
    } on FormatException {
      return 'damaged';
    }
    if (manifest is! Map<String, Object?>) return 'damaged';
    if (manifest['key'] != key) return 'stale';
    if (manifest case {'regions': final List<Object?> entries, 'tiles': final List<Object?> tiles}) {
      final baked = <(BigInt, Transform, ui.Rect)>[];
      for (final tile in tiles) {
        if (tile case [final String id, final num scale, final num x, final num y,
            final num l, final num t, final num r, final num b]) {
          baked.add((BigInt.parse(id), Transform(scale: scale.toDouble(),
            translateX: x.toDouble(), translateY: y.toDouble()),
            ui.Rect.fromLTRB(l.toDouble(), t.toDouble(), r.toDouble(), b.toDouble())));
        } else {
          return 'damaged';
        }
      }
      final found = <(ui.Rect, String, int)>[];
      for (final entry in entries) {
        if (entry case {'file': final String file, 'hash': final int hash,
            'rect': [final num x, final num y, final int width, final int height]}) {
          found.add((ui.Rect.fromLTWH(x.toDouble(), y.toDouble(),
            width.toDouble(), height.toDouble()), file, hash));
        } else {
          return 'damaged';
        }
      }
      for (final (i, (a, _, _)) in found.indexed) {
        if (found.skip(i + 1).any((other) => _area(a.intersect(other.$1)) > 0)) return 'damaged';
      }
      for (final (rect, file, hash) in found) {
        final Uint8List bytes;
        try {
          bytes = await File('${dir.path}/$file').readAsBytes();
        } on FileSystemException {
          pending.add(rect);
          continue;
        }
        final width = rect.width.toInt(), height = rect.height.toInt();
        if (bytes.length != width * height * 4 || _hash(bytes) != hash) {
          pending.add(rect);
          continue;
        }
        final image = Completer<ui.Image>();
        ui.decodeImageFromPixels(bytes, width, height, ui.PixelFormat.rgba8888, image.complete);
        regions.add((rect.topLeft, await image.future));
      }
      _baked = baked;
      _loaded = true;
      deferred.addAll([for (final (id, _, bounds) in baked) if (_covered(bounds)) id]);
      if (deferred.isNotEmpty) _fetchDeferred();
      return 'loaded';
    }
    return 'damaged';
  }

  void start(core.FrameOut frame, ui.Rect inkBounds) {
    _drop();
    requireVectors();
    final area = ui.Rect.fromLTRB(inkBounds.left.floorToDouble() - 1,
      inkBounds.top.floorToDouble() - 1, inkBounds.right.ceilToDouble() + 1,
      inkBounds.bottom.ceilToDouble() + 1);
    for (var y = area.top; y < area.bottom; y += regionSize) {
      for (var x = area.left; x < area.right; x += regionSize) {
        pending.add(ui.Rect.fromLTRB(x, y, (x + regionSize).clamp(x, area.right),
          (y + regionSize).clamp(y, area.bottom)));
      }
    }
    _committed = core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: frame.pinnedEmbeds,
      tiles: frame.tiles,
      activeMesh: _empty,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );
    _baked = [for (final tile in frame.tiles) (tile.id, tile.transform, _rect(tile.bounds))];
  }

  /// Rasterizes once at the canvas origin before cutting out saved regions.
  Future<void> bakeViewport(core.FrameOut frame, ui.Rect inkBounds, ui.Size viewport) async {
    if (!(ui.Offset.zero & viewport).contains(inkBounds.inflate(1).topLeft) ||
        !(ui.Offset.zero & viewport).contains(inkBounds.inflate(1).bottomRight)) {
      throw ArgumentError.value(inkBounds, 'inkBounds', 'Baked ink must fit inside the viewport');
    }
    start(frame, inkBounds);
    final generation = _generation;
    inFlight = true;
    try {
      final recorder = ui.PictureRecorder();
      super.paint(ui.Canvas(recorder), frame);
      final picture = recorder.endRecording();
      final ui.Image snapshot;
      try {
        snapshot = await picture.toImage(viewport.width.ceil(), viewport.height.ceil());
      } finally {
        picture.dispose();
      }
      try {
        while (generation == _generation && pending.isNotEmpty) {
          final region = pending.first;
          final watch = Stopwatch()..start();
          final recorder = ui.PictureRecorder();
          ui.Canvas(recorder).drawImage(snapshot, -region.topLeft, ui.Paint());
          final crop = recorder.endRecording();
          final ui.Image image;
          try {
            image = await crop.toImage(region.width.ceil(), region.height.ceil());
          } finally {
            crop.dispose();
          }
          if (generation != _generation) {
            image.dispose();
            return;
          }
          tileUs.add(watch.elapsedMicroseconds);
          regions.add((region.topLeft, image));
          pending.removeAt(0);
        }
      } finally {
        snapshot.dispose();
      }
    } finally {
      if (generation == _generation) inFlight = false;
    }
  }

  /// True when loaded regions (disjoint, checked on load) cover the tile's ink
  /// plus 1 px of antialiasing.
  bool _covered(ui.Rect bounds) {
    final ink = bounds.inflate(1);
    final inside = regions.fold(0.0, (sum, region) => sum + _area(ink.intersect(region.$1 &
      ui.Size(region.$2.width.toDouble(), region.$2.height.toDouble()))));
    return inside >= _area(ink) - 1e-3;
  }

  void _bakeNext() {
    final committed = _committed;
    if (inFlight || committed == null || _editFrame) return;
    if (pending.isEmpty && _appendTiles != null && _quiet < appendIdleFrames) return;
    final stale = pending.isNotEmpty ? null : patches.keys.firstOrNull;
    final region = pending.firstOrNull ?? (stale == null ? null : _regionAt(stale));
    if (region == null) return;
    final generation = _generation;
    final recorder = ui.PictureRecorder();
    final canvas = ui.Canvas(recorder)..translate(-region.left, -region.top);
    if (stale == null) {
      super.paint(canvas, committed);
    } else {
      // Outside its patches the old image already holds exactly what a full bake would.
      _paintPatched(canvas, committed, ui.Offset.zero, only: stale);
    }
    final picture = recorder.endRecording();
    final watch = Stopwatch()..start();
    inFlight = true;
    picture.toImage(region.width.ceil(), region.height.ceil()).then((image) {
      if (generation != _generation) return image.dispose();
      tileUs.add(watch.elapsedMicroseconds);
      if (stale == null) {
        regions.add((region.topLeft, image));
        pending.remove(region);
        return;
      }
      final index = regions.indexWhere((old) => old.$1 == region.topLeft);
      regions[index].$2.dispose();
      regions[index] = (region.topLeft, image);
      patches.remove(region.topLeft);
      _findPatchTiles();
    }).whenComplete(() {
      picture.dispose();
      if (generation == _generation) inFlight = false;
    });
  }

  ui.Offset? shift(core.FrameOut frame) {
    if (!useRaster || _committed == null || frame.tiles.length != _baked.length) return null;
    ui.Offset? delta;
    final tolerance = exactPanOnly ? 1 / 1024 : 0.01;
    for (var i = 0; i < _baked.length; i++) {
      final (id, before, _) = _baked[i];
      final now = frame.tiles[i];
      if (now.id != id || now.transform.scale != before.scale) return null;
      final tileDelta = ui.Offset(now.transform.translateX - before.translateX,
        now.transform.translateY - before.translateY);
      delta ??= exactPanOnly
        ? ui.Offset(tileDelta.dx.roundToDouble(), tileDelta.dy.roundToDouble())
        : tileDelta;
      if ((tileDelta - delta).distance > tolerance) return null;
    }
    if (delta == null) return null;
    return ui.Offset(delta.dx.roundToDouble(), delta.dy.roundToDouble());
  }

  @override
  void paintScreen(ui.Canvas canvas, core.FrameOut frame, {
    required double pixelRatio,
    required bool deviceAligned,
    bool selectionChrome = true,
  }) {
    screenFrame = frame;
    paint(canvas, frame, pixelRatio: deviceAligned ? pixelRatio : null);
  }

  @override
  void paint(ui.Canvas canvas, core.FrameOut frame, {bool selectionChrome = true, double? pixelRatio}) {
    final offset = shift(frame);
    if (offset == null) {
      if (preview(frame) case (final scale, final origin)) {
        canvas.save();
        canvas.translate(origin.dx, origin.dy);
        canvas.scale(scale);
        final paint = ui.Paint()..filterQuality = ui.FilterQuality.low;
        for (final (topLeft, image) in regions) {
          canvas.drawImage(image, topLeft, paint);
        }
        return canvas.restore();
      }
      if (deferred.isNotEmpty) throw StateError('Deferred tiles have no source without the cache');
      return super.paint(canvas, frame, selectionChrome: selectionChrome, pixelRatio: pixelRatio);
    }
    _paintPatched(canvas, frame, offset);
    if (pending.isNotEmpty) {
      final unbaked = ui.Path();
      for (final region in pending) {
        unbaked.addRect(region.shift(offset));
      }
      canvas.save();
      canvas.clipPath(unbaked, doAntiAlias: false);
      super.paint(canvas, core.FrameOut(floatingEmbeds: const [],
        pinnedEmbeds: const [],
        tiles: frame.tiles,
        activeMesh: _empty,
        spaceKind: core.SpaceKind.infinite,
        pages: const [],
        activePageIndex: 0,
        pageCount: 0,
      ));
      canvas.restore();
    }
    super.paint(canvas, core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: const [],
      activeMesh: frame.activeMesh,
      activeTransform: frame.activeTransform,
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    ));
  }

  /// Draws region images with their patches cut out, then exact vectors inside
  /// the patches, so each pixel has one source. [only] limits it to one region.
  void _paintPatched(ui.Canvas canvas, core.FrameOut frame, ui.Offset offset, {ui.Offset? only}) {
    for (final (origin, image) in regions) {
      if (only != null && origin != only) continue;
      final cut = _appendTiles == null ? patches[origin] : null;
      if (cut == null) {
        canvas.drawImage(image, origin + offset, ui.Paint());
        continue;
      }
      canvas.save();
      canvas.clipPath(ui.Path.combine(ui.PathOperation.difference,
        _cut([_regionAt(origin)], offset), _cut(cut, offset)), doAntiAlias: false);
      canvas.drawImage(image, origin + offset, ui.Paint());
      canvas.restore();
    }
    final cut = only == null ? patches.values.expand((rects) => rects) : patches[only] ?? const <ui.Rect>[];
    if (cut.isEmpty) return;
    if (_patchTiles.any(deferred.contains)) throw StateError('Patched tiles have no source');
    canvas.save();
    canvas.clipPath(_cut(cut, offset), doAntiAlias: false);
    super.paint(canvas, core.FrameOut(floatingEmbeds: const [],
      pinnedEmbeds: const [],
      activeMesh: _empty,
      tiles: [for (final tile in frame.tiles) if (_patchTiles.contains(tile.id)) tile],
      spaceKind: core.SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    ));
    canvas.restore();
  }

  @override
  void dispose() {
    if (deferred.isNotEmpty) core.deferMeshes(tiles: frb.Uint64List(0));
    deferred.clear();
    _drop();
    super.dispose();
  }

  void _drop() {
    _generation++;
    inFlight = false;
    for (final (_, image) in regions) {
      image.dispose();
    }
    regions.clear();
    pending.clear();
    patches.clear();
    _patchTiles = const {};
    _appendTiles = null;
    tileUs.clear();
    _committed = null;
    _baked = const [];
    _loaded = false;
  }
}

ui.Rect _rect(Float32List b) => ui.Rect.fromLTRB(b[0], b[1], b[2], b[3]);

ui.Offset _origin(Transform t) => ui.Offset(t.translateX, t.translateY);

double _area(ui.Rect rect) => rect.width > 0 && rect.height > 0 ? rect.width * rect.height : 0;

bool _sameInk(ui.Rect a, ui.Rect b) =>
  (a.topLeft - b.topLeft).distance < 0.01 && (a.bottomRight - b.bottomRight).distance < 0.01;

int _hash(Uint8List bytes) =>
  Uint32List.view(bytes.buffer, bytes.offsetInBytes, bytes.length ~/ 4)
    .fold(2166136261, (hash, word) => ((hash ^ word) * 16777619) & 0xffffffff);

final _empty = Mesh(vertices: Float32List(0), indices: Uint32List(0), outlinePoints: Float32List(0), outlineCounts: Uint32List(0));

/// Linux process memory: peak and current RSS, plus i915 DRM buffer totals
/// per client with the PCI device that owns them.
Map<String, Object?> processMemory() {
  int? field(List<String> lines, String key) {
    for (final line in lines) {
      if (line.startsWith('$key:')) return int.tryParse(line.split(RegExp(r'\s+'))[1]);
    }
    return null;
  }
  final status = File('/proc/self/status').readAsLinesSync();
  final drm = <String, (String, int)>{};
  for (final entry in Directory('/proc/self/fdinfo').listSync()) {
    try {
      final lines = File(entry.path).readAsLinesSync();
      final client = lines.where((line) => line.startsWith('drm-client-id:'));
      final device = lines.where((line) => line.startsWith('drm-pdev:'));
      final total = field(lines, 'drm-total-system0');
      if (client.isNotEmpty && device.isNotEmpty && total != null) {
        drm[client.first] = (device.first.split(RegExp(r'\s+'))[1], total);
      }
    } on FileSystemException {
      continue;
    }
  }
  return {
    'vm_hwm_kib': field(status, 'VmHWM'),
    'vm_rss_kib': field(status, 'VmRSS'),
    'drm_devices': drm.values.map((entry) => entry.$1).toSet().toList(),
    'drm_total_system_kib': drm.values.fold<int>(0, (sum, entry) => sum + entry.$2),
  };
}

/// Pixel comparison of two same-size RGBA renders, split into pixels on a
/// region seam (the two rows or columns either side of a grid edge) and the rest.
Map<String, Object?> compareRenders(ByteData exact, ByteData cached, int width,
    ui.Offset gridOrigin) {
  var differing = 0, over32 = 0, maxDiff = 0, seamPixels = 0, seamDiffering = 0;
  var exactInk = 0, cachedInk = 0, missingInk = 0, diffSum = 0;
  bool onSeam(int position, double origin) {
    final inRegion = (position - origin).floor() % regionSize;
    return inRegion == 0 || inRegion == regionSize - 1;
  }
  for (var y = 0; y < exact.lengthInBytes ~/ 4 ~/ width; y++) {
    final seamRow = onSeam(y, gridOrigin.dy);
    for (var x = 0; x < width; x++) {
      final at = (y * width + x) * 4;
      var diff = 0;
      for (var channel = 0; channel < 4; channel++) {
        final delta = (exact.getUint8(at + channel) - cached.getUint8(at + channel)).abs();
        if (delta > diff) diff = delta;
      }
      if (exact.getUint8(at + 3) > 0) exactInk++;
      if (cached.getUint8(at + 3) > 0) cachedInk++;
      if (exact.getUint8(at + 3) > 32 && cached.getUint8(at + 3) == 0) missingInk++;
      diffSum += diff;
      final seam = seamRow || onSeam(x, gridOrigin.dx);
      if (seam) seamPixels++;
      if (diff == 0) continue;
      differing++;
      if (diff > 32) over32++;
      if (diff > maxDiff) maxDiff = diff;
      if (seam) seamDiffering++;
    }
  }
  return {
    'pixels': exact.lengthInBytes ~/ 4,
    'differing_pixels': differing,
    'differing_over_32': over32,
    'max_channel_diff': maxDiff,
    'mean_channel_diff': diffSum / (exact.lengthInBytes ~/ 4),
    'missing_ink_pixels': missingInk,
    'seam_pixels': seamPixels,
    'seam_differing_pixels': seamDiffering,
    'exact_ink_pixels': exactInk,
    'cached_ink_pixels': cachedInk,
  };
}
