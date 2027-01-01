import 'dart:math';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart';
import '../support/map_canvas.dart';
import '../support/pump.dart';

typedef _Map = Map<String, Map<String, Object?>>;

typedef _State = ({_Map topics, Object layout, int? page, Offset root, Uint8List file});

typedef _Case = ({
  String name,
  String topic,
  bool everywhere,
  List<core.MapEditIn> Function(int Function(String) id) before,
  Future<void> Function(_Canvas canvas) byHand,
  MapCommand Function(MapBranch Function(String) topic, _Map before, _Map after) request,
  void Function(_Map before, _Map after) changes,
});

const _branch = ['Food', 'Ramen', 'Sushi'];

Rect _rect(_Map map, String heading) => map[heading]!['rect']! as Rect;

Object? _of(_Map map, String heading, String field) => map[heading]![field];

_Map _topics(core.MindMapOut map) {
  final names = {for (final topic in map.topics) topic.id: topic.heading};
  return {
    for (final topic in map.topics)
      topic.heading: {
        'id': topic.id,
        'parent': [
          for (final other in map.topics)
            if (other.children.contains(topic.id)) other.heading,
        ].firstOrNull,
        'children': [for (final id in topic.children) names[id]],
        'childCount': topic.childCount,
        'rect': Rect.fromLTWH(topic.rect.$1, topic.rect.$2, topic.rect.$3, topic.rect.$4),
        'box': topic.rect,
        'headingAt': topic.headingAt,
        'headingSize': topic.headingSize,
        'side': topic.side,
        'manual': topic.manual,
        'collapsed': topic.collapsed,
        'connector': topic.connectorEndpoints,
        'items': [for (final item in topic.items) (item.id, item.content.text?.text, item.content.text?.rect)],
      },
  };
}

(double, double) _by(_Map before, _Map after, String heading) {
  final by = _rect(after, heading).topLeft - _rect(before, heading).topLeft;
  return (by.dx, by.dy);
}

core.MapEditIn _fold(int topic) => core.MapEditIn(kind: core.MapEditKind.collapse, topic: topic, collapsed: true);

final class _Canvas {
  _Canvas(this.tester, this.size);

  final WidgetTester tester;
  final Size size;

  _Map get topics => _topics(shownMap(size));

  double get scale => shownCard(size).width / shownMap(size).bounds.$3;

  BigInt revision() => RustEngine().frame(size.width, size.height, 0).assistantRevision!;

  int edit(List<core.MapEditIn> edits) {
    final turn = core.beginMindMapEdit(id: core.listEmbeds().single.id, revision: revision())!;
    return core.editMindMap(turn: turn, edits: edits, images: [])!;
  }

  Rect screen(String heading) {
    final bounds = shownMap(size).bounds;
    final rect = _rect(topics, heading).shift(Offset(-bounds.$1, -bounds.$2));
    return shownCard(size).topLeft + rect.topLeft * scale & rect.size * scale;
  }

  Offset below(String heading) {
    final topic = screen(heading);
    final bottom = [for (final other in topics.keys) screen(other).bottom].reduce(max);
    return Offset(topic.center.dx, bottom + topic.height / 2 + 20 * scale);
  }

  Future<Rect> exported() async {
    final paged = core.canvasSpaceInfo().spaceKind == core.SpaceKind.pages;
    final geometry = (await tester.runAsync(
      () => core.exportGeometry(
        snapshot: core.exportSnapshot(viewportW: size.width, viewportH: size.height),
        range: paged ? geo.ExportRange.allPages : geo.ExportRange.wholeCanvas,
        unit: geo.ExportUnit.pt,
      ),
    ))!;
    final map = geometry.pages.singleWhere((page) => page.embeds.isNotEmpty).embeds.single;
    return Rect.fromLTRB(map.left, map.top, map.right, map.bottom);
  }

  Future<void> refresh() async {
    coreChanged(tester);
    await settle(tester);
  }

  Future<void> build(String changes, {required bool paged}) async {
    if (paged) {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    } else {
      core.newCanvas();
    }
    expect(
      core.applyMapProposal(revision: revision(), id: 0, source: BigInt.zero, root: 0, changes: changes),
      isNotNull,
    );
    await show();
  }

  Future<void> trip({required bool paged}) async {
    await build(
      '[["root",0,"Trip"],["add",-1,"Food"],["add",-1,"Places"],["add",-2,"Ramen"],["add",-2,"Sushi"]]',
      paged: paged,
    );
    final sushi = topics['Sushi']!['id']! as int;
    final at = _rect(topics, 'Sushi').topLeft + const Offset(10, 40);
    edit([
      core.MapEditIn(kind: core.MapEditKind.place, topic: sushi, at: (at.dx, at.dy)),
      core.MapEditIn(kind: core.MapEditKind.resize, topic: sushi, size: const (129, 90)),
      core.MapEditIn(
        kind: core.MapEditKind.add,
        topic: sushi,
        content: const core.MapContentData(
          text: core.MapTextData(text: 'Book early', rect: (8, 50, 100, 30)),
        ),
      ),
    ]);
  }

  Future<void> fit() async {
    core.goToEmbed(id: core.listEmbeds().single.id, width: size.width, height: size.height);
    coreChanged(tester);
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
  }

  Future<Uint8List> save() async => (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))))!;

  Future<_State> state() async => (
    topics: topics,
    layout: shownMap(size).layout,
    page: core.listEmbeds().single.pageIndex,
    root: screen('Trip').topLeft,
    file: await save(),
  );

  Future<void> matches(_State wanted) async {
    final now = await state();
    expect(now.topics, wanted.topics);
    expect((now.layout, now.page), (wanted.layout, wanted.page));
    expect(now.root, wanted.root);
    expect(now.file, wanted.file);
  }

  Future<void> select(String heading) async {
    await tester.tapAt(screen(heading).center);
    await settle(tester);
  }

  Future<void> drag(String heading, Offset release) async {
    await select(heading);
    final from = screen(heading).center;
    await tester.dragFrom(from, release - from);
    await settle(tester);
  }

  Future<void> tap(String tooltip) async {
    await tester.tap(find.byTooltip(tooltip));
    await settle(tester);
  }

  Future<void> request(
    MapCommand Function(MapBranch Function(String) topic) command,
    _State before,
    _State manual,
    Object? edited,
  ) async {
    final told = <MapTopicRef>[];
    final session = CanvasSession(RustEngine(), CanvasController(RustEngine()), shown: revision, changed: told.add);
    final id = core.listEmbeds().single.id;
    final access = session.grant({MapGrant.read, MapGrant.edit}, branch: (map: id, topic: shownMap(size).root));
    final readable = <String, MapBranch>{};
    void read(MapBranch topic) {
      readable[topic.heading] = topic;
      topic.children.forEach(read);
    }

    read(access.read().value!);
    expect(readable.keys, unorderedEquals(before.topics.keys));
    final preview = access.preview(command((heading) => readable[heading]!)).value!;
    await matches(before);
    expect(preview.revealsHidden, manual.topics.keys.any((heading) => !before.topics.containsKey(heading)));
    expect(
      {
        for (final topic in preview.topics)
          topic.heading: [
            topic.rect,
            topic.collapsed,
            if (topic.parent case final parent?) preview.topics[parent].heading else null,
          ],
      },
      {
        for (final MapEntry(key: heading, value: topic) in manual.topics.entries)
          if (before.topics.containsKey(heading)) heading: [topic['box'], topic['collapsed'], topic['parent']],
      },
    );
    final accepted = session.accept(preview);
    expect(accepted.status, MapStatus.applied);
    await refresh();
    await matches(manual);
    expect(accepted.value, (map: id, source: core.sourceRevision(id: id), topic: edited));
    expect(told, [accepted.value]);
    await history();
    await matches(before);
    await history(redo: true);
    await matches(manual);
    expect(core.canRedo(), isFalse);
  }

  Future<void> history({bool redo = false}) async {
    if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await press(tester, LogicalKeyboardKey.keyZ, LogicalKeyboardKey.controlLeft);
    if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settle(tester);
  }

  Future<void> show() async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    await tester.pumpWidget(
      const MaterialApp(
        home: CanvasScreen(
          inkLayer: false,
          settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
        ),
      ),
    );
    await settle(tester);
  }

  Future<void> reopen(Uint8List file) async {
    await tester.pumpWidget(const SizedBox());
    core.newCanvas();
    expect(core.listEmbeds(), isEmpty);
    await tester.runAsync(() => core.openDocument(bytes: file));
  }
}

final _cases = <_Case>[
  (
    name: 'moving a branch to open space',
    topic: 'Food',
    everywhere: true,
    before: (id) => [],
    byHand: (canvas) => canvas.drag('Food', canvas.below('Food')),
    request: (topic, before, after) => MoveTopic(topic('Food'), by: _by(before, after, 'Food')),
    changes: (before, after) {
      expect(_of(after, 'Food', 'parent'), 'Trip');
      expect(_of(after, 'Food', 'manual'), isNotNull);
      final by = _rect(after, 'Food').topLeft - _rect(before, 'Food').topLeft;
      expect(by.dy, greaterThan(100));
      for (final heading in _branch) {
        expect((_rect(after, heading).topLeft - _rect(before, heading).topLeft - by).distance, lessThan(1e-12));
      }
      expect(after['Places'], before['Places']);
    },
  ),
  (
    name: 'moving a branch under a topic on the other side',
    topic: 'Food',
    everywhere: true,
    before: (id) => [],
    byHand: (canvas) => canvas.drag('Food', canvas.screen('Places').center),
    request: (topic, before, after) => ReparentTopic(topic('Food'), topic('Places')),
    changes: (before, after) {
      expect(_of(after, 'Places', 'children'), ['Food']);
      expect(_of(after, 'Trip', 'children'), ['Places']);
      expect(_of(after, 'Food', 'children'), ['Ramen', 'Sushi']);
      for (final heading in _branch) {
        expect(_of(after, heading, 'side'), _of(before, 'Places', 'side'));
      }
      expect(_of(after, 'Sushi', 'manual'), isNotNull);
      expect(_of(after, 'Sushi', 'items'), _of(before, 'Sushi', 'items'));
    },
  ),
  (
    name: 'moving a placed topic up to the root',
    topic: 'Sushi',
    everywhere: false,
    before: (id) => [],
    byHand: (canvas) => canvas.drag('Sushi', canvas.screen('Trip').center),
    request: (topic, before, after) => ReparentTopic(topic('Sushi'), topic('Trip')),
    changes: (before, after) {
      expect(_of(after, 'Trip', 'children'), ['Food', 'Places', 'Sushi']);
      expect(_of(after, 'Food', 'children'), ['Ramen']);
      expect(_of(after, 'Sushi', 'manual'), isNull);
    },
  ),
  (
    name: 'moving a topic under a collapsed one',
    topic: 'Places',
    everywhere: true,
    before: (id) => [_fold(id('Food'))],
    byHand: (canvas) => canvas.drag('Places', canvas.screen('Food').center),
    request: (topic, before, after) => ReparentTopic(topic('Places'), topic('Food')),
    changes: (before, after) {
      expect(before.keys, ['Trip', 'Food', 'Places']);
      expect(_of(after, 'Food', 'collapsed'), isFalse);
      expect(_of(after, 'Food', 'children'), ['Ramen', 'Sushi', 'Places']);
      expect(_of(after, 'Sushi', 'manual'), isNotNull);
    },
  ),
  (
    name: 'moving a topic beside its sibling',
    topic: 'Places',
    everywhere: false,
    before: (id) => [],
    byHand: (canvas) {
      final food = canvas.screen('Food');
      return canvas.drag('Places', food.bottomCenter + Offset(0, 8 * canvas.scale));
    },
    request: (topic, before, after) => MoveTopicBeside(topic('Places'), topic('Food'), after: true),
    changes: (before, after) {
      expect(_of(after, 'Trip', 'children'), ['Food', 'Places']);
      expect(_of(after, 'Places', 'manual'), isNull);
      expect(_rect(after, 'Places').top, greaterThan(_rect(after, 'Food').bottom));
      expect(_rect(after, 'Places').left, greaterThan(_rect(after, 'Trip').right));
    },
  ),
  (
    name: 'collapsing a branch',
    topic: 'Food',
    everywhere: true,
    before: (id) => [],
    byHand: (canvas) async {
      await canvas.select('Food');
      await canvas.tap('Collapse branch');
    },
    request: (topic, before, after) => CollapseTopic(topic('Food')),
    changes: (before, after) {
      expect(after.keys, ['Trip', 'Food', 'Places']);
      expect((_of(after, 'Food', 'collapsed'), _of(after, 'Food', 'childCount')), (true, 2));
    },
  ),
  (
    name: 'collapsing the whole map',
    topic: 'Trip',
    everywhere: false,
    before: (id) => [_fold(id('Food'))],
    byHand: (canvas) async {
      await canvas.select('Trip');
      await canvas.tap('Collapse branch');
    },
    request: (topic, before, after) => CollapseTopic(topic('Trip')),
    changes: (before, after) => expect(after.keys, ['Trip']),
  ),
  (
    name: 'expanding a branch',
    topic: 'Food',
    everywhere: true,
    before: (id) => [_fold(id('Food'))],
    byHand: (canvas) => canvas.tap('Expand branch'),
    request: (topic, before, after) => ExpandTopic(topic('Food')),
    changes: (before, after) {
      expect(before.keys, ['Trip', 'Food', 'Places']);
      expect(after.keys, unorderedEquals(['Trip', 'Places', ..._branch]));
      expect(_of(after, 'Sushi', 'manual'), isNotNull);
      expect(_of(after, 'Sushi', 'items'), hasLength(1));
    },
  ),
  (
    name: 'expanding the whole map',
    topic: 'Trip',
    everywhere: false,
    before: (id) => [_fold(id('Food')), _fold(id('Trip'))],
    byHand: (canvas) => canvas.tap('Expand branch'),
    request: (topic, before, after) => ExpandTopic(topic('Trip')),
    changes: (before, after) {
      expect(before.keys, ['Trip']);
      expect(after.keys, ['Trip', 'Food', 'Places']);
      expect(_of(after, 'Food', 'collapsed'), isTrue);
    },
  ),
];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  Future<void> compare(WidgetTester tester, Size size, _Case edit, {bool paged = false, core.MapLayout? layout}) async {
    final canvas = _Canvas(tester, size);
    await canvas.trip(paged: paged);
    final ids = canvas.topics;
    if (layout != null) canvas.edit([core.MapEditIn(kind: core.MapEditKind.layout, layout: layout)]);
    final setup = edit.before((heading) => ids[heading]!['id']! as int);
    if (setup.isNotEmpty) canvas.edit(setup);
    await canvas.fit();
    final before = await canvas.state();

    await edit.byHand(canvas);
    final manual = await canvas.state();
    expect(manual.topics, isNot(before.topics));
    if (layout == null) edit.changes(before.topics, manual.topics);
    expect((manual.root - before.root).distance, lessThan(1e-6));
    await canvas.history();
    await canvas.matches(before);
    await canvas.request(
      (topic) => edit.request(topic, before.topics, manual.topics),
      before,
      manual,
      _of(before.topics, edit.topic, 'id'),
    );

    final place = await canvas.exported();
    await canvas.reopen(manual.file);
    expect(await canvas.exported(), place);
    expect(canvas.topics, manual.topics);
    expect(core.listEmbeds().single.pageIndex, manual.page);
    for (final heading in ['Trip', 'Food']) {
      if (canvas.topics[heading]?['collapsed'] != true) continue;
      canvas.edit([
        core.MapEditIn(kind: core.MapEditKind.collapse, topic: ids[heading]!['id']! as int, collapsed: false),
      ]);
    }
    final shown = canvas.topics;
    expect(shown.keys, unorderedEquals(ids.keys));
    for (final heading in ids.keys) {
      for (final field in ['id', 'items']) {
        expect(shown[heading]![field], ids[heading]![field]);
      }
    }
  }

  for (final size in const [Size(375, 740), Size(820, 1100), Size(1280, 800)]) {
    for (final paged in [false, true]) {
      group('at ${size.width} on ${paged ? 'paper' : 'infinite canvas'}', () {
        final widest = size.width == 1280 && !paged;
        for (final edit in _cases.where((edit) => edit.everywhere || widest)) {
          testWidgets('${edit.name} by request equals the manual edit, one undo step and a reopened map', (
            tester,
          ) async {
            await compare(tester, size, edit, paged: paged);
          });
        }

        if (!widest) return;

        testWidgets('a topic dropped on the root stays on the side it is shown on', (tester) async {
          final canvas = _Canvas(tester, size);
          await canvas.build(
            '[["root",0,"Trip"],["add",-1,"Food"],["add",-2,"Ramen"],["add",-1,"Places"],["add",-4,"Kyoto"],["add",-4,"Nara"]]',
            paged: paged,
          );
          await canvas.fit();
          final before = await canvas.state();
          expect(_of(before.topics, 'Ramen', 'side'), core.BranchSide.left);
          await canvas.drag('Ramen', canvas.screen('Trip').center);
          final manual = await canvas.state();
          expect(_of(manual.topics, 'Trip', 'children'), ['Food', 'Places', 'Ramen']);
          expect(_of(manual.topics, 'Ramen', 'side'), core.BranchSide.left);
          await canvas.history();
          await canvas.matches(before);
          await canvas.request(
            (topic) => ReparentTopic(topic('Ramen'), topic('Trip')),
            before,
            manual,
            _of(before.topics, 'Ramen', 'id'),
          );
        });

        for (final layout in [core.MapLayout.horizontal, core.MapLayout.vertical]) {
          testWidgets('a ${layout.name} map takes each branch edit by request as by hand', (tester) async {
            for (final edit in _cases.where((edit) => edit.everywhere)) {
              await compare(tester, size, edit, paged: paged, layout: layout);
              await tester.pumpWidget(const SizedBox());
            }
          });
        }
      });
    }
  }
}
