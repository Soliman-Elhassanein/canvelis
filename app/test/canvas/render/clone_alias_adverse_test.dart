import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/render/vello_tiles.dart';
import 'package:canvelis/settings.dart' show HighlighterOverlap;
import 'package:canvelis/src/rust/api.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/src/rust/scene.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/frames.dart';

const _size = ui.Size(140, 140);
List<StyleRun> _run(int color, {bool highlighter = false}) => [
      outlineRun(color, highlighter: highlighter, bounds: highlighter ? [10, 10, 30, 30] : const []),
    ];

FrameOut _frame(List<VisibleTile> tiles, {SelectionOut? selection, PaperSpecOut? paper}) =>
    infiniteFrame(tiles, selection: selection, paper: paper, marked: false);

Future<int> _pixel(FlutterPresenter presenter, FrameOut frame, int x, int y) => pixelAt(presenter, frame, x, y, size: _size);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('clonedFrom rejects legacy no-ack, overlap/darkPaper mismatch, and missing source without silent corruption', () async {
    final srcId = BigInt.from(1);
    final cloneId = BigInt.from(2);
    final srcTile = VisibleTile(
      id: srcId,
      transform: unmoved,
      changedMesh: rectMesh(10, 10, 30, 30),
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

    final legacy = FlutterPresenter()..viewport = _size;
    addTearDown(legacy.dispose);
    legacy.update(_frame([srcTile]));
    legacy.update(_frame([
      VisibleTile(id: srcId, transform: unmoved, bounds: srcTile.bounds, contentGeneration: BigInt.from(10)),
      cloneRef,
    ]));
    expect(legacy.debugClonedReused, 0);

    final optIn = FlutterPresenter(onRetainedAcks: (_) {})..viewport = _size;
    addTearDown(optIn.dispose);
    optIn.update(_frame([srcTile]));
    optIn.overlap = HighlighterOverlap.darken;
    optIn.update(_frame([
      VisibleTile(id: srcId, transform: unmoved, bounds: srcTile.bounds, contentGeneration: BigInt.from(10)),
      cloneRef,
    ]));
    expect(optIn.debugClonedReused, 0);

    optIn.overlap = HighlighterOverlap.blend;
    optIn.update(_frame([srcTile]));
    optIn.update(_frame(
      [
        VisibleTile(id: srcId, transform: unmoved, bounds: srcTile.bounds, contentGeneration: BigInt.from(10)),
        cloneRef,
      ],
      paper: darkPaper,
    ));
    expect(optIn.debugClonedReused, 0);

    optIn.update(_frame([
      VisibleTile(
        id: BigInt.from(99),
        transform: unmoved,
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
    final presenter = FlutterPresenter(vello: fallback, onRetainedAcks: ackLog.add)..viewport = _size;

    final t0 = BigInt.from(1);
    final t1 = BigInt.from(2);
    final t2 = BigInt.from(3);
    final hl = BigInt.from(4);

    final f0 = _frame([
      VisibleTile(
        id: t0,
        transform: unmoved,
        changedMesh: rectMesh(10, 10, 30, 30),
        changedStyles: _run(0xff1565c0),
        bounds: Float32List.fromList([10, 10, 30, 30]),
        contentGeneration: BigInt.from(1),
      ),
      VisibleTile(
        id: hl,
        transform: unmoved,
        changedMesh: rectMesh(10, 10, 30, 30),
        changedStyles: _run(0xffffeb3b, highlighter: true),
        bounds: Float32List.fromList([10, 10, 30, 30]),
        contentGeneration: BigInt.from(2),
      ),
    ]);
    presenter.update(f0);
    expect(presenter.debugMeshUpdates, 2);

    final f1 = _frame([
      VisibleTile(id: t0, transform: unmoved, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(1)),
      VisibleTile(id: hl, transform: unmoved, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(2)),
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
      VisibleTile(id: t0, transform: unmoved, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(1)),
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
        transform: unmoved,
        changedMesh: rectMesh(10, 10, 30, 30),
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
        VisibleTile(id: t0, transform: unmoved, bounds: Float32List.fromList([10, 10, 30, 30]), contentGeneration: BigInt.from(5)),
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
