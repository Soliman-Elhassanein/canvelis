import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

const _viewport = ui.Size(120, 120);
final _zeroBounds = Float32List(4);

final _paper = PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: 0xffffffff,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 20,
  lineColor: 0xffd0d0d0,
  imageAssetId: null,
  imageCoverFit: false,
);

Mesh _mesh() => Mesh(
  vertices: Float32List.fromList([10, 10, 50, 10, 10, 50]),
  indices: Uint32List.fromList([0, 1, 2]),
  outlinePoints: Float32List(0),
  outlineCounts: Uint32List(0),
);

FrameOut _frame({
  double scale = 1,
  double tx = 0,
  Mesh? mesh,
  bool highlighter = false,
}) => FrameOut(
  floatingEmbeds: const [],
  pinnedEmbeds: const [],
  tiles: [
    VisibleTile(
      id: BigInt.one,
      transform: Transform(scale: scale, translateX: tx, translateY: 0),
      bounds: _zeroBounds,
      changedMesh: mesh,
      changedStyles: mesh == null
          ? null
          : [
              StyleRun(
                color: highlighter ? 0xffffd600 : 0xff202020,
                isHighlighter: highlighter,
                indexStart: 0,
                indexCount: 3,
                outlineStart: 0,
                outlineCount: 0,
                outlinePointStart: 0,
                bounds: Float32List.fromList([10, 10, 50, 50]),
              ),
            ],
    ),
  ],
      activeMesh: Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0),
      ),
  infinitePaper: _paper,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

Future<Uint8List> _render(
  FlutterPresenter presenter,
  FrameOut frame, {
  double ratio = 1,
}) async {
  final recorder = ui.PictureRecorder();
  presenter.paintScreen(
    ui.Canvas(recorder)..scale(ratio),
    frame,
    pixelRatio: ratio,
    deviceAligned: false,
    selectionChrome: false,
  );
  final picture = recorder.endRecording();
  final image = await picture.toImage(
    (_viewport.width * ratio).round(),
    (_viewport.height * ratio).round(),
  );
  final data = await image.toByteData(format: ui.ImageByteFormat.rawRgba);
  image.dispose();
  picture.dispose();
  return Uint8List.fromList(data!.buffer.asUint8List());
}

int _rgb(Uint8List pixels, double x, double y, double ratio) {
  final i =
      (((y * ratio).floor() * (_viewport.width * ratio).round()) +
          (x * ratio).floor()) *
      4;
  return pixels[i] << 16 | pixels[i + 1] << 8 | pixels[i + 2];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test(
    'Vello screen ink keeps exact 2x DPR pixels across pan, zoom reversal, and settled frames',
    () async {
    final presenter = FlutterPresenter()..viewport = _viewport;
    addTearDown(presenter.dispose);
    final original = _frame(mesh: _mesh());
    presenter.update(original);
    final exact = await _render(presenter, original, ratio: 2);
    expect(_rgb(exact, 20, 20, 2), 0x202020);

    final panned = _frame(tx: 16);
    presenter.update(panned);
    final moved = await _render(presenter, panned, ratio: 2);
    expect(_rgb(moved, 20, 20, 2), 0xffffff);
    expect(_rgb(moved, 36, 20, 2), 0x202020);

    final zoomed = _frame(scale: 1.5, tx: 4);
    presenter.update(zoomed);
    final enlarged = await _render(presenter, zoomed, ratio: 2);
    expect(_rgb(enlarged, 34, 25, 2), 0x202020);

    final reversed = _frame(mesh: null);
    presenter.update(reversed);
    final returned = await _render(presenter, reversed, ratio: 2);
    expect(returned, exact);
    },
  );

  test(
    'Vello screen ink changes overlap style without reusing stale colors',
    () async {
    final presenter = FlutterPresenter()..viewport = _viewport;
    addTearDown(presenter.dispose);
    final first = _frame(mesh: _mesh(), highlighter: true);
    presenter.update(first);
    final yellow = await _render(presenter, first, ratio: 2);
      expect(
        _rgb(yellow, 20, 20, 2),
        highlighterInk(0xffffd600).toARGB32() & 0xffffff,
      );

    presenter.overlap = HighlighterOverlap.darken;
    final changed = _frame(mesh: _mesh(), highlighter: true);
    presenter.update(changed);
    final darkened = await _render(presenter, changed, ratio: 2);
      expect(
        _rgb(darkened, 20, 20, 2),
        highlighterInk(0xffffd600).toARGB32() & 0xffffff,
      );
    expect(darkened, yellow);
    },
  );
}
