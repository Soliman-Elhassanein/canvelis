import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

const _root = MapDraft('Journey', [
  MapDraft('Tickets', [MapDraft('Train')]),
  MapDraft('Packing'),
  MapDraft('Hotel'),
]);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final engine = RustEngine();
  NewMapLayout? standard;
  late MapRegistry maps;

  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;
  core.MindMapOut map(int id) => core.mindMap(id: id, revision: shown())!;
  MapPreview preview(CreateMap request) => maps.open({MapGrant.create}).call(createMap, request).value!;

  setUp(() {
    core.newCanvas();
    shown();
    standard = null;
    maps = MapRegistry(
      engine,
      CanvasController(engine),
      platform: MapPlatform.linux,
      shown: shown,
      changed: (_) {},
      layout: () => standard ?? NewMapLayout.twoSided,
    );
  });

  test('Apply stores exactly what the preview drew, in one undo step, and reopening keeps it', () async {
    for (final layout in NewMapLayout.values) {
      core.newCanvas();
      shown();
      maps.close();
      maps = MapRegistry(engine, CanvasController(engine), platform: MapPlatform.linux, shown: shown, changed: (_) {});
      final checked = preview(CreateMap(_root, layout: layout));
      final topics = [for (final topic in checked.topics) (topic.heading, topic.rect)];
      final landing = checked.landing!.rect;
      final id = maps.session.accept(checked).value!.map;
      List<(String, MapRect)> stored() => [for (final topic in map(id).topics) (topic.heading, topic.rect)];
      expect(map(id).layout, layout.bridge);
      expect(stored(), unorderedEquals(topics));
      final bytes = await core.saveDocument(canvasId: List.filled(16, 7));
      core.undo();
      expect(core.listEmbeds(), isEmpty);
      await core.openDocument(bytes: bytes);
      shown();
      expect(map(id).layout, layout.bridge, reason: 'reopened');
      expect(stored(), unorderedEquals(topics));
      expect(landing.$3, greaterThan(0));
    }
  });

  test('the default reaches every way to make a map, a named layout wins, and old maps stay', () {
    MapRect rect(CreateMap request) => maps.open({MapGrant.create}).call(findPlace, request).value!.rect;
    final old = maps.session.start(shown())!;
    final wide = rect(const CreateMap(_root, at: (700, 450)));
    standard = NewMapLayout.vertical;
    expect(rect(const CreateMap(_root, at: (700, 450))), isNot(wide));
    final drawn = maps.session.start(shown())!;
    final asked = maps.session.accept(preview(const CreateMap(_root, at: (700, 450)))).value!.map;
    final named = maps.session.accept(preview(const CreateMap(_root, at: (700, 450), layout: NewMapLayout.horizontal))).value!.map;
    standard = null;
    final after = maps.session.start(shown())!;
    expect([for (final id in [old, drawn, asked, named, after]) map(id).layout], [
      core.MapLayout.twoSided,
      core.MapLayout.vertical,
      core.MapLayout.vertical,
      core.MapLayout.horizontal,
      core.MapLayout.twoSided,
    ]);
  });
}
