import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter_test/flutter_test.dart';

import '../../support/render_frames.dart' show tile, styled, square, infinite, white, page, paged;
import '../../support/frames.dart' show Frames;
import '../../support/text_boxes.dart' show loadTextFonts;

class _Photos extends EmbedImages {
  _Photos() : super((_) => null);
  @override
  void paint(ui.Canvas canvas, ui.Rect rect, int id, {required bool damaged, double? pageWidth, required double pixelRatio}) {
    canvas.drawRect(rect, ui.Paint()..color = ui.Color(id == 1 ? 0x80000000 : 0xff903010));
  }
}

const size = ui.Size(128, 128);
const dark = PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: 0xff181818,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 25,
  lineColor: 0xff323232,
  imageCoverFit: true,
);
const clearDark = PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: 0x00181818,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 25,
  lineColor: 0xff323232,
  imageCoverFit: true,
);

class _HeldTexture extends VelloTiles {
  _HeldTexture(this.committed, this.added) : super(Frames(), preferGpu: false);

  final Map<BigInt, ui.Color> committed;
  final List<VisibleTile> added;

  @override
  bool get coversCommittedWithTexture => true;

  @override
  bool get directEligible => true;

  @override
  List<VisibleTile> get addedInk => added;

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) => true;

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    if (committed[tile.id] case final color?) {
      canvas.drawRect(const ui.Rect.fromLTWH(6, 6, 104, 104), ui.Paint()..color = color);
    }
    return true;
  }

  @override
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) {}
}

EmbedFrame card({
  int? from,
  int id = 1,
  int? text,
  bool alpha = true,
  bool drag = false,
  double left = 8,
  double top = 8,
  double side = 40,
}) => EmbedFrame(
  id: text ?? id,
  assetId: alpha ? 1 : 2,
  name: '',
  rect: Float64List.fromList([left, top, side, side]),
  kind: text == null ? EmbedKind.image : EmbedKind.text,
  textStamp: 1,
  pageWidth: side,
  damaged: false,
  selected: drag,
  inkFrom: from,
  fullLength: false, seeThrough: alpha || text != null,
);

VisibleTile stroke(int id, int color, {bool marker = false, double start = 6}) {
  final mesh = square(start, start, 110, 110);
  final t = tile(id, mesh: mesh);
  return VisibleTile(
    id: t.id,
    transform: t.transform,
    changedMesh: mesh,
    changedStyles: [styled(mesh, color, highlighter: marker)],
    bounds: t.bounds,
    base: t.base,
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });
  late FlutterPresenter presenter;
  late _Photos photos;
  setUp(() {
    newCanvas();
    photos = _Photos();
    presenter = FlutterPresenter(embeds: photos)..viewport = size;
  });
  tearDown(() {
    presenter.dispose();
    photos.dispose();
  });

  Future<Uint8List> shot(FrameOut frame, {FrameOut? above}) async {
    final r = ui.PictureRecorder();
    final c = ui.Canvas(r);
    for (final f in [frame, ?above]) {
      presenter.update(f);
      presenter.paintScreen(c, f, pixelRatio: 1, deviceAligned: true);
    }
    final picture = r.endRecording();
    final image = await picture.toImage(128, 128);
    final bytes = (await image.toByteData())!.buffer.asUint8List();
    image.dispose();
    picture.dispose();
    return bytes;
  }

  int text() {
    startText(x: 8, y: 8);
    return addText(text: 'Hi', color: 0xff0020ff, size: 20, wrap: 0, width: 40, height: 40)!;
  }

  test('a raised PDF repaints between earlier and later ink when the page arrives', () async {
    var color = const ui.Color(0xffffffff);
    photos.paintColumn = (canvas, id, rect, viewport, ratio) => canvas.drawRect(rect, ui.Paint()..color = color);
    final book = EmbedFrame(id: 1, assetId: 0, name: '', kind: EmbedKind.pdf, textStamp: 0,
        rect: Float64List.fromList([8, -100000, 80, 200000]), pageWidth: 540, damaged: false,
        selected: false, inkFrom: 1, fullLength: true, seeThrough: false);
    final frame = infinite([stroke(1, 0xff2040c0), stroke(2, 0xff409020, start: 40)], images: [book]);
    List<int> pixel(Uint8List bytes, int x) => bytes.sublist((128 * 60 + x) * 4, (128 * 60 + x) * 4 + 3);
    expect(pixel(await shot(frame), 24), [255, 255, 255]);
    color = const ui.Color(0xff80a0b0);
    photos.pdfPageChanged();
    final bytes = await shot(frame);
    expect(pixel(bytes, 24), [128, 160, 176]);
    expect(pixel(bytes, 60), [64, 144, 32]);
  });

  for (final paper in [white, dark]) {
    for (final pages in [false, true]) {
      test('raised solid photo with later pen and highlighter on ${pages ? 'page' : 'canvas'} ${paper.paperColor}', () async {
        final old = stroke(1, 0xff2040c0);
        final later = [stroke(2, 0xff409020, start: 26), stroke(3, 0xffffff00, marker: true, start: 34)];
        FrameOut scene(List<VisibleTile> tiles, int? from) => pages
            ? paged([
                page(
                  1,
                  [1, 1, 120, 120],
                  tiles,
                  images: [card(from: from, alpha: false, left: 6, top: 6, side: 44)],
                  paper: paper,
                ),
              ])
            : infinite(
                tiles,
                images: [card(from: from, alpha: false, left: 6, top: 6, side: 44)],
                paper: paper,
              );
        final expected = await shot(scene(later, null));
        final actual = await shot(scene([old, ...later], 1));
        for (var y = 12; y < 44; y++) {
          final i = (128 * y + 12) * 4;
          expect(actual.sublist(i, i + 128), expected.sublist(i, i + 128));
        }
      });
    }
    for (final words in [false, true]) {
      test('see-through ${words ? 'text' : 'photo'} matches key order on ${paper.paperColor}', () async {
        presenter.overlap = paper == white ? HighlighterOverlap.darken : HighlighterOverlap.blend;
        final id = words ? text() : null;
        final old = stroke(1, 0xff2020ff);
        final marker = stroke(2, 0xffffff00, marker: true);
        final expected = await shot(
          infinite([old], paper: paper),
          above: infinite(
            [marker],
            images: [card(text: id)],
            paper: paper == dark ? clearDark : null,
          ),
        );
        final actual = await shot(
          infinite(
            [old, marker],
            images: [card(text: id, from: 1)],
            paper: paper,
          ),
        );
        final inner = card(text: id).card.deflate(1);
        for (var y = 9; y < 47; y++) {
          for (var x = 9; x < 47; x++) {
            if (!words && !inner.contains(ui.Offset(x + 0.5, y + 0.5))) continue;
            for (var i = (128 * y + x) * 4; i < (128 * y + x) * 4 + 4; i++) {
              expect(actual[i], closeTo(expected[i], 2), reason: 'byte $i');
            }
          }
        }
      });
    }
  }
  test('solid letters under a later highlighter match key order', () async {
    final id = text();
    final old = stroke(1, 0xff202020);
    final marker = stroke(2, 0xffffff00, marker: true);
    final expected = await shot(
      infinite([old]),
      above: infinite([marker], images: [card(text: id)], paper: null),
    );
    final actual = await shot(infinite([old, marker], images: [card(text: id, from: 1)]));
    final solid = [
      for (var i = 0; i < actual.length; i += 4)
        if (expected[i] == 0 && expected[i + 2] == 148) i,
    ];
    expect(solid, isNotEmpty);
    for (final i in solid) {
      expect(actual[i + 2], 148);
    }
  });
  test('boxes share a layer until an intervening stroke touches them', () async {
    final a = text(), b = text();
    final old = stroke(1, 0xff202020), marker = stroke(3, 0xffffff00, marker: true);
    for (final split in [false, true]) {
      await shot(
        infinite(
          [old, if (split) stroke(2, 0xff202020), marker],
          images: [
            card(text: a, from: 1),
            card(text: b, from: split ? 2 : 1),
          ],
        ),
      );
      expect(presenter.raisedGroups, split ? 2 : 1);
    }
  });
  test('no patch without a raise and ten unrelated strokes reuse later ink', () async {
    final old = stroke(1, 0xff202020), marker = stroke(2, 0xffffff00, marker: true);
    await shot(infinite([old, marker], images: [card()]));
    expect(presenter.raisedRecordings, 0);
    var made = 0;
    for (var n = 0; n <= 10; n++) {
      await shot(
        infinite(
          [old, marker, for (var i = 0; i < n; i++) stroke(i + 3, 0xff204020, start: 88)],
          images: [card(from: 1)],
          changed: n == 0 ? null : const ChangedInk(left: 88, top: 88, right: 110, bottom: 110, onlyAdded: true),
        ),
      );
      if (n == 0) made = presenter.raisedRecordings;
    }
    expect(presenter.raisedRecordings, made);
  });
  for (final pages in [false, true]) {
    for (final blue in [180, 255]) {
      test('see-through photo under a later highlighter on light ${pages ? 'page' : 'canvas'} keeps ink of blue $blue below it', () async {
        final old = stroke(1, 0xff202000 | blue);
        final marker = stroke(2, 0xffffff00, marker: true);
        FrameOut scene(List<VisibleTile> tiles, {int? from}) => pages
            ? paged([
                page(
                  1,
                  [0, 0, 128, 128],
                  tiles,
                  images: [card(from: from)],
                  paper: white,
                ),
              ])
            : infinite(tiles, images: [card(from: from)]);
        final pixels = await shot(scene([old, marker], from: 1));
        expect(pixels[(32 * 128 + 32) * 4 + 2], closeTo(blue == 180 ? 90 : 127, 2));
      });
    }
  }
  test('past the limit the layer shows and nothing is painted anew', () async {
    final pixels = await shot(infinite([stroke(1, 0xff2020ff), stroke(2, 0xffffff00, marker: true)], images: [card(from: 1, side: 96)]));
    expect(presenter.raisedGroups, 1);
    expect(pixels[(32 * 128 + 32) * 4 + 2], closeTo(74, 2));
  });
  test('dragging a see-through photo keeps its colours', () async {
    final tiles = [stroke(1, 0xff2020ff), stroke(2, 0xffffff00, marker: true)];
    for (final left in [8.0, 20.0]) {
      final pixels = await shot(infinite(tiles, images: [card(from: 1, drag: true, left: left)]));
      expect(pixels[(32 * 128 + 32) * 4 + 2], closeTo(127, 2));
    }
  });
  test('see-through groups cap at eight by joining the oldest', () async {
    final ids = [for (var i = 0; i < 9; i++) text()];
    final tiles = [stroke(1, 0xff202020), for (var i = 0; i < 8; i++) stroke(i + 2, 0xff204080), stroke(10, 0xffffff00, marker: true)];
    final embeds = [for (var i = 0; i < 9; i++) card(text: ids[i], from: i + 1)];
    await shot(infinite(tiles, images: embeds));
    expect(presenter.raisedGroups, 8);
  });
  test('raised card overflowing a page edge clips inside and stays faint outside', () async {
    final old = stroke(1, 0xff2040c0);
    final later = stroke(2, 0xff409020, start: 26);
    final overflowing = card(from: 1, alpha: false, left: 20, top: 20, side: 40);
    FrameOut scene(List<VisibleTile> tiles, int? from) => paged([
      page(
        1,
        [40, 20, 110, 110],
        tiles,
        images: [card(from: from, alpha: false, left: 20, top: 20, side: 40)],
        overflow: true,
        paper: white,
      ),
    ]);
    final expected = await shot(scene([later], null));
    final actual = await shot(scene([old, later], 1));
    expect(overflowing.pictureRect.left, 20);
    for (var y = 30; y < 50; y++) {
      for (final x in [28, 32, 46, 52]) {
        final i = (128 * y + x) * 4;
        expect(actual.sublist(i, i + 4), expected.sublist(i, i + 4), reason: '($x,$y)');
      }
    }
  });
  test('raise while GPU picture is held back paints added highlighter once', () async {
    final old = stroke(1, 0xff2040c0);
    final markerMesh = square(6, 6, 110, 110);
    final markerBase = tile(2, mesh: markerMesh);
    final addedMarker = VisibleTile(
      id: markerBase.id,
      transform: markerBase.transform,
      changedMesh: markerMesh,
      changedStyles: [styled(markerMesh, 0xffffff00, highlighter: true)],
      bounds: markerBase.bounds,
      base: markerBase.base,
      addedMesh: markerMesh,
      addedStyles: [styled(markerMesh, 0xffffff00, highlighter: true)],
      addedAfter: 0,
    );
    final held = _HeldTexture({BigInt.from(1): const ui.Color(0xff2040c0)}, [addedMarker]);
    final live = FlutterPresenter(embeds: photos, vello: held)
      ..viewport = size
      ..overlap = HighlighterOverlap.blend;
    final frame = infinite([old, addedMarker], images: [card(from: 1, alpha: false)], paper: dark);
    live.update(frame);
    final r = ui.PictureRecorder();
    final c = ui.Canvas(r);
    live.paintScreen(c, frame, pixelRatio: 1, deviceAligned: true);
    expect(live.leftBetween, isTrue);
    expect(live.leftAbove, isTrue);
    live.paintBetween(c);
    live.paintAbove(c);
    final actualImg = await r.endRecording().toImage(128, 128);
    final actual = (await actualImg.toByteData())!.buffer.asUint8List();
    actualImg.dispose();
    live.dispose();
    presenter.overlap = HighlighterOverlap.blend;
    final expected = await shot(
      infinite([old], paper: dark),
      above: infinite([stroke(2, 0xffffff00, marker: true)], images: [card(alpha: false)], paper: clearDark),
    );
    expect(actual[(28 * 128 + 28) * 4 + 1], closeTo(expected[(28 * 128 + 28) * 4 + 1], 2));
  });
  test('a stroke that has reached the GPU picture stays on a raised card while the next one is added', () async {
    VisibleTile adding(int color, int after) {
      final mesh = square(6, 6, 110, 110);
      final whole = tile(2, mesh: mesh);
      return VisibleTile(
        id: whole.id,
        transform: whole.transform,
        changedMesh: mesh,
        changedStyles: [styled(mesh, color)],
        bounds: whole.bounds,
        base: whole.base,
        addedMesh: mesh,
        addedStyles: [styled(mesh, color)],
        addedAfter: after,
      );
    }

    final old = stroke(1, 0xff2040c0), first = adding(0xff409020, 0), second = adding(0xff802060, 1);
    final added = [first];
    final held = _HeldTexture({BigInt.from(1): const ui.Color(0xff2040c0)}, added);
    final live = FlutterPresenter(embeds: photos, vello: held)..viewport = size;
    late ui.Canvas c;
    late ui.PictureRecorder r;
    for (final next in [first, second]) {
      added
        ..clear()
        ..addAll([if (next == second) first, next]);
      final frame = infinite([old, next], images: [card(from: 1, alpha: false)]);
      live.update(frame);
      if (next == second) added.remove(first);
      r = ui.PictureRecorder();
      c = ui.Canvas(r);
      live.paintScreen(c, frame, pixelRatio: 1, deviceAligned: true);
      live.paintBetween(c);
    }
    final image = await r.endRecording().toImage(128, 128);
    final pixels = (await image.toByteData())!.buffer.asUint8List();
    image.dispose();
    live.dispose();
    expect(pixels.sublist((28 * 128 + 28) * 4, (28 * 128 + 28) * 4 + 3), [0x40, 0x90, 0x20]);
  });
}
