import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/requests.dart';
import 'package:canvelis/extensions/store.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

const _all = {MapGrant.read, MapGrant.edit, MapGrant.create};
const _heart = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]';
const _unlisted = ['map.remove_topic', 'map.change_topics', 'map.later'];

MapResult<MapPreview> _never(MapAccess access, Object input) => throw StateError('ran');

class _LargeBranch extends RustEngine {
  @override
  List<MapRow> mapBranch(MapTopicRef branch) => [
    for (var i = 1; i <= 64; i++)
      (id: i, parent: i == 1 ? null : 1, heading: '\u0001' * 200, collapsed: false),
  ];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final engine = RustEngine();
  late MapRegistry maps;
  late PreferenceTable preferences;
  late List<MapPreview> shown;
  late List<String> notices;
  late int saves;
  var ids = 0;

  BigInt revision() => engine.frame(1440, 900, 0).assistantRevision!;
  ExtensionRequests open(Set<MapGrant> grants, {MapSelection? branch}) => ExtensionRequests(
    maps.open(grants, branch: branch),
    review: (preview) async {
      shown.add(preview);
      return maps.session.accept(preview);
    },
    preferences: preferences,
    initials: const {('layout', PreferenceScope.package): 'vertical'},
    saved: () => saves++,
    canvas: 'aa',
    notice: notices.add,
  );
  Future<ExtensionReply> ask(ExtensionRequests requests, String operation, [Map<String, Object?> input = const {}, int version = 1]) =>
      requests.answer(ExtensionRequest(id: ++ids, operation: operation, version: version, input: input));
  int heart() => engine.applyMapProposal(revision(), 0, BigInt.zero, 0, _heart)!;
  core.MindMapOut map(int id) => core.mindMap(id: id, revision: revision())!;
  Map<String, String?> tree(int id) {
    final topics = {for (final topic in map(id).topics) topic.id: topic};
    return {
      for (final topic in topics.values)
        topic.heading: topics.values.where((parent) => parent.children.contains(topic.id)).firstOrNull?.heading,
    };
  }

  setUp(() {
    core.newCanvas();
    revision();
    preferences = PreferenceTable();
    shown = [];
    notices = [];
    saves = 0;
    maps = MapRegistry(
      engine,
      CanvasController(engine),
      platform: MapPlatform.linux,
      shown: revision,
      room: () => (area: (0, 0, 1440, 900), panels: const []),
      bounds: (_, _) => const MapResult(MapStatus.ready, value: (screen: (1, 2, 3, 4), screenPerMapUnit: 2)),
      changed: (_) {},
      operations: [
        ...mapOperations.where((operation) => !_unlisted.contains(operation.id)),
        for (final id in _unlisted)
          MapOperation<Object, MapPreview>(
            id,
            1,
            needs: const {MapGrant.read, MapGrant.edit},
            scope: MapScope.branch,
            fields: const [],
            answer: MapAnswer.preview,
            failures: const {},
            run: _never,
          ),
      ],
    );
  });

  test('a registry operation scripts were not given is refused with every grant, before a preview or a write', () async {
    final id = heart();
    final client = maps.open(_all, branch: (map: id, topic: 1));
    expect([for (final operation in client.discover()) operation.id], containsAll(_unlisted));
    expect([for (final operation in scriptMapOperations) operation.id], isNot(anyElement(isIn(_unlisted))));
    final before = await core.saveDocument(canvasId: List.filled(16, 7));
    final requests = open(_all, branch: (map: id, topic: 1));
    for (final operation in [..._unlisted, 'map.undo', 'canvas.read', 'assistant.ask', '']) {
      expect((await ask(requests, operation)).status, 'unsupported', reason: operation);
    }
    expect((await ask(requests, 'map.branch', const {}, 2)).status, 'unsupported');
    expect(shown, isEmpty);
    expect(await core.saveDocument(canvasId: List.filled(16, 7)), before);
  });

  test('an oversized branch reply returns no data and no handles', () async {
    final id = heart();
    maps.close();
    final large = _LargeBranch();
    maps = MapRegistry(large, CanvasController(large), platform: MapPlatform.linux, shown: revision, changed: (_) {});
    final requests = open(_all, branch: (map: id, topic: 1));
    final reply = await ask(requests, 'map.branch');
    expect((reply.status, reply.problem, reply.value), ('invalid', 'size', null));
    expect(shown, isEmpty);
    expect(saves, 0);
  });

  test('a refused preference growth triggers no save and preserves the old value', () async {
    final requests = open(const {});
    for (var i = 0; i < 10; i++) {
      expect(preferences.write('x', '\u0001' * 4096, canvas: '$i'), isTrue);
    }
    expect(preferences.write('layout', 'vertical'), isTrue);
    final reply = await ask(requests, 'preference.set', {'key': 'layout', 'value': '\u0001' * 4096});
    expect(reply.status, 'refused');
    expect(preferences.read('layout'), 'vertical');
    expect(saves, 0);
  });

  test('a script reads and edits only the branch the user selected', () async {
    final id = heart();
    final requests = open(_all, branch: (map: id, topic: 2));
    final branch = (await ask(requests, 'map.branch')).value! as Map<String, Object?>;
    final parent = branch['id'];
    final child = ((branch['children']! as List).single as Map)['id'];
    expect(parent, isNot(child));
    expect(branch, {
      'id': parent,
      'heading': 'Valves',
      'collapsed': false,
      'children': [
        {'id': child, 'heading': 'Mitral', 'collapsed': false, 'children': isEmpty},
      ],
    });
    expect((await ask(requests, 'map.bounds', {'topic': parent})).value, {'x': 1.0, 'y': 2.0, 'width': 3.0, 'height': 4.0, 'scale': 2.0});
    final added = await ask(requests, 'map.add_topic', {
      'parent': parent,
      'topic': {
        'heading': 'Aortic',
        'children': [
          {'heading': 'Cusps'},
        ],
      },
    });
    expect([added.status, added.value], ['applied', null]);
    expect(tree(id), {'Heart': null, 'Valves': 'Heart', 'Muscle': 'Heart', 'Mitral': 'Valves', 'Aortic': 'Valves', 'Cusps': 'Aortic'});
    expect((await ask(requests, 'map.rename_topic', {'topic': child, 'heading': 'Tricuspid'})).status, 'stale');
    expect((await ask(open(_all), 'map.branch')).status, 'refused');
  });

  test('every edit in the table reaches the map it names', () async {
    for (final (operation, input, check) in <(String, Map<String, Object?>, bool Function(int))>[
      ('map.rename_topic', {'topic': 'Valves', 'heading': 'Flaps'}, (id) => tree(id).containsKey('Flaps')),
      ('map.move_topic', {'topic': 'Valves', 'by': {'x': 0, 'y': 300}}, (id) => core.canUndo()),
      ('map.move_topic_beside', {'topic': 'Valves', 'sibling': 'Muscle', 'after': true},
          (id) => map(id).topics.firstWhere((topic) => topic.heading == 'Heart').children.first == 3),
      ('map.reparent_topic', {'topic': 'Muscle', 'parent': 'Valves'}, (id) => tree(id)['Muscle'] == 'Valves'),
      ('map.collapse_topic', {'topic': 'Valves'}, (id) => map(id).topics.any((topic) => topic.heading == 'Valves' && topic.collapsed)),
    ]) {
      core.newCanvas();
      revision();
      maps.close();
      maps = MapRegistry(engine, CanvasController(engine), platform: MapPlatform.linux, shown: revision, changed: (_) {});
      final id = heart();
      final requests = open(_all, branch: (map: id, topic: 1));
      final root = (await ask(requests, 'map.branch')).value! as Map;
      final handles = {
        for (final child in (root['children']! as List).cast<Map>()) child['heading']: child['id'],
      };
      final reply = await ask(requests, operation, {
        for (final entry in input.entries)
          entry.key: handles[entry.value] ?? entry.value,
      });
      expect(reply.status, 'applied', reason: '$operation ${reply.problem}');
      expect(check(id), isTrue, reason: operation);
      core.undo();
      expect(tree(id), {'Heart': null, 'Valves': 'Heart', 'Muscle': 'Heart', 'Mitral': 'Valves'}, reason: operation);
    }
  });

  test('input that does not fit the table is invalid and shows nothing', () async {
    final id = heart();
    final requests = open(_all, branch: (map: id, topic: 1));
    final topic = ((await ask(requests, 'map.branch')).value! as Map)['id'];
    Map<String, Object?> nested(int depth) => {
      'heading': 'Topic $depth',
      if (depth > 1) 'children': [nested(depth - 1)],
    };
    const root = {'heading': 'Journey'};
    for (final (operation, input) in <(String, Map<String, Object?>)>[
      ('map.create', {}),
      ('map.create', {'root': 'Journey'}),
      ('map.create', {'root': {'heading': 4}}),
      ('map.create', {'root': {'heading': ''}}),
      ('map.create', {'root': {'heading': 'x' * 257}}),
      ('map.create', {'root': {...root, 'children': 'Tickets'}}),
      ('map.create', {'root': {...root, 'children': ['Tickets']}}),
      ('map.create', {'root': {...root, 'id': 1}}),
      ('map.create', {'root': nested(33)}),
      ('map.create', {'root': nested(4000)}),
      ('map.create', {'root': root, 'layout': 'radial'}),
      ('map.create', {'root': root, 'at': {'x': double.nan, 'y': 0}}),
      ('map.create', {'root': root, 'at': {'x': 1}}),
      ('map.create', {'root': root, 'approved': true}),
      ('map.branch', {'map': id}),
      ('map.rename_topic', {'topic': 0, 'heading': 'New'}),
      ('map.rename_topic', {'topic': 9, 'heading': 'New'}),
      ('map.rename_topic', {'topic': 1.5, 'heading': 'New'}),
      ('map.rename_topic', {'topic': '1', 'heading': 'New'}),
      ('map.move_topic', {'topic': topic}),
      ('map.move_topic', {'topic': topic, 'by': {'x': double.infinity, 'y': 0}}),
      ('preference.get', {}),
      ('preference.get', {'key': 'x' * 65}),
      ('preference.get', {'key': 'a', 'scope': 'device'}),
      ('preference.set', {'key': 'a', 'value': ['list']}),
      ('preference.set', {'key': 'a', 'value': 'x' * 4097}),
      ('notice.show', {'text': '  '}),
      ('notice.show', {'text': 'x' * 201}),
    ]) {
      expect((await ask(requests, operation, input)).status, 'invalid', reason: '$operation $input');
    }
    expect([shown, notices, saves], [isEmpty, isEmpty, 0]);
    expect(core.listEmbeds(), hasLength(1));
  });

  test('a landing is measured without a preview and a layout name is honoured', () async {
    final requests = open({MapGrant.create});
    final place = await ask(requests, 'map.placement', {'root': {'heading': 'Journey'}});
    expect((place.value! as Map).keys, containsAll(['x', 'y', 'width', 'height']));
    expect(shown, isEmpty);
    await ask(requests, 'map.create', {'root': {'heading': 'Journey', 'children': {}}, 'layout': 'horizontal'});
    expect(map(core.listEmbeds().single.id).layout, core.MapLayout.horizontal);
  });

  test('preferences keep small values, fall back to what the panel shows, and are bounded', () async {
    final requests = open(const {});
    Future<Object?> read(String key, [String scope = 'package']) async =>
        (await ask(requests, 'preference.get', {'key': key, 'scope': scope})).value;
    expect(await read('layout'), 'vertical');
    for (final value in ['horizontal', 3, 1.5, true]) {
      expect((await ask(requests, 'preference.set', {'key': 'layout', 'value': value})).status, 'ready');
      expect(await read('layout'), value);
    }
    await ask(requests, 'preference.set', {'key': 'layout', 'scope': 'canvas', 'value': 'own'});
    expect([await read('layout'), await read('layout', 'canvas')], [true, 'own']);
    await ask(requests, 'preference.set', {'key': 'layout'});
    expect(await read('layout'), 'vertical');
    for (var i = 0; i < 64; i++) {
      await ask(requests, 'preference.set', {'key': 'k$i', 'value': i});
    }
    expect((await ask(requests, 'preference.set', {'key': 'more', 'value': 1})).status, 'refused');
    expect((await ask(requests, 'preference.set', {'key': 'k1', 'value': 2})).status, 'ready');
  });
}
