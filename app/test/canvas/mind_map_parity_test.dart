import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart';
import '../support/map_canvas.dart';
import '../support/pills.dart';
import '../support/pump.dart';

const _size = Size(1280, 800);

BigInt _revision() => RustEngine().frame(_size.width, _size.height, 0).assistantRevision!;

Map<String, Object?> _content(core.MindMapOut map) => {
  'root': map.root,
  'layout': map.layout,
  'bounds': map.bounds,
  'topics': [
    for (final topic in map.topics)
      {
        'id': topic.id,
        'heading': topic.heading,
        'headingAt': topic.headingAt,
        'headingSize': topic.headingSize,
        'centered': topic.centered,
        'rect': topic.rect,
        'connector': topic.connectorEndpoints,
        'side': topic.side,
        'manual': topic.manual,
        'collapsed': topic.collapsed,
        'children': topic.children.toList(),
        'items': topic.items.length,
      },
  ],
};

List<Map<String, Object?>> _document() {
  final revision = _revision();
  return [
    for (final embed in core.listEmbeds())
      {'page': embed.pageIndex, ..._content(core.mindMap(id: embed.id, revision: revision)!)},
  ];
}

List<Object?> _headings() => [
  for (final map in _document())
    for (final topic in map['topics']! as List) topic['heading'],
];

Object _tree(MapDraft draft) => [draft.heading, for (final child in draft.children) _tree(child)];

Object _shownTree(core.MindMapOut map, int id) {
  final topic = map.topics.singleWhere((topic) => topic.id == id);
  return [topic.heading, for (final child in topic.children) _shownTree(map, child)];
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final add = find.byTooltip('Add child');

  Future<void> heading(WidgetTester tester, String text) async {
    await tester.enterText(mapEditor, text);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
  }

  Future<void> journey(WidgetTester tester, {required bool paged}) async {
    await blankMap(tester, _size, paged: paged);
    await heading(tester, 'Journey');
    await tester.tap(add);
    await settle(tester);
    await heading(tester, 'Tickets');
  }

  Future<void> rename(WidgetTester tester, String text) async {
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await settle(tester);
    await heading(tester, text);
  }

  Future<void> addChild(WidgetTester tester, String text) async {
    await tester.tap(add);
    await settle(tester);
    await heading(tester, text);
  }

  Offset middle(String heading) {
    final map = shownMap(_size);
    final card = shownCard(_size);
    final (left, top, width, height) = map.topics.singleWhere((topic) => topic.heading == heading).rect;
    return card.topLeft +
        Offset(left - map.bounds.$1 + width / 2, top - map.bounds.$2 + height / 2) * (card.width / map.bounds.$3);
  }

  Future<void> history(WidgetTester tester, {bool redo = false}) async {
    if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await press(tester, LogicalKeyboardKey.keyZ, LogicalKeyboardKey.controlLeft);
    if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settle(tester);
  }

  Future<void> show(WidgetTester tester, String path) async {
    await tester.pumpWidget(
      MaterialApp(
        home: CanvasScreen(
          inkLayer: false,
          canvasPath: path,
          settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
        ),
      ),
    );
    await settle(tester);
  }

  for (final paged in [false, true]) {
    final space = paged ? 'paper' : 'infinite canvas';

    testWidgets('each manual map step undoes and redoes alone on $space', (tester) async {
      await blankMap(tester, _size, paged: paged);
      final steps = [<Map<String, Object?>>[]];
      final named = <List<Object?>>[];
      void note() {
        steps.add(_document());
        named.add(_headings());
      }

      note();
      await heading(tester, 'Journey');
      note();
      await tester.tap(add);
      await settle(tester);
      note();
      await heading(tester, 'Tickets');
      note();
      await rename(tester, 'Bookings');
      note();
      expect(
        named,
        [
          [''],
          ['Journey'],
          ['Journey', ''],
          ['Journey', 'Tickets'],
          ['Journey', 'Bookings'],
        ],
      );
      for (final step in steps.reversed.skip(1)) {
        await history(tester);
        expect(_document(), step);
      }
      for (final step in steps.skip(1)) {
        await history(tester, redo: true);
        expect(_document(), step);
      }
      expect(core.canRedo(), isFalse);
    });

    testWidgets('a reopened manual map keeps its tree and geometry and takes another child on $space', (tester) async {
      await journey(tester, paged: paged);
      final before = _document();
      final place = shownCard(_size);
      final canvasId = List.filled(16, 7);
      final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: canvasId)))!;
      await tester.pumpWidget(const SizedBox());
      core.newCanvas();
      expect(core.listEmbeds(), isEmpty);
      expect(await tester.runAsync(() => core.openDocument(bytes: bytes)), canvasId);
      await show(tester, 'reopened');
      expect(_document(), before);
      expect(shownCard(_size), place);
      expect(core.canUndo(), isFalse);
      expect(await tester.runAsync(() => core.saveDocument(canvasId: canvasId)), bytes);

      await tester.tapAt(_size.center(Offset.zero));
      await settle(tester);
      await tester.tap(add);
      await settle(tester);
      await heading(tester, 'Hotels');
      final map = shownMap(_size);
      final root = map.topics.singleWhere((topic) => topic.id == map.root);
      expect(
        [
          for (final id in root.children)
            for (final topic in map.topics)
              if (topic.id == id) (topic.heading, topic.side),
        ],
        [('Tickets', core.BranchSide.right), ('Hotels', core.BranchSide.left)],
      );
      await history(tester);
      await history(tester);
      expect(_document(), before);
    });

    testWidgets('a copied manual map is a separate equal map and one undo removes it on $space', (tester) async {
      await journey(tester, paged: paged);
      final original = _document().single;
      final id = core.listEmbeds().single.id;
      await pillAction(tester, id, 'Copy');
      expect(_document(), [original]);
      expect(core.canPaste(), isTrue);
      await tester.tapAt(const Offset(640, 620), kind: PointerDeviceKind.mouse);
      await settle(tester);
      await press(tester, LogicalKeyboardKey.keyV, LogicalKeyboardKey.controlLeft);
      await settle(tester);
      expect(_document(), [original, original]);
      final copy = core.listEmbeds().singleWhere((embed) => embed.id != id).id;
      final revision = _revision();
      final turn = core.beginMindMapEdit(id: copy, revision: revision)!;
      expect(
        core.editMindMap(
          turn: turn,
          edits: [const core.MapEditIn(kind: core.MapEditKind.heading, topic: 1, text: 'Return')],
          images: [],
        ),
        1,
      );
      final changed = _revision();
      expect({'page': original['page'], ..._content(core.mindMap(id: id, revision: changed)!)}, original);
      expect(core.mindMap(id: copy, revision: changed)!.topics.first.heading, 'Return');
      core.undo();
      core.undo();
      expect(_document(), [original]);
      expect(core.listEmbeds().single.id, id);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('an exported manual map matches the canvas on $space', (tester) async {
      await journey(tester, paged: paged);
      final shown = shownMap(_size);
      final geometry = (await tester.runAsync(
        () => core.exportGeometry(
          snapshot: core.exportSnapshot(viewportW: _size.width, viewportH: _size.height),
          range: paged ? geo.ExportRange.allPages : geo.ExportRange.wholeCanvas,
          unit: geo.ExportUnit.pt,
        ),
      ))!;
      expect(geometry.pages, hasLength(paged ? 2 : 1));
      final page = geometry.pages.singleWhere((page) => page.embeds.isNotEmpty);
      final exported = page.embeds.single;
      expect(_content(exported.mindMap!), _content(shown));
      final width = exported.right - exported.left;
      final height = exported.bottom - exported.top;
      expect(height / width, closeTo(shown.bounds.$4 / shown.bounds.$3, 1e-6));
      expect(exported.left, greaterThanOrEqualTo(0));
      expect(exported.top, greaterThanOrEqualTo(0));
      expect(exported.bottom, lessThanOrEqualTo(page.height));
      if (paged) {
        expect(exported.right, greaterThan(page.width));
        expect(geometry.pages.indexOf(page), core.listEmbeds().single.pageIndex);
        expect(page.width, closeTo(210 * 72 / 25.4, 0.1));
        expect(page.height, closeTo(297 * 72 / 25.4, 0.1));
      } else {
        expect(exported.right, lessThanOrEqualTo(page.width));
      }
    });

    testWidgets('a proposed map equals the manual one and keeps its own undo step on $space', (tester) async {
      await journey(tester, paged: paged);
      final manual = _document();
      for (var step = 0; step < 4; step++) {
        await history(tester);
      }
      expect(_document(), isEmpty);
      expect(core.canUndo(), paged);
      final id = core.applyMapProposal(
        revision: _revision(),
        id: 0,
        source: BigInt.zero,
        root: 0,
        changes: '[["root",0,"Journey"],["add",-1,"Tickets"]]',
      );
      expect(id, isNotNull);
      coreChanged(tester);
      await settle(tester);
      final proposed = _document();
      expect(proposed, manual);

      await tester.tapAt(shownCard(_size).centerLeft + const Offset(60, 0));
      await settle(tester);
      await tester.tap(add);
      await settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      final extended = _document();
      expect(_headings(), unorderedEquals(['Journey', 'Tickets', '']));
      await history(tester);
      expect(_document(), proposed);
      await history(tester);
      expect(_document(), isEmpty);
      await history(tester, redo: true);
      expect(_document(), proposed);
      await history(tester, redo: true);
      expect(_document(), extended);
      expect(core.canRedo(), isFalse);
    });

    testWidgets('an accepted request equals the manual map and its preview, copy and export on $space', (tester) async {
      await journey(tester, paged: paged);
      final manual = _document().single;
      await history(tester);
      await history(tester);
      await history(tester);
      await history(tester);
      final session = CanvasSession(RustEngine(), CanvasController(RustEngine()), shown: _revision, changed: (_) {});
      final access = session.grant({MapGrant.create});
      const uneven = MapDraft('A', [
        MapDraft('B'),
        MapDraft('C'),
        MapDraft('D', [MapDraft('E'), MapDraft('F')]),
      ]);
      const journeyDraft = MapDraft('Journey', [MapDraft('Tickets')]);
      final centre = (_size.width / 2, _size.height / 2);
      for (final (draft, at, offPage) in [
        (journeyDraft, null, const <String>{}),
        (journeyDraft, centre, const <String>{}),
        (uneven, centre, paged ? {'E', 'F'} : const <String>{}),
        if (!paged) (uneven, null, const <String>{}),
      ]) {
        final preview = access.preview(CreateMap(draft, at: at)).value!;
        expect(_document(), isEmpty);
        expect(session.accept(preview).status, MapStatus.applied);
        final accepted = _document().single;
        final landing = preview.landing!;
        expect(landing.page, accepted['page']);
        final (left, top, width, height) = landing.rect;
        expect((shownCard(_size).topLeft - Offset(left, top)).distance, lessThan(0.01));
        expect((shownCard(_size).bottomRight - Offset(left + width, top + height)).distance, lessThan(0.01));
        if (draft.heading == 'Journey') expect(accepted, manual);
        expect(accepted['page'], manual['page']);
        final map = shownMap(_size);
        final topics = map.topics;
        expect(_shownTree(map, map.root), _tree(draft));
        expect(
          [for (final topic in preview.topics) (topic.heading, topic.rect)],
          [for (final topic in topics) (topic.heading, topic.rect)],
        );

        final geometry = (await tester.runAsync(
          () => core.exportGeometry(
            snapshot: core.exportSnapshot(viewportW: _size.width, viewportH: _size.height),
            range: paged ? geo.ExportRange.allPages : geo.ExportRange.wholeCanvas,
            unit: geo.ExportUnit.pt,
          ),
        ))!;
        final page = geometry.pages.singleWhere((page) => page.embeds.isNotEmpty);
        final placed = page.embeds.single;
        final exported = placed.mindMap!;
        if (at == null) {
          expect(placed.left, greaterThanOrEqualTo(-0.01));
          expect(placed.top, greaterThanOrEqualTo(-0.01));
          expect(placed.right, lessThanOrEqualTo(page.width + 0.01));
          expect(placed.bottom, lessThanOrEqualTo(page.height + 0.01));
        } else if (paged) {
          expect(placed.right, greaterThan(page.width));
        }
        expect(
          [for (final topic in exported.topics) (topic.id, topic.heading, topic.rect, topic.connectorEndpoints)],
          [
            for (final topic in topics)
              (topic.id, offPage.contains(topic.heading) ? '' : topic.heading, topic.rect, topic.connectorEndpoints),
          ],
        );

        core.selectEmbeds(ids: [core.listEmbeds().single.id]);
        expect(core.copySelection(), isTrue);
        core.paste(x: _size.width / 2, y: _size.height / 2);
        expect(_document(), [accepted, accepted]);
        core.undo();
        expect(_document(), [accepted]);
        core.undo();
        expect(_document(), isEmpty);
      }
      if (paged) {
        final before = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))))!;
        final refused = access.preview(const CreateMap(uneven));
        expect((refused.status, refused.value), (MapStatus.noRoom, null));
        expect(await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))), before);
      }
    });

    for (final (name, target, result, steps, byHand, request) in <(
      String,
      String,
      String,
      int,
      Future<void> Function(WidgetTester),
      MapCommand Function(MapBranch),
    )>[
      (
        'renaming the root',
        'Journey',
        'Trip',
        1,
        (tester) => rename(tester, 'Trip'),
        (root) => RenameTopic(root, 'Trip'),
      ),
      (
        'renaming a child',
        'Tickets',
        'Bookings',
        1,
        (tester) => rename(tester, 'Bookings'),
        (root) => RenameTopic(root.children.single, 'Bookings'),
      ),
      (
        'adding under the root',
        'Journey',
        'Hotels',
        2,
        (tester) => addChild(tester, 'Hotels'),
        (root) => AddTopic(root, const MapDraft('Hotels')),
      ),
      (
        'adding under a child',
        'Tickets',
        'Hotels',
        2,
        (tester) => addChild(tester, 'Hotels'),
        (root) => AddTopic(root.children.single, const MapDraft('Hotels')),
      ),
    ]) {
      testWidgets('$name by request equals the manual edit and is one undo step on $space', (tester) async {
        await journey(tester, paged: paged);
        final before = _document();
        await tester.tapAt(middle(target));
        await settle(tester);
        await byHand(tester);
        final manual = _document();
        expect(manual, isNot(equals(before)));
        for (var step = 0; step < steps; step++) {
          await history(tester);
        }
        expect(_document(), before);
        final still = target == 'Journey' ? 'Tickets' : 'Journey';
        final place = middle(still);
        void matches(List<Map<String, Object?>> state) {
          expect(_document(), state);
          expect((middle(still) - place).distance, lessThan(0.001));
        }

        final session = CanvasSession(RustEngine(), CanvasController(RustEngine()), shown: _revision, changed: (_) {});
        final map = shownMap(_size);
        final access = session.grant(
          {MapGrant.read, MapGrant.edit},
          branch: (map: core.listEmbeds().single.id, topic: map.root),
        );
        final preview = access.preview(request(access.read().value!)).value!;
        matches(before);
        final accepted = session.accept(preview);
        expect(accepted.status, MapStatus.applied);
        coreChanged(tester);
        await settle(tester);
        matches(manual);
        final changed = accepted.value!;
        expect(changed.map, core.listEmbeds().single.id);
        expect(changed.source, core.sourceRevision(id: changed.map));
        expect(shownMap(_size).topics.singleWhere((topic) => topic.id == changed.topic).heading, result);
        expect(
          [for (final topic in preview.topics) (topic.heading, topic.rect)],
          unorderedEquals([for (final topic in shownMap(_size).topics) (topic.heading, topic.rect)]),
        );
        await history(tester);
        matches(before);
        await history(tester, redo: true);
        matches(manual);
      });
    }
  }

  testWidgets('a request whose page is deleted before it is accepted adds nothing', (tester) async {
    await journey(tester, paged: true);
    final page = core.listEmbeds().single.pageIndex!;
    final session = CanvasSession(RustEngine(), CanvasController(RustEngine()), shown: _revision, changed: (_) {});
    final access = session.grant({MapGrant.create});
    final preview = access
        .preview(CreateMap(const MapDraft('Trip'), at: (_size.width / 2, _size.height / 2)))
        .value!;
    expect(preview.landing!.page, page);
    expect(core.deletePage(index: page), isNull);
    _revision();
    expect(_document(), isEmpty);
    final before = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))))!;
    expect(session.accept(preview).status, isNot(MapStatus.applied));
    expect(await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))), before);
    core.undo();
    expect(_headings(), ['Journey', 'Tickets']);
  });

  testWidgets('a canvas left open still takes map edits after its document is replaced', (tester) async {
    await journey(tester, paged: false);
    final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))))!;
    await tester.runAsync(() => core.openDocument(bytes: bytes));
    await show(tester, 'reopened');
    await tester.tapAt(_size.center(Offset.zero));
    await settle(tester);
    await tester.tap(add);
    await settle(tester);
    await heading(tester, 'Hotels');
    expect(_headings(), unorderedEquals(['Journey', 'Tickets', 'Hotels']));

    core.newCanvas();
    await show(tester, 'blank');
    expect(_document(), isEmpty);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Add mind map'));
    await tester.pump();
    await tester.ensureVisible(find.text('Start with a blank map'));
    await tester.pump();
    await tester.tap(find.text('Start with a blank map'));
    await settle(tester);
    await tester.tapAt(_size.center(Offset.zero));
    await settle(tester);
    await heading(tester, 'Budget');
    await tester.tap(add);
    await settle(tester);
    await heading(tester, 'Food');
    expect(_headings(), unorderedEquals(['Budget', 'Food']));
  });

  testWidgets('manual headings may repeat, stay blank, run long or span lines', (tester) async {
    await journey(tester, paged: false);
    final long = 'x' * 257;
    for (final text in ['Tickets', 'Two\nlines', long]) {
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await settle(tester);
      await heading(tester, text);
    }
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(_headings(), unorderedEquals(['Journey', 'Tickets', 'Tickets', 'Two\nlines', long, '']));
    final before = _document();
    final bytes = (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 7))))!;
    await tester.pumpWidget(const SizedBox());
    core.newCanvas();
    await tester.runAsync(() => core.openDocument(bytes: bytes));
    expect(_document(), before);
  });
}
