import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/embed_images.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/pinned_card.dart' show PinnedCard;
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart' show VisibleTile;
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart' show Frames;
import '../../support/render_frames.dart' show inkColor, liveColor, page, paged, pinned, square, tile;

const _strokes = [
  ui.Rect.fromLTRB(52, 40, 108, 98),
  ui.Rect.fromLTRB(56, 58, 108, 70),
];
const _active = ui.Rect.fromLTRB(56, 50, 108, 62);

class _Texture extends VelloTiles {
  _Texture(this.addedInk, this.liveReady) : super(Frames(), preferGpu: false);

  final bool liveReady;

  @override
  final List<VisibleTile> addedInk;

  @override
  bool get leftToTexture => true;

  @override
  bool get coversCommittedWithTexture => true;

  @override
  bool get directEligible => true;

  @override
  bool canPaint(VisibleTile tile, double ratio, {bool interim = false}) => tile.id != VelloTiles.liveId || liveReady;

  @override
  bool paint(ui.Canvas canvas, VisibleTile tile, double ratio, {bool interim = false}) {
    if (tile.id == VelloTiles.liveId) {
      canvas.drawRect(_active, ui.Paint()..color = const ui.Color(liveColor));
    } else if (!addedInk.any((piece) => piece.id == tile.id)) {
      canvas.drawRect(_strokes[tile.id.toInt() - 1], ui.Paint()..color = ui.Color(inkColor(tile.id)));
    }
    return true;
  }

  @override
  void update(List<VisibleTile> visible, double ratio, {VelloStyle style = const VelloStyle()}) {}
}

class _Images extends EmbedImages {
  _Images() : super((_) => null);

  @override
  void paint(ui.Canvas canvas, ui.Rect rect, int id, {required bool damaged, double? pageWidth, required double pixelRatio}) {
    canvas.drawRect(rect, ui.Paint()..color = const ui.Color(0xff0000ff));
  }
}

Future<Uint8List> _render(FrameOut frame, {required bool direct, bool liveReady = true}) async {
  final images = _Images();
  addTearDown(images.dispose);
  var paintedPdf = false;
  images.paintPdfOverflow = (canvas, id, rect) {
    expect(id, 2);
    paintedPdf = true;
    canvas.drawRect(rect, ui.Paint()..color = const ui.Color(0xffffffff));
    return true;
  };
  final pending = frame.pages.single.tiles.where((tile) => tile.addedMesh != null).toList();
  final embeds = frame.pages.single.pinnedEmbeds;
  final website = embeds.where((embed) => embed.kind == EmbedKind.web).firstOrNull;
  final presenter = FlutterPresenter(embeds: images, vello: direct ? _Texture(pending, liveReady) : null)
    ..viewport = const ui.Size(128, 128)
    ..deskColor = const ui.Color(0xff000000)
    ..roundEmbeds = false
    ..livePages = {2, if (website != null) website.id}
    ..update(frame);
  addTearDown(presenter.dispose);
  final recorder = ui.PictureRecorder();
  final canvas = ui.Canvas(recorder)..clipRect(ui.Offset.zero & presenter.viewport);
  presenter.paintScreen(canvas, frame, pixelRatio: 1, deviceAligned: true);
  if (website != null) {
    canvas
      ..save()
      ..clipRRect(website.card)
      ..drawColor(const ui.Color(0xff800080), ui.BlendMode.src);
    presenter.paintOnPage(canvas, embeds, website.id);
    canvas.restore();
  }
  if (presenter.leftOver) presenter.paintOver(canvas);
  expect(presenter.leftBetween, direct);
  if (presenter.leftBetween) presenter.paintBetween(canvas);
  if (direct && pending.isNotEmpty) expect(presenter.leftAbove, isTrue);
  if (presenter.leftAbove) presenter.paintAbove(canvas);
  final picture = recorder.endRecording();
  addTearDown(picture.dispose);
  expect(paintedPdf, isTrue);
  final image = await picture.toImage(128, 128);
  addTearDown(image.dispose);
  return (await image.toByteData())!.buffer.asUint8List();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  FrameOut scene({bool pending = false, bool website = false}) {
    final pdf = EmbedFrame(
      id: 2,
      assetId: 0,
      name: '',
      rect: Float64List.fromList([44, 24, 76, 56]),
      kind: EmbedKind.pdf,
      textStamp: 0,
      pageWidth: 76,
      damaged: false,
      selected: false,
      inkFrom: 1,
      fullLength: false,
      seeThrough: false,
    );
    final strokes = [
      for (final (i, rect) in _strokes.indexed)
        tile(i + 1, mesh: square(rect.left, rect.top, rect.right, rect.bottom)),
    ];
    if (pending) {
      final later = strokes.last;
      strokes.last = VisibleTile(
        id: later.id,
        transform: later.transform,
        bounds: later.bounds,
        base: later.base,
        changedMesh: later.changedMesh,
        changedStyles: later.changedStyles,
        addedMesh: later.changedMesh,
        addedStyles: later.changedStyles,
        addedAfter: 0,
      );
    }
    return paged([
      page(1, [8, 8, 80, 120], strokes,
          images: [
            pinned(1, 5, [36, 20, 76, 92]),
            if (website)
              EmbedFrame(
                id: 3,
                assetId: 6,
                name: 'https://example.org',
                rect: Float64List.fromList([48, 16, 72, 84]),
                kind: EmbedKind.web,
                textStamp: 0,
                pageWidth: 360,
                damaged: false,
                selected: false,
                fullLength: false,
                seeThrough: false,
              ),
            pdf,
          ],
          live: pending ? square(_active.left, _active.top, _active.right, _active.bottom) : null,
          overflow: true),
    ]);
  }

  List<int> rgb(Uint8List pixels, int y) {
    final start = (128 * y + 96) * 4;
    return pixels.sublist(start, start + 3);
  }

  test('texture edge repair keeps a raised live PDF between older and newer ink over an image', () async {
    newCanvas();
    final frame = scene();
    final ordinary = await _render(frame, direct: false);
    final direct = await _render(frame, direct: true);

    final white = rgb(ordinary, 48);
    expect(white.first, greaterThan(0));
    expect(white, everyElement(white.first));
    expect(rgb(ordinary, 64)[1], greaterThan(rgb(ordinary, 64)[0]));
    expect(rgb(ordinary, 92)[0], greaterThan(rgb(ordinary, 92)[1]));
    expect(rgb(ordinary, 104)[2], greaterThan(rgb(ordinary, 104)[0]));
    for (final y in [48, 64, 92, 104]) {
      expect(rgb(direct, y), rgb(ordinary, y), reason: 'Desk overflow at (96, $y)');
    }
  });

  test('pending texture refresh keeps added and active ink over raised PDF overflow', () async {
    newCanvas();
    final frame = scene(pending: true);
    final ordinary = await _render(frame, direct: false);
    final active = rgb(ordinary, 54);
    expect(active[1], greaterThan(active[2]));
    expect(active[2], greaterThan(active[0]));
    expect(rgb(ordinary, 60), active);
    final added = rgb(ordinary, 66);
    expect(added[1], greaterThan(added[2]));
    expect(added[0], greaterThan(0));
    for (final ready in [true, false]) {
      final direct = await _render(frame, direct: true, liveReady: ready);
      for (final y in [48, 54, 60, 66]) {
        expect(rgb(direct, y), rgb(ordinary, y), reason: 'Desk overflow at (96, $y), live tile ready: $ready');
      }
    }
  });

  test('texture edge repair preserves raised PDF overflow above a live website', () async {
    newCanvas();
    final frame = scene(website: true);
    final ordinary = await _render(frame, direct: false);
    final direct = await _render(frame, direct: true);
    final shaded = rgb(ordinary, 48);
    expect(shaded[0], greaterThan(128));
    expect(shaded[1], greaterThan(0));
    expect(shaded[2], shaded[0]);
    expect(rgb(ordinary, 36), shaded);
    for (final y in [48, 36]) {
      expect(rgb(direct, y), shaded, reason: 'Raised PDF over website at (96, $y)');
    }
  });
}
