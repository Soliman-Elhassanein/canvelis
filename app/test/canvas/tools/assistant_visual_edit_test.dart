import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/screens/assistant_chat.dart' show VisualEditRequest;
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/skills_menu.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/floating_embeds.dart' show settings;
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

class _Page extends SealedPage {
  _Page(super.code);

  @override
  void resize(int width, int height, double scale) {}
}

String _fixture(String name) => File('test/fixtures/visual/edit/$name').readAsStringSync();

void main() {
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  final pick = find.byKey(const ValueKey('assistant-pick'));
  final edit = find.byKey(const ValueKey('assistant-edit'));

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.ensureVisible(target);
    await tester.pump();
    await tester.tap(target);
    await frames(tester);
  }

  Future<void> open(WidgetTester tester) async {
    await openCanvas(tester, size: const Size(1280, 800), settings: settings, startVisual: _Page.new);
    await tap(tester, find.byTooltip('Assistant'));
  }

  int addVisual(String fixture, String name, List<double> rect) {
    final id = core.addVisualDraft(rect: rect);
    expect(core.setVisualCode(id: id, code: fixture), isTrue);
    expect(core.renameEmbed(id: id, name: name), isTrue);
    return id;
  }

  Future<void> pickAt(WidgetTester tester, Offset center) async {
    await tap(tester, pick);
    await press(tester, center);
    await key(tester, LogicalKeyboardKey.escape);
  }

  VisualEditRequest authorize(WidgetTester tester, int id, String name) =>
      tester.widget<AssistantPanel>(find.byType(AssistantPanel)).editTarget!(id, name)!;

  testWidgets('one Visual edit applies a single version and one Undo restores it', (tester) async {
    await open(tester);
    final source = _fixture('slider.html');
    const span = 'max="120"';
    final id = addVisual(source, 'Heart rate', const [340.0, 220.0, 360.0, 240.0]);
    coreChanged(tester);
    await frames(tester);
    await pickAt(tester, const Offset(520, 340));
    expect(find.byTooltip('Remove Heart rate'), findsOneWidget);
    expect(edit, findsOneWidget);
    final before = core.visual(id: id)!;
    final target = authorize(tester, id, 'Heart rate');
    final tx = target.transaction;
    expect(tx.manifest, hasLength(1));
    final token = tx.manifest.single['id']!;
    void invoke(String name, Map<String, Object> args) => tx.invoke(name, jsonEncode({'id': token, ...args}));
    invoke('read_reference', {'start': source.indexOf(span), 'length': span.length});
    invoke('propose_visual', {
      'changes': [
        {'before': span, 'after': 'max="180"'},
      ],
    });
    final proposal = tx.proposal!;
    final history = core.debugSessionStats().undoLen;
    expect(await target.apply(proposal), isTrue);
    await frames(tester);
    final applied = core.visual(id: id)!;
    expect(applied.$1, source.replaceFirst(span, 'max="180"'));
    expect(applied.$3, before.$3 + 1);
    expect(find.text('Someone else wrote this visual.'), findsNothing);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox).first).windows;
    expect(windows.asking, isFalse);
    expect(windows.page, isA<_Page>());
    expect(core.debugSessionStats().undoLen, history + BigInt.one);
    core.undo();
    expect(core.visual(id: id), before);
    expect(core.listEmbeds().map((item) => item.id), contains(id));
  });

  testWidgets('the Edit control demands exactly one Visual reference', (tester) async {
    await open(tester);
    addVisual(_fixture('slider.html'), 'Heart rate', const [340.0, 220.0, 360.0, 240.0]);
    addVisual(_fixture('volume.html'), 'Volume control', const [340.0, 480.0, 360.0, 240.0]);
    coreChanged(tester);
    await frames(tester);
    await pickAt(tester, const Offset(520, 340));
    expect(edit, findsOneWidget);
    await pickAt(tester, const Offset(520, 600));
    expect(edit, findsNothing);
    await tap(tester, find.byTooltip('Remove Volume control'));
    expect(edit, findsOneWidget);
  });

  testWidgets('a text reference never offers an edit', (tester) async {
    await open(tester);
    addText('Heart rate notes', at: const Offset(130, 180));
    coreChanged(tester);
    await frames(tester);
    await pickAt(tester, const Offset(160, 196));
    expect(find.byType(InputChip), findsWidgets);
    expect(edit, findsNothing);
  });

  testWidgets('Change it focuses one target and Retry never becomes Ask', (tester) async {
    await open(tester);
    final id = addVisual(_fixture('volume.html'), 'Volume control', const [340.0, 220.0, 360.0, 240.0]);
    coreChanged(tester);
    await frames(tester);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox).first).windows;
    windows.change!(id, 'Volume control');
    await frames(tester);
    expect(windows.prompt, isNull);
    final label = find.text('Editing Volume control');
    expect(label, findsOneWidget);
    final panel = tester.state<AssistantPanelState>(find.byType(AssistantPanel));
    final photo = File('test/fixtures/embeds/intake/corners.png').readAsBytesSync();
    unawaited(panel.dropImages(Offset.zero, () async => [ImageBytes(photo)]));
    await pumpUntilFound(tester, find.text('Image 1'));
    await tap(tester, pick);
    expect(find.byTooltip('Cancel picking'), findsNothing);
    expect(label, findsOneWidget);
    final draft = find.byKey(const ValueKey('assistant-draft'));
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        if (call.method == 'read') reads++;
        return null;
      },
    );
    await tester.enterText(draft, 'Raise the volume');
    await frames(tester);
    await tap(tester, find.byTooltip('Send'));
    expect(reads, 1);
    expect(find.text('Image 1'), findsOneWidget);
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(label, findsOneWidget);
    await tap(tester, find.byTooltip('Retry'));
    expect(reads, 2);
    expect(label, findsOneWidget);
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Raise the volume');
    await tap(tester, find.byTooltip('Stop editing Volume control'));
    expect(find.byTooltip('Retry'), findsNothing);
    expect(find.byTooltip('Remove Volume control'), findsOneWidget);
  });

  testWidgets('changing a skill keeps the authorized edit and its retry', (tester) async {
    await open(tester);
    final id = addVisual(_fixture('volume.html'), 'Volume control', const [340.0, 220.0, 360.0, 240.0]);
    coreChanged(tester);
    await frames(tester);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox).first).windows;
    windows.change!(id, 'Volume control');
    await frames(tester);
    final label = find.text('Editing Volume control');
    expect(label, findsOneWidget);
    final draft = find.byKey(const ValueKey('assistant-draft'));
    await tester.enterText(draft, 'Raise the volume');
    await frames(tester);
    final skills = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    await skills.save('Explain', 'One line');
    await skills.save('Other', 'Different');
    await tap(tester, find.byTooltip('Skills'));
    await tap(tester, find.text('Explain'));
    expect(label, findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Raise the volume');
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        if (call.method == 'read') reads++;
        return null;
      },
    );
    await tap(tester, find.byTooltip('Send'));
    expect(reads, 1);
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(label, findsOneWidget);
    await tap(tester, find.byTooltip('Skills'));
    await tap(tester, find.text('Other'));
    expect(label, findsOneWidget);
    expect(find.byTooltip('Retry'), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Raise the volume');
  });

  testWidgets('the editing chip cancels the authorization and keeps the Visual unchanged', (tester) async {
    await open(tester);
    final source = _fixture('volume.html');
    const span = 'value="35"';
    final id = addVisual(source, 'Volume control', const [340.0, 220.0, 360.0, 240.0]);
    coreChanged(tester);
    await frames(tester);
    await pickAt(tester, const Offset(520, 340));
    await tap(tester, edit);
    expect(find.text('Editing Volume control'), findsOneWidget);
    expect(find.byTooltip('Stop editing Volume control'), findsOneWidget);
    expect(find.byTooltip('Edit this Visual'), findsNothing);
    final before = core.visual(id: id)!;
    final target = authorize(tester, id, 'Volume control');
    final tx = target.transaction;
    final token = tx.manifest.single['id']!;
    tx.invoke('read_reference', jsonEncode({'id': token, 'start': source.indexOf(span), 'length': span.length}));
    tx.invoke('propose_visual', jsonEncode({
      'id': token,
      'changes': [
        {'before': span, 'after': 'value="50"'},
      ],
    }));
    final proposal = tx.proposal!;
    target.cancel();
    expect(tx.valid, isFalse);
    expect(await target.apply(proposal), isFalse);
    expect(core.visual(id: id), before);
    await tap(tester, find.byTooltip('Stop editing Volume control'));
    expect(find.text('Editing Volume control'), findsNothing);
    expect(find.byTooltip('Edit this Visual'), findsOneWidget);
  });

  testWidgets('a Visual changed before Apply refuses the proposal and adds no version', (tester) async {
    await open(tester);
    final source = _fixture('slider.html');
    const span = 'max="120"';
    final id = addVisual(source, 'Heart rate', const [340.0, 220.0, 360.0, 240.0]);
    coreChanged(tester);
    await frames(tester);
    await pickAt(tester, const Offset(520, 340));
    final before = core.visual(id: id)!;
    final target = authorize(tester, id, 'Heart rate');
    final tx = target.transaction;
    final token = tx.manifest.single['id']!;
    tx.invoke('read_reference', jsonEncode({'id': token, 'start': source.indexOf(span), 'length': span.length}));
    tx.invoke('propose_visual', jsonEncode({
      'id': token,
      'changes': [
        {'before': span, 'after': 'max="180"'},
      ],
    }));
    final proposal = tx.proposal!;
    final stale = source.replaceFirst(span, 'max="99"');
    expect(core.setVisualCode(id: id, code: stale), isTrue);
    expect(await target.apply(proposal), isFalse);
    final refused = core.visual(id: id)!;
    expect(refused.$1, stale);
    expect(refused.$3, before.$3);
    core.undo();
    expect(core.visual(id: id)!.$1, source);
  });
}
