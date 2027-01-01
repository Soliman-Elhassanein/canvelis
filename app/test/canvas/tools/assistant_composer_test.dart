import 'dart:async';
import 'dart:ui' as ui;

import 'package:canvelis/ai/chat_skills.dart';
import 'package:canvelis/screens/skills_menu.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/main.dart' show CanvasScreen, SpikeApp;
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/floating_embeds.dart' show settings;
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

void main() {
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
    await (FontLoader('InstrumentSerif')..addFont(rootBundle.load('assets/fonts/InstrumentSerif-Regular.ttf'))).load();
  });

  final draft = find.byKey(const ValueKey('assistant-draft'));
  final pick = find.byKey(const ValueKey('assistant-pick'));
  final review = find.byKey(const ValueKey('assistant-context'));
  final surface = find.byType(AssistantPickSurface);

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await frames(tester);
  }

  Future<void> start(WidgetTester tester, double width) async {
    await openCanvas(tester, size: Size(width, 800), settings: settings);
    await tap(tester, find.byTooltip('Assistant'));
    await tester.enterText(draft, 'Check these');
    await frames(tester);
    expect(pick.hitTestable(), findsOneWidget);
    expect(find.byTooltip('Attach images').hitTestable(), findsOneWidget);
  }

  testWidgets('stale and interrupted PDF checks never insert a chip', (tester) async {
    await start(tester, 820);
    await tap(tester, pick);
    final request = tester.widget<AssistantPickSurface>(surface).request;
    request.pdfText!('sample.pdf · p. 1 · text', 'words', () async => false);
    await frames(tester);
    expect(find.byType(InputChip), findsNothing);
    final pending = Completer<bool>();
    request.pdfText!('sample.pdf · p. 1 · text', 'words', () => pending.future);
    await tap(tester, pick);
    await tap(tester, pick);
    pending.complete(true);
    await frames(tester);
    expect(find.byType(InputChip), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
  });

  testWidgets('PDF checks respect the current turn, attachment, route and open conversation', (tester) async {
    await start(tester, 820);
    final panel = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
    final label = 'same.pdf · p. 1 · text';
    var pending = Completer<bool>();
    Future<void> add() async {
      await tap(tester, pick);
      final request = tester.widget<AssistantPickSurface>(surface).request;
      var adding = true;
      request.pdfText!(label, 'first', () => adding ? Future.value(true) : pending.future);
      await frames(tester);
      adding = false;
      await tap(tester, pick);
    }

    await add();
    final removed = panel.validatePdf(() => true);
    tester.widget<InputChip>(find.byType(InputChip)).onDeleted!();
    await frames(tester);
    await add();
    pending.complete(true);
    expect(await removed, isFalse);
    expect(await panel.validatePdf(() => true), isTrue);
    await tap(tester, pick);
    final request = tester.widget<AssistantPickSurface>(surface).request;
    request.pdfText!(label, 'second', () async => true);
    await frames(tester);
    await tap(tester, pick);
    expect(find.byType(InputChip), findsOneWidget);
    expect(await panel.validatePdf(() => true), isTrue);
    pending = Completer<bool>();
    var active = true;
    final stopped = panel.validatePdf(() => active);
    active = false;
    pending.complete(true);
    expect(await stopped, isFalse);
    pending = Completer<bool>();
    final hidden = panel.validatePdf(() => true);
    await tap(tester, find.byTooltip('Minimize assistant'));
    await tap(tester, find.byTooltip('Assistant'));
    pending.complete(true);
    expect(await hidden, isFalse);
    pending = Completer<bool>();
    final covered = panel.validatePdf(() => true);
    await tap(tester, review);
    await tap(tester, find.text('Close'));
    pending.complete(true);
    expect(await covered, isFalse);
    pending = Completer<bool>();
    final stale = panel.validatePdf(() => true);
    pending.complete(false);
    expect(await stale, isFalse);
    await frames(tester);
    expect(find.textContaining('Remove or reselect the linked PDF text. You can keep any snapshots.'), findsOneWidget);
    expect(find.text(label), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
  });

  testWidgets('conversation keeps the user skill across minimize and replaces it on library reload', (tester) async {
    await start(tester, 375);
    final skills = find.byTooltip('Skills');
    await tap(tester, pick);
    await tap(tester, skills);
    expect(surface, findsNothing);
    expect(find.text('New skill'), findsOneWidget);
    expect(find.text('Quiz me'), findsNothing);
    await key(tester, LogicalKeyboardKey.escape);
    final owner = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    expect(owner.items, isEmpty);
    expect(await owner.save('Explain', 'In two lines'), SkillWrite.unconfirmed);
    await tap(tester, skills);
    await tap(tester, find.text('Explain'));
    await tap(tester, find.byTooltip('Minimize assistant'));
    await tap(tester, find.byTooltip('Assistant'));
    expect(tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills.instructions, 'In two lines');
    expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
    Future<void> reload(ChatSkillLibrary library) async {
      await tester.pumpWidget(
        MaterialApp(
          key: const ValueKey('device-session'),
          home: CanvasScreen(settings: settings, skills: library),
        ),
      );
      await frames(tester);
    }

    await reload(ChatSkillLibrary(initial: {'First': 'Old'}));
    await tap(tester, find.byTooltip('Assistant'));
    await tap(tester, skills);
    await tap(tester, find.text('First'));
    await reload(ChatSkillLibrary(initial: {'First': 'New'}));
    final refreshed = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    expect(refreshed.items, {'First': 'New'});
    expect(refreshed.instructions, isNull);
  });

  testWidgets('touch panning the pin offscreen ends Pick and leaves the conversation intact', (tester) async {
    await start(tester, 1280);
    await tester.drag(find.text('Assistant'), const Offset(-100, 55));
    await frames(tester);
    await tap(tester, find.byTooltip('Pin to canvas'));
    await tap(tester, pick);
    final request = tester.widget<AssistantPickSurface>(surface).request;
    request.add(998, 'Prior notes');
    await frames(tester);
    final touch = await tester.startGesture(const Offset(110, 300), kind: ui.PointerDeviceKind.touch);
    await touch.moveTo(const Offset(1210, 300));
    await frames(tester);
    await touch.up();
    await frames(tester);
    expect(pick, findsNothing);
    expect(surface, findsNothing);
    request.add(999, 'Late');
    await tap(tester, find.byTooltip('Assistant'));
    expect(find.text('Prior notes'), findsOneWidget);
    expect(find.text('Late'), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
    await tap(tester, pick);
    expect(tester.widget<AssistantPickSurface>(surface).request.selected(), {998});
    await tap(tester, find.text('Done'));
  });

  testWidgets('pin projection protects crops and keeps session data out of the document', (tester) async {
    await start(tester, 1280);
    final owner = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    await owner.save('Private skill', 'Private instruction');
    owner.select('Private skill');
    await tester.drag(find.text('Assistant'), const Offset(-300, 55));
    await frames(tester);
    await tap(tester, pick);
    await press(tester, const Offset(170, 170), to: const Offset(240, 260));
    await settle(tester);
    AssistantPick current() => tester.widget<AssistantPickSurface>(surface).request;
    final old = current();
    old.add(998, 'Session reference');
    await tap(tester, find.byTooltip('Pin to canvas'));
    old.add(999, 'Late');
    await frames(tester);
    expect(surface, findsNothing);
    final panel = find.byKey(const ValueKey('assistant-frame'));
    final startRect = tester.getRect(panel);
    core.zoomAt(x: startRect.left, y: startRect.top, factor: .8);
    coreChanged(tester);
    await frames(tester);
    final rect = tester.getRect(panel);
    expect(rect.width, closeTo(startRect.width * .8, .01));
    await tap(tester, pick);
    expect(current().selected(), {998});
    await press(tester, rect.centerLeft - const Offset(80, 50), to: rect.centerRight + const Offset(80, 50));
    await settle(tester);
    expect(find.text('Handwriting · Crop 2'), findsNothing);
    expect(find.text('Choose an unobstructed area of visible handwriting.'), findsOneWidget);
    core.pan(dx: 5000, dy: 5000);
    coreChanged(tester);
    await frames(tester);
    expect(pick, findsNothing);
    await press(tester, const Offset(170, 170), to: const Offset(240, 260));
    await settle(tester);
    await tap(tester, find.byTooltip('Assistant'));
    expect(find.text('Handwriting · Crop 2'), findsNothing);
    expect(surface, findsNothing);
    expect(find.text('Handwriting · Crop 1'), findsOneWidget);
    expect(find.text('Session reference'), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
    expect(tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills.instructions, 'Private instruction');
    Future<List<int>> save() async => (await tester.runAsync(() => core.saveDocument(canvasId: List.filled(16, 1))))!;
    final bytes = await save();
    for (final marker in ['Private skill', 'Private instruction', 'Session reference', 'Check these']) {
      expect(String.fromCharCodes(bytes), isNot(contains(marker)));
    }
    await tester.enterText(draft, '');
    owner.clear();
    await tap(tester, find.byTooltip('Remove Session reference'));
    await tap(tester, find.byTooltip('Remove Handwriting · Crop 1'));
    expect(await save(), orderedEquals(bytes));
    await tap(tester, pick);
    final pending = current();
    final handle = tester.getSemantics(find.bySemanticsLabel('Resize assistant'));
    handle.owner!.performAction(handle.id, ui.SemanticsAction.increase);
    pending.add(999, 'Late');
    await frames(tester);
    expect(surface, findsNothing);
    expect(find.text('Late'), findsNothing);
    await tap(tester, pick);
    await tap(tester, find.byTooltip('Float on screen'));
    expect(surface, findsNothing);
  });

  testWidgets('moving and docking revoke pending crops and retain the conversation', (tester) async {
    await start(tester, 1280);
    final owner = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    await owner.save('Teach', 'Explain once');
    owner.select('Teach');
    await tap(tester, pick);
    await press(tester, const Offset(170, 170), to: const Offset(240, 260));
    await settle(tester);
    final dock = find.byTooltip('Dock assistant');
    for (final action in ['move', 'dock', 'resize', 'minimize']) {
      if (surface.evaluate().isEmpty) await tap(tester, pick);
      final old = tester.widget<AssistantPickSurface>(surface).request;
      final drag = await tester.startGesture(const Offset(170, 170), kind: ui.PointerDeviceKind.mouse);
      await drag.moveTo(const Offset(240, 260));
      await drag.up();
      await tester.pump();
      switch (action) {
        case 'move':
          await tester.drag(find.text('Assistant'), const Offset(-140, 72));
          await frames(tester);
          expect(dock.hitTestable(), findsOneWidget);
          await keep(tester, 'moved');
        case 'dock':
          await tap(tester, dock);
          expect(dock, findsNothing);
        case 'resize':
          await tester.drag(find.byKey(const ValueKey('assistant-resize')), const Offset(-50, -40));
        case 'minimize':
          await tap(tester, find.byTooltip('Minimize assistant'));
          await tap(tester, find.byTooltip('Assistant'));
      }
      await settle(tester);
      expect(surface, findsNothing);
      old.add(999, 'Late');
      await frames(tester);
      expect(find.text('Late'), findsNothing);
      expect(find.text('Handwriting · Crop 2'), findsNothing);
      expect(find.text('Handwriting · Crop 1'), findsOneWidget);
      expect(tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills.instructions, 'Explain once');
      expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
    }
  });

  testWidgets('Pick retains distinct same-name references and locates one without editing', (tester) async {
    await start(tester, 1280);
    final a = addText('First', at: const Offset(130, 180));
    final b = addText('Second', at: const Offset(130, 280));
    for (final id in [a, b]) {
      expect(core.renameEmbed(id: id, name: 'Pulse'), isTrue);
    }
    coreChanged(tester);
    await frames(tester);
    final before = core.debugSessionStats();
    await tap(tester, pick);
    AssistantPick current() => tester.widget<AssistantPickSurface>(surface).request;
    await press(tester, const Offset(145, 196));
    await press(tester, const Offset(145, 296));
    await press(tester, const Offset(145, 296));
    expect(current().selected(), {a, b});
    expect(find.text('Pulse · 1'), findsOneWidget);
    expect(find.text('Pulse · 2'), findsOneWidget);
    await tap(tester, find.text('Pulse · 2'));
    expect(surface, findsNothing);
    expect(find.text('Reference 2 of 2'), findsOneWidget);
    await tap(tester, find.text('Locate'));
    expect(current().selected(), {b});
    await key(tester, LogicalKeyboardKey.escape);
    expect(surface, findsNothing);
    await tap(tester, find.byTooltip('Remove Pulse · 1'));
    await tap(tester, pick);
    expect(current().selected(), {b});
    await tap(tester, find.text('Done'));
    expect(core.debugSessionStats().undoLen, before.undoLen);
    expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
  });

  testWidgets('Escape from the focused draft and keyboard Pick both end picking', (tester) async {
    await start(tester, 1280);
    await tap(tester, pick);
    tester.widget<TextField>(draft).focusNode!.requestFocus();
    await frames(tester);
    expect(surface, findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    expect(surface, findsNothing);
    Focus.of(tester.element(find.descendant(of: pick, matching: find.byIcon(Icons.highlight_alt)))).requestFocus();
    await frames(tester);
    await key(tester, LogicalKeyboardKey.enter);
    expect(surface, findsOneWidget);
    await key(tester, LogicalKeyboardKey.escape);
    expect(surface, findsNothing);
  });

  testWidgets('an instant route cover invalidates an outstanding PDF check', (tester) async {
    await start(tester, 1280);
    await tester.pumpWidget(const SpikeApp(key: ValueKey('direct')));
    await frames(tester);
    await tap(tester, find.byTooltip('Assistant'));
    await tap(tester, pick);
    final request = tester.widget<AssistantPickSurface>(surface).request;
    final pending = Completer<bool>();
    var adding = true;
    request.pdfText!('sample.pdf · p. 1 · text', 'words', () => adding ? Future.value(true) : pending.future);
    await frames(tester);
    adding = false;
    await tap(tester, pick);
    final panel = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
    final check = panel.validatePdf(() => true);
    final context = tester.element(draft);
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('Exit?')),
    );
    Navigator.pop(context);
    pending.complete(true);
    expect(await check, isFalse);
    await settle(tester);
    expect(find.byType(InputChip), findsOneWidget);
  });

  testWidgets('direct launch rejects a crop after an immediate dialog push and pop', (tester) async {
    await start(tester, 1280);
    await tester.pumpWidget(const SpikeApp(key: ValueKey('direct')));
    await frames(tester);
    await tap(tester, find.byTooltip('Assistant'));
    await tap(tester, pick);
    final old = tester.widget<AssistantPickSurface>(surface).request;
    final drag = await tester.startGesture(const Offset(170, 170), kind: ui.PointerDeviceKind.mouse);
    await drag.moveTo(const Offset(240, 260));
    await drag.up();
    await tester.pump();
    final context = tester.element(draft);
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('Exit?')),
    );
    Navigator.pop(context);
    await settle(tester);
    expect(find.text('Handwriting · Crop 1'), findsNothing);
    expect(surface, findsNothing);
    await tap(tester, pick);
    old.add(42, 'Stale');
    await frames(tester);
    expect(find.text('Stale'), findsNothing);
    expect(surface, findsOneWidget);
  });

  testWidgets('covering routes cancel pending captures even after dismissal', (tester) async {
    await start(tester, 1280);
    await tap(tester, pick);
    await press(tester, const Offset(108, 184), to: const Offset(210, 234));
    await settle(tester);
    final request = tester.widget<AssistantPickSurface>(surface).request;
    final drag = await tester.startGesture(const Offset(112, 174), kind: ui.PointerDeviceKind.mouse);
    await drag.moveTo(const Offset(232, 259));
    await drag.up();
    await tester.pump();
    final context = tester.element(draft);
    showDialog<void>(
      context: context,
      builder: (_) => const AlertDialog(title: Text('Exit?')),
    );
    await tester.pump();
    final covered = surface.evaluate().isNotEmpty;
    final accepted = CanvasScreen.pick(context, request);
    Navigator.pop(context);
    await settle(tester);
    expect(find.text('Handwriting · Crop 1'), findsOneWidget);
    expect(find.text('Handwriting · Crop 2'), findsNothing);
    request.add(999, 'Late');
    await frames(tester);
    expect(find.text('Late'), findsNothing);
    expect(covered, isFalse);
    expect(accepted, isFalse);
    expect(surface, findsNothing);
    await tap(tester, pick);
    expect(surface, findsOneWidget);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('review crop, minimize and resize without losing context at $width', (tester) async {
      await start(tester, width);
      await press(tester, const Offset(150, 192), to: const Offset(200, 230), kind: ui.PointerDeviceKind.stylus);
      expect(core.debugSessionStats().strokeCount, BigInt.one);
      await tap(tester, pick);
      expect(surface, findsOneWidget);
      await press(tester, const Offset(105, 160), to: const Offset(246, 277));
      await settle(tester);
      const name = 'Handwriting · Crop 1';
      expect(find.text(name), findsOneWidget);
      await keep(tester, 'composer-$width');
      expect(find.byTooltip('Minimize assistant'), findsNothing);
      await tap(tester, find.byKey(const ValueKey('embed-pill-assistant')));
      await tap(tester, find.byTooltip('Minimize assistant'));
      expect(surface, findsNothing);
      await tap(tester, find.byTooltip('Assistant'));
      await tap(tester, find.text(name));
      await tap(tester, find.text('View full context (1)'));
      final dialog = find.byType(AlertDialog);
      expect(find.descendant(of: dialog, matching: find.text('Check these')), findsOneWidget);
      expect(find.descendant(of: dialog, matching: find.byType(Image)), findsOneWidget);
      await tap(tester, find.text('Close'));
      await tap(tester, find.byTooltip('Remove $name'));
      await tap(tester, pick);
      await press(tester, const Offset(105, 160), to: const Offset(246, 277));
      await settle(tester);
      expect(find.text('Handwriting · Crop 2'), findsOneWidget);
      await tester.drag(find.byKey(const ValueKey('assistant-resize')), const Offset(-350, -500));
      await frames(tester);
      expect(surface, findsNothing);
      expect(review.hitTestable(), findsOneWidget);
      await tap(tester, review);
      expect(find.text('Handwriting · Crop 2'), findsWidgets);
      await tap(tester, find.text('Close'));
      await keep(tester, "after-$width");
      await press(tester, const Offset(214, 378), to: const Offset(244, 405), kind: ui.PointerDeviceKind.stylus);
      expect(core.debugSessionStats().strokeCount, BigInt.two);
      expect(tester.widget<TextField>(draft).controller!.text, 'Check these');
    });
  }
}
