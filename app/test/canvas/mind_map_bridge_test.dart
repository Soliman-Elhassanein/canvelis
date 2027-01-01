import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/rust_engine.dart' show mapBatchFits;
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/ports.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/render/same_frame.dart';
import 'package:canvelis/src/rust/api.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_engine.dart';
import '../support/noted_engine.dart' show spellAnswer;
import '../support/render_frames.dart';

class _Store implements CanvasStore {
  @override
  Future<void> save() async {}
}

void main() {
  test('map transport bounds serialized bytes, IDs, photo imports and point triples', () {
    MapEditIn heading(int id, int count) => MapEditIn(kind: MapEditKind.heading, topic: id, text: 'é' * count);
    expect(mapBatchFits([heading(1, 100000)], 0), isTrue);
    expect(mapBatchFits([heading(1, 100000), heading(2, 1)], 0), isFalse);
    expect(mapBatchFits([heading(0x100000001, 1)], 0), isFalse);
    const photo = MapEditIn(kind: MapEditKind.add, topic: 1, content: MapContentData(
      photo: MapPhotoData(assetId: 0, rect: (0.0, 0.0, 20.0, 30.0)),
    ));
    expect(mapBatchFits([photo], 0), isFalse);
    expect(mapBatchFits([photo], 1), isTrue);
    expect(mapBatchFits(List.filled(21, photo), 21), isFalse);
    MapEditIn ink(int length) => MapEditIn(kind: MapEditKind.add, topic: 1, content: MapContentData(
      ink: MapInkData(color: 0xff000000, highlighter: false, fillOpacity: 0, points: Float32List(length)),
    ));
    expect(mapBatchFits([ink(4)], 0), isFalse);
    expect(mapBatchFits([ink(600000)], 0), isTrue);
    expect(mapBatchFits([ink(600000), ink(3)], 0), isFalse);
  });

  test('only accepted map creation dirties a canvas', () async {
    for (final result in [null, 7]) {
      final engine = FakeEngine()..reset([spellAnswer('addMindMap(1, Plan)', result)]);
      final canvas = CanvasController(engine, autosave: Autosave(_Store()));
      expect(canvas.addMindMap(BigInt.one, 'Plan'), result);
      expect(engine.log, engine.script);
      expect(canvas.unsaved, result != null);
      await canvas.flush();
    }
  });

  test('a map revision change invalidates an otherwise identical frame', () {
    FrameOut shown(int key) => infinite([], images: [
      EmbedFrame(id: 1, assetId: 0, name: 'Plan', kind: EmbedKind.mindMap,
        rect: Float64List.fromList([0, 0, 200, 120]), textStamp: 0, pageWidth: 200,
        selected: false, fullLength: false, seeThrough: true, damaged: false,
        mapRevision: BigInt.from(key)),
    ]);
    expect(sameFrame(shown(1), shown(1)), isTrue);
    expect(sameFrame(shown(1), shown(2)), isFalse);
  });
}
