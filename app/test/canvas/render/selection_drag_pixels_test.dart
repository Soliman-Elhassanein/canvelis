import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart' show darkPaper, emptyMesh, lightPaper, mark, rectMesh;
import '../../support/pictures.dart' show pngOf;
import '../../support/render_frames.dart' show f32, page, paged, pinned;

const _vp = ui.Size(200, 160);
const _gridPaper = core.PaperSpecOut(
  pattern: core.PaperPattern.grid, paperColor: 0xfffaf6eb, basePattern: core.PaperPattern.grid,
  spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: 0xffc8d2e0, imageCoverFit: false,
);
const _gridPat = InfinitePatternFrame(coarseSpacingPx: 32, fineSpacingPx: 8, fineAlpha: 0.4, phaseXPx: 0, phaseYPx: 0);
ui.Rect _r(double l, double t, double r, double b) => ui.Rect.fromLTRB(l, t, r, b);
String _hex(int c) => '0x${c.toUnsigned(32).toRadixString(16).padLeft(8, '0')}';

class _Rival implements PictureHolder {
  _Rival(this._bytes);
  int _bytes;
  @override
  int get bytes => _bytes;
  @override
  void letGo(Kept rank, int bytes) => _bytes = rank == Kept.shown ? _bytes : (_bytes - bytes).clamp(0, _bytes);
}

Mesh _rects(List<(double, double, double, double)> rs) => Mesh(
  vertices: Float32List(0), indices: Uint32List(0),
  outlinePoints: f32([for (final (l, t, r, b) in rs) ...[l, t, r, t, r, b, l, b]]),
  outlineCounts: Uint32List.fromList(List.filled(rs.length, 4)),
);

StyleRun _run(int color, {bool hl = false, int start = 0, int count = 1, int pts = 0, List<double> bounds = const []}) =>
    StyleRun(color: color, isHighlighter: hl, indexStart: 0, indexCount: 0, outlineStart: start,
      outlineCount: count, outlinePointStart: pts, bounds: f32(bounds));

VisibleTile _tile(int id, {Mesh? mesh, List<StyleRun>? styles, double x = 0, double y = 0,
    double s = 1, List<double> b = const [0, 0, 0, 0], int base = 1}) =>
    VisibleTile(id: BigInt.from(id), transform: Transform(scale: s, translateX: x, translateY: y),
      changedMesh: mesh, changedStyles: styles, bounds: f32(b), base: BigInt.from(base));

VisibleTile _box(int id, ui.Rect r, {int? color, bool hl = false, double x = 0, double y = 0, double s = 1, int base = 1}) =>
    _tile(id, mesh: color == null ? null : rectMesh(r.left, r.top, r.right, r.bottom),
      styles: color == null ? null : [_run(color, hl: hl, bounds: hl ? [r.left, r.top, r.right, r.bottom] : const [])],
      x: x, y: y, s: s, b: [r.left * s + x, r.top * s + y, r.right * s + x, r.bottom * s + y], base: base);

core.SelectionOut _sel(ui.Rect box, (double, double) pivot, {Mesh? mesh, List<StyleRun>? styles,
    List<VisibleTile>? lifted, double dx = 0, double dy = 0, double s = 1, double a = 0,
    List<double> outline = const [], int? paper}) {
  final (px, py) = pivot;
  return core.SelectionOut(
    outline: f32(outline), mesh: mesh, styles: styles, lifted: lifted, pivot: f32([px, py]), scale: s, angle: a,
    bounds: f32([px + dx + s * (box.left - px), py + dy + s * (box.top - py),
      px + dx + s * (box.right - px), py + dy + s * (box.bottom - py)]),
    moved: f32([dx, dy]), hasEmbed: false, hasInk: true, paperColor: paper,
  );
}

core.FrameOut _inf(List<VisibleTile> tiles, {List<core.EmbedFrame> embeds = const [], core.SelectionOut? sel,
    core.PaperSpecOut? paper, InfinitePatternFrame? pat, core.InkMark? mark, int? view, core.ChangedInk? ch}) =>
    core.FrameOut(changed: ch, mark: mark, viewRevision: view, pinnedEmbeds: embeds, floatingEmbeds: const [],
      tiles: tiles, activeMesh: emptyMesh(), selection: sel, spaceKind: core.SpaceKind.infinite,
      infinitePaper: paper ?? lightPaper, infinitePattern: pat, pages: const [], activePageIndex: 0, pageCount: 0);

Future<Uint8List> _png(int argb) => pngOf(24, 24, (c) => c.drawColor(ui.Color(argb), ui.BlendMode.src));

Future<void> _waitDecoded(EmbedImages embeds, List<int> ids) async {
  for (final id in ids) {
    for (var i = 0; embeds.lookup(id, 24, 1) == null; i++) {
      if (i > 500) fail('Timed out waiting for asset $id');
      await Future<void>.delayed(const Duration(milliseconds: 2));
    }
  }
}

Future<Uint8List> _raster(FlutterPresenter p, core.FrameOut f, ui.Size vp,
    {double ratio = 1, bool aligned = true, bool chrome = false, bool paint = false}) async {
  final rec = ui.PictureRecorder(), c = ui.Canvas(rec)..scale(ratio);
  paint ? p.paint(c, f, selectionChrome: chrome, pixelRatio: ratio)
      : p.paintScreen(c, f, pixelRatio: ratio, deviceAligned: aligned, selectionChrome: chrome);
  final pic = rec.endRecording(), img = await pic.toImage((vp.width * ratio).round(), (vp.height * ratio).round());
  final bytes = Uint8List.fromList((await img.toByteData(format: ui.ImageByteFormat.rawRgba))!.buffer.asUint8List());
  img.dispose();
  pic.dispose();
  return bytes;
}

int _argb(Uint8List b, int w, int x, int y) {
  final i = (y * w + x) * 4;
  return (b[i + 3] << 24) | (b[i] << 16) | (b[i + 1] << 8) | b[i + 2];
}

int _scan(int w, int h, ui.Rect? rect, double ratio, bool Function(int i) hit) {
  final (x0, y0, x1, y1) = rect == null ? (0, 0, w, h) : (
    (rect.left * ratio).floor().clamp(0, w), (rect.top * ratio).floor().clamp(0, h),
    (rect.right * ratio).ceil().clamp(0, w), (rect.bottom * ratio).ceil().clamp(0, h),
  );
  var n = 0;
  for (var y = y0; y < y1; y++) {
    for (var x = x0; x < x1; x++) {
      if (hit((y * w + x) * 4)) n++;
    }
  }
  return n;
}

int _nonBase(Uint8List b, int w, int base, {ui.Rect? rect, double ratio = 1}) {
  final (br, bg, bb, ba) = ((base >> 16) & 0xff, (base >> 8) & 0xff, base & 0xff, (base >> 24) & 0xff);
  return _scan(w, b.length ~/ (w * 4), rect, ratio, (i) => b[i] != br || b[i + 1] != bg || b[i + 2] != bb || b[i + 3] != ba);
}

int _diffs(Uint8List a, Uint8List b, {int? w, ui.Rect? rect, double ratio = 1}) {
  expect(a.length, b.length);
  final width = w ?? a.length ~/ 4;
  return _scan(width, a.length ~/ (width * 4), rect, ratio,
    (i) => a[i] != b[i] || a[i + 1] != b[i + 1] || a[i + 2] != b[i + 2] || a[i + 3] != b[i + 3]);
}

void _eq(Uint8List actual, Uint8List expected, int w, String step) {
  expect(actual.length, expected.length, reason: '$step: byte length');
  var n = 0, fx = -1, fy = -1;
  for (var i = 0; i < actual.length; i += 4) {
    if (actual[i] != expected[i] || actual[i + 1] != expected[i + 1] ||
        actual[i + 2] != expected[i + 2] || actual[i + 3] != expected[i + 3]) {
      if (n++ == 0) (fx, fy) = ((i ~/ 4) % w, (i ~/ 4) ~/ w);
    }
  }
  if (n > 0) {
    fail('$step: $n mismatches; first ($fx, $fy) actual=${_hex(_argb(actual, w, fx, fy))} '
      'expected=${_hex(_argb(expected, w, fx, fy))}');
  }
}

class _Harness {
  _Harness({EmbedImages? embeds, this.freshEmbeds, HighlighterOverlap overlap = HighlighterOverlap.blend})
      : reused = FlutterPresenter(embeds: embeds)..viewport = _vp..overlap = overlap;
  final FlutterPresenter reused;
  final EmbedImages? freshEmbeds;
  final _ink = <BigInt, (Mesh, List<StyleRun>?)>{};
  (Mesh, List<StyleRun>?)? _float;
  List<VisibleTile>? _lifted;

  void observe(core.FrameOut f) {
    for (final t in [...f.tiles, for (final p in f.pages) ...p.tiles]) {
      if (t.changedMesh case final m?) _ink[t.id] = (m, t.changedStyles);
    }
    final s = f.selection;
    if (s == null || s.pivot.isEmpty || !s.hasInk) {
      _float = null;
      _lifted = null;
    } else if (s.mesh case final m?) {
      _float = (m, s.styles);
      _lifted = null;
    } else if (s.lifted case final l?) {
      _float = null;
      _lifted = List.of(l);
    }
  }

  VisibleTile _hyd(VisibleTile t) => VisibleTile(
    id: t.id, transform: t.transform, changedMesh: _ink[t.id]?.$1 ?? t.changedMesh,
    changedStyles: _ink[t.id]?.$2 ?? t.changedStyles, bounds: t.bounds,
    contentGeneration: t.contentGeneration, clonedFrom: t.clonedFrom, base: t.base,
  );

  core.FrameOut _copy(core.FrameOut f, List<VisibleTile> tiles, List<core.PageFrameOut> pages, core.SelectionOut? sel) =>
      core.FrameOut(mark: f.mark, presentationEpoch: f.presentationEpoch, viewRevision: f.viewRevision, rested: f.rested,
        pinnedEmbeds: f.pinnedEmbeds, floatingEmbeds: f.floatingEmbeds, tiles: tiles, activeMesh: f.activeMesh,
        activeStyle: f.activeStyle, activeTransform: f.activeTransform, activeTip: f.activeTip, activeLast: f.activeLast,
        selection: sel, spaceKind: f.spaceKind, infinitePaper: f.infinitePaper, infinitePattern: f.infinitePattern,
        pages: pages, activePageIndex: f.activePageIndex, pageCount: f.pageCount, lastPageBottomY: f.lastPageBottomY);

  Future<Uint8List> _fresh(core.FrameOut f, ui.Size vp, double ratio, bool aligned, bool chrome, bool paint) async {
    final fresh = FlutterPresenter(embeds: freshEmbeds)
      ..viewport = vp..overlap = reused.overlap..pixelRatio = ratio..deskColor = reused.deskColor;
    try {
      final tiles = [for (final t in f.tiles) _hyd(t)];
      final pages = [for (final p in f.pages) core.PageFrameOut(pinnedEmbeds: p.pinnedEmbeds, pageId: p.pageId,
        pageNumber: p.pageNumber, rectScreen: p.rectScreen, paper: p.paper, tiles: [for (final t in p.tiles) _hyd(t)],
        activeMesh: p.activeMesh, activeStyle: p.activeStyle, activeTransform: p.activeTransform,
        selection: p.selection, hasOverflow: p.hasOverflow)];
      final s = f.selection;
      core.SelectionOut? hs = s;
      if (_lifted != null && s != null && s.pivot.length == 2 && s.hasInk) {
        final lifted = _lifted!, ids = {for (final t in tiles) t.id};
        fresh.update(_copy(f, [...tiles, for (final t in lifted) if (!ids.contains(t.id)) _hyd(t)], pages, null));
        final refs = [for (final t in lifted) VisibleTile(
          id: t.id, transform: t.transform, bounds: t.bounds, contentGeneration: t.contentGeneration, base: t.base)];
        hs = core.SelectionOut(outline: s.outline, bounds: s.bounds, lifted: refs, pivot: s.pivot, scale: s.scale,
          angle: s.angle, moved: s.moved, hasEmbed: s.hasEmbed, hasInk: true, stretch: s.stretch, paperColor: s.paperColor);
      } else if (s != null && s.pivot.isNotEmpty && s.hasInk && s.mesh == null && _float != null) {
        hs = core.SelectionOut(outline: s.outline, bounds: s.bounds, mesh: _float!.$1, styles: _float!.$2, pivot: s.pivot,
          scale: s.scale, angle: s.angle, moved: s.moved, hasEmbed: s.hasEmbed, hasInk: true,
          stretch: s.stretch, paperColor: s.paperColor);
      }
      final target = _copy(f, tiles, pages, hs);
      fresh.update(target);
      return await _raster(fresh, target, vp, ratio: ratio, aligned: aligned, chrome: chrome, paint: paint);
    } finally {
      fresh.dispose();
    }
  }

  Future<Uint8List> check(core.FrameOut f, String step, List<ui.Rect> regions,
      {ui.Size vp = _vp, double ratio = 1, bool aligned = true, bool chrome = false, bool paint = false,
      int? paper, void Function(Uint8List, Uint8List)? probe}) async {
    observe(f);
    reused..viewport = vp..pixelRatio = ratio..update(f);
    final actual = await _raster(reused, f, vp, ratio: ratio, aligned: aligned, chrome: chrome, paint: paint);
    final expected = await _fresh(f, vp, ratio, aligned, chrome, paint);
    final w = (vp.width * ratio).round(), bg = paper ?? f.infinitePaper?.paperColor ?? lightPaper.paperColor;
    for (final (tag, buf) in [('fresh', expected), ('reused', actual)]) {
      expect(_nonBase(buf, w, bg), greaterThan(0), reason: '$step ($tag): non-paper');
      for (final rect in regions) {
        expect(_nonBase(buf, w, bg, rect: rect, ratio: ratio), greaterThan(0), reason: '$step ($tag): missing ink in $rect');
      }
    }
    probe?.call(actual, expected);
    _eq(actual, expected, w, step);
    return actual;
  }
}

core.FrameOut _tick(RustEngine e) => e.frame(_vp.width, _vp.height, 8333);
(double, double) _center(Float32List b) => ((b[0] + b[2]) / 2, (b[1] + b[3]) / 2);
void _reset() {
  core.newCanvas();
  core.setSmoothing(strength: 0);
  core.setPrediction(on_: false);
  core.setPenKind(ballpoint: false, dashed: false);
}
void _gesture(int id, List<(double, double)> pts, {bool up = true}) {
  final p = BigInt.from(id), t0 = id * 100000;
  core.pointerDown(id: p, x: pts.first.$1, y: pts.first.$2, tUs: BigInt.from(t0));
  for (var i = 1; i < pts.length; i++) {
    core.pointerMove(id: p, x: pts[i].$1, y: pts[i].$2, tUs: BigInt.from(t0 + i * 4000));
  }
  if (up) core.pointerUp(id: p, tUs: BigInt.from(t0 + pts.length * 4000));
}
void _stroke(int id, core.Tool tool, int color, double width, List<(double, double)> pts) {
  core.setTool(tool: tool);
  tool == core.Tool.draw ? core.setPenStyle(color: color, widthPx: width) : core.setHighlighterStyle(color: color, widthPx: width);
  _gesture(id, pts);
}
void _selectRect(int id, double x0, double y0, double x1, double y1) {
  core.setTool(tool: core.Tool.select);
  core.setSelectMode(mode: core.SelectMode.rectangle);
  _gesture(id, [(x0, y0), (x1, y1)]);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('repeated RustEngine selection drags match fresh presenter across commit, cancel, and re-grab', () async {
    _reset();
    final engine = RustEngine(), h = _Harness();
    addTearDown(h.reused.dispose);
    h.observe(_tick(engine));
    _stroke(1, core.Tool.draw, 0xff1565c0, 8, const [(18, 24), (18, 76), (18, 128)]);
    _stroke(2, core.Tool.highlight, 0xff40c060, 18, const [(24, 96), (100, 96), (178, 96)]);
    _stroke(3, core.Tool.draw, 0xffc62828, 8, const [(52, 34), (72, 52), (94, 68)]);
    _stroke(4, core.Tool.highlight, 0xfff5c518, 16, const [(48, 52), (74, 52), (98, 52)]);
    final drawn = _tick(engine);
    h.reused.update(drawn);
    h.observe(drawn);
    _selectRect(10, 40, 22, 108, 78);
    expect(core.selectionCount(), greaterThanOrEqualTo(2));
    final blue = _r(10, 18, 26, 134), green = _r(20, 84, 182, 108), tgt = _r(42, 26, 104, 72);
    var f = _tick(engine);
    final before1 = await h.check(f, 'before 1', [blue, green, tgt]);
    Future<void> drag(int id, (double, double) start, List<(double, double)> steps,
        ui.Rect Function(double, double) moved, Uint8List prev, String name, {bool pull = false}) async {
      final p = BigInt.from(id), t0 = id * 100000;
      pull ? core.startPull(id: p, x: start.$1, y: start.$2, corner: core.Corner.shape)
          : core.pointerDown(id: p, x: start.$1, y: start.$2, tUs: BigInt.from(t0));
      for (final (i, (dx, dy)) in steps.indexed) {
        core.pointerMove(id: p, x: start.$1 + dx, y: start.$2 + dy, tUs: BigInt.from(t0 + 4000 + i * 4000));
        f = _tick(engine);
        expect(f.selection!.pivot.length, 2);
        if (pull) expect(f.selection!.stretch, isNotNull);
        final cur = await h.check(f, '$name $i', [blue, green, moved(dx, dy)]);
        expect(_diffs(cur, prev), greaterThan(0), reason: '$name $i');
        prev = cur;
      }
    }
    final tgt1 = tgt.shift(const ui.Offset(44, 34));
    await drag(11, _center(f.selection!.bounds), const [(12, 8), (24, 18), (34, 28), (44, 34)],
      (dx, dy) => tgt.shift(ui.Offset(dx, dy)), before1, 'drag 1');
    core.pointerUp(id: BigInt.from(11), tUs: BigInt.from(1130000));
    await h.check(_tick(engine), 'drag 1 commit', [blue, green, tgt1]);
    f = _tick(engine);
    final commit1 = await h.check(f, 'drag 1 settled', [blue, green, tgt1]);
    expect(_diffs(commit1, before1), greaterThan(0));
    await drag(12, _center(f.selection!.bounds), const [(-18, -16), (-32, -26), (-44, -34)],
      (dx, dy) => tgt.shift(ui.Offset(44 + dx, 34 + dy)), commit1, 'drag 2');
    core.cancelStroke();
    await h.check(_tick(engine), 'drag 2 cancel', [blue, green, tgt1]);
    f = _tick(engine);
    final cancel2 = await h.check(f, 'drag 2 settled', [blue, green, tgt1]);
    _eq(cancel2, commit1, _vp.width.round(), 'drag 2 cancel matches commit 1');
    final b3 = f.selection!.bounds, rs = _r(86, 60, 186, 132);
    await drag(13, (b3[2], b3[3]), const [(18, 14), (30, 20), (38, 26)],
      (dx, dy) => _r(86, 60, 148 + dx, 106 + dy), cancel2, 'drag 3', pull: true);
    core.pointerUp(id: BigInt.from(13), tUs: BigInt.from(1330000));
    await h.check(_tick(engine), 'drag 3 commit', [blue, green, rs]);
    expect(_diffs(await h.check(_tick(engine), 'drag 3 settled', [blue, green, rs]), commit1), greaterThan(0));
  });

  test('repeated synthetic drags with lifted tiles, floating mesh, chrome toggles, paint modes, and pages match fresh presenter', () async {
    final h = _Harness();
    addTearDown(h.reused.dispose);
    final (r1, r2, r3, r2c) = (_r(10, 10, 42, 42), _r(55, 25, 85, 55), _r(110, 30, 145, 65), _r(91, 53, 121, 83));
    final (t1, t3, t2c2, t2c3) = (_box(1, r1), _box(3, r3), _box(2, r2, x: 36, y: 28, base: 2), _box(2, r2, x: 36, y: 28, base: 3));
    for (final (name, f, regs, paint, aligned, chrome) in [
      ('seed', _inf([_box(1, r1, color: 0xff1565c0), _box(2, r2, color: 0xffc62828), _box(3, r3, color: 0xff2e7d32)]), [r1, r2, r3], false, true, false),
      ('lift 2', _inf([t1, t3], sel: _sel(r2, (70, 40), lifted: [_box(2, r2)], outline: [50, 20, 90, 20, 90, 60, 50, 60])), [r1, r2, r3], false, true, true),
      for (final (i, (dx, dy, p, al, ch, out)) in const [
        (12.0, 8.0, false, true, true, [60.0, 28.0, 105.0, 28.0, 105.0, 68.0, 60.0, 68.0]),
        (24.0, 18.0, true, false, true, [72.0, 38.0, 117.0, 38.0, 117.0, 78.0, 72.0, 78.0]),
        (36.0, 28.0, false, false, false, <double>[]),
      ].indexed) ('drag $i', _inf([t1, t3], sel: _sel(r2, (70, 40), dx: dx, dy: dy, outline: out)), [r1, r2.shift(ui.Offset(dx, dy)), r3], p, al, ch),
      ('commit 2', _inf([t1, _box(2, r2, color: 0xffc62828, x: 36, y: 28, base: 2), t3]), [r1, r2c, r3], false, true, false),
      ('relift 2', _inf([t1, t3], sel: _sel(r2c, (106, 68), lifted: [t2c2])), [r1, r2c, r3], false, true, false),
      for (final (i, (dx, dy)) in const [(-20.0, -10.0), (-60.0, 20.0)].indexed)
        ('relift $i', _inf([t1, t3], sel: _sel(r2c, (106, 68), dx: dx, dy: dy)), [r1, r2c.shift(ui.Offset(dx, dy)), r3], false, true, false),
      ('cancel 2', _inf([t1, _box(2, r2, color: 0xffc62828, x: 36, y: 28, base: 3), t3]), [r1, r2c, r3], false, true, false),
      ('lift 3', _inf([t1, t2c3], sel: _sel(r3, (127.5, 47.5), lifted: [t3])), [r1, r2c, r3], false, true, false),
      for (final (i, (dx, dy)) in const [(-90.0, -5.0), (-15.0, 28.0)].indexed)
        ('overlap $i', _inf([t1, t2c3], sel: _sel(r3, (127.5, 47.5), dx: dx, dy: dy)), [r1, r2c, r3.shift(ui.Offset(dx, dy))], false, true, false),
    ]) {
      final bytes = await h.check(f, name, regs, paint: paint, aligned: aligned, chrome: chrome);
      if (name == 'cancel 2') expect(_argb(bytes, _vp.width.round(), 46, 88), lightPaper.paperColor);
    }
    final ph = _Harness();
    addTearDown(ph.reused.dispose);
    final (pb, fm, fs) = (_r(24, 24, 62, 62), rectMesh(-12, -12, 12, 12), [_run(0xffad1457)]);
    for (final (i, (dx, dy)) in const [(0.0, 0.0), (18.0, 12.0), (36.0, 24.0)].indexed) {
      final sel = _sel(_r(78, 58, 102, 82), (90, 70), mesh: i == 0 ? fm : null, styles: i == 0 ? fs : null,
        dx: dx, dy: dy, paper: lightPaper.paperColor);
      final bytes = await ph.check(paged([page(1, [12, 12, 188, 148], [_box(10, pb, color: i == 0 ? 0xff0277bd : null)])], selection: sel),
        'paged $i', [_r(0, 0, 8, 8), pb, _r(78 + dx, 58 + dy, 102 + dx, 82 + dy)]);
      expect(_argb(bytes, _vp.width.round(), 4, 4), ph.reused.deskColor.toARGB32());
    }
  });

  test('translucent strokes and overlapping highlighters match fresh presenter across blend modes, paper tones, and mid-drag style flips', () async {
    final (rB, rY, rG, rM, fBox) = (_r(16, 20, 44, 130), _r(48, 20, 128, 70), _r(90, 50, 165, 100), _r(130, 20, 175, 65), _r(22, 35, 120, 113));
    final bgFull = [
      _box(1, rB, color: 0xff1565c0), _box(2, rY, color: 0xfff5c518, hl: true),
      _box(3, rG, color: 0xff40c060, hl: true), _box(4, rM, color: 0x80d81b60),
    ];
    final bgRefs = [_box(1, rB), _box(2, rY), _box(3, rG), _box(4, rM)], bgRegs = [rB, rY, rG, rM];
    final fm = _rects([(-38, -10, -8, 25), (-14, -40, 32, -8), (24, -32, 60, 38)]);
    final fs = [
      _run(0x800288d1, bounds: [-38, -10, -8, 25]),
      _run(0xfff5c518, hl: true, start: 1, pts: 8, bounds: [-14, -40, 32, -8]),
      _run(0xffec407a, hl: true, start: 2, pts: 16, bounds: [24, -32, 60, 38]),
    ];
    final w = _vp.width.round();
    for (final mode in HighlighterOverlap.values) {
      for (final paper in [lightPaper, darkPaper]) {
        final h = _Harness(overlap: mode), tag = '${mode.name} ${_hex(paper.paperColor)}';
        await h.check(_inf(bgFull, paper: paper, sel: _sel(fBox, (60, 75), mesh: fm, styles: fs)),
          '$tag home', [...bgRegs, _r(22, 65, 52, 100), _r(84, 43, 120, 113)], probe: (b, _) {
          final (bg, ys, gs, yg, cs, ps, py) = (_argb(b, w, 185, 145), _argb(b, w, 60, 26), _argb(b, w, 140, 88),
            _argb(b, w, 124, 60), _argb(b, w, 46, 88), _argb(b, w, 100, 108), _argb(b, w, 96, 46));
          expect(bg, paper.paperColor);
          for (final v in [ys, gs, cs, ps]) {
            expect(v, isNot(paper.paperColor));
          }
          expect(yg, allOf(isNot(paper.paperColor), isNot(ys), isNot(gs)));
          expect(py, allOf(isNot(paper.paperColor), isNot(ys), isNot(ps)));
        });
        for (final (i, (dx, dy, a, s)) in const [(14.0, -6.0, 0.0, 1.0), (34.0, 12.0, 0.0, 1.0), (20.0, -4.0, 0.35, 1.15)].indexed) {
          await h.check(_inf(bgRefs, paper: paper, sel: _sel(fBox, (60, 75), dx: dx, dy: dy, a: a, s: s)), '$tag move $i', bgRegs);
        }
        h.reused.dispose();
      }
    }
    final fh = _Harness(overlap: HighlighterOverlap.blend);
    addTearDown(fh.reused.dispose);
    var last = await fh.check(_inf(bgFull, sel: _sel(fBox, (60, 75), mesh: fm, styles: fs)), 'flip 0', [_r(118, 55, 128, 66), _r(88, 100, 115, 112)]);
    for (final (mode, paper, pat, dx, dy, name) in [
      (HighlighterOverlap.darken, lightPaper, null, 4.0, 2.0, 'flip darken'),
      (HighlighterOverlap.blend, lightPaper, null, 8.0, 4.0, 'flip blend'),
      (HighlighterOverlap.blend, darkPaper, null, 12.0, 6.0, 'flip dark'),
      (HighlighterOverlap.blend, _gridPaper, _gridPat, 16.0, 8.0, 'flip grid'),
    ]) {
      fh.reused.overlap = mode;
      final cur = await fh.check(_inf(bgRefs, paper: paper, pat: pat, sel: _sel(fBox, (60, 75), dx: dx, dy: dy)), name, [rY, rG]);
      expect(_diffs(cur, last), greaterThan(0), reason: name);
      last = cur;
    }
    final lh = _Harness(overlap: HighlighterOverlap.darken);
    addTearDown(lh.reused.dispose);
    final (rH, rHc, yRef) = (_r(50, 40, 100, 80), _r(74, 54, 124, 94), _box(2, rY));
    for (final (name, frame, regs) in [
      ('hl seed', _inf([bgFull[1], _box(20, rH, color: 0xfff5c518, hl: true)]), [rH]),
      ('hl home', _inf([yRef], sel: _sel(rH, (75, 60), lifted: [_box(20, rH)])), [rH]),
      ('hl shift', _inf([yRef], sel: _sel(rH, (75, 60), dx: 24, dy: 14)), [rY, rHc]),
      ('hl commit', _inf([yRef, _box(20, rH, color: 0xfff5c518, hl: true, x: 24, y: 14, base: 2)]), [rHc]),
      ('hl relift', _inf([yRef], sel: _sel(rHc, (99, 74), lifted: [_box(20, rH, x: 24, y: 14, base: 2)])), [rHc]),
      ('hl cancel', _inf([yRef, _box(20, rH, color: 0xfff5c518, hl: true, x: 24, y: 14, base: 3)]), [rHc]),
    ]) {
      await lh.check(frame, name, regs);
    }
  });

  test('unrelated pixel edits mid-drag invalidate cached background and match fresh presenter', () async {
    final h = _Harness();
    addTearDown(h.reused.dispose);
    final w = _vp.width.round(), m0 = mark(1, 0, 0), fm = rectMesh(-12, -12, 12, 12), fs = [_run(0xff2e7d32)];
    final (r1, r2, r3, cR, fR) = (_r(20, 20, 60, 60), _r(120, 100, 160, 140), _r(165, 16, 188, 42), _r(4, 4, 8, 8), _r(78, 58, 102, 82));
    final (t1, t1b, t2) = (_box(1, r1), _box(1, _r(4, 4, 60, 60), base: 2), _box(2, r2));
    await h.check(
      _inf([_box(1, r1, color: 0xff1565c0), _box(2, r2, color: 0xffc62828)], mark: m0, view: 1,
        sel: _sel(fR, (90, 70), mesh: fm, styles: fs)),
      'warm 0', [r1, r2, fR],
    );
    var prev = await h.check(_inf([t1, t2], mark: m0, view: 1, sel: _sel(fR, (90, 70), dx: 10, dy: 4)), 'warm 1', [r1, r2, fR.shift(const ui.Offset(10, 4))]);
    for (final (name, tiles, dx, dy, ch, regs, diffR, cleared) in [
      ('corner add', [_tile(1, mesh: _rects([(20, 20, 60, 60), (4, 4, 8, 8)]),
          styles: [_run(0xff1565c0, count: 2)], b: [4, 4, 60, 60], base: 2), t2],
        14.0, 6.0, const core.ChangedInk(left: 4, top: 4, right: 8, bottom: 8, onlyAdded: true),
        [cR], _r(2, 2, 10, 10), null),
      ('corner follow', [t1b, t2], 18.0, 8.0, null, [cR], null, null),
      ('recolor', [t1b, _box(2, r2, color: 0xff6a1b9a)], 20.0, 10.0, null, [r2], r2, null),
      ('recolor follow', [t1b, t2], 24.0, 12.0, null, [r2], null, null),
      ('add t3', [t1b, t2, _box(3, r3, color: 0xffef6c00)], 26.0, 14.0, null, [r3], r3, null),
      ('drop t3', [t1b, t2], 28.0, 16.0, null, [r1], r3, r3),
    ]) {
      final before = prev;
      prev = await h.check(_inf(tiles, mark: m0, view: 1, ch: ch, sel: _sel(fR, (90, 70), dx: dx, dy: dy)), name, regs, probe: (b, _) {
        if (diffR != null) expect(_diffs(b, before, w: w, rect: diffR), greaterThan(0), reason: name);
        if (cleared != null) expect(_nonBase(b, w, lightPaper.paperColor, rect: cleared), 0, reason: name);
      });
    }
    final assets = {1: await _png(0xff00acc1), 2: await _png(0xffffb300)};
    final re = EmbedImages((id) => assets[id]), fe = EmbedImages((id) => assets[id]), eh = _Harness(embeds: re, freshEmbeds: fe);
    addTearDown(() { eh.reused.dispose(); re.dispose(); fe.dispose(); });
    prev = await eh.check(_inf([_box(1, r1, color: 0xff1565c0)], mark: m0, view: 1, sel: _sel(fR, (90, 70), mesh: fm, styles: fs)), 'embed base', [r1]);
    await _waitDecoded(re, const [1, 2]);
    await _waitDecoded(fe, const [1, 2]);
    final (eTop, eBot) = (_r(150, 50, 174, 74), _r(150, 110, 174, 134));
    for (final (name, embeds, dx, dy, regs, chR, cleared) in [
      ('embed appear', [pinned(1, 1, [150, 50, 24, 24])], 4.0, 2.0, [eTop], [eTop], null),
      ('embed swap', [pinned(1, 2, [150, 50, 24, 24])], 8.0, 4.0, [eTop], [eTop], null),
      ('embed move', [pinned(1, 2, [150, 110, 24, 24])], 12.0, 6.0, [eBot], [eTop, eBot], null),
      ('embed drop', const <core.EmbedFrame>[], 16.0, 8.0, [r1], [eBot], eBot),
    ]) {
      final before = prev;
      prev = await eh.check(_inf([t1], embeds: embeds, mark: m0, view: 1, sel: _sel(fR, (90, 70), dx: dx, dy: dy)), name, regs, probe: (b, _) {
        for (final cr in chR) {
          expect(_diffs(b, before, w: w, rect: cr), greaterThan(0), reason: '$name $cr');
        }
        if (cleared != null) expect(_nonBase(b, w, lightPaper.paperColor, rect: cleared), 0);
      });
    }
    _reset();
    final engine = RustEngine(), rh = _Harness();
    addTearDown(rh.reused.dispose);
    rh.observe(_tick(engine));
    _stroke(21, core.Tool.draw, 0xff1565c0, 8, const [(55, 45), (95, 75)]);
    final drawn = _tick(engine);
    rh.reused.update(drawn);
    rh.observe(drawn);
    _selectRect(22, 40, 30, 110, 90);
    final (x1, y1) = _center(_tick(engine).selection!.bounds);
    _gesture(23, [(x1, y1), (x1 + 14, y1 + 10)]);
    final beforeRust = await rh.check(_tick(engine), 'rust edit before', [_r(60, 45, 118, 95)]);
    _stroke(24, core.Tool.draw, 0xffef6c00, 10, const [(150, 20), (185, 45)]);
    final un = _r(140, 12, 194, 54);
    expect(_diffs(await rh.check(_tick(engine), 'rust edit after', [un]), beforeRust, w: w, rect: un), greaterThan(0));
    _selectRect(25, 55, 40, 125, 105);
    final (x2, y2) = _center(_tick(engine).selection!.bounds);
    _gesture(26, [(x2, y2), (x2 + 20, y2 + 12)], up: false);
    await rh.check(_tick(engine), 'rust edit drag 2', [un, _r(75, 55, 145, 115)]);
    core.cancelStroke();
  });

  test('pan, camera scale, pixel ratio, viewport resize, and selection scale during drag match fresh presenter', () async {
    final h = _Harness();
    addTearDown(h.reused.dispose);
    final (r1, rE, fR) = (_r(20, 20, 60, 60), _r(208, 24, 232, 56), _r(85, 65, 115, 95));
    final (fm, fs, refs) = (rectMesh(-15, -15, 15, 15), [_run(0xffc62828)], [_box(1, r1), _box(2, rE)]);
    final base = await h.check(_inf([_box(1, r1, color: 0xff1565c0), _box(2, rE, color: 0xffef6c00)],
      mark: mark(1, 0, 0), view: 1, sel: _sel(fR, (100, 80), mesh: fm, styles: fs)), 'tx base', [r1, fR]);
    final ip = await h.check(_inf([_box(1, r1, x: 14, y: -10), _box(2, rE, x: 14, y: -10)],
      mark: mark(1, 14, -10), view: 2, sel: _sel(fR.shift(const ui.Offset(14, -10)), (114, 70))),
      'int pan', [r1.shift(const ui.Offset(14, -10)), fR.shift(const ui.Offset(14, -10))]);
    expect(_diffs(ip, base), greaterThan(0));
    var prev = await h.check(_inf([_box(1, r1, x: 17.5, y: -6.25), _box(2, rE, x: 17.5, y: -6.25)],
      sel: _sel(fR.shift(const ui.Offset(17.5, -6.25)), (117.5, 73.75))), 'frac pan', [_r(37, 13, 78, 54), _r(102, 58, 133, 89)]);
    expect(_diffs(prev, ip), greaterThan(0));
    for (final s in [1.5, 0.75, 1.0]) {
      final cur = await h.check(_inf([_box(1, r1, s: s), _box(2, rE, s: s)], mark: mark(s, 0, 0), view: 3, sel: _sel(fR, (100, 80))),
        'cam $s', [_r(20 * s, 20 * s, 60 * s, 60 * s), fR]);
      expect(_diffs(cur, prev), greaterThan(0));
      prev = cur;
    }
    for (final ratio in [2.0, 1.0]) {
      final dx = ratio == 2.0 ? 6.0 : 10.0;
      await h.check(_inf(refs, mark: mark(1, 0, 0), view: 4, sel: _sel(fR, (100, 80), dx: dx)),
        'dpr $ratio', [r1, fR.shift(ui.Offset(dx, 0))], ratio: ratio);
    }
    for (final vp in [const ui.Size(240, 180), _vp]) {
      await h.check(_inf(refs, mark: mark(1, 0, 0), view: 5, sel: _sel(fR, (100, 80), dx: 10)),
        'vp ${vp.width.toInt()}x${vp.height.toInt()}', [r1, if (vp.width > 220) _r(205, 20, 235, 60), fR.shift(const ui.Offset(10, 0))], vp: vp);
    }
    prev = base;
    for (final (s, a, dx, name) in const [(1.35, 0.0, 0.0, 'sel 1.35'), (0.65, 0.0, 0.0, 'sel 0.65'), (1.0, 0.5, 8.0, 'sel rot')]) {
      final cur = await h.check(_inf(refs, mark: mark(1, 0, 0), view: 6, sel: _sel(fR, (100, 80), dx: dx, s: s, a: a)),
        name, [r1, _r(80, 60, 130, 105)]);
      expect(_diffs(cur, prev), greaterThan(0), reason: name);
      prev = cur;
    }
    _reset();
    final engine = RustEngine(), rh = _Harness();
    addTearDown(rh.reused.dispose);
    rh.observe(_tick(engine));
    _stroke(31, core.Tool.draw, 0xff1565c0, 8, const [(20, 24), (20, 120)]);
    _stroke(32, core.Tool.draw, 0xffc62828, 8, const [(64, 52), (108, 84)]);
    final drawn = _tick(engine);
    rh.reused.update(drawn);
    rh.observe(drawn);
    _selectRect(33, 52, 40, 120, 96);
    final (x1, y1) = _center(_tick(engine).selection!.bounds);
    _gesture(34, [(x1, y1), (x1 + 10, y1 + 6)]);
    final bPan = await rh.check(_tick(engine), 'rust drag 1', [_r(12, 18, 28, 126), _r(66, 50, 126, 98)]);
    core.pan(dx: 22, dy: -14);
    var rf = _tick(engine);
    final aPan = await rh.check(rf, 'rust pan', [_r(34, 4, 50, 112), _r(88, 36, 148, 84)]);
    expect(_diffs(aPan, bPan), greaterThan(0));
    final (x2, y2) = _center(rf.selection!.bounds);
    _gesture(35, [(x2, y2), (x2 - 8, y2 + 12)]);
    final bZoom = await rh.check(_tick(engine), 'rust drag 2', [_r(34, 4, 50, 112), _r(80, 48, 140, 96)]);
    core.zoomAt(x: 100, y: 80, factor: 1.4);
    rf = _tick(engine);
    final aZoom = await rh.check(rf, 'rust zoom', [_r(60, 20, 180, 140)]);
    expect(_diffs(aZoom, bZoom), greaterThan(0));
    final (x3, y3) = _center(rf.selection!.bounds);
    _gesture(36, [(x3, y3), (x3 - 14, y3 - 10)], up: false);
    await rh.check(_tick(engine), 'rust drag 3', [_r(40, 10, 170, 130)]);
    core.cancelStroke();
    _eq(await rh.check(_tick(engine), 'rust cancel', [_r(60, 20, 180, 140)]), aZoom, _vp.width.round(), 'cancel matches zoom');
  });

  test('memory pressure, relieve, hidden resume, invalidateScreen, and dispose keep drag pixels exact and leak nothing', () async {
    final memory = PictureMemory(limit: 256 * 1024), embeds = EmbedImages((_) => null, memory: memory), rival = _Rival(0);
    memory.join(rival);
    final h = _Harness(embeds: embeds);
    addTearDown(() { h.reused.dispose(); memory.leave(rival); embeds.dispose(); });
    final (bgR, fR, fm, fs) = (_r(20, 20, 62, 62), _r(76, 56, 104, 84), rectMesh(-14, -14, 14, 14), [_run(0xffc62828)]);
    core.FrameOut drag(double dx, double dy, {bool seed = false}) => _inf([_box(1, bgR, color: seed ? 0xff1565c0 : null)],
      sel: _sel(fR, (90, 70), mesh: seed ? fm : null, styles: seed ? fs : null, dx: dx, dy: dy));
    for (final (name, dx, dy, seed, act) in [
      ('warm 0', 0.0, 0.0, true, null), ('warm 1', 8.0, 4.0, false, null),
      ('relieve 0', 14.0, 8.0, false, h.reused.relieve), ('relieve 1', 20.0, 12.0, false, null),
      ('mem visible', 26.0, 16.0, false, () => memory.relieve(hidden: false)),
      ('mem hidden', 32.0, 20.0, false, () { memory.relieve(hidden: true); expect(memory.used, 0); memory.resume(); }),
      ('mem rival', 38.0, 24.0, false, () => memory.room(220 * 1024, Kept.shown)),
      ('invalidate 0', 42.0, 26.0, false, h.reused.invalidateScreen), ('invalidate 1', 46.0, 28.0, false, null),
    ]) {
      act?.call();
      await h.check(drag(dx, dy, seed: seed), name, [bgR, fR.shift(ui.Offset(dx, dy))]);
    }
    final tinyEmbeds = EmbedImages((_) => null, memory: PictureMemory(limit: 64)), th = _Harness(embeds: tinyEmbeds);
    addTearDown(() { th.reused.dispose(); tinyEmbeds.dispose(); });
    final (rC, rK) = (_r(104, 76, 132, 104), _r(76, 56, 104, 84));
    for (final (name, frame, regs) in [
      ('tiny 0', drag(0, 0, seed: true), [bgR, fR]),
      ('tiny 1', drag(14, 10), [bgR, fR.shift(const ui.Offset(14, 10))]),
      ('tiny 2', drag(28, 20), [bgR, fR.shift(const ui.Offset(28, 20))]),
      ('tiny commit', _inf([_box(1, bgR), _box(2, rC, color: 0xffc62828)]), [bgR, rC]),
      ('tiny cancel', _inf([_box(1, bgR), _box(2, rK, color: 0xffc62828, base: 2)]), [bgR, rK]),
    ]) {
      await th.check(frame, name, regs);
    }
    final held = <Object>{};
    ui.Picture.onCreate = held.add;
    ui.Picture.onDispose = held.remove;
    ui.Image.onCreate = held.add;
    ui.Image.onDispose = held.remove;
    addTearDown(() { ui.Picture.onCreate = null; ui.Picture.onDispose = null; ui.Image.onCreate = null; ui.Image.onDispose = null; });
    final leak = FlutterPresenter()..viewport = _vp;
    for (final (i, f) in [
      drag(0, 0, seed: true), drag(20, 12),
      _inf([_box(1, bgR), _box(2, _r(96, 68, 124, 96), color: 0xffc62828)]),
      _inf([_box(1, bgR), _box(2, rK, color: 0xffc62828, base: 2)]),
    ].indexed) {
      leak.update(f);
      expect(_nonBase(await _raster(leak, f, _vp), _vp.width.round(), lightPaper.paperColor, rect: bgR), greaterThan(0), reason: 'leak $i');
      if (i == 1) leak.relieve();
    }
    leak.dispose();
    for (final sw = Stopwatch()..start(); held.isNotEmpty && sw.elapsed < const Duration(seconds: 5);) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    expect(held, isEmpty, reason: 'pictures and images still held after dispose');
  });
}
