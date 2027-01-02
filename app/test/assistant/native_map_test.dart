import 'dart:convert';

import 'package:canvelis/ai/service.dart';
import 'package:canvelis/assistant/map_goal.dart';
import 'package:canvelis/assistant/map_target.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  final engine = RustEngine();
  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;
  MapRegistry registry([Iterable<MapOperation> operations = mapOperations]) => MapRegistry(
    engine,
    CanvasController(engine),
    platform: MapPlatform.linux,
    operations: operations,
    shown: shown,
    room: () => (area: (0, 0, 1440, 900), panels: const []),
    changed: (_) {},
  );
  late MapRegistry maps;
  late MapTarget target;
  setUp(() {
    core.newCanvas();
    shown();
    maps = registry();
    target = MapTarget(maps, () => true);
  });

  const two = '[["root",0,"Trip"],["add",-1,"Bus"]]';
  const three = '[["root",0,"Trip"],["add",-1,"Bus"],["add",-1,"Rail"]]';
  test('a covered canvas refuses creation in every layout', () {
    final covered = MapRegistry(
      engine,
      CanvasController(engine),
      platform: MapPlatform.linux,
      shown: shown,
      room: () => (area: (0, 0, 375, 900), panels: const [(0.0, 0.0, 375.0, 900.0)]),
      changed: (_) => fail('Nothing should be applied'),
    );
    final turn = MapTarget(covered, () => true).begin(MapGoal.create, 'Map this');
    expect(() => turn.preview(two), throwsA(AiFault.referenceChanged));
    expect(turn.refusal, MapStatus.noRoom);
    expect(turn.native, isNull);
    expect(turn.apply(), isFalse);
    expect(core.listEmbeds(), isEmpty);
    turn.close();
    covered.close();
  });

  test('count, shape, cancellation, and single use approval', () {
    final turn = target.begin(MapGoal.create, 'Create a mind map with two nodes');
    for (final bad in [three, '[["root",0,"Trip"],["add",-2,"Loop"]]', '[["root",0,"Trip"],["root",0,"Trip"]]']) {
      expect(() => turn.preview(bad), throwsA(AiFault.malformed));
    }
    turn.preview(two);
    expect(turn.native!.topics, hasLength(2));
    expect(core.listEmbeds(), isEmpty);
    final cancelled = turn.native!;
    turn.close();
    expect(cancelled.topics, isEmpty);
    expect(maps.session.accept(cancelled).status, MapStatus.cancelled);
    final next = target.begin(MapGoal.create, 'Make a mind map with two children');
    expect(() => next.preview(two), throwsA(AiFault.malformed));
    next.preview(three);
    expect(next.apply(), isTrue);
    expect(next.apply(), isFalse);
    expect(core.listEmbeds(), hasLength(1));
    final focus = next.followUp!;
    final edit = focus.begin(MapGoal.edit, 'Add one missing step to the second branch');
    expect(() => edit.preview('[["add",2,"Wrong"]]'), throwsA(AiFault.malformed));
    expect(() => edit.preview('[["add",3,"Right"],["add",1,"Extra"]]'), throwsA(AiFault.malformed));
    edit.preview('[["add",3,"Tickets"]]');
    expect(edit.apply(), isTrue);
    final current = engine.mindMap(core.listEmbeds().single.id, shown())!;
    final rail = current.topics.singleWhere((t) => t.heading == 'Rail');
    expect(rail.children, [current.topics.singleWhere((t) => t.heading == 'Tickets').id]);
  });

  test('resolve one unambiguous parent and send only that row', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(three);
    expect(start.apply(), isTrue);
    final focus = start.followUp!;
    for (final question in [
      'Add one child under "Bus" or "Rail"',
      'Add one child under the first or second branch',
      'Add one child under the first and second branch',
      'Add one child beside "Rail"',
      'Add one child below "Unknown"',
      'Add one child near Rail',
      'Add one child under "Bus" and "Rail"',
    ]) {
      expect(() => focus.begin(MapGoal.edit, question), throwsA(AiFault.referenceChanged));
    }
    const question = 'Add one child to this branch';
    final turn = focus.begin(MapGoal.edit, question);
    final payload = turn.request.prepare(question).question;
    expect(jsonDecode(payload)['branch'].single[2], 'Trip');
    expect(payload, isNot(contains('Rail')));
    turn.close();
    final one = focus.begin(MapGoal.edit, 'Add a branch');
    expect(() => one.preview('[["add",1,"A"],["add",1,"B"]]'), throwsA(AiFault.malformed));
    one.preview('[["add",1,"A"]]');
    maps.close();
    expect(one.apply(), isFalse);
    expect(engine.mindMap(core.listEmbeds().single.id, shown())!.topics, hasLength(3));
  });

  test('manual rename, follow-up, undo and cancellation keep the same map', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(three);
    expect(start.apply(), isTrue);
    final focus = start.followUp!;
    final id = core.listEmbeds().single.id;
    final edit = engine.beginMindMapEdit(id, shown())!;
    expect(engine.editMindMap(edit, [
      const core.MapEditIn(kind: core.MapEditKind.heading, topic: 2, text: 'Coach'),
    ], const []), isNotNull);
    final before = core.debugSessionStats().undoLen;
    const question = 'Add one child under "Coach"';
    final add = focus.begin(MapGoal.edit, question);
    final plan = add.request.prepare(question);
    final row = jsonDecode(plan.question)['branch'].single;
    expect(row[2], 'Coach');
    plan.decode({'changes': [
      {'action': 'add', 'target': row[0], 'heading': 'Seats'},
    ]});
    expect(add.apply(), isTrue);
    final topics = engine.mindMap(id, shown())!.topics;
    expect(topics.singleWhere((t) => t.heading == 'Coach').children, [topics.singleWhere((t) => t.heading == 'Seats').id]);
    expect(topics.singleWhere((t) => t.heading == 'Rail').children, isEmpty);
    core.undo();
    expect(focus.headings, unorderedEquals(['Trip', 'Coach', 'Rail']));
    final cancel = focus.begin(MapGoal.edit, 'Add a branch')..preview('[["add",1,"Plane"]]');
    cancel.close();
    expect(cancel.apply(), isFalse);
    expect(core.debugSessionStats().undoLen, before);
    expect(core.listEmbeds().single.id, id);
  });

  test('a literal child goes only under the named parent and follows its current title', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(three);
    expect(start.apply(), isTrue);
    final id = core.listEmbeds().single.id;
    final branch = MapTarget(maps, () => true, branch: (map: id, topic: 2), label: 'Branch · Bus');
    final edit = engine.beginMindMapEdit(id, shown())!;
    expect(engine.editMindMap(edit, [
      const core.MapEditIn(kind: core.MapEditKind.heading, topic: 2, text: 'Coach'),
    ], const []), isNotNull);
    expect(branch.label, 'Branch · Coach #$id/2');
    final focus = start.followUp!;
    final titled = MapTarget(maps, () => true, branch: (map: id, topic: 2),
        mapTitle: () => engine.mindMap(id, shown())!.topics.singleWhere((t) => t.id == 1).heading);
    expect(titled.label, 'Branch · Coach · Trip #$id/2');
    final renameRoot = engine.beginMindMapEdit(id, shown())!;
    expect(engine.editMindMap(renameRoot, [
      const core.MapEditIn(kind: core.MapEditKind.heading, topic: 1, text: 'Tour'),
    ], const []), isNotNull);
    expect(titled.label, 'Branch · Coach · Tour #$id/2');
    core.undo();
    expect(titled.label, 'Branch · Coach · Trip #$id/2');
    final single = focus.begin(MapGoal.edit, 'Add the missing child under "Coach"');
    for (final parent in [2, -1]) {
      expect(() => single.preview('[["add",2,"First"],["add",$parent,"Extra"]]'), throwsA(AiFault.malformed));
    }
    single.close();
    const below = 'Add one child below "Coach"';
    final check = focus.begin(MapGoal.edit, below);
    expect(jsonDecode(check.request.prepare(below).question)['branch'].single[2], 'Coach');
    check.close();
    const question = 'Add "Tickets" under "Coach"';
    final turn = focus.begin(MapGoal.edit, question);
    final plan = turn.request.prepare(question);
    final row = jsonDecode(plan.question)['branch'].single;
    expect(row[2], 'Coach');
    expect(plan.question, isNot(contains('Rail')));
    final child = {'action': 'add', 'target': row[0], 'heading': 'Tickets'};
    for (final extra in [row[0], -1]) {
      expect(() => plan.decode({'changes': [
        child,
        {'action': 'add', 'target': extra, 'heading': 'Unrequested'},
      ]}), throwsA(AiFault.malformed));
    }
    expect(() => plan.decode({'changes': [{...child, 'heading': 'Other'}]}), throwsA(AiFault.malformed));
    final before = core.debugSessionStats().undoLen;
    plan.decode({'changes': [child]});
    expect(turn.apply(), isTrue);
    final topics = engine.mindMap(id, shown())!.topics;
    expect(topics, hasLength(4));
    expect(topics.singleWhere((t) => t.heading == 'Coach').children, [topics.singleWhere((t) => t.heading == 'Tickets').id]);
    expect(topics.singleWhere((t) => t.heading == 'Rail').children, isEmpty);
    expect(core.debugSessionStats().undoLen, before + BigInt.one);
    final rename = branch.begin(MapGoal.edit, 'Rename "Coach" to "Shuttle"')..preview('[["rename",1,"Shuttle"]]');
    expect(rename.apply(), isTrue);
    expect(rename.followUp!.label, 'Branch · Shuttle #$id/2');
    expect(rename.followUp!.headings, ['Shuttle', 'Tickets']);
    core.undo();
    expect(rename.followUp!.label, 'Branch · Coach #$id/2');
  });

  test('a count in a quoted destination does not change the requested child count', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview('[["root",0,"Trip"],["add",-1,"Two Children"]]');
    expect(start.apply(), isTrue);
    const question = 'Add the missing child under "Two Children"';
    final turn = start.followUp!.begin(MapGoal.edit, question);
    final plan = turn.request.prepare(question);
    final row = jsonDecode(plan.question)['branch'].single;
    expect(row[2], 'Two Children');
    expect(() => turn.preview('[["add",2,"First"],["add",2,"Extra"]]'), throwsA(AiFault.malformed));
    plan.decode({'changes': [
      {'action': 'add', 'target': row[0], 'heading': 'Rename'},
    ]});
    expect(turn.apply(), isTrue);
    final topics = engine.mindMap(core.listEmbeds().single.id, shown())!.topics;
    expect(topics, hasLength(3));
    expect(topics.singleWhere((t) => t.heading == 'Two Children').children,
        [topics.singleWhere((t) => t.heading == 'Rename').id]);
  });

  test('manual insert is resolved against the current branch and rename is undoable', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(two);
    expect(start.apply(), isTrue);
    final focus = start.followUp!;
    final id = core.listEmbeds().single.id;
    final edit = engine.beginMindMapEdit(id, shown())!;
    expect(engine.editMindMap(edit, [
      const core.MapEditIn(kind: core.MapEditKind.insert, parent: 1, index: 1, side: core.BranchSide.left),
    ], const []), 3);
    const question = 'Rename the new child to "Train"';
    final turn = focus.begin(MapGoal.edit, question);
    final plan = turn.request.prepare(question);
    final rows = jsonDecode(plan.question)['branch'] as List;
    expect(plan.question, isNot(contains('Bus')));
    expect(rows, hasLength(1));
    plan.decode({'changes': [
      {'action': 'rename', 'target': rows.single[0], 'heading': 'Train'},
    ]});
    expect(turn.apply(), isTrue);
    expect(focus.headings, contains('Train'));
    core.undo();
    expect(focus.headings, isNot(contains('Train')));
  });

  test('a branch may be a source without becoming the destination', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(two);
    expect(start.apply(), isTrue);
    final focus = start.followUp!;
    const unrelated = 'Create a new mind map about cities';
    final fresh = focus.begin(MapGoal.create, unrelated);
    expect(fresh.request.prepare(unrelated).question, isNot(contains('Bus')));
    fresh.close();
    const qualified = 'Create a map from this branch with two children';
    final sourced = focus.begin(MapGoal.create, qualified);
    expect(jsonDecode(sourced.request.prepare(qualified).question)['source'][1][2], 'Bus');
    expect(() => sourced.preview(two), throwsA(AiFault.malformed));
    sourced.close();
    const copy = 'Create a new mind map from this branch';
    final turn = focus.begin(MapGoal.create, copy);
    final data = jsonDecode(turn.request.prepare(copy).question);
    expect(data['branch'], isNull);
    expect(data['source'][1][2], 'Bus');
    expect(() => turn.preview('[["root",0,"Cities"],["add",1,"Rome"]]'), throwsA(AiFault.malformed));
    turn.close();
    expect(core.listEmbeds(), hasLength(1));
  });

  test('an explanation has a read grant only and cannot become an edit', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(two);
    expect(start.apply(), isTrue);
    const question = 'Explain this map';
    final read = start.followUp!.begin(MapGoal.read, question);
    final plan = read.request.prepare(question);
    expect(plan.schema, isNull);
    expect(plan.question, contains('Bus'));
    expect(() => read.preview('[["delete",2,"Bus"]]'), throwsA(AiFault.malformed));
    read.close();
    expect(() => read.request.prepare(question), throwsA(AiFault.referenceChanged));
  });

  test('missing permission, changed document and stale approval never write', () {
    final denied = MapTarget(registry([readBranch]), () => true);
    expect(() => denied.begin(MapGoal.create, 'Map this'), throwsA(AiFault.referenceUnavailable));
    final turn = target.begin(MapGoal.create, 'Map this');
    turn.preview(two);
    maps.close();
    expect(turn.request.current(), isFalse);
    expect(turn.apply(), isFalse);
    expect(core.listEmbeds(), isEmpty);
  });

  test('32 changes require one approval and a stale removal cannot be replayed', () {
    final start = target.begin(MapGoal.create, 'Map this')..preview(two);
    expect(start.apply(), isTrue);
    final focus = start.followUp!;
    final remove = focus.begin(MapGoal.remove, 'Remove "Bus"')..preview('[["delete",2,"Bus"]]');
    expect(remove.native!.removed?.heading, 'Bus');
    final batch = focus.begin(MapGoal.edit, 'Add topics');
    String steps(int count) => jsonEncode([for (var i = 0; i < count; i++) ['add', i == 0 ? 1 : -1, 'Stop $i']]);
    expect(() => batch.preview(steps(33)), throwsA(AiFault.malformed));
    final before = core.debugSessionStats().undoLen;
    batch.preview(steps(32));
    expect(batch.apply(), isTrue);
    expect(remove.apply(), isFalse);
    expect(core.debugSessionStats().undoLen, before + BigInt.one);
    final fresh = focus.begin(MapGoal.remove, 'Remove "Bus"')..preview('[["delete",2,"Bus"]]');
    expect(fresh.apply(), isTrue);
    expect(focus.headings, isNot(contains('Bus')));
  });
}
