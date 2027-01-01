import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/autosave.dart';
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
import '../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final editor = find.byKey(const ValueKey('map-editor'));
  final topic = find.byKey(const ValueKey('map-topic'));

  Future<void> blank(
    WidgetTester tester,
    Size size, {
    bool paged = false,
    bool ask = false,
    bool openAssistant = false,
    Autosave? autosave,
    VoidCallback? onBack,
    DeviceSettings? settings,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    if (paged) {
      core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
      core.addPage(afterActive: true);
    } else {
      core.loadScene(seed: BigInt.zero, strokes: 0);
    }
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
    await tester.pumpWidget(
      MaterialApp(
        home: CanvasScreen(
          inkLayer: false,
          autosave: autosave,
          onBack: onBack,
          settings: settings ?? const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}),
        ),
      ),
    );
    await settle(tester);
    if (openAssistant) {
      await tester.tap(find.byTooltip('Assistant'));
      await settle(tester);
      expect(find.byKey(const ValueKey('assistant-draft')), findsOneWidget);
    }
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pumpAndSettle();
    if (openAssistant) expect(find.text('Add mind map').hitTestable(), findsOneWidget);
    await tester.tap(find.text('Add mind map'));
    await tester.pump();
    if (ask) {
      final choice = find.byKey(const ValueKey('map-ask'));
      await tester.ensureVisible(choice);
      await tester.pump();
      await tester.tap(choice);
      await settle(tester);
      return;
    }
    final start = find.text('Start with a blank map');
    await tester.ensureVisible(start);
    await tester.pump();
    await tester.tap(start);
    await settle(tester);
    expect(tester.widget<TextField>(editor).focusNode!.hasFocus, isTrue);
    expect(core.listEmbeds().where((e) => e.kind == core.EmbedKind.mindMap), hasLength(1));
  }

  final chat = find.byKey(const ValueKey('assistant-draft'));
  final pick = find.byKey(const ValueKey('assistant-pick'));

  testWidgets('topic Ask AI keeps the chosen branch and opens no duplicate composer', (tester) async {
    await blank(tester, const Size(1440, 900));
    await tester.enterText(editor, 'Circulation');
    await tester.tap(find.byTooltip('Add child'));
    await settle(tester);
    await tester.enterText(editor, 'Valves');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.tap(find.byTooltip('Ask AI'));
    await settle(tester);
    expect(find.textContaining('Branch · Valves · Circulation #'), findsOneWidget);
    expect(chat, findsOneWidget);
    expect(core.listEmbeds(), hasLength(1));
  });

  testWidgets('Ask AI after topic autosave opens the saved branch', (tester) async {
    final autosave = Autosave(MemoryStore());
    await blank(tester, const Size(1440, 900), autosave: autosave);
    await tester.enterText(editor, 'Heart');
    await autosave.saveNow();
    await tester.tap(find.byTooltip('Ask AI'));
    await settle(tester);
    expect(find.text('Finish editing this topic first.'), findsNothing);
    expect(find.textContaining('Map · Heart #'), findsOneWidget);
    expect(editor, findsNothing);
    await autosave.flush();
  });

  testWidgets('a phone keeps the whole map name and its drag beside the placement controls', (tester) async {
    await blank(tester, const Size(375, 812), ask: true);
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
    await blank(tester, const Size(232, 720), ask: true, settings: const DeviceSettings(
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
      await blank(tester, const Size(1440, 900), autosave: autosave);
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
    await blank(tester, const Size(820, 1100), autosave: autosave);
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
    await blank(tester, const Size(1440, 900), autosave: autosave);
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
    await blank(tester, const Size(1440, 900), autosave: autosave, onBack: () => left = true);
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
    await blank(tester, const Size(820, 1100), autosave: autosave);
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
    await blank(tester, const Size(820, 1100), autosave: old, onBack: () => left = true);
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
    await blank(tester, const Size(820, 1100), autosave: autosave);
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
    await blank(tester, const Size(1440, 900), autosave: autosave, onBack: () => left = true);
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
    await blank(tester, const Size(820, 1100));
    await tester.enterText(editor, 'Heart');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await settle(tester);
    expect(tester.widget<TextField>(editor).controller!.text, 'Heart\n');
    expect(find.byTooltip('Delete branch'), findsNothing);
  });

  testWidgets('Rename saves a note and stylus Text can reopen the heading', (tester) async {
    await blank(tester, const Size(1440, 900));
    await tester.enterText(editor, 'Heart');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.tapAt(tester.getRect(topic).bottomCenter - const Offset(0, 15));
    await settle(tester);
    await tester.enterText(editor, 'Valve');
    await tester.tap(find.byTooltip('Rename topic'));
    await settle(tester);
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
    await blank(tester, const Size(1440, 900));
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
    await blank(tester, const Size(1440, 900), paged: true);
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
    await blank(tester, const Size(820, 1100));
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
      await blank(tester, size, ask: true, openAssistant: true);
      expect(find.text('New mind map'), findsOneWidget);
      expect(chat, findsOneWidget);
      expect(core.listEmbeds(), isEmpty);
    });

    testWidgets('Ask AI opens the same composer and cancellation leaves no map at ${size.width}', (tester) async {
      await blank(tester, size, ask: true);
      expect(find.text('New mind map'), findsOneWidget);
      expect(chat, findsOneWidget);
      await tester.enterText(chat, 'Circulation');
      await tester.tap(find.byTooltip('Cancel map request'));
      await settle(tester);
      expect(core.listEmbeds(), isEmpty);
      expect(tester.widget<TextField>(chat).controller!.text, 'Circulation');
    });

    testWidgets('Blank map and touch branch controls at ${size.width}', (tester) async {
      await blank(tester, size);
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
      final layout = find.byTooltip('Map layout');
      await tester.ensureVisible(layout);
      await settle(tester);
      expect(layout.hitTestable(), findsOneWidget);
      expect(tester.getRect(topic), before);
      await tester.sendKeyEvent(LogicalKeyboardKey.f2);
      await settle(tester);
      expect(tester.widget<TextField>(editor).controller!.text, 'Valves');
    });
  }

  testWidgets('Move a branch into open paper and keep its heading and offset', (tester) async {
    await blank(tester, const Size(1440, 900));
    await tester.enterText(editor, 'Circulation');
    await tester.sendKeyEvent(LogicalKeyboardKey.tab);
    await settle(tester);
    await tester.enterText(editor, 'Valves');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    final before = tester.getRect(topic);
    const delta = Offset(-30, 151);
    await tester.dragFrom(before.centerRight - const Offset(2, 0), delta);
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
