import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/canvas/render/frame_owner.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/screens/floating_palette.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/memory_store.dart';
import '../support/map_canvas.dart';
import '../support/text_boxes.dart';
import '../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final editor = mapEditor;
  final topic = mapTopic;

  final chat = find.byKey(const ValueKey('assistant-draft'));
  final pick = find.byKey(const ValueKey('assistant-pick'));

  testWidgets('native map controls add one child per undo step in every document the screen shows', (tester) async {
    const size = Size(820, 1100);
    for (final replace in <void Function()>[
      () {},
      () => core.newCanvas(),
      () => core.loadScene(seed: BigInt.zero, strokes: 0),
    ]) {
      await blankMap(tester, size);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      replace();
      await tester.pumpWidget(const SizedBox());
      await blankMap(tester, size);
      await tester.enterText(editor, 'Journey');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      await tester.tap(find.byTooltip('Add child'));
      await settle(tester);
      expect(shownMap(size).topics.map((item) => item.heading), ['Journey', '']);
      core.undo();
      expect(shownMap(size).topics.single.heading, 'Journey');
      core.undo();
      expect(shownMap(size).topics.single.heading, isEmpty);
      core.undo();
      expect(core.listEmbeds(), isEmpty);
    }
  });

  testWidgets('native map controls follow a document replaced under the same screen', (tester) async {
    const size = Size(1440, 900);
    await blankMap(tester, size);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    core.newCanvas();
    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(
      inkLayer: false, canvasPath: 'next',
      settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
    )));
    await settle(tester);
    await addMap(tester, size);
    await tester.enterText(editor, 'Journey');
    await tester.tap(find.byTooltip('Add child'));
    await settle(tester);
    expect(shownMap(size).topics.map((item) => item.heading), ['Journey', '']);
  });

  CanvasSession live(WidgetTester tester) =>
      CanvasScreen.mapsOf(tester.state<State<CanvasScreen>>(find.byType(CanvasScreen))).session;

  testWidgets('a live request waits for the topic editor, avoids it and selects its map once', (tester) async {
    const size = Size(1440, 900);
    final autosave = Autosave(MemoryStore());
    await blankMap(tester, size, autosave: autosave);
    final manual = shownCard(size);
    final session = live(tester);
    final preview = session.grant({MapGrant.create})
        .preview(const CreateMap(MapDraft('Journey', [MapDraft('Tickets')]))).value!;
    final (left, top, width, height) = preview.landing!.rect;
    final landing = Rect.fromLTWH(left, top, width, height);
    expect(landing.overlaps(manual), isFalse);
    expect(session.accept(preview).status, MapStatus.busy);
    await tester.enterText(editor, 'Mine');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await autosave.flush();
    final applied = session.accept(preview);
    expect((applied.status, autosave.dirty), (MapStatus.applied, true));
    await settle(tester);
    expect(landing.contains(tester.getCenter(topic)), isTrue);
    expect(core.listEmbeds(), hasLength(2));
    expect(session.accept(preview).value, applied.value);
    expect(core.listEmbeds(), hasLength(2));
    await autosave.flush();
  });

  for (final paged in [false, true]) {
    testWidgets('a live client reads the selection where it is drawn without asking for frames, paged $paged', (tester) async {
      const size = Size(1440, 900);
      await blankMap(tester, size, paged: paged);
      await tester.enterText(editor, 'Journey');
      await tester.tap(find.byTooltip('Add child'));
      await settle(tester);
      await tester.enterText(editor, 'Tickets');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      final state = tester.state<State<CanvasScreen>>(find.byType(CanvasScreen));
      final map = core.listEmbeds().single.id;
      final client = CanvasScreen.mapsOf(state).open({...MapGrant.values}, branch: (map: map, topic: shownMap(size).root));
      await tester.pump(FrameOwner.awakeAfterPointer);
      await tester.pumpAndSettle();
      Rect drawn(MapBranch of) {
        final (left, top, width, height) = client.call(readBounds, of).value!.screen;
        return Rect.fromLTWH(left, top, width, height);
      }

      expect(tester.binding.hasScheduledFrame, isFalse);
      final chosen = client.call(readSelection, ()).value!;
      expect(chosen.heading, 'Tickets');
      final child = drawn(chosen);
      expect(child, rectMoreOrLessEquals(tester.getRect(topic), epsilon: 1));
      final whole = drawn(client.call(readBranch, ()).value!);
      expect(whole.expandToInclude(child), whole);
      expect(whole.width, greaterThan(child.width));
      expect(client.discover(), hasLength(mapOperations.length));
      client.call(findPlace, const CreateMap(MapDraft('Trip')));
      final waiting = client.call(renameTopic, RenameTopic(chosen, 'Hotels')).value!;
      var told = 0;
      client.watch((_) => told++);
      expect(tester.binding.hasScheduledFrame, isFalse);

      final session = CanvasScreen.mapsOf(state).session;
      expect(session.accept(waiting).status, MapStatus.applied);
      expect((told, tester.binding.hasScheduledFrame), (0, true));
      await settle(tester);
      expect(told, 1);
      expect(shownMap(size).topics.map((item) => item.heading), ['Journey', 'Hotels']);

      final next = CanvasScreen.mapsOf(state).open({MapGrant.read}, branch: (map: map, topic: shownMap(size).root));
      await settle(tester);
      final root = next.call(readBranch, ()).value!;
      core.pan(dx: 30, dy: 0);
      expect(next.call(readBounds, root).status, MapStatus.busy);
      await tester.pumpWidget(const SizedBox());
      expect(next.discover(), isEmpty);
      expect(next.call(readSelection, ()).status, MapStatus.stale);
      expect(next.call(readBounds, root).status, MapStatus.stale);
    });
  }

  for (final zoom in [1.0, 2.0]) {
    for (final resized in [1.0, 1.5]) {
      testWidgets('bounds convert a drawn distance into a move, zoom $zoom, map scaled $resized', (tester) async {
        const size = Size(1440, 900);
        await blankMap(tester, size);
        await tester.enterText(editor, 'Journey');
        await tester.tap(find.byTooltip('Add child'));
        await settle(tester);
        await tester.enterText(editor, 'Tickets');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        final map = core.listEmbeds().single.id;
        final root = shownMap(size).root;
        final frame = RustEngine().frame(size.width, size.height, 0).pinned.single;
        final card = frame.pictureRect;
        if (resized != 1) {
          final rect = [card.left, card.top, card.width * resized, card.height * resized];
          expect(RustEngine().resizePinnedEmbed(map, rect, width: frame.pageWidth, commit: true), isTrue);
        }
        core.zoomAt(x: 720, y: 450, factor: zoom);
        coreChanged(tester);
        await settle(tester);
        final registry = CanvasScreen.mapsOf(tester.state<State<CanvasScreen>>(find.byType(CanvasScreen)));
        MapClient open() => registry.open({...MapGrant.values}, branch: (map: map, topic: root));
        MapBounds child(MapClient client) =>
            client.call(readBounds, client.call(readBranch, ()).value!.children.single).value!;
        final client = open();
        final before = child(client);
        expect(before.screenPerMapUnit, moreOrLessEquals(zoom * resized, epsilon: .001));
        const right = 30.0, down = 90.0;
        final move = MoveTopic(
          client.call(readBranch, ()).value!.children.single,
          by: (right / before.screenPerMapUnit, down / before.screenPerMapUnit),
        );
        expect(registry.session.accept(client.call(moveTopic, move).value!).status, MapStatus.applied);
        await settle(tester);
        final after = child(open());
        expect(after.screen.$1 - before.screen.$1, moreOrLessEquals(right, epsilon: .01));
        expect(after.screen.$2 - before.screen.$2, moreOrLessEquals(down, epsilon: .01));
        expect(after.screenPerMapUnit, moreOrLessEquals(before.screenPerMapUnit, epsilon: .001));
        const command = CreateMap(MapDraft('Trip'), at: (300, 250));
        final landing = client.call(findPlace, command).value!.rect;
        final made = registry.session.accept(client.call(createMap, command).value!).value!;
        await settle(tester);
        final drawn = RustEngine().frame(size.width, size.height, 0).pinned.singleWhere((card) => card.id == made.map).pictureRect;
        expect(drawn, rectMoreOrLessEquals(Rect.fromLTWH(landing.$1, landing.$2, landing.$3, landing.$4), epsilon: .5));
      });
    }
  }

  testWidgets('selecting a whole map selects its central topic for a client', (tester) async {
    const size = Size(1440, 900);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    final engine = RustEngine();
    final revision = engine.frame(size.width, size.height, 0).assistantRevision!;
    final map = engine.addPopulatedMindMap(revision, ['Journey', 'Tickets'])!;
    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(
      inkLayer: false,
      settings: DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
    )));
    await settle(tester);
    final maps = CanvasScreen.mapsOf(tester.state<State<CanvasScreen>>(find.byType(CanvasScreen)));
    final client = maps.open({MapGrant.read}, branch: (map: map, topic: 1));
    expect(client.call(readSelection, ()).status, MapStatus.stale);
    core.setTool(tool: core.Tool.select);
    core.selectEmbeds(ids: [map]);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      key: tester.widget<CanvasScreen>(find.byType(CanvasScreen)).key,
      inkLayer: false,
      settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
    )));
    await settle(tester);
    expect(client.call(readSelection, ()).value!.heading, 'Journey');
    core.clearSelection();
    expect(client.call(readSelection, ()).status, MapStatus.stale);
  });

  testWidgets('folding the branch that holds the selected topic selects the folded topic', (tester) async {
    const size = Size(1440, 900);
    await blankMap(tester, size);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    core.undo();
    coreChanged(tester);
    await settle(tester);
    final session = live(tester);
    final made = session.grant({MapGrant.create})
        .preview(const CreateMap(MapDraft('Journey', [MapDraft('Tickets', [MapDraft('Trains')]), MapDraft('Food')]))).value!;
    final map = session.accept(made).value!.map;
    await settle(tester);
    MapAccess grant() => session.grant({MapGrant.read, MapGrant.edit}, branch: (map: map, topic: 1));
    final access = grant();
    final trains = access.read().value!.children.first.children.single;
    final rename = access.preview(RenameTopic(trains, 'Night trains')).value!;
    expect(session.accept(rename).value!.topic, 3);
    await settle(tester);
    final folding = grant();
    final fold = folding.preview(CollapseTopic(folding.read().value!.children.first)).value!;
    expect(session.accept(fold).value!.topic, 2);
    await settle(tester);
    await tester.tap(find.byTooltip('Add child'));
    await settle(tester);
    final topics = shownMap(size).topics;
    final tickets = topics.singleWhere((topic) => topic.heading == 'Tickets');
    expect((tickets.collapsed, tickets.children.length), (false, 2));
  });

  testWidgets('a request without a place keeps clear of an open floating window', (tester) async {
    const size = Size(1440, 900);
    const command = CreateMap(MapDraft('Journey', [MapDraft('Tickets')]));
    await blankMap(tester, size);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    core.undo();
    final window = addText('Packing', at: const Offset(570, 435), width: 300);
    expect(core.floatEmbed(id: window), isTrue);
    coreChanged(tester);
    await settle(tester);
    final card = find.byKey(ValueKey('floating-picture-$window'));
    Rect landing() {
      final access = live(tester).grant({MapGrant.create});
      final (left, top, width, height) = access.preview(command).value!.landing!.rect;
      return Rect.fromLTWH(left, top, width, height);
    }

    final shown = tester.getRect(card);
    expect(landing().overlaps(shown), isFalse);
    expect(core.setFloatingEmbedState(id: window, state: core.FloatingState.closed), isTrue);
    coreChanged(tester);
    await settle(tester);
    expect(card, findsNothing);
    expect(landing().overlaps(shown), isTrue);
  });

  testWidgets('leaving the screen or its document ends a pending request', (tester) async {
    const size = Size(1440, 900);
    const command = CreateMap(MapDraft('Journey', [MapDraft('Tickets')]));
    const settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'});
    Future<(CanvasSession, MapPreview)> pending() async {
      await blankMap(tester, size);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      final session = live(tester);
      return (session, session.grant({MapGrant.create}).preview(command).value!);
    }

    final (closed, left) = await pending();
    await tester.pumpWidget(const SizedBox());
    expect((closed.accept(left).status, left.topics.length, core.listEmbeds().length), (MapStatus.stale, 0, 1));

    final (old, dropped) = await pending();
    core.newCanvas();
    expect(old.accept(dropped).status, MapStatus.stale);
    final (renamed, switched) = await pending();
    await tester.pumpWidget(const MaterialApp(home: CanvasScreen(inkLayer: false, canvasPath: 'next', settings: settings)));
    await settle(tester);
    expect(renamed.accept(switched).status, MapStatus.stale);
    expect(core.listEmbeds(), hasLength(1));
    final fresh = live(tester);
    final retry = fresh.grant({MapGrant.create}).preview(command).value!;
    expect(fresh.accept(retry).status, MapStatus.applied);
    await settle(tester);
  });

  testWidgets('topic Ask AI keeps the chosen branch and opens no duplicate composer', (tester) async {
    await blankMap(tester, const Size(1440, 900));
    await tester.enterText(editor, 'Circulation');
    await tester.tap(find.byTooltip('Add child'));
    await settle(tester);
    await tester.enterText(editor, 'Valves');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await chooseTopicAction(tester, 'Ask AI');
    expect(find.textContaining('Branch · Valves · Circulation #'), findsOneWidget);
    expect(chat, findsOneWidget);
    expect(core.listEmbeds(), hasLength(1));
  });

  testWidgets('Ask AI after topic autosave opens the saved branch', (tester) async {
    final autosave = Autosave(MemoryStore());
    await blankMap(tester, const Size(1440, 900), autosave: autosave);
    await tester.enterText(editor, 'Heart');
    await autosave.saveNow();
    await chooseTopicAction(tester, 'Ask AI');
    expect(find.text('Finish editing this topic first.'), findsNothing);
    expect(find.textContaining('Map · Heart #'), findsOneWidget);
    expect(editor, findsNothing);
    await autosave.flush();
  });

  testWidgets('a phone keeps the whole map name and its drag beside the placement controls', (tester) async {
    await blankMap(tester, const Size(375, 812), ask: true);
    final name = find.text('New mind map');
    expect(tester.getSize(name).width, greaterThan(90));
    expect(tester.renderObject<RenderParagraph>(find.descendant(of: name, matching: find.byType(RichText))).didExceedMaxLines, isFalse);
    final before = tester.getTopLeft(name);
    await tester.drag(name, const Offset(0, -80));
    await settle(tester);
    expect((tester.getTopLeft(name) - before - const Offset(0, -80)).distance, lessThan(.01));
    for (final label in ['Cancel map request', 'Dock assistant', 'Pin to canvas', 'Minimize assistant']) {
      expect(find.byTooltip(label).hitTestable(), findsOneWidget);
    }
  });

  testWidgets('a compact floating panel keeps Cancel map request reachable', (tester) async {
    await blankMap(tester, const Size(232, 720), ask: true, settings: const DeviceSettings(
      penPopupShown: true,
      seenHints: {'penMenuHint', 'pinchExit'},
      embedsOverTools: true,
    ));
    expect(find.text('New mind map'), findsOneWidget);
    await tester.drag(find.text('New mind map'), const Offset(-40, 100));
    await settle(tester);
    await tester.tapAt(const Offset(4, 60));
    await settle(tester);
    expect(find.byTooltip('Cancel map request').hitTestable(), findsOneWidget);
    await tester.tap(find.byTooltip('Cancel map request'));
    await settle(tester);
    expect(find.text('New mind map'), findsNothing);
    expect(find.text('Assistant'), findsOneWidget);
    expect(core.listEmbeds(), isEmpty);
  });

  test('map removal needs a current preview target and one Undo restores the topic', () {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final engine = RustEngine();
    BigInt revision() => engine.frame(1440, 900, 0).assistantRevision!;
    const initial = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]';
    final id = engine.applyMapProposal(revision(), 0, BigInt.zero, 0, initial)!;
    final source = engine.sourceRevision(id)!;
    const removal = '[["delete",4,"Mitral"]]';
    expect(engine.previewMapProposal(id, source, 2, removal), contains('Remove'));
    expect(engine.mindMap(id, revision())!.topics, hasLength(4));
    expect(engine.applyMapProposal(revision(), id, source, 2, removal), id);
    expect(engine.mindMap(id, revision())!.topics.map((t) => t.heading), unorderedEquals(['Heart', 'Valves', 'Muscle']));
    core.undo();
    expect(engine.mindMap(id, revision())!.topics, hasLength(4));
    expect(engine.applyMapProposal(revision(), id, source, 2, removal), isNull);
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });

  test('preview is read only, apply is atomic and Undo invalidates the original source', () {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final engine = RustEngine();
    BigInt revision() => engine.frame(1440, 900, 0).assistantRevision!;
    const initial = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"]]';
    expect(engine.previewMapProposal(0, BigInt.zero, 0, initial), contains('Valves'));
    expect(core.listEmbeds(), isEmpty);
    final id = engine.applyMapProposal(revision(), 0, BigInt.zero, 0, initial)!;
    final source = engine.sourceRevision(id)!;
    const edit = '[["rename",2,"Flow"],["add",2,"Leaflets"]]';
    expect(engine.previewMapProposal(id, source, 2, edit), contains('Leaflets'));
    expect(engine.mapBranchHeadings(id, source, 2), isNot(contains('Muscle')));
    expect(engine.previewMapProposal(id, source, 2, '[["rename",3,"Outside"]]'), isNull);
    expect(engine.applyMapProposal(revision(), id, source, 2, edit), id);
    expect(engine.mindMap(id, revision())!.topics, hasLength(4));
    core.undo();
    expect(engine.applyMapProposal(revision(), id, source, 2, edit), isNull);
    final restored = engine.mindMap(id, revision())!;
    expect(restored.topics.map((item) => item.heading), unorderedEquals(['Heart', 'Valves', 'Muscle']));
    core.undo();
    expect(core.listEmbeds(), isEmpty);
  });

  for (final placement in ['docked', 'floating', 'pinned']) {
    testWidgets('Topic autosave preserves chat focus while $placement', (tester) async {
      final store = MemoryStore();
      final autosave = Autosave(store);
      await blankMap(tester, const Size(1440, 900), autosave: autosave);
      await tester.tap(find.byTooltip('Assistant'));
      await settle(tester);
      if (placement != 'docked') {
        await tester.drag(find.text('Assistant'), const Offset(-120, 60));
        await settle(tester);
        expect(find.byTooltip('Pin to canvas'), findsOneWidget);
      }
      if (placement == 'pinned') {
        await tester.tap(find.byTooltip('Pin to canvas'));
        await settle(tester);
        expect(find.byTooltip('Float on screen'), findsOneWidget);
      }
      await tester.enterText(editor, 'Heart');
      await tester.enterText(chat, 'Private');
      final saved = store.saved;
      await autosave.saveNow();
      await settle(tester);
      expect(store.saved, greaterThan(saved));
      expect(tester.widget<TextField>(chat).focusNode!.hasFocus, isTrue);
      tester.testTextInput.enterText('Private question');
      await tester.pump();
      expect(tester.widget<TextField>(chat).controller!.text, 'Private question');
      expect(tester.widget<TextField>(editor).controller!.text, 'Heart');
      await autosave.flush();
    });
  }

  testWidgets('document replacement keeps only a copy action for the previous draft', (tester) async {
    final autosave = Autosave(MemoryStore());
    await blankMap(tester, const Size(820, 1100), autosave: autosave);
    await tester.enterText(editor, 'Previous draft');
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') copies.add((call.arguments as Map)['text'] as String);
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    var left = false;
    core.loadScene(seed: BigInt.one, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false, autosave: autosave, canvasPath: 'next', onBack: () => left = true,
      settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
    )));
    await settle(tester);
    await tester.pump(const Duration(seconds: 7));
    expect(editor, findsNothing);
    expect(copies, isEmpty);
    await tester.tap(find.text('Copy draft'));
    await tester.pump();
    expect(copies, ['Previous draft']);
    await autosave.flush();
    expect(autosave.dirty, isFalse);
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(left, isTrue);
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('Add child immediately after autosave waits for the saved topic frame', (tester) async {
    final autosave = Autosave(MemoryStore());
    await blankMap(tester, const Size(1440, 900), autosave: autosave);
    await tester.enterText(editor, 'Heart');
    await autosave.saveNow();
    await tester.tap(find.byTooltip('Add child'));
    await settle(tester);
    expect(find.text('Copy draft'), findsNothing);
    final frame = RustEngine().frame(1440, 900, 0);
    final map = core.mindMap(id: core.listEmbeds().single.id, revision: frame.assistantRevision!)!;
    expect(map.topics, hasLength(2));
    expect(map.topics.singleWhere((topic) => topic.id == map.root).heading, 'Heart');
    await autosave.flush();
  });

  testWidgets('second edit before presentation stays dirty and Back waits for its save', (tester) async {
    final errors = <Object>[];
    final autosave = Autosave(MemoryStore(), onFailure: (error, _) => errors.add(error));
    var left = false;
    await blankMap(tester, const Size(1440, 900), autosave: autosave, onBack: () => left = true);
    await tester.enterText(editor, 'First');
    await autosave.saveNow();
    tester.testTextInput.enterText('Second');
    await tester.idle();
    await autosave.saveNow();
    expect(errors, isEmpty);
    expect(autosave.dirty, isTrue);
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(left, isTrue);
    final frame = RustEngine().frame(1440, 900, 0);
    expect(core.mindMap(id: core.listEmbeds().single.id, revision: frame.assistantRevision!)!.topics.single.heading, 'Second');
  });

  testWidgets('a modal suspends topic autosave without rejecting or losing the draft', (tester) async {
    final errors = <Object>[];
    final autosave = Autosave(MemoryStore(), onFailure: (error, _) => errors.add(error));
    await blankMap(tester, const Size(820, 1100), autosave: autosave);
    await tester.enterText(editor, 'Covered');
    final navigator = Navigator.of(tester.element(editor));
    final dialog = showDialog<void>(context: tester.element(editor), builder: (_) => const AlertDialog(title: Text('Busy')));
    await settle(tester);
    await autosave.flush();
    expect(errors, isEmpty);
    expect(autosave.dirty, isTrue);
    navigator.pop();
    await dialog;
    await settle(tester);
    await autosave.flush();
    expect(autosave.dirty, isFalse);
    expect(find.text('Copy draft'), findsNothing);
    expect(tester.widget<TextField>(editor).controller!.text, 'Covered');
  });

  testWidgets('a late Back save cannot leave a replacement session', (tester) async {
    final store = MemoryStore();
    final old = Autosave(store);
    var left = false;
    await blankMap(tester, const Size(820, 1100), autosave: old, onBack: () => left = true);
    await tester.enterText(editor, 'Before switch');
    final pending = Completer<void>();
    store.gate = pending;
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(store.gate, isNull);
    final next = Autosave(MemoryStore());
    core.loadScene(seed: BigInt.one, strokes: 0);
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false, autosave: next, onBack: () => left = true,
      settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
    )));
    pending.complete();
    await settle(tester);
    expect(old.beforeSave, isNull);
    expect(next.beforeSave, isNotNull);
    expect(left, isFalse);
    expect(editor, findsNothing);
    await next.flush();
  });

  testWidgets('backgrounding a rejected draft preserves it until the owner resumes', (tester) async {
    final errors = <Object>[];
    final autosave = Autosave(MemoryStore(), onFailure: (error, _) => errors.add(error));
    await blankMap(tester, const Size(820, 1100), autosave: autosave);
    final text = 'Heart\n' * 1200;
    await tester.enterText(editor, text);
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await autosave.flush();
    expect(autosave.dirty, isTrue);
    expect(errors, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, text);
    await tester.enterText(editor, 'Recovered');
    await autosave.flush();
    expect(autosave.dirty, isFalse);
    expect(errors, isEmpty);
  });

  testWidgets('Picking waits for the map editor and leaves save and Back available', (tester) async {
    final store = MemoryStore();
    final autosave = Autosave(store);
    var left = false;
    await blankMap(tester, const Size(1440, 900), autosave: autosave, onBack: () => left = true);
    await tester.tap(find.byTooltip('Assistant'));
    await settle(tester);
    for (final text in ['', 'Heart']) {
      await tester.enterText(editor, text);
      await tester.tap(pick);
      await settle(tester);
      expect(find.byType(AssistantPickSurface), findsNothing);
      expect(tester.widget<TextField>(editor).controller!.text, text);
    }
    await tester.enterText(editor, 'Heart');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.tap(pick);
    await settle(tester);
    expect(find.byType(AssistantPickSurface), findsOneWidget);
    await tester.dragFrom(const Offset(400, 410), const Offset(-320, 0));
    await settle(tester);
    await tester.tap(pick);
    await settle(tester);
    expect(find.byType(AssistantPickSurface), findsNothing);
    await autosave.flush();
    expect(store.saved, greaterThan(0));
    await tester.tap(find.byTooltip('Back'));
    await settle(tester);
    expect(left, isTrue);
  });

  testWidgets('Shift Enter after Escape edits the same heading', (tester) async {
    await blankMap(tester, const Size(820, 1100));
    await tester.enterText(editor, 'Heart');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, 'Heart\n');
    expect(shownMap(const Size(820, 1100)).topics, hasLength(1));
  });

  testWidgets('Rename saves a note and stylus Text can reopen the heading', (tester) async {
    await blankMap(tester, const Size(1440, 900));
    await tester.enterText(editor, 'Heart');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await doubleTapAt(tester, tester.getCenter(topic));
    await tester.enterText(editor, 'Heart');
    await chooseTopicAction(tester, 'Rename topic');
    expect(tester.widget<TextField>(editor).controller!.text, 'Heart');
    final heading = tester.getCenter(editor);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyT);
    await settle(tester);
    await tester.tapAt(heading, kind: PointerDeviceKind.stylus);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, 'Heart');
  });

  testWidgets('Changing pen width cancels the current stroke and permits the next one', (tester) async {
    await blankMap(tester, const Size(1440, 900));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    final start = tester.getCenter(topic);
    final pen = await tester.startGesture(start, kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(24, 0));
    await tester.pump(const Duration(milliseconds: 32));
    await tester.pump(const Duration(milliseconds: 32));
    final palette = tester.widget<FloatingPalette>(find.byType(FloatingPalette));
    palette.onChanged(palette.color, palette.width + 1);
    await pen.up();
    await settle(tester);
    final retry = await tester.startGesture(start, kind: PointerDeviceKind.stylus);
    await retry.moveBy(const Offset(0, 24));
    await retry.up();
    await settle(tester);
    final frame = RustEngine().frame(1440, 900, 0);
    final map = core.mindMap(id: core.listEmbeds().single.id, revision: frame.assistantRevision!)!;
    final points = map.topics.single.items.single.content.ink!.points;
    expect(points[points.length - 2], greaterThan(points[1]));
  });

  testWidgets('Page navigation waits for a rejected heading to be corrected', (tester) async {
    await blankMap(tester, const Size(1440, 900), paged: true);
    final draft = 'Heart\n' * 1200;
    await tester.enterText(editor, draft);
    final first = core.canvasSpaceInfo().activePageIndex;
    final destination = first == 0 ? 1 : 0;
    void jump() => tester.widget<DepthGauge>(find.byType(DepthGauge)).onPage(destination);
    jump();
    await settle(tester);
    expect(core.canvasSpaceInfo().activePageIndex, first);
    expect(tester.widget<TextField>(editor).controller!.text, draft);
    expect(find.text('Copy draft'), findsOneWidget);
    await tester.enterText(editor, 'Heart');
    jump();
    await settle(tester);
    expect(core.canvasSpaceInfo().activePageIndex, destination);
    expect(editor, findsNothing);
  });

  testWidgets('Only an unchanged rejected draft closes after successful Copy draft', (tester) async {
    await blankMap(tester, const Size(820, 1100));
    final draft = 'Heart\n' * 1200;
    final pending = Completer<void>();
    final copies = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copies.add((call.arguments as Map)['text'] as String);
        if (copies.length == 1) throw PlatformException(code: 'blocked');
        if (copies.length == 2) await pending.future;
      }
      return null;
    });
    addTearDown(() => messenger.setMockMethodCallHandler(SystemChannels.platform, null));
    Future<void> rejectAndCopy() async {
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      await tester.tap(find.text('Copy draft'));
      await tester.pump();
    }

    await tester.enterText(editor, draft);
    await rejectAndCopy();
    expect(tester.widget<TextField>(editor).controller!.text, draft);
    await tester.enterText(editor, draft);
    await rejectAndCopy();
    await tester.enterText(editor, '${draft}updated');
    await tester.enterText(editor, draft);
    pending.complete();
    await tester.pump();
    expect(editor, findsOneWidget);
    await rejectAndCopy();
    await settle(tester);
    expect(copies, [draft, draft, draft]);
    expect(editor, findsNothing);
  });

  for (final size in [const Size(375, 740), const Size(820, 1100), const Size(1440, 900)]) {
    testWidgets('More stays above an open assistant at ${size.width}', (tester) async {
      await blankMap(tester, size, ask: true, openAssistant: true);
      expect(find.text('New mind map'), findsOneWidget);
      expect(chat, findsOneWidget);
      expect(core.listEmbeds(), isEmpty);
    });

    testWidgets('Ask AI opens the same composer and cancellation leaves no map at ${size.width}', (tester) async {
      await blankMap(tester, size, ask: true);
      expect(find.text('New mind map'), findsOneWidget);
      expect(chat, findsOneWidget);
      await tester.enterText(chat, 'Circulation');
      await tester.tap(find.byTooltip('Cancel map request'));
      await settle(tester);
      expect(core.listEmbeds(), isEmpty);
      expect(tester.widget<TextField>(chat).controller!.text, 'Circulation');
    });

    testWidgets('Blank map and touch branch controls at ${size.width}', (tester) async {
      await blankMap(tester, size);
      await tester.enterText(editor, 'Circulation');
      final add = find.byTooltip('Add child');
      expect(add.hitTestable(), findsOneWidget);
      await tester.tap(add);
      await settle(tester);
      await tester.enterText(editor, 'Valves');
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await settle(tester);
      expect(editor, findsNothing);
      final frame = RustEngine().frame(size.width, size.height, 0);
      final map = core.mindMap(id: core.listEmbeds().single.id, revision: frame.assistantRevision!)!;
      expect(map.topics, hasLength(2));
      final root = map.topics.singleWhere((topic) => topic.id == map.root);
      expect(root.heading, 'Circulation');
      expect(map.topics.singleWhere((topic) => topic.id == root.children.single).heading, 'Valves');
      final before = tester.getRect(topic);
      await openTopicMenu(tester);
      final layout = find.text('Both sides');
      await tester.ensureVisible(layout);
      await settle(tester);
      expect(layout.hitTestable(), findsOneWidget);
      expect(tester.getRect(topic), before);
      await tester.tap(layout);
      await settle(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await settle(tester);
      expect(tester.widget<TextField>(editor).controller!.text, 'Valves');
    });
  }

  testWidgets('Move a branch into open paper and keep its heading and offset', (tester) async {
    await blankMap(tester, const Size(1440, 900));
    await tester.enterText(editor, 'Circulation');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await settle(tester);
    await tester.enterText(editor, 'Valves');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    final before = tester.getRect(topic);
    const delta = Offset(-30, 151);
    await tester.dragFrom(before.centerLeft + const Offset(2, 0), delta);
    await settle(tester);
    expect((tester.getRect(topic).center - before.center - delta).distance, lessThan(1));
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, 'Valves');
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.delete);
    await settle(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.f2);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, 'Circulation');
  });
}
