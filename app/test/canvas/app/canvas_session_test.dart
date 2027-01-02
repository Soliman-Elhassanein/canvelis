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

  test('branch changes are single history steps that name the edited topic', () async {
    for (final (command, topic) in <(MapCommand Function(MapBranch), int)>[
      ((heart) => MoveTopic(heart.children.first, by: (40, 300)), 2),
      ((heart) => MoveTopicBeside(heart.children.first, heart.children.last, after: true), 2),
      ((heart) => ReparentTopic(heart.children.last, heart.children.first), 3),
      ((heart) => CollapseTopic(heart.children.first), 2),
    ]) {
      core.newCanvas();
      session = open();
      final map = heart();
      final before = (await bytes(), shape(map));
      final access = session.grant({MapGrant.read, MapGrant.edit}, branch: (map: map, topic: 1));
      late MapPreview preview;
      await untouched(() => preview = access.preview(command(access.read().value!)).value!);
      final edits = (controller.edits, redraws);
      final applied = session.accept(preview).value!;
      expect(applied, (map: map, source: engine.sourceRevision(map), topic: topic));
      expect((controller.edits, redraws), (edits.$1 + 1, edits.$2 + 1));
      expect(
        [for (final topic in preview.topics) (topic.heading, topic.rect, topic.collapsed)],
        [for (final topic in topics(map)) (topic.heading, topic.rect, topic.collapsed)],
      );
      final after = (await bytes(), shape(map));
      await untouched(() => expect(session.accept(preview).value, applied));
      core.undo();
      expect((await bytes(), shape(map)).toString(), before.toString());
      await untouched(() => session.accept(preview));
      core.redo();
      expect((await bytes(), shape(map)).toString(), after.toString());
    }
  });

  test('a topic can move to either side of its sibling', () async {
    final map = heart();
    List<String> order() => [
      for (final topic in session.grant({MapGrant.read}, branch: (map: map, topic: 1)).read().value!.children) topic.heading,
    ];
    for (final (after, expected) in [(true, ['Muscle', 'Valves']), (false, ['Valves', 'Muscle'])]) {
      final access = session.grant({MapGrant.read, MapGrant.edit}, branch: (map: map, topic: 1));
      final topics = {for (final topic in access.read().value!.children) topic.heading: topic};
      final command = MoveTopicBeside(topics['Valves']!, topics['Muscle']!, after: after);
      expect(session.accept(access.preview(command).value!).status, MapStatus.applied);
      expect(order(), expected);
    }
  });

  test('unfolding says that topics were hidden without naming them', () async {
    final map = heart();
    MapAccess fresh() => session.grant({MapGrant.read, MapGrant.edit}, branch: (map: map, topic: 1));
    MapBranch named(MapAccess access, String heading) =>
        access.read().value!.children.singleWhere((topic) => topic.heading == heading);
    var access = fresh();
    final folded = access.preview(CollapseTopic(named(access, 'Valves'))).value!;
    expect(folded.topics.singleWhere((topic) => topic.collapsed).heading, 'Valves');
    expect(folded.revealsHidden, isFalse);
    expect(session.accept(folded).status, MapStatus.applied);
    for (final command in <MapCommand Function(MapAccess)>[
      (access) => ReparentTopic(named(access, 'Muscle'), named(access, 'Valves')),
      (access) => ExpandTopic(named(access, 'Valves')),
    ]) {
      access = fresh();
      final preview = access.preview(command(access)).value!;
      expect(preview.revealsHidden, isTrue);
      expect([for (final topic in preview.topics) topic.heading], unorderedEquals(['Heart', 'Valves', 'Muscle']));
      expect([for (final topic in preview.topics) topic.collapsed], everyElement(isFalse));
      preview.cancel();
    }
    access = fresh();
    final opened = access.preview(ExpandTopic(named(access, 'Valves'))).value!;
    expect(session.accept(opened).status, MapStatus.applied);
    expect(named(fresh(), 'Valves').children.single.heading, 'Mitral');
    access.revoke();
    expect((opened.revealsHidden, opened.topics.length), (false, 0));
  });

  test('unfolding past the readable limit refuses further requests until it is undone', () async {
    final map = heart();
    MapAccess fresh() => session.grant(_all, branch: (map: map, topic: 1));
    void change(MapCommand Function(MapBranch) command) {
      final access = fresh();
      expect(session.accept(access.preview(command(access.read().value!)).value!).status, MapStatus.applied);
    }

    MapBranch named(MapBranch heart, String heading) => heart.children.singleWhere((topic) => topic.heading == heading);
    for (final group in ['Arteries', 'Veins']) {
      change((heart) => AddTopic(heart, MapDraft(group, [for (var i = 0; i < 31; i++) MapDraft('$group $i')])));
      change((heart) => CollapseTopic(named(heart, group)));
    }
    change((heart) => ExpandTopic(named(heart, 'Arteries')));
    final readable = fresh().read().value!;
    change((heart) => ExpandTopic(named(heart, 'Veins')));
    expect(topics(map).length, greaterThan(64));
    await refuses(fresh().read, MapStatus.unsupported);
    await refuses(() => fresh().preview(CollapseTopic(readable)), MapStatus.refused);
    core.undo();
    expect(named(fresh().read().value!, 'Veins').collapsed, isTrue);
  });

  test('both topics of a branch change must come from the same access', () async {
    final map = heart();
    MapAccess grant([int topic = 1]) => session.grant(_all, branch: (map: map, topic: topic));
    final (own, other) = (grant(), grant());
    final (mine, theirs) = (own.read().value!, other.read().value!);
    for (final command in [
      ReparentTopic(mine.children.last, theirs.children.first),
      ReparentTopic(theirs.children.last, mine.children.first),
      ReparentTopic(theirs.children.last, theirs.children.first),
      MoveTopicBeside(mine.children.first, theirs.children.last),
      MoveTopicBeside(theirs.children.first, mine.children.last),
      MoveTopic(theirs.children.first, by: (10, 10)),
      CollapseTopic(theirs.children.first),
      ExpandTopic(theirs.children.first),
      RemoveTopic(theirs.children.last),
      ChangeTopics([TopicChange.add(mine, 'Own'), TopicChange.add(theirs, 'Foreign')]),
      ChangeTopics([TopicChange.add(mine, 'Own'), TopicChange.rename(theirs, 'Foreign')]),
    ]) {
      await refuses(() => own.preview(command), MapStatus.refused);
    }
    final reader = session.grant({MapGrant.read, MapGrant.create}, branch: (map: map, topic: 1));
    final readOnly = reader.read().value!;
    await refuses(() => reader.preview(CollapseTopic(readOnly)), MapStatus.refused);
    await refuses(() => reader.preview(RemoveTopic(readOnly.children.last)), MapStatus.refused);
    await refuses(() => reader.preview(ChangeTopics([TopicChange.add(readOnly, 'A')])), MapStatus.refused);
    final scoped = grant(2);
    final valves = scoped.read().value!;
    for (final command in [
      MoveTopic(valves, by: (0, 200)),
      ReparentTopic(valves, valves.children.single),
      MoveTopic(valves.children.single, by: (double.nan, 0)),
      ReparentTopic(valves.children.single, valves),
      MoveTopic(valves.children.single, by: (0, 0)),
      ExpandTopic(valves),
    ]) {
      await refuses(() => scoped.preview(command), MapStatus.invalid);
    }
    expect(scoped.preview(CollapseTopic(valves)).value!.topics.single.collapsed, isTrue);
  });

  test('every branch change ends with its preview, grant, source or document', () async {
    final commands = <MapCommand Function(MapBranch)>[
      (heart) => MoveTopic(heart.children.first, by: (0, 300)),
      (heart) => MoveTopicBeside(heart.children.first, heart.children.last, after: true),
      (heart) => ReparentTopic(heart.children.last, heart.children.first),
      (heart) => CollapseTopic(heart.children.first),
      (heart) => RemoveTopic(heart.children.last),
      (heart) => ChangeTopics([TopicChange.add(heart, 'A'), const TopicChange.addUnder(1, 'B')]),
      (heart) => ExpandTopic(heart.children.first),
    ];
    final ends = <(void Function(MapAccess, MapPreview), MapStatus)>[
      ((_, preview) => preview.cancel(), MapStatus.cancelled),
      ((access, _) => access.preview(_journey), MapStatus.cancelled),
      ((access, _) => access.revoke(), MapStatus.refused),
      ((_, _) => session.close(), MapStatus.stale),
      ((_, _) => core.newCanvas(), MapStatus.stale),
      ((_, _) {
        core.renameEmbed(id: core.listEmbeds().single.id, name: 'Body');
        core.undo();
      }, MapStatus.stale),
    ];
    for (final (index, command) in commands.indexed) {
      for (final (end, status) in ends) {
        core.newCanvas();
        session = open();
        final map = heart();
        if (index == commands.length - 1) {
          final folding = session.grant(_all, branch: (map: map, topic: 1));
          session.accept(folding.preview(CollapseTopic(folding.read().value!.children.first)).value!);
        }
        final access = session.grant(_all, branch: (map: map, topic: 1));
        final preview = access.preview(command(access.read().value!)).value!;
        busy = true;
        await refuses(() => session.accept(preview), MapStatus.busy);
        busy = false;
        end(access, preview);
        await refuses(() => session.accept(preview), status);
        await refuses(() => session.accept(preview), status);
      }
    }
  });

  test('removal takes one empty, unfolded, uniquely named leaf and says what disappears', () async {
    final map = heart();
    final access = session.grant(_all, branch: (map: map, topic: 2));
    final valves = access.read().value!;
    final preview = access.preview(RemoveTopic(valves.children.single)).value!;
    expect(preview.removed, (heading: 'Mitral', parent: 'Valves'));
    expect([for (final topic in preview.topics) topic.heading], ['Valves']);
    final applied = session.accept(preview).value!;
    expect((applied.map, applied.topic), (map, 2));
    expect(headings(map), unorderedEquals(['Heart', 'Valves', 'Muscle']));
    core.undo();
    expect(headings(map), contains('Mitral'));

    final whole = session.grant(_all, branch: (map: map, topic: 1));
    final root = whole.read().value!;
    for (final kept in [root, root.children.first]) {
      await refuses(() => whole.preview(RemoveTopic(kept)), MapStatus.invalid);
    }
    final shared = session.grant(_all, branch: (map: map, topic: 4));
    await refuses(() => shared.preview(RemoveTopic(shared.read().value!)), MapStatus.invalid);
    session.accept(whole.preview(AddTopic(root.children.last, const MapDraft('mitral'))).value!);
    final repeated = session.grant(_all, branch: (map: map, topic: 1));
    final twin = repeated.read().value!.children.last.children.single;
    final refused = repeated.preview(RemoveTopic(twin));
    expect((refused.status, refused.fault?.problem), (MapStatus.invalid, MapProblem.repeated));

    final turn = engine.beginMindMapEdit(map, shown())!;
    engine.editMindMap(turn, [
      const core.MapEditIn(kind: core.MapEditKind.collapse, topic: 2, collapsed: true),
    ], const []);
    final folded = session.grant(_all, branch: (map: map, topic: 1));
    await refuses(() => folded.preview(RemoveTopic(folded.read().value!.children.first)), MapStatus.invalid);
  });

  test('a revoked removal no longer names the topic', () {
    final access = session.grant(_all, branch: (map: heart(), topic: 1));
    final preview = access.preview(RemoveTopic(access.read().value!.children.last)).value!;
    access.revoke();
    expect((preview.removed, preview.topics.length), (null, 0));
  });

  test('a batch of changes is checked as a whole and undone in one step', () async {
    final map = heart();
    final access = session.grant(_all, branch: (map: map, topic: 2));
    final valves = access.read().value!;
    final mitral = valves.children.single;
    for (final (changes, problem, topic) in <(List<TopicChange>, MapProblem, int?)>[
      (const [], MapProblem.request, null),
      (List.generate(40, (i) => TopicChange.add(valves, '$i')), MapProblem.size, null),
      ([TopicChange.add(valves, 'A'), const TopicChange.addUnder(2, 'B')], MapProblem.topic, 1),
      ([TopicChange.add(valves, 'A'), const TopicChange.addUnder(0, 'B')], MapProblem.topic, 1),
      ([TopicChange.add(valves, 'A'), const TopicChange.addUnder(-4, 'B')], MapProblem.topic, 1),
      ([TopicChange.rename(valves, 'A'), const TopicChange.addUnder(1, 'B')], MapProblem.topic, 1),
      ([TopicChange.add(valves, 'A'), TopicChange.add(mitral, ' ')], MapProblem.heading, 1),
      ([TopicChange.add(valves, 'A'), TopicChange.add(valves, ' mitral')], MapProblem.repeated, 1),
    ]) {
      await untouched(() {
        final result = access.preview(ChangeTopics(changes));
        expect((result.status, result.fault), (MapStatus.invalid, (problem: problem, topic: topic)));
      });
    }
    final changes = [TopicChange.add(mitral, 'Leaflets'), const TopicChange.addUnder(1, 'Front')];
    final preview = access.preview(ChangeTopics(changes)).value!;
    changes.add(TopicChange.rename(valves, 'Late'));
    expect(preview.removed, isNull);
    expect([for (final topic in preview.topics) topic.heading], ['Valves', 'Mitral', 'Leaflets', 'Front']);
    expect(session.accept(preview).status, MapStatus.applied);
    await refuses(() => session.accept(preview), MapStatus.applied);
    expect(headings(map), isNot(contains('Late')));
    core.undo();
    expect(headings(map), unorderedEquals(['Heart', 'Valves', 'Mitral', 'Muscle']));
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
    final narrow = preview(phone).value!.landing!;
    expect((narrow.rect.$3, narrow.rect.$4), (landing.rect.$3, landing.rect.$4));
    expect(narrow.rect.$3, greaterThan(phone.area.$3));
    await refuses(() => preview((area: phone.area, panels: [phone.area])), MapStatus.noRoom);
    final chosen = preview(phone, at: (187, 400)).value!.landing!;
    expect((chosen.rect.$3, chosen.rect.$4), (landing.rect.$3, landing.rect.$4));
    final first = session.grant({MapGrant.create}).preview(_journey).value!;
    final waiting = session.grant({MapGrant.create}).preview(_journey).value!;
    expect(session.accept(first).status, MapStatus.applied);
    await refuses(() => session.accept(waiting), MapStatus.noRoom);
  });

  test('bounds and placement check their own grant and source', () async {
    var measured = 0;
    session = CanvasSession(engine, controller, shown: shown, changed: (_) {}, bounds: (_, _) {
      measured++;
      return const MapResult(MapStatus.ready, value: (screen: (0, 0, 1, 1), screenPerMapUnit: 1));
    });
    final map = heart();
    final access = session.grant({MapGrant.read, MapGrant.edit}, branch: (map: map, topic: 1));
    final topic = access.read().value!;
    await refuses(() => access.place(_journey), MapStatus.refused);
    expect((access.bounds(topic).status, measured), (MapStatus.ready, 1));
    core.renameEmbed(id: map, name: 'Body');
    await refuses(() => access.bounds(topic), MapStatus.stale);
    expect(measured, 1);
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
