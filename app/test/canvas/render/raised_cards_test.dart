import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/ink_replay.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/raised_cards.dart';
import 'package:canvelis/canvas/render/retained_ink.dart' show TileInk;
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:canvelis/src/rust/stroke.dart' show Mesh;
import 'package:flutter/rendering.dart' show RenderRepaintBoundary;
import 'package:flutter/widgets.dart' as w;
import 'package:flutter_test/flutter_test.dart';

import '../../support/render_frames.dart' show tile, styled, square, infinite, white, page, paged, liveColor;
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

  for (final (crossing, gap) in [(false, true), (true, true), (true, false)]) {
    testWidgets('paused pen stays above replay through lift, crossing=$crossing gap=$gap', (tester) async {
      final replay = InkReplay();
      addTearDown(replay.dispose);
      final key = w.GlobalKey();
      presenter.deskColor = const ui.Color(0xff000000);
      final pen = square(48, gap ? 54 : 90, 64, 112);
      final recorded = crossing ? square(32, 96, 96, 104) : square(8, 8, 16, 16);
      final photo = card(alpha: false, left: 24, top: 48, side: 80);
      final samples = <List<int>>[];
      for (final held in [true, false]) {
        final sheets = [
          page(1, [0, 0, 128, 46], []),
          page(2, [0, 82, 128, 128], [], images: [if (gap) photo], overflow: gap, live: held ? pen : null),
        ];
        final frame = FrameOut(pinnedEmbeds: const [], floatingEmbeds: const [], tiles: const [],
          activeMesh: sheets.first.activeMesh, spaceKind: SpaceKind.pages, pages: sheets, activePageIndex: 1, pageCount: 2,
          replay: [
            for (var i = 0; i < (held ? 1 : 2); i++)
              ReplayGroup(index: i, page: BigInt.from(crossing ? 2 : i + 1), revision: BigInt.from(i + 1), first: 0,
                  members: BigInt.one, x: 0, y: 0, scale: 1),
          ]);
        presenter.update(frame);
        final recorder = ui.PictureRecorder();
        presenter.paintScreen(ui.Canvas(recorder), frame, pixelRatio: 1, deviceAligned: true);
        final picture = recorder.endRecording();
        final base = picture.toImageSync(128, 128);
        picture.dispose();
        addTearDown(base.dispose);
        final layer = replay.layer(frame, frame, BigInt.from(20000), const ui.Color(0xff000000), HighlighterOverlap.blend,
            (index, _) => [ReplayStroke(start: BigInt.zero, end: BigInt.one, color: index == 0 ? 0xffc62828 : liveColor,
              highlight: false, count: index == 0 ? 2 : 0,
              points: index == 0 ? recorded.outlinePoints : pen.outlinePoints, contours: pen.outlineCounts)],
            paintCard: presenter.paintReplayCard, paintActive: presenter.paintReplayActive);
        await tester.pumpWidget(w.Center(child: w.RepaintBoundary(key: key, child: w.SizedBox.fromSize(size: size,
            child: w.Stack(alignment: w.Alignment.topLeft, children: [w.RawImage(image: base), ?layer])))));
        final result = (key.currentContext!.findRenderObject()! as RenderRepaintBoundary).toImageSync();
        final data = (await tester.runAsync(() => result.toByteData()))!;
        result.dispose();
        int pixel(int x, int y) => data.getUint32((y * 128 + x) * 4);
        if (gap) {
          for (final (x, rgb) in [(56, [0, 137, 123]), (80, [144, 48, 16])]) {
            for (final (channel, value) in rgb.indexed) {
              expect(data.getUint8((64 * 128 + x) * 4 + channel), closeTo(value * .32, 2));
            }
          }
        }
        if (crossing) expect(pixel(80, 100), 0xc62828ff);
        expect(pixel(56, 108), 0x00897bff);
        expect(pixel(56, 100), 0x00897bff);
        samples.add([pixel(56, 64), pixel(80, 64), pixel(56, 100)]);
      }
      expect(samples.first, samples.last);
    });
  }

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
    return addStyledText(text: 'Hi', color: 0xff0020ff, size: 20, wrap: 0, width: 40, height: 40)!;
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

  Future<Uint8List> redrawn(FrameOut frame) async {
    final kept = presenter;
    presenter = FlutterPresenter(embeds: photos)
      ..viewport = size
      ..overlap = kept.overlap;
    try {
      return await shot(frame);
    } finally {
      presenter.dispose();
      presenter = kept;
    }
  }

  const everywhere = ChangedInk(left: 6, top: 6, right: 110, bottom: 110, onlyAdded: false);

  for (final overlap in HighlighterOverlap.values) {
    for (final pages in [false, true]) {
      test('recolouring ink below a raised photo and undoing it keeps the ink above on a ${pages ? 'page' : 'canvas'} with $overlap', () async {
        presenter.overlap = overlap;
        FrameOut scene(List<VisibleTile> tiles, {ChangedInk? changed}) => pages
            ? paged([page(1, [0, 0, 128, 128], tiles, images: [card(from: 1)])], changed: changed)
            : infinite(tiles, images: [card(from: 1)], changed: changed);
        VisibleTile above() => stroke(2, 0xffffff00, marker: true, start: 20);
        await shot(scene([stroke(1, 0xff2020ff), above()]));
        for (final color in [0xff20a040, 0xff2020ff]) {
          final made = presenter.raisedRecordings;
          final actual = await shot(scene([stroke(1, color), tile(2)], changed: everywhere));
          expect(actual, await redrawn(scene([stroke(1, color), above()])));
          expect(presenter.raisedRecordings - made, overlap == HighlighterOverlap.blend ? 1 : 0);
        }
      });
    }
  }

  test('changed, reordered, raised past and removed ink above a photo is drawn anew', () async {
    presenter.overlap = HighlighterOverlap.darken;
    VisibleTile below() => stroke(1, 0xff2020ff);
    VisibleTile green() => stroke(2, 0xff20a040, start: 20);
    VisibleTile red([int color = 0xffa02020]) => stroke(3, color, start: 30);
    await shot(infinite([below(), green(), red()], images: [card(from: 1)]));
    for (final (kept, whole, from) in [
      ([tile(1), tile(2), red(0xff602080)], [below(), green(), red(0xff602080)], 1),
      ([tile(1), tile(2), red()], [below(), green(), red()], 1),
      ([tile(1), tile(3), tile(2)], [below(), red(), green()], 1),
      ([tile(1), tile(3), tile(2)], [below(), red(), green()], 2),
      ([tile(1), tile(3)], [below(), red()], 1),
      ([tile(1), tile(3, x: 4)], [below(), VisibleTile(id: red().id, transform: tile(3, x: 4).transform, changedMesh: red().changedMesh, changedStyles: red().changedStyles, bounds: red().bounds)], 1),
    ]) {
      final made = presenter.raisedRecordings;
      final actual = await shot(infinite(kept, images: [card(from: from)], changed: everywhere));
      expect(actual, await redrawn(infinite(whole, images: [card(from: from)])));
      expect(presenter.raisedRecordings, made + 1);
    }
  });

  test('an image that finishes loading keeps the recorded ink of the same changed frame', () async {
    final inks = {
      BigInt.one: TileInk(square(6, 6, 110, 110), [styled(square(6, 6, 110, 110), 0xff2020ff)]),
      BigInt.two: TileInk(square(20, 20, 110, 110), [styled(square(20, 20, 110, 110), 0xffffff00, highlighter: true)]),
    };
    Future<Uint8List> paint(RaisedCards raised, int photo) async {
      final frame = infinite([tile(1), tile(2)], images: [card(from: 1)], changed: everywhere);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      raised
        ..beginFrame(frame, coversTexture: false, textureMoved: false, hasAddedInk: false)
        ..paintSheet(
          canvas,
          theme: photos.theme,
          pageId: 0,
          embeds: frame.pinnedEmbeds,
          tiles: frame.tiles,
          livePages: const {},
          viewport: size,
          darkPaper: false,
          overlap: HighlighterOverlap.blend,
          roundEmbeds: false,
          shadows: false,
          countGroups: true,
          clipTo: null,
          pixelRatio: 1,
          paintPaper: (canvas) => canvas.drawColor(const ui.Color(0xffffffff), ui.BlendMode.src),
          inkOf: (id) => (token: inks[id]!, box: inks[id]!.box, inkFor: inks[id]!.inkFor),
          paintCard: (canvas, embed, {required shadows}) => canvas.drawRect(embed.card.outerRect, ui.Paint()..color = ui.Color(photo)),
          paintTexts: (_, _) {},
        )
        ..pruneUnused();
      final picture = recorder.endRecording();
      final image = await picture.toImage(128, 128);
      final bytes = (await image.toByteData())!.buffer.asUint8List();
      image.dispose();
      picture.dispose();
      return bytes;
    }

    final raised = RaisedCards(), fresh = RaisedCards();
    addTearDown(raised.dispose);
    addTearDown(fresh.dispose);
    final waiting = await paint(raised, 0x20000000);
    final made = raised.recordings;
    final loaded = await paint(raised, 0x80903010);
    expect(loaded, isNot(waiting));
    expect(loaded, await paint(fresh, 0x80903010));
    expect(made, 3);
    expect(raised.recordings, made);
  });

  Mesh joined(List<Mesh> parts) => Mesh(
    vertices: Float32List(0),
    indices: Uint32List(0),
    outlinePoints: Float32List.fromList([for (final part in parts) ...part.outlinePoints]),
    outlineCounts: Uint32List.fromList([for (final part in parts) ...part.outlineCounts]),
  );
  VisibleTile inked(int id, Mesh mesh, int color) {
    final t = tile(id, mesh: mesh);
    return VisibleTile(id: t.id, transform: t.transform, changedMesh: mesh, changedStyles: [styled(mesh, color)], bounds: t.bounds, base: t.base);
  }

  List<EmbedFrame> pair(double top) => [
    card(from: 1, top: top, side: 30),
    card(from: 1, left: 80, top: top, side: 30),
  ];

  test('two photos dragged together show no ink undone beside them', () async {
    presenter.overlap = HighlighterOverlap.darken;
    final kept = square(12, 12, 30, 30), undone = square(12, 46, 30, 56);
    await shot(infinite([stroke(1, 0xff2020ff), inked(2, joined([kept, undone]), 0xff20a040)], images: pair(8)));
    final after = [stroke(1, 0xff2020ff), inked(2, kept, 0xff20a040)];
    await shot(infinite([tile(1), after[1]], images: pair(8), changed: const ChangedInk(left: 12, top: 46, right: 30, bottom: 56, onlyAdded: false)));
    final made = presenter.raisedRecordings;
    await shot(infinite([tile(1), tile(2)], images: pair(8)));
    expect(presenter.raisedRecordings, made);
    expect(await shot(infinite([tile(1), tile(2)], images: pair(20))), await redrawn(infinite(after, images: pair(20))));
  });

  test('ink changed far from a photo leaves its recording usable for a later change below it', () async {
    presenter.overlap = HighlighterOverlap.darken;
    final near = square(12, 12, 30, 30);
    final before = joined([near, square(80, 80, 90, 90)]), after = joined([near, square(100, 100, 110, 110)]);
    await shot(infinite([stroke(1, 0xff2020ff), inked(2, before, 0xff20a040)], images: [card(from: 1)]));
    final made = presenter.raisedRecordings;
    await shot(infinite([tile(1), inked(2, after, 0xff20a040)], images: [card(from: 1)], changed: const ChangedInk(left: 80, top: 80, right: 110, bottom: 110, onlyAdded: false)));
    final actual = await shot(infinite([stroke(1, 0xffa02020), tile(2)], images: [card(from: 1)], changed: everywhere));
    expect(actual, await redrawn(infinite([stroke(1, 0xffa02020), inked(2, after, 0xff20a040)], images: [card(from: 1)])));
    expect(presenter.raisedRecordings, made);
  });

  test('an unrelated image that finishes loading keeps ink recorded above a raised photo', () async {
    VisibleTile above() => stroke(2, 0xffffff00, marker: true, start: 20);
    await shot(infinite([stroke(1, 0xff2020ff), above()], images: [card(from: 1)]));
    final made = presenter.raisedRecordings;
    for (final changed in [null, everywhere]) {
      photos.pdfPageChanged();
      final actual = await shot(infinite([tile(1), tile(2)], images: [card(from: 1)], changed: changed));
      expect(actual, await redrawn(infinite([stroke(1, 0xff2020ff), above()], images: [card(from: 1)])));
    }
    expect(presenter.raisedRecordings, made);
  });

  test('ink removed after panning away and back leaves the photo clear', () async {
    presenter.overlap = HighlighterOverlap.darken;
    await shot(infinite([stroke(1, 0xff2020ff), inked(2, square(12, 12, 30, 30), 0xff20a040)], images: [card(from: 1)]));
    final made = presenter.raisedRecordings;
    await shot(infinite([tile(1, x: 60), tile(2, x: 60)], images: [card(from: 1, left: 68)], changed: const ChangedInk(left: 0, top: 100, right: 20, bottom: 110, onlyAdded: false)));
    expect(presenter.raisedRecordings, made);
    expect(
      await shot(infinite([tile(1)], images: [card(from: 1)], changed: everywhere)),
      await redrawn(infinite([stroke(1, 0xff2020ff)], images: [card(from: 1)])),
    );
  });

  test('two photos dragged onto ink that lay between them show it', () async {
    presenter.overlap = HighlighterOverlap.darken;
    final whole = [stroke(1, 0xff2020ff), inked(2, square(45, 12, 60, 30), 0xff20a040)];
    List<EmbedFrame> at(double left) => [
      card(from: 1, left: left, side: 30),
      card(from: 1, left: left + 60, side: 30),
    ];
    await shot(infinite(whole, images: at(8)));
    expect(await shot(infinite([tile(1), tile(2)], images: at(24))), await redrawn(infinite(whole, images: at(24))));
  });
}
