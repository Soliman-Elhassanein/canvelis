import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:canvelis/src/rust/stroke.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/frames.dart';

const _size = ui.Size(140, 140);
const _id = Transform(scale: 1, translateX: 0, translateY: 0);
final _lightPaper = PaperSpecOut(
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
final _darkPaper = PaperSpecOut(
  pattern: PaperPattern.blank,
  paperColor: 0xff111111,
  basePattern: PaperPattern.blank,
  spacingMm: 8,
  marginEnabled: false,
  marginMm: 20,
  lineColor: 0xff333333,
  imageAssetId: null,
  imageCoverFit: false,
);

Mesh _rectMesh(double x0, double y0, double x1, double y1) => Mesh(
      vertices: Float32List(0),
      indices: Uint32List(0),
      outlinePoints: Float32List.fromList([x0, y0, x1, y0, x1, y1, x0, y1]),
      outlineCounts: Uint32List.fromList([4]),
    );

List<StyleRun> _run(int color, {bool highlighter = false}) => [
      StyleRun(
        color: color,
        isHighlighter: highlighter,
        indexStart: 0,
        indexCount: 0,
        outlineStart: 0,
        outlineCount: 1,
        outlinePointStart: 0,
        bounds: highlighter ? Float32List.fromList([10, 10, 30, 30]) : Float32List(0),
      ),
    ];

FrameOut _frame(List<VisibleTile> tiles, {SelectionOut? selection, PaperSpecOut? paper}) => FrameOut(
      floatingEmbeds: const [],
      pinnedEmbeds: const [],
      tiles: tiles,
      activeMesh: Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0),
      ),
      activeStyle: null,
      activeTransform: null,
      selection: selection,
      infinitePaper: paper ?? _lightPaper,
      spaceKind: SpaceKind.infinite,
      pages: const [],
      activePageIndex: 0,
      pageCount: 0,
    );

Future<int> _pixel(TilePictures presenter, FrameOut frame, int x, int y) async {
  final rec = ui.PictureRecorder();
  presenter.paint(ui.Canvas(rec), frame, selectionChrome: false, pixelRatio: 1);
  final pic = rec.endRecording();
  final img = await pic.toImage(_size.width.toInt(), _size.height.toInt());
  final data = (await img.toByteData(format: ui.ImageByteFormat.rawRgba))!;
  final off = (y * img.width + x) * 4;
  final px = (data.getUint8(off + 3) << 24) |
      (data.getUint8(off) << 16) |
      (data.getUint8(off + 1) << 8) |
      data.getUint8(off + 2);
  img.dispose();
  pic.dispose();
  return px;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('clonedFrom rejects legacy no-ack, overlap/darkPaper mismatch, and missing source without silent corruption', () async {
    final srcId = BigInt.from(1);
    final cloneId = BigInt.from(2);
    final srcTile = VisibleTile(
      id: srcId,
      transform: _id,
      changedMesh: _rectMesh(10, 10, 30, 30),
      changedStyles: _run(0xff1565c0),
      bounds: Float32List.fromList([10, 10, 30, 30]),
      contentGeneration: BigInt.from(10),
    );
    final cloneRef = VisibleTile(
      id: cloneId,
      transform: const Transform(scale: 1, translateX: 40, translateY: 0),
      bounds: Float32List.fromList([50, 10, 70, 30]),
      contentGeneration: BigInt.from(11),
      clonedFrom: srcId,
    );

    final legacy = TilePictures()..viewport = _size;
    addTearDown(legacy.dispose);
    legacy.update(_frame([srcTile]));
    legacy.update(_frame([
      VisibleTile(id: srcId, transform: _id, bounds: srcTile.bounds, contentGeneration: BigInt.from(10)),
      cloneRef,
    ]));
    expect(legacy.debugClonedReused, 0);

    final optIn = TilePictures(onRetainedAcks: (_) {})..viewport = _size;
    addTearDown(optIn.dispose);
    optIn.update(_frame([srcTile]));
    optIn.overlap = HighlighterOverlap.darken;
    optIn.update(_frame([
      VisibleTile(id: srcId, transform: _id, bounds: srcTile.bounds, contentGeneration: BigInt.from(10)),
      cloneRef,
    ]));
    expect(optIn.debugClonedReused, 0);

    optIn.overlap = HighlighterOverlap.blend;
    optIn.update(_frame([srcTile]));
    optIn.update(_frame(
      [
        VisibleTile(id: srcId, transform: _id, bounds: srcTile.bounds, contentGeneration: BigInt.from(10)),
        cloneRef,
      ],
      paper: _darkPaper,
    ));
    expect(optIn.debugClonedReused, 0);

    optIn.update(_frame([
      VisibleTile(
        id: BigInt.from(99),
        transform: _id,
        bounds: srcTile.bounds,
        contentGeneration: BigInt.from(12),
        clonedFrom: BigInt.from(999),
      ),
    ]));
    expect(optIn.debugClonedReused, 0);
  });

  test('duplicate-of-duplicate, source edit/reload, highlighter order, lifted subset, relieve, and dispose stay exact', () async {
    final fallback = VelloTiles(Frames(), preferGpu: false);
    final ackLog = <List<RetainedTileAck>>[];
    final presenter = TilePictures(vello: fallback, onRetainedAcks: ackLog.add)..viewport = _size;

    final t0 = BigInt.from(1);
    final t1 = BigInt.from(2);
    final t2 = BigInt.from(3);
    final hl = BigInt.from(4);

    final f0 = _frame([
      VisibleTile(
        id: t0,
        transform: _id,
        changedMesh: _rectMesh(10, 10, 30, 30),
        changedStyles: _run(0xff1565c0),
        bounds: Float32List.fromList([10, 10, 30, 30]),
        contentGeneration: BigInt.from(1),
      ),
      VisibleTile(
        id: hl,
        transform: _id,
        changedMesh: _rectMesh(10, 10, 30, 30),
        changedStyles: _run(0xffffeb3b, highlighter: true),
        bounds: Float32List.fromList([10, 10, 30, 30]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(f0);
    expect(presenter.debugPicturesRecorded, 2);

    final f1 = _frame([
      VisibleTile(id: t0, transform: _id, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(1)),
      VisibleTile(id: hl, transform: _id, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(2)),
      VisibleTile(
        id: t1,
        transform: const Transform(scale: 1, translateX: 40, translateY: 0),
        bounds: Float32List.fromList([50, 10, 70, 30]),
        contentGeneration: BigInt.from(3),
        clonedFrom: t0,
      ),
    ]);
    presenter.update(f1);
    expect(presenter.debugClonedReused, 1);

    final f2 = _frame([
      VisibleTile(id: t0, transform: _id, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(1)),
      VisibleTile(id: t1, transform: const Transform(scale: 1, translateX: 40, translateY: 0), bounds: Float32List.fromList([50, 10, 70, 30]), contentGeneration: BigInt.from(3)),
      VisibleTile(
        id: t2,
        transform: const Transform(scale: 1, translateX: 80, translateY: 0),
        bounds: Float32List.fromList([90, 10, 110, 30]),
        contentGeneration: BigInt.from(4),
        clonedFrom: t1,
      ),
    ]);
    presenter.update(f2);
    expect(presenter.debugClonedReused, 2);
    expect(await _pixel(presenter, f2, 20, 20), 0xff1565c0);
    expect(await _pixel(presenter, f2, 60, 20), 0xff1565c0);
    expect(await _pixel(presenter, f2, 100, 20), 0xff1565c0);

    final fEditedSource = _frame([
      VisibleTile(
        id: t0,
        transform: _id,
        changedMesh: _rectMesh(10, 10, 30, 30),
        changedStyles: _run(0xffc62828),
        bounds: Float32List.fromList([10, 10, 30, 30]),
        contentGeneration: BigInt.from(5),
      ),
      VisibleTile(id: t1, transform: const Transform(scale: 1, translateX: 40, translateY: 0), bounds: Float32List.fromList([50, 10, 70, 30]), contentGeneration: BigInt.from(3)),
      VisibleTile(id: t2, transform: const Transform(scale: 1, translateX: 80, translateY: 0), bounds: Float32List.fromList([90, 10, 110, 30]), contentGeneration: BigInt.from(4)),
    ]);
    presenter.update(fEditedSource);
    expect(await _pixel(presenter, fEditedSource, 20, 20), 0xffc62828);
    expect(await _pixel(presenter, fEditedSource, 60, 20), 0xff1565c0);
    expect(await _pixel(presenter, fEditedSource, 100, 20), 0xff1565c0);

    final fLifted = _frame(
      [
        VisibleTile(id: t0, transform: _id, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(5)),
        VisibleTile(id: t2, transform: const Transform(scale: 1, translateX: 80, translateY: 0), bounds: Float32List.fromList([90, 10, 110, 30]), contentGeneration: BigInt.from(4)),
      ],
      selection: SelectionOut(
        bounds: Float32List.fromList([50, 10, 70, 30]),
        outline: Float32List(0),
        pivot: Float32List.fromList([60, 20]),
        moved: Float32List.fromList([0, 40]),
        scale: 1,
        angle: 0,
        hasInk: true,
        hasEmbed: false,
        lifted: [
          VisibleTile(
            id: t1,
            transform: const Transform(scale: 1, translateX: 40, translateY: 0),
            bounds: Float32List.fromList([50, 10, 70, 30]),
            contentGeneration: BigInt.from(3),
          ),
        ],
      ),
    );
    presenter.update(fLifted);
    expect(await _pixel(presenter, fLifted, 60, 60), 0xff1565c0);
    expect(await _pixel(presenter, fLifted, 100, 20), 0xff1565c0);

    expect(ackLog.last.length, 3);
    fallback.relieve();
      expect(fallback.inkOf(t1), isNull);
      expect(ackLog.last.map((ack) => ack.id), unorderedEquals([t0, t1, t2]));
      expect(await _pixel(presenter, fLifted, 60, 60), 0xff1565c0);

    presenter.dispose();
    expect(ackLog.last, isEmpty);
    expect(presenter.debugImageBytes, 0);
  });
}
