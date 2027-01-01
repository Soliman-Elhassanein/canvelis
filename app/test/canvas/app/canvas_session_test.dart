import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

const _all = {MapGrant.read, MapGrant.edit, MapGrant.create};
const _journey = CreateMap(MapDraft('Journey', [MapDraft('Tickets')]));
const _heart = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]';

class _Controller extends CanvasController {
  _Controller(super.engine);

  int edits = 0;

  @override
  void edited() => edits++;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final engine = RustEngine();
  late _Controller controller;
  late CanvasSession session;
  late bool busy;
  late int redraws;
  void Function()? onChanged;

  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;
  CanvasSession open() => CanvasSession(engine, controller, shown: () => busy ? null : shown(), changed: (_) {
    redraws++;
    onChanged?.call();
  });
  Future<List<int>> bytes() => core.saveDocument(canvasId: List.filled(16, 7));
  List<core.MapTopicOut> topics(int map) => engine.mindMap(map, shown())!.topics;
  List<Object?> shape(int map) => [
    for (final topic in topics(map)) (topic.id, topic.heading, topic.rect, topic.side, topic.children.join(',')),
  ];
  List<String> headings(int map) => [for (final topic in topics(map)) topic.heading];
  int heart() => engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _heart)!;

  Future<void> untouched(void Function() act) async {
    final before = (await bytes(), controller.edits, redraws, core.canUndo(), core.canRedo());
    act();
    expect(await bytes(), before.$1);
    expect((controller.edits, redraws, core.canUndo(), core.canRedo()), (before.$2, before.$3, before.$4, before.$5));
  }

  Future<void> refuses(MapResult<Object> Function() act, MapStatus status) => untouched(() => expect(act().status, status));

  setUp(() {
    core.newCanvas();
    shown();
    controller = _Controller(engine);
    busy = false;
    redraws = 0;
    onChanged = null;
    session = open();
  });

  test('an accepted two-topic map is one edit beside a manual child and survives reopening', () async {
    final access = session.grant({MapGrant.create});
    final dropped = access.preview(_journey).value!;
    await untouched(() {
      expect([for (final topic in dropped.topics) (topic.heading, topic.parent)], [('Journey', null), ('Tickets', 0)]);
      dropped.cancel();
    });
    await refuses(() => session.accept(dropped), MapStatus.cancelled);

    final preview = access.preview(_journey).value!;
    final applied = session.accept(preview).value!;
    final map = applied.map;
    expect((controller.edits, redraws, applied.source, applied.topic), (1, 1, engine.sourceRevision(map), 1));
    await untouched(() {
      expect(session.accept(preview).value, applied);
      preview.cancel();
      expect(session.accept(preview).status, MapStatus.applied);
    });
    final made = topics(map);
    expect([for (final topic in made) topic.rect], [for (final topic in preview.topics) topic.rect]);
    expect(made.where((topic) => topic.connectorEndpoints != null), hasLength(1));

    final turn = engine.beginMindMapEdit(map, shown())!;
    expect(session.write(() => engine.editMindMap(turn, [
      const core.MapEditIn(kind: core.MapEditKind.insert, parent: 1, index: 1, side: core.BranchSide.left),
    ], const [])), 3);
    expect(controller.edits, 2);
    final full = await bytes();
    core.undo();
    expect(headings(map), ['Journey', 'Tickets']);
    core.undo();
    expect(engine.listEmbeds(), isEmpty);
    await untouched(() => session.accept(preview));
    core.redo();
    expect(headings(map), ['Journey', 'Tickets']);
    core.redo();
    expect(await bytes(), full);
    final before = shape(map);
    await core.openDocument(bytes: full);
    expect(shape(map), before);
    expect(await bytes(), full);
  });

  test('a manual session keeps blank and repeated topics that a request refuses', () async {
    final map = session.start(shown())!;
    for (final index in [0, 1]) {
      final turn = engine.beginMindMapEdit(map, shown())!;
      expect(session.write(() => engine.editMindMap(turn, [
        core.MapEditIn(kind: core.MapEditKind.insert, parent: 1, index: index, side: core.BranchSide.right),
      ], const [])), isNotNull);
    }
    expect(headings(map), ['', '', '']);
    expect(controller.edits, 3);
    session.close();
    await untouched(() {
      expect(session.start(shown()), isNull);
      expect(session.write(() => throw StateError('closed')), isNull);
    });
  });

  test('a read and its previews hold only the granted branch', () async {
    final map = heart();
    final access = session.grant(_all, branch: (map: map, topic: 2));
    final branch = access.read().value!;
    expect((branch.heading, branch.children.single.heading), ('Valves', 'Mitral'));
    final added = access.preview(AddTopic(branch.children.single, const MapDraft('Leaflets'))).value!;
    expect([for (final topic in added.topics) topic.heading], ['Valves', 'Mitral', 'Leaflets']);
    final applied = session.accept(added).value!;
    expect((applied.map, applied.topic), (map, 5));
    await refuses(access.read, MapStatus.stale);
    expect(topics(map).map((topic) => topic.heading), unorderedEquals(['Heart', 'Valves', 'Muscle', 'Mitral', 'Leaflets']));

    final next = session.grant(_all, branch: (map: map, topic: 2));
    final renamed = next.preview(RenameTopic(next.read().value!, 'Flow')).value!;
    expect(session.accept(renamed).status, MapStatus.applied);
    expect(headings(map), contains('Flow'));
  });

  test('a collapsed branch keeps its hidden topics out of the read', () async {
    final map = heart();
    final turn = engine.beginMindMapEdit(map, shown())!;
    engine.editMindMap(turn, [const core.MapEditIn(kind: core.MapEditKind.collapse, topic: 2, collapsed: true)], const []);
    final branch = session.grant({MapGrant.read}, branch: (map: map, topic: 2)).read().value!;
    expect((branch.heading, branch.collapsed, branch.children.length), ('Valves', true, 0));
    final hidden = session.grant({MapGrant.read}, branch: (map: map, topic: 4));
    expect(hidden.read().status, MapStatus.unsupported);
  });

  test('missing grants, foreign handles and foreign previews are refused', () async {
    final map = heart();
    final branch = (map: map, topic: 2);
    await refuses(session.grant({MapGrant.edit, MapGrant.create}, branch: branch).read, MapStatus.refused);
    await refuses(session.grant(_all).read, MapStatus.refused);
    await refuses(session.grant(_all, branch: (map: 99, topic: 1)).read, MapStatus.refused);
    final reader = session.grant({MapGrant.read}, branch: branch);
    final topic = reader.read().value!;
    await refuses(() => reader.preview(AddTopic(topic, const MapDraft('A'))), MapStatus.refused);
    await refuses(() => reader.preview(_journey), MapStatus.refused);
    final editor = session.grant(_all, branch: branch);
    await refuses(() => editor.preview(RenameTopic(topic, 'A')), MapStatus.refused);
    final preview = editor.preview(_journey).value!;
    await refuses(() => open().accept(preview), MapStatus.refused);
    expect(session.accept(preview).status, MapStatus.applied);
  });

  test('revoking and closing end earlier reads and previews for good', () async {
    final branch = (map: heart(), topic: 2);
    for (final (end, status) in [
      ((MapAccess access) => access.revoke(), MapStatus.refused),
      ((MapAccess _) => session.close(), MapStatus.stale),
    ]) {
      final access = session.grant(_all, branch: branch);
      final read = access.read().value!;
      final preview = access.preview(AddTopic(read, const MapDraft('Late'))).value!;
      end(access);
      expect((read.heading, read.children.length, preview.topics.length), ('', 0, 0));
      session.grant(_all, branch: branch);
      await refuses(access.read, status);
      await refuses(() => access.preview(_journey), status);
      await refuses(() => session.accept(preview), status);
    }
  });

  test('another document takes no earlier read, preview or approval', () async {
    final first = await bytes();
    for (final replace in <Future<void> Function()>[
      () async => core.newCanvas(),
      () async => core.loadScene(seed: BigInt.zero, strokes: 0),
      () => core.openDocument(bytes: first),
    ]) {
      session = open();
      final map = heart();
      final access = session.grant(_all, branch: (map: map, topic: 2));
      final read = access.read().value!;
      final previews = [
        session.grant({MapGrant.create}).preview(_journey).value!,
        access.preview(AddTopic(read, const MapDraft('Late'))).value!,
      ];
      await replace();
      heart();
      await refuses(access.read, MapStatus.stale);
      await refuses(() => access.preview(_journey), MapStatus.stale);
      for (final preview in previews) {
        await refuses(() => session.accept(preview), MapStatus.stale);
      }
      expect((read.heading, previews.last.topics.length), ('', 0));
    }
  });

  test('a newer edit makes the read and its preview stale even after undo', () async {
    final map = heart();
    final access = session.grant(_all, branch: (map: map, topic: 2));
    final read = access.read().value!;
    final preview = access.preview(AddTopic(read, const MapDraft('Late'))).value!;
    core.renameEmbed(id: map, name: 'Body');
    core.undo();
    await refuses(() => session.accept(preview), MapStatus.stale);
    await refuses(access.read, MapStatus.stale);
    await refuses(() => access.preview(AddTopic(read, const MapDraft('Late'))), MapStatus.stale);
    final fresh = session.grant(_all, branch: (map: map, topic: 2));
    expect(session.accept(fresh.preview(AddTopic(fresh.read().value!, const MapDraft('Late'))).value!).status, MapStatus.applied);
  });

  test('a busy canvas keeps the approval for a retry', () async {
    final preview = session.grant({MapGrant.create}).preview(_journey).value!;
    busy = true;
    await refuses(() => session.accept(preview), MapStatus.busy);
    busy = false;
    core.setTool(tool: core.Tool.draw);
    core.pointerDown(id: BigInt.one, x: 40, y: 40, tUs: BigInt.zero);
    expect(session.accept(preview).status, MapStatus.busy);
    core.cancelStroke();
    expect(session.accept(preview).status, MapStatus.applied);
  });

  test('a listener that accepts again or throws cannot repeat the edit', () async {
    final preview = session.grant({MapGrant.create}).preview(_journey).value!;
    onChanged = () {
      expect(session.accept(preview).status, MapStatus.applied);
      throw StateError('listener');
    };
    expect(() => session.accept(preview), throwsStateError);
    expect(session.accept(preview).status, MapStatus.applied);
    expect((engine.listEmbeds().length, controller.edits, redraws), (1, 1, 1));
    core.undo();
    expect(core.canUndo(), isFalse);
  });

  test('a newer preview cancels the older one and a refused preview does not', () async {
    final access = session.grant({MapGrant.create});
    final older = access.preview(_journey).value!;
    final newer = access.preview(const CreateMap(MapDraft('Trip'))).value!;
    await refuses(() => access.preview(const CreateMap(MapDraft(''))), MapStatus.invalid);
    await refuses(() => session.accept(older), MapStatus.cancelled);
    final other = session.grant({MapGrant.create}).preview(CreateMap(const MapDraft('Other'), at: (300, 200))).value!;
    expect(session.accept(newer).status, MapStatus.applied);
    expect(session.accept(other).status, MapStatus.applied);
  });

  test('default placement avoids panels and content, and reports no room without shrinking', () async {
    MapResult<MapPreview> preview(MapRoom room, {(double, double)? at}) =>
        CanvasSession(engine, controller, shown: shown, changed: (_) {}, room: () => room)
            .grant({MapGrant.create}).preview(CreateMap(_journey.root, at: at));
    bool overlap(MapRect a, MapRect b) =>
        a.$1 < b.$1 + b.$3 && b.$1 < a.$1 + a.$3 && a.$2 < b.$2 + b.$4 && b.$2 < a.$2 + a.$4;
    const area = (0.0, 0.0, 1440.0, 900.0);
    const panel = (700.0, 400.0, 100.0, 100.0);
    final landing = preview((area: area, panels: const [panel])).value!.landing!;
    expect(overlap(landing.rect, panel), isFalse);
    const phone = (area: (0.0, 0.0, 375.0, 812.0), panels: <MapRect>[]);
    await refuses(() => preview(phone), MapStatus.noRoom);
    final chosen = preview(phone, at: (187, 400)).value!.landing!;
    expect((chosen.rect.$3, chosen.rect.$4), (landing.rect.$3, landing.rect.$4));
    final first = session.grant({MapGrant.create}).preview(_journey).value!;
    final waiting = session.grant({MapGrant.create}).preview(_journey).value!;
    expect(session.accept(first).status, MapStatus.applied);
    await refuses(() => session.accept(waiting), MapStatus.noRoom);
  });

  test('faults name the topic and a draft cannot change after its preview', () async {
    final access = session.grant({MapGrant.create});
    MapResult<MapPreview> draft(MapDraft root) => access.preview(CreateMap(root));
    for (final (root, problem, topic) in [
      (const MapDraft(' '), MapProblem.heading, 0),
      (const MapDraft('A', [MapDraft('B', [MapDraft('C')]), MapDraft(' b')]), MapProblem.repeated, 3),
      (MapDraft('A', [MapDraft('x' * 257)]), MapProblem.heading, 1),
      (MapDraft('A', List.generate(40, (i) => MapDraft('$i'))), MapProblem.size, null),
    ]) {
      await untouched(() {
        final result = draft(root);
        expect((result.status, result.fault, result.value), (MapStatus.invalid, (problem: problem, topic: topic), null));
      });
    }
    final children = [const MapDraft('Tickets')];
    final root = MapDraft('Journey', children);
    final preview = draft(root).value!;
    children.add(root);
    expect(headings(session.accept(preview).value!.map), ['Journey', 'Tickets']);
    expect(draft(root).status, MapStatus.invalid);
  });
}
