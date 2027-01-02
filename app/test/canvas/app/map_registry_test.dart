import 'dart:async';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

const _all = {MapGrant.read, MapGrant.edit, MapGrant.create};
const _journey = CreateMap(MapDraft('Journey', [MapDraft('Tickets')]));
const _heart = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]';
const _free = {'map.placement', 'map.create'};
const _reads = {'map.branch', 'map.bounds'};
const _edits = {
  'map.add_topic',
  'map.rename_topic',
  'map.move_topic',
  'map.move_topic_beside',
  'map.reparent_topic',
  'map.collapse_topic',
  'map.expand_topic',
  'map.remove_topic',
  'map.change_topics',
};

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
  late MapRegistry registry;
  late int redraws;
  late bool busy;
  MapSelection? selected;
  MapRoom? room;
  Set<int>? measured;
  void Function()? onChanged;

  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;
  MapRegistry start({
    MapPlatform? platform = MapPlatform.linux,
    Iterable<MapOperation> operations = mapOperations,
  }) => MapRegistry(
    engine,
    controller,
    platform: platform,
    operations: operations,
    shown: () => busy ? null : shown(),
    room: () => room ?? (area: (0, 0, 1440, 900), panels: const []),
    selected: () => selected,
    bounds: (map, topics) {
      measured = topics;
      return const MapResult(MapStatus.ready, value: (screen: (1, 2, 3, 4), screenPerMapUnit: 2));
    },
    changed: (_) {
      redraws++;
      onChanged?.call();
    },
  );
  Future<List<int>> bytes() => core.saveDocument(canvasId: List.filled(16, 7));
  int heart() => engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _heart)!;
  Set<String> offered(MapClient client) => {for (final operation in client.discover()) operation.id};
  MapBranch read(MapClient client) => client.call(readBranch, ()).value!;
  void fold(int map, int topic, {bool collapsed = true}) {
    final turn = engine.beginMindMapEdit(map, shown())!;
    expect(
      engine.editMindMap(turn, [
        core.MapEditIn(kind: core.MapEditKind.collapse, topic: topic, collapsed: collapsed),
      ], const []),
      isNotNull,
    );
  }

  Future<void> untouched(void Function() act) async {
    final before = (await bytes(), controller.edits, redraws, core.canUndo(), core.canRedo());
    act();
    expect(await bytes(), before.$1);
    expect((controller.edits, redraws, core.canUndo(), core.canRedo()), (before.$2, before.$3, before.$4, before.$5));
  }

  Map<String, Object> inputs(MapBranch topic) => {
    'map.selection': (),
    'map.branch': (),
    'map.bounds': topic,
    'map.placement': _journey,
    'map.create': _journey,
    'map.add_topic': AddTopic(topic, const MapDraft('New')),
    'map.rename_topic': RenameTopic(topic, 'New'),
    'map.move_topic': MoveTopic(topic, by: (0, 300)),
    'map.move_topic_beside': MoveTopicBeside(topic, topic),
    'map.reparent_topic': ReparentTopic(topic, topic),
    'map.collapse_topic': CollapseTopic(topic),
    'map.expand_topic': ExpandTopic(topic),
    'map.remove_topic': RemoveTopic(topic),
    'map.change_topics': ChangeTopics([TopicChange.add(topic, 'New')]),
  };

  setUp(() {
    core.newCanvas();
    shown();
    controller = _Controller(engine);
    redraws = 0;
    busy = false;
    selected = null;
    room = null;
    measured = null;
    onChanged = null;
    registry = start();
  });

  test('a client is offered only what its grants, branch, selection, platform and document allow', () async {
    final map = heart();
    final valves = (map: map, topic: 2);
    final handle = read(registry.open(_all, branch: valves));
    Future<void> offers(MapClient client, Set<String> expected, {bool Function(MapOperation)? may}) async {
      final mayUse = may ?? (_) => true;
      expect(offered(client), expected);
      for (final operation in mapOperations) {
        final found = client.find(operation.id, operation.version);
        expect(found.status == MapStatus.ready, expected.contains(operation.id), reason: operation.id);
        if (expected.contains(operation.id)) {
          expect(found.value, same(operation));
          continue;
        }
        await untouched(() {
          final result = client.call<Object, Object>(operation, inputs(handle)[operation.id]!);
          final told = result.status == MapStatus.refused ? MapStatus.unsupported : result.status;
          expect((found.status, result.value), (told, null), reason: operation.id);
          if (!mayUse(operation)) expect(found.status, MapStatus.unsupported, reason: operation.id);
        });
      }
    }

    bool Function(MapOperation) only(Set<MapGrant> grants, {bool branch = true}) =>
        (operation) => grants.containsAll(operation.needs) && (branch || operation.scope == MapScope.document);
    await offers(registry.open({}, branch: valves), {}, may: only({}));
    await offers(registry.open({MapGrant.create}), _free);
    await offers(registry.open({MapGrant.create}, branch: valves), _free);
    await offers(registry.open({MapGrant.edit}, branch: valves), {}, may: only({MapGrant.edit}));
    await offers(registry.open({MapGrant.read}), {}, may: only({MapGrant.read}, branch: false));
    await offers(registry.open({MapGrant.read}, branch: valves), _reads, may: only({MapGrant.read}));
    final reader = registry.open({MapGrant.read}, branch: valves);
    final unbound = registry.open({MapGrant.read});
    await offers(registry.open({MapGrant.read, MapGrant.edit}, branch: valves), {..._reads, ..._edits});
    await offers(registry.open(_all), _free);
    await offers(registry.open(_all, branch: (map: 99, topic: 1)), _free);

    final client = registry.open(_all, branch: valves);
    for (final (selection, inside) in [
      ((map: map, topic: 2), true),
      ((map: map, topic: 4), true),
      ((map: map, topic: 1), false),
      ((map: map, topic: 3), false),
      ((map: 99, topic: 2), false),
      (null, false),
    ]) {
      selected = selection;
      await offers(client, {if (inside) 'map.selection', ..._free, ..._reads, ..._edits});
    }

    for (final platform in MapPlatform.values) {
      await offers(start(platform: platform).open({MapGrant.create}), _free);
    }
    await offers(start(platform: null).open(_all, branch: valves), {});

    core.renameEmbed(id: map, name: 'Body');
    await offers(client, _free);
    final revoked = registry.open(_all, branch: valves)..close();
    await offers(revoked, {}, may: (_) => false);
    core.newCanvas();
    heart();
    await offers(client, {});
    await offers(reader, {}, may: only({MapGrant.read}));
    await offers(unbound, {}, may: only({MapGrant.read}, branch: false));
    await offers(registry.open(_all, branch: valves), {});
  });

  test('an operation limited to one platform is absent and refused on the others', () {
    const tablet = MapOperation<(), MapBranch>('map.tablet', 1, needs: {}, scope: MapScope.document, fields: [],
        answer: MapAnswer.branch, failures: {}, platforms: {MapPlatform.ios}, run: _never);
    final client = start(operations: const [tablet]).open(_all);
    expect(client.discover(), isEmpty);
    expect(client.call(tablet, ()).status, MapStatus.unsupported);
  });

  test('unknown IDs, other versions, forged operations and wrong inputs never run', () async {
    final client = registry.open(_all, branch: (map: heart(), topic: 1));
    for (final (id, version) in [('map.delete', 1), ('map.create', 0), ('map.create', 2), ('', 1), ('MAP.CREATE', 1)]) {
      expect(client.find(id, version).status, MapStatus.unsupported);
    }
    const forged = MapOperation<(), MapBranch>('map.branch', 1, needs: {}, scope: MapScope.document, fields: [],
        answer: MapAnswer.branch, failures: {}, run: _never);
    expect(client.call(forged, ()).status, MapStatus.unsupported);
    expect(() => start(operations: const [readBranch, forged]), throwsArgumentError);
    selected = (map: core.listEmbeds().single.id, topic: 1);
    final valid = inputs(read(client));
    await untouched(() {
      for (final operation in mapOperations) {
        for (final wrong in <Object>['', 1, const {}, _journey, ()]) {
          if (wrong.runtimeType == valid[operation.id].runtimeType) continue;
          final result = client.call<Object, Object>(operation, wrong);
          expect((result.status, result.value), (MapStatus.invalid, null), reason: '${operation.id} $wrong');
        }
      }
    });
  });

  test('every edit runs by ID as one commit, one event and one history entry, and replay keeps Redo', () async {
    MapBranch valves(MapBranch heart) => heart.children.first;
    MapBranch muscle(MapBranch heart) => heart.children.last;
    final commands = <String, MapCommand Function(MapBranch)>{
      'map.create': (_) => _journey,
      'map.add_topic': (heart) => AddTopic(valves(heart), const MapDraft('Aortic')),
      'map.rename_topic': (heart) => RenameTopic(valves(heart), 'Flow'),
      'map.move_topic': (heart) => MoveTopic(valves(heart), by: (40, 300)),
      'map.move_topic_beside': (heart) => MoveTopicBeside(valves(heart), muscle(heart), after: true),
      'map.reparent_topic': (heart) => ReparentTopic(muscle(heart), valves(heart)),
      'map.collapse_topic': (heart) => CollapseTopic(valves(heart)),
      'map.expand_topic': (heart) => ExpandTopic(valves(heart)),
      'map.remove_topic': (heart) => RemoveTopic(valves(heart).children.single),
      'map.change_topics': (heart) => ChangeTopics([
        TopicChange.add(muscle(heart), 'Fibres'),
        const TopicChange.addUnder(1, 'Septum'),
        TopicChange.rename(valves(heart), 'Flow'),
      ]),
    };
    expect(commands.keys, unorderedEquals([for (final operation in mapOperations) if (operation.needsApproval) operation.id]));
    for (final MapEntry(key: id, value: command) in commands.entries) {
      core.newCanvas();
      registry = start();
      final map = heart();
      if (id == 'map.expand_topic') fold(map, 2);
      final before = await bytes();
      final client = registry.open(_all, branch: (map: map, topic: 1));
      final told = <MapCommit>[];
      client.watch(told.add);
      late MapPreview preview;
      await untouched(() {
        final operation = client.find(id, 1).value!;
        preview = client.call<Object, Object>(operation, command(read(client))).value! as MapPreview;
      });
      expect(told, isEmpty);
      final edits = (controller.edits, redraws);
      final applied = registry.session.accept(preview);
      expect(applied.status, MapStatus.applied, reason: id);
      expect(told, isEmpty, reason: id);
      await pumpEventQueue();
      expect((controller.edits, redraws), (edits.$1 + 1, edits.$2 + 1), reason: id);
      expect(told, [(own: true)], reason: id);
      final after = await bytes();
      expect(after, isNot(before));
      await untouched(() => expect(registry.session.accept(preview).value, applied.value));
      core.undo();
      expect(await bytes(), before, reason: id);
      expect(core.canRedo(), isTrue);
      await untouched(() => expect(registry.session.accept(preview).value, applied.value));
      core.redo();
      expect(await bytes(), after, reason: id);
      await pumpEventQueue();
      expect(told, [(own: true)]);
    }
  });

  test('declared limits are the ones the engine holds', () async {
    final root = createMap.fields.singleWhere((field) => field.type == MapFieldType.tree);
    final heading = renameTopic.fields.singleWhere((field) => field.type == MapFieldType.text);
    final batch = changeTopics.fields.single;
    expect((root.bytes, addTopic.fields.last.topics), (heading.bytes, root.topics));
    expect((batch.type, batch.bytes, batch.topics), (MapFieldType.changes, heading.bytes, mostDraftTopics));
    final map = heart();
    final client = registry.open(_all, branch: (map: map, topic: 1));
    MapDraft tree(int topics) => MapDraft('T', [for (var i = 1; i < topics; i++) MapDraft('$i')]);
    final topic = read(client);
    await untouched(() {
      for (final (over, status) in [(0, MapStatus.ready), (1, MapStatus.invalid)]) {
        final text = 'é' * (heading.bytes! ~/ 2) + 'x' * over;
        expect(client.call(renameTopic, RenameTopic(topic, text)).status, status);
        expect(client.call(createMap, CreateMap(MapDraft(text), at: (700, 400))).status, status);
        expect(client.call(addTopic, AddTopic(topic, tree(root.topics! + over))).status, status);
        expect(client.call(createMap, CreateMap(tree(root.topics! + over), at: (700, 400))).status, status);
        expect(client.call(changeTopics, ChangeTopics([TopicChange.rename(topic, text)])).status, status);
        final changes = [for (var i = 0; i < batch.topics! + over; i++) TopicChange.add(topic, '$i')];
        expect(client.call(changeTopics, ChangeTopics(changes)).status, status);
      }
    });
  });

  test('selection and bounds stay inside the granted branch and leave folded topics out', () async {
    final map = heart();
    final client = registry.open(_all, branch: (map: map, topic: 2));
    selected = (map: map, topic: 4);
    final mitral = client.call(readSelection, ()).value!;
    expect(mitral.heading, 'Mitral');
    expect(client.call(readBounds, mitral).value, (screen: (1.0, 2.0, 3.0, 4.0), screenPerMapUnit: 2.0));
    expect(measured, {4});
    client.call(readBounds, read(client));
    expect(measured, {2, 4});

    for (final outside in <MapSelection?>[(map: map, topic: 1), (map: map, topic: 3), (map: 99, topic: 4), null]) {
      selected = outside;
      final result = client.call(readSelection, ());
      expect((result.status, result.value, result.fault), (MapStatus.stale, null, null));
    }
    final whole = registry.open(_all, branch: (map: map, topic: 1));
    measured = null;
    expect(client.call(readBounds, read(whole)).status, MapStatus.refused);
    expect(measured, isNull);

    fold(map, 2);
    expect(client.call(readBounds, mitral).status, MapStatus.stale);
    final folded = registry.open(_all, branch: (map: map, topic: 1));
    selected = (map: map, topic: 4);
    expect(client.call(readSelection, ()).status, MapStatus.stale);
    expect(folded.call(readSelection, ()).status, MapStatus.stale);
    expect(offered(folded), isNot(contains('map.selection')));
    folded.call(readBounds, read(folded));
    expect(measured, {1, 2, 3});
    final hidden = registry.open(_all, branch: (map: map, topic: 4));
    expect(hidden.call(readSelection, ()).status, MapStatus.unsupported);
    folded.close();
    measured = null;
    expect(folded.call(readBounds, mitral).status, MapStatus.refused);
    expect(measured, isNull);
  });

  test('placement finds room without creating an approval or ending a waiting preview', () async {
    final client = registry.open({MapGrant.create});
    final waiting = client.call(createMap, _journey).value!;
    await untouched(() {
      expect(client.call(findPlace, _journey).value, waiting.landing);
      final chosen = client.call(findPlace, CreateMap(_journey.root, at: (400, 300))).value!;
      expect(chosen.rect.$1, lessThan(400));
      expect(client.call(findPlace, CreateMap(_journey.root, at: (double.nan, 0))).status, MapStatus.failed);
      final blank = client.call(findPlace, const CreateMap(MapDraft(' ')));
      expect((blank.status, blank.fault), (MapStatus.invalid, (problem: MapProblem.heading, topic: 0)));
      room = (area: (0, 0, 1440, 900), panels: const [(0, 0, 1440, 900)]);
      expect(client.call(findPlace, _journey).status, MapStatus.noRoom);
      expect(client.call(createMap, _journey).status, MapStatus.noRoom);
      room = null;
    });
    expect(registry.session.accept(waiting).status, MapStatus.applied);
    final (left, top, width, height) = waiting.landing!.rect;
    final next = client.call(findPlace, _journey).value!.rect;
    expect(next.$1 < left + width && left < next.$1 + next.$3 && next.$2 < top + height && top < next.$2 + next.$4, isFalse);
    core.newCanvas();
    await untouched(() => expect(client.call(findPlace, _journey).status, MapStatus.stale));
  });

  test('a commit reaches its own client and permitted readers of the same map once', () async {
    final map = heart();
    final other = registry.session.accept(
      registry.open({MapGrant.create}).call(createMap, CreateMap(_journey.root, at: (300, 750))).value!,
    ).value!.map;
    final told = <String>[];
    MapClient client(String name, Set<MapGrant> grants, [int? of, int topic = 1]) =>
        registry.open(grants, branch: of == null ? null : (map: of, topic: topic))
          ..watch((commit) => told.add('$name ${commit.own}'));
    final writer = client('writer', _all, map);
    client('reader', {MapGrant.read}, map, 3);
    client('editor without reading', {MapGrant.edit}, map);
    client('reader of another map', {MapGrant.read}, other);
    final maker = client('maker', {MapGrant.create});
    client('closed', _all, map).close();
    final preview = writer.call(renameTopic, RenameTopic(read(writer), 'Body')).value!;
    registry.session.accept(preview);
    registry.session.accept(preview);
    client('late', _all, map);
    await pumpEventQueue();
    expect(told, ['writer true', 'reader false']);
    told.clear();
    busy = true;
    final made = maker.call(createMap, CreateMap(_journey.root, at: (1100, 750))).value!;
    expect(registry.session.accept(made).status, MapStatus.busy);
    await pumpEventQueue();
    expect(told, isEmpty);
    busy = false;
    expect(registry.session.accept(made).status, MapStatus.applied);
    await pumpEventQueue();
    expect(told, ['maker true']);
  });

  test('cancelling, revoking or switching documents stops what was not told yet', () async {
    for (final (inside, stop, expected) in <(bool, void Function(MapClient, MapWatch), List<String>)>[
      for (final (stop, inside, before) in <(void Function(MapClient, MapWatch), List<String>, List<String>)>[
        ((_, next) => next.cancel(), ['first', 'reader'], ['first', 'reader']),
        ((writer, _) => writer.close(), ['first', 'reader'], ['reader']),
        ((_, _) => registry.close(), ['first'], []),
        ((_, _) => core.newCanvas(), ['first'], []),
      ]) ...[(true, stop, inside), (false, stop, before)],
    ]) {
      core.newCanvas();
      registry = start();
      final map = heart();
      final told = <String>[];
      final writer = registry.open(_all, branch: (map: map, topic: 1));
      late final MapWatch next;
      writer.watch((_) {
        told.add('first');
        if (inside) stop(writer, next);
      });
      next = writer.watch((_) => told.add('second')).value!;
      registry.open({MapGrant.read}, branch: (map: map, topic: 2)).watch((_) => told.add('reader'));
      final preview = writer.call(renameTopic, RenameTopic(read(writer), 'Body')).value!;
      expect(registry.session.accept(preview).status, MapStatus.applied);
      if (!inside) stop(writer, next);
      await pumpEventQueue();
      expect(told, expected, reason: 'inside a callback: $inside');
    }
  });

  test('a failing listener loses only its own watch and cannot hide the commit', () async {
    final client = registry.open(_all);
    final errors = <Object>[];
    var told = 0;
    client.watch((_) => throw StateError('listener'));
    client.watch((_) => told++);
    MapStatus create(double x) =>
        registry.session.accept(client.call(createMap, CreateMap(_journey.root, at: (x, 400))).value!).status;
    for (final x in [300.0, 900.0]) {
      expect(runZonedGuarded(() => create(x), (error, _) => errors.add(error)), MapStatus.applied);
      await pumpEventQueue();
    }
    expect((errors.length, told), (1, 2));
    onChanged = () => throw StateError('host');
    expect(() => create(600), throwsStateError);
    await pumpEventQueue();
    expect(told, 3);
  });

  test('a listener runs after accept, can read, propose and undo, but cannot commit', () async {
    final client = registry.open(_all);
    final seen = <String>[];
    MapPreview? next;
    MapStatus? nested;
    final watch = client.watch((_) {
      if (nested != null) return;
      next = client.call(createMap, CreateMap(_journey.root, at: (900, 400))).value!;
      nested = registry.session.accept(next!).status;
      core.undo();
      seen.add('first');
    }).value!;
    client.watch((_) => seen.add('second ${core.listEmbeds().length}'));
    registry.session.accept(client.call(createMap, CreateMap(_journey.root, at: (300, 400))).value!);
    expect(seen, isEmpty);
    expect(core.listEmbeds(), hasLength(1));
    await pumpEventQueue();
    expect(seen, ['first', 'second 0']);
    expect((nested, core.canRedo(), controller.edits), (MapStatus.busy, true, 1));
    watch.cancel();
    expect(registry.session.accept(next!).status, MapStatus.applied);
    expect(core.listEmbeds(), hasLength(1));
    await pumpEventQueue();
    expect(seen, ['first', 'second 0', 'second 1']);
  });

  test('two commits before delivery are told in order, once each', () async {
    final told = <String>[];
    final makers = [for (final name in ['a', 'b']) registry.open({MapGrant.create})..watch((commit) => told.add('$name ${commit.own}'))];
    for (final (index, x) in [(1, 300.0), (0, 900.0)]) {
      final made = makers[index].call(createMap, CreateMap(_journey.root, at: (x, 400))).value!;
      expect(registry.session.accept(made).status, MapStatus.applied);
    }
    expect(told, isEmpty);
    await pumpEventQueue();
    expect(told, ['b true', 'a true']);
  });

  test('watches are bounded per client and per document and end with their client', () {
    final client = registry.open({MapGrant.create});
    final watches = [for (var i = 0; i < 16; i++) client.watch((_) {}).value!];
    expect(client.watch((_) {}).status, MapStatus.refused);
    watches.first
      ..cancel()
      ..cancel();
    expect(client.watch((_) {}).status, MapStatus.ready);
    final others = [for (var i = 0; i < 15; i++) registry.open({MapGrant.create})];
    for (final other in others) {
      for (var i = 0; i < 16; i++) {
        expect(other.watch((_) {}).status, MapStatus.ready);
      }
    }
    final late = registry.open({MapGrant.create});
    expect(late.watch((_) {}).status, MapStatus.refused);
    client.close();
    expect(late.watch((_) {}).status, MapStatus.ready);
    expect(client.watch((_) {}).status, MapStatus.refused);
    registry.close();
    expect(registry.open(_all).watch((_) {}).status, MapStatus.refused);
  });

  test('every point names its unit', () {
    final points = {
      for (final operation in mapOperations)
        for (final field in operation.fields)
          if (field.type == MapFieldType.point) '${operation.id}.${field.name}': field.unit,
      for (final operation in mapOperations)
        if ({MapAnswer.bounds, MapAnswer.landing}.contains(operation.answer)) operation.id: operation.answerUnit,
    };
    expect(points, {
      'map.placement.at': MapUnit.screen,
      'map.create.at': MapUnit.screen,
      'map.move_topic.by': MapUnit.map,
      'map.bounds': MapUnit.screen,
      'map.placement': MapUnit.screen,
    });
  });

  test('a waiting preview ends with its client, its replacement or its document', () async {
    for (final (end, status) in <(void Function(MapClient, MapPreview), MapStatus)>[
      ((_, preview) => preview.cancel(), MapStatus.cancelled),
      ((client, _) => client.call(createMap, _journey), MapStatus.cancelled),
      ((client, _) => client.close(), MapStatus.refused),
      ((_, _) => registry.close(), MapStatus.stale),
      ((_, _) => core.newCanvas(), MapStatus.stale),
    ]) {
      core.newCanvas();
      registry = start();
      final client = registry.open(_all);
      var told = 0;
      client.watch((_) => told++);
      final preview = client.call(createMap, _journey).value!;
      end(client, preview);
      await pumpEventQueue();
      await untouched(() {
        expect(registry.session.accept(preview).status, status);
        expect(createMap.failures, contains(status));
      });
      expect(told, 0);
    }
  });

  test('every operation answers only with its declared failures', () {
    final map = heart();
    fold(map, 2);
    final states = <MapClient Function()>[
      () => registry.open(_all, branch: (map: map, topic: 1)),
      () => registry.open(_all, branch: (map: map, topic: 4)),
      () => registry.open(const {}),
      () => registry.open(_all, branch: (map: map, topic: 1))..close(),
      () => start(platform: null).open(_all),
    ];
    final handle = read(states.first());
    for (final state in states) {
      for (final operation in mapOperations) {
        for (final input in [inputs(handle)[operation.id]!, Object(), const CreateMap(MapDraft(''))]) {
          final status = state().call<Object, Object>(operation, input).status;
          if (status != MapStatus.ready) expect(operation.failures, contains(status), reason: operation.id);
        }
      }
    }
  });
}

MapResult<MapBranch> _never(MapAccess access, () input) => throw StateError('ran');
