import 'dart:convert';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/retained_ink.dart';
import 'package:canvelis/canvas/render/vello_screen_ink.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart' show debugPrintSynchronously, listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

const _size = ui.Size(1440, 900);
final _screen = ui.Offset.zero & _size;
const _enabled = bool.fromEnvironment('CPU_REGION_99');

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  if (_enabled) setUpAll(() => RustLib.init());
  for (final load in [100000, 0]) {
    testWidgets('CPU release region versus full committed ink with $load seeded strokes', (tester) async {
      final retained = RetainedInk(null, null)..overlap = HighlighterOverlap.darken;
      addTearDown(retained.dispose);
      core.loadScene(seed: BigInt.zero, strokes: load);
      core.FrameOut next() {
        final out = core.frame(width: _size.width, height: _size.height, frameIntervalUs: BigInt.from(16667));
        retained.update(out, 1);
        return out;
      }

      next();
      if (load == 0) {
        core.setTool(tool: core.Tool.highlight);
        void mark(int color, double left, double right, double y) {
          core.setHighlighterStyle(color: color, widthPx: 16);
          core.pointerDown(id: BigInt.one, x: left, y: y, tUs: BigInt.zero);
          core.pointerMove(id: BigInt.one, x: right, y: y + 1.25, tUs: BigInt.from(8000));
          core.pointerUp(id: BigInt.one, tUs: BigInt.from(16000));
          next();
        }
        mark(0xff40c060, 380, 1100, 498);
        mark(0xfff5c518, 640, 800, 450);
      }
      core.setTool(tool: core.Tool.select);
      core.setSelectMode(mode: core.SelectMode.rectangle);
      next();
      core.pointerDown(id: BigInt.one, x: 594, y: load == 0 ? 426 : 324, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 846, y: load == 0 ? 474 : 576, tUs: BigInt.from(4000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(8000));
      next();
      expect(core.selectionCount(), load == 100000 ? 10419 : 1);
      core.pointerDown(id: BigInt.two, x: 720, y: 450, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.two, x: 752, y: 474, tUs: BigInt.from(16667));
      next();
      core.pointerMove(id: BigInt.two, x: 784, y: 498, tUs: BigInt.from(33334));
      final drag = next();
      expect(retained.hasFloating, isTrue);
      final hidden = _record(retained, drag);
      core.pointerUp(id: BigInt.two, tUs: BigInt.from(50001));
      final rest = next();
      expect(retained.hasFloating, isFalse);
      final full = _record(retained, rest);
      final memory = PictureMemory();
      ui.Rect? eligible({core.FrameOut? after, _Layer? backdrop, PictureMemory? budget}) =>
          _damage(drag, after ?? rest, backdrop, budget ?? memory);
      expect(eligible(), isNull);
      expect(eligible(backdrop: hidden, after: drag), isNull);
      expect(eligible(backdrop: hidden, budget: PictureMemory(limit: hidden.bytes - 1)), isNull);
      expect(eligible(backdrop: hidden, budget: PictureMemory()..relieve(hidden: true)), isNull);
      final dirty = eligible(backdrop: hidden);
      expect(dirty, isNotNull, reason: 'changed=${rest.changed} rested=${rest.rested} '
          'lists=${drag.tileList},${rest.tileList} epochs=${drag.presentationEpoch},${rest.presentationEpoch}');
      final area = dirty!;
      final cropped = _record(retained, rest, region: area);
      expect(eligible(backdrop: hidden, after: next()), isNull);
      final expected = await _pixels(full.picture);
      final split = await _pixels(full.picture, background: hidden.picture, dirty: area);
      final local = await _pixels(cropped.picture, background: hidden.picture, dirty: area);
      debugPrintSynchronously(jsonEncode({
        'region99': load,
        'dirty': [area.left, area.top, area.right, area.bottom],
        'only_added': rest.changed!.onlyAdded,
        'hidden': hidden.metrics,
        'rest': full.metrics,
        'cropped': cropped.metrics,
        'same_origin': _delta(expected, split, area),
        'region_origin': _delta(expected, local, area),
      }));
      expect(listEquals(expected, split), isTrue, reason: 'full raster with complementary destination clips');
      expect(listEquals(expected, local), isTrue, reason: 'cropped raster must match before enabling reuse');
    }, skip: !_enabled);
  }
}

ui.Rect? _damage(core.FrameOut before, core.FrameOut after, _Layer? hidden, PictureMemory memory) {
  final list = before.tileList;
  final change = after.changed;
  if (hidden == null || !identical(hidden.frame, before) || !memory.room(hidden.bytes, Kept.spare) ||
      list == null || after.tileList != list + BigInt.one || before.mark == null || before.mark != after.mark ||
      before.viewRevision == null || before.viewRevision != after.viewRevision ||
      before.presentationEpoch == null || before.presentationEpoch != after.presentationEpoch ||
      selectionDark(before) != selectionDark(after) || before.selection?.pivot.length != 2 ||
      after.selection?.pivot.isEmpty != true || after.rested == null || change == null) {
    return null;
  }
  for (final frame in [before, after]) {
    if (frame.spaceKind != core.SpaceKind.infinite || frame.tilesChangedOnly || frame.tiles.isEmpty ||
        frame.pages.isNotEmpty || frame.pinnedEmbeds.isNotEmpty || frame.floatingEmbeds.isNotEmpty ||
        frame.activeTransform != null || frame.replay != null || frame.selection?.hasInk != true) {
      return null;
    }
  }
  final rect = ui.Rect.fromLTRB(change.left, change.top, change.right, change.bottom);
  if (!rect.isFinite || rect.isEmpty) return null;
  final area = ui.Rect.fromLTRB(rect.left.floorToDouble(), rect.top.floorToDouble(),
      rect.right.ceilToDouble(), rect.bottom.ceilToDouble()).inflate(2).intersect(_screen);
  return area.isEmpty || area == _screen ? null : area;
}

class _Layer {
  _Layer(this.frame, this.picture, this.ink, this.micros);

  final core.FrameOut frame;
  final ui.Picture picture;
  final ScreenInk ink;
  final int micros;
  int get bytes => picture.approximateBytesUsed + ink.vertexBytes;
  Map<String, int> get metrics => {'pixels': ink.usage.pixels, 'runs': ink.usage.runs, 'bytes': bytes, 'us': micros};
}

_Layer _record(RetainedInk retained, core.FrameOut frame, {ui.Rect? region}) {
  final clock = Stopwatch()..start();
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder);
  final ink = ScreenInk(_size, 1, region: region);
  final dark = selectionDark(frame);
  try {
    for (final tile in frame.tiles) {
      final source = retained[tile.id];
      if (source == null && tile.contentGeneration == null) continue;
      final content = source!.inkFor(retained.overlap, dark)!;
      final t = tile.transform;
      ink.add(canvas, content, (a: t.scale, b: 0, c: 0, d: t.scale, x: t.translateX, y: t.translateY));
    }
    ink.flush(canvas);
    final picture = recorder.endRecording();
    clock.stop();
    addTearDown(picture.dispose);
    expect(ink.rendered, isTrue);
    return _Layer(frame, picture, ink, clock.elapsedMicroseconds);
  } finally {
    if (recorder.isRecording) recorder.endRecording().dispose();
  }
}

Future<Uint32List> _pixels(ui.Picture ink, {ui.Picture? background, ui.Rect? dirty}) async {
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..drawColor(const ui.Color(0xffebdcca), ui.BlendMode.src);
  if (background != null) {
    final area = dirty!;
    canvas
      ..save()
      ..clipRect(area, clipOp: ui.ClipOp.difference, doAntiAlias: false)
      ..drawPicture(background)
      ..restore()
      ..clipRect(area, doAntiAlias: false);
  }
  canvas.drawPicture(ink);
  final picture = recorder.endRecording();
  try {
    final image = await picture.toImage(_size.width.toInt(), _size.height.toInt());
    try {
      return Uint32List.sublistView((await image.toByteData())!);
    } finally {
      image.dispose();
    }
  } finally {
    picture.dispose();
  }
}

Map<String, int> _delta(Uint32List expected, Uint32List actual, ui.Rect area) {
  var inside = 0, outside = 0;
  final width = _size.width.toInt();
  for (var i = 0; i < expected.length; i++) {
    if (expected[i] == actual[i]) continue;
    if (area.contains(ui.Offset((i % width) + 0.5, (i ~/ width) + 0.5))) {
      inside++;
    } else {
      outside++;
    }
  }
  return {'inside': inside, 'outside': outside};
}
