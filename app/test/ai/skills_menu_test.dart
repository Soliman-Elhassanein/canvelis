import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' show SemanticsAction;

import 'package:canvelis/ai/chat_skills.dart';
import 'package:canvelis/screens/skills_menu.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  Future<void> open(WidgetTester tester, ChatSkills skills, Size size) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(
      MaterialApp(
        theme: CanvelisTheme.light(),
        home: Scaffold(
          body: Align(
            alignment: Alignment.bottomRight,
            child: SizedBox(
              width: 340,
              child: Row(
                children: [
                  Flexible(child: SkillsMenu(skills: skills)),
                  const Expanded(
                    child: TextField(decoration: InputDecoration(hintText: 'Draft')),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await tester.pumpAndSettle();
  }

  final button = find.byTooltip('Skills');
  final name = find.widgetWithText(TextField, 'Name');
  final instructions = find.widgetWithText(TextField, 'Instructions');

  Future<void> create(WidgetTester tester, {bool submit = true}) async {
    await tap(tester, button);
    expect(find.text('Quiz me'), findsNothing);
    expect(find.text('Grill me'), findsNothing);
    await tap(tester, find.text('New skill'));
    for (final field in [name, instructions]) {
      expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    }
    await tester.enterText(name, 'One');
    await tester.enterText(instructions, 'First');
    if (submit) await tap(tester, find.text('Save'));
  }

  for (final size in [const Size(375, 812), const Size(820, 1180), const Size(1440, 900)]) {
    testWidgets('manage only user skills at ${size.width}', (tester) async {
      final skills = ChatSkills(ChatSkillLibrary(write: (_) async {}));
      await open(tester, skills, size);
      await create(tester);
      expect(skills.selected, isNull);
      await tap(tester, button);
      await tap(tester, find.text('One'));
      expect(skills.instructions, 'First');
      await tap(tester, button);
      await tap(tester, find.byTooltip('Edit One'));
      expect(tester.widget<TextField>(instructions).controller!.text, 'First');
      await tester.enterText(name, 'Two');
      await tester.enterText(instructions, 'Second');
      await tap(tester, find.text('Save'));
      expect(skills.instructions, 'Second');
      await tap(tester, button);
      await tap(tester, find.text('Clear skill'));
      expect(skills.instructions, isNull);
      await tap(tester, button);
      await tap(tester, find.byTooltip('Edit Two'));
      await tap(tester, find.text('Delete'));
      expect(skills.items, isNotEmpty);
      await tap(tester, find.text('Delete'));
      expect(skills.items, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final size in [const Size(375, 812), const Size(820, 1180), const Size(1440, 900)]) {
    for (final count in [1, 30]) {
      for (final (place, at) in [('below', Alignment.center), ('above', Alignment.bottomLeft)]) {
        testWidgets('$count skills open $place the button at ${size.width}', (tester) async {
          tester.view.devicePixelRatio = 1;
          tester.view.physicalSize = size;
          addTearDown(tester.view.reset);
          final skills = ChatSkills(ChatSkillLibrary(initial: {for (var i = 0; i < count; i++) 'Skill $i': 'Body'}));
          await tester.pumpWidget(MaterialApp(
            theme: CanvelisTheme.light(),
            home: Scaffold(body: Align(alignment: at, child: SkillsMenu(skills: skills))),
          ));
          final anchor = tester.getRect(button);
          await tap(tester, button);
          final menu = tester.getRect(find.ancestor(of: find.text('New skill'), matching: find.byType(SingleChildScrollView)));
          if (place == 'below') {
            expect(menu.top, closeTo(anchor.bottom, .01));
          } else {
            expect(menu.bottom, closeTo(anchor.top, .01));
          }
          expect((Offset.zero & size).expandToInclude(menu), Offset.zero & size);
          expect(menu.left, closeTo(math.max(8, anchor.left), .01));
          await tap(tester, find.text('New skill'));
          expect(name, findsOneWidget);
        });
      }
    }
  }

  testWidgets('keyboard opens menu and typing stays in the editor', (tester) async {
    final skills = ChatSkills(ChatSkillLibrary(initial: {'One': 'First'}));
    await open(tester, skills, const Size(375, 812));
    Future<void> key(LogicalKeyboardKey key) async {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }

    await key(LogicalKeyboardKey.tab);
    await key(LogicalKeyboardKey.enter);
    await key(LogicalKeyboardKey.arrowDown);
    await key(LogicalKeyboardKey.enter);
    expect(name, findsOneWidget);
    await tester.enterText(name, 'one');
    await key(LogicalKeyboardKey.tab);
    expect(tester.testTextInput.isVisible, isTrue);
    tester.testTextInput.enterText('Body');
    await tester.pump();
    expect(tester.widget<TextField>(instructions).controller!.text, 'Body');
    await tap(tester, find.text('Save'));
    expect(find.text('Choose a different name.'), findsOneWidget);
    await key(LogicalKeyboardKey.escape);
    expect(name, findsNothing);
    expect(skills.items, {'One': 'First'});
    expect(tester.widget<EditableText>(find.byType(EditableText)).controller.text, isEmpty);
  });

  testWidgets('pending writes prevent dismissal and unconfirmed changes can retry', (tester) async {
    final pending = Completer<void>();
    var writes = 0;
    final skills = ChatSkills(
      ChatSkillLibrary(
        write: (_) async {
          if (++writes == 1) await pending.future;
        },
      ),
    );
    await open(tester, skills, const Size(375, 812));
    await create(tester);
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsOneWidget);
    pending.completeError(StateError('failed'));
    await tester.pumpAndSettle();
    expect(find.textContaining('Changes may be lost'), findsOneWidget);
    await tap(tester, find.text('Retry'));
    expect(writes, 2);
    expect(find.byType(AlertDialog), findsNothing);
  });

  testWidgets('empty fields, long names and an open phone keyboard fit', (tester) async {
    final long = 'Long name ' * 30;
    final skills = ChatSkills(ChatSkillLibrary(initial: {long: 'Body'}));
    skills.select(long);
    await open(tester, skills, const Size(375, 667));
    await tap(tester, button);
    await tap(tester, find.text('New skill'));
    tester.view.viewInsets = const FakeViewPadding(bottom: 320);
    await tester.pumpAndSettle();
    await tap(tester, find.text('Save'));
    expect(find.text('Enter a name and instructions.'), findsOneWidget);
    expect(tester.takeException(), isNull);
    await tap(tester, find.text('Cancel'));
    expect(skills.items, {long: 'Body'});
  });

  testWidgets('an already removed skill does not leave a stuck confirmation', (tester) async {
    final skills = ChatSkills(ChatSkillLibrary(initial: {'A': 'Body'}));
    await open(tester, skills, const Size(375, 812));
    await tap(tester, button);
    await tap(tester, find.byTooltip('Edit A'));
    await tap(tester, find.text('Delete'));
    await skills.delete('A');
    await tap(tester, find.text('Delete'));
    expect(find.text('This skill no longer exists.'), findsOneWidget);
  });

  testWidgets('Edit has its own semantic action and never selects the row', (tester) async {
    final skills = ChatSkills(ChatSkillLibrary(initial: {'One': 'Original'}));
    await open(tester, skills, const Size(375, 812));
    await tap(tester, button);
    final edit = tester.getSemantics(find.byTooltip('Edit One'));
    expect(edit.id, isNot(tester.getSemantics(find.text('One')).id));
    edit.owner!.performAction(edit.id, SemanticsAction.tap);
    await tester.pumpAndSettle();
    expect(find.text('Edit skill'), findsOneWidget);
    expect(skills.selected, isNull);
  });

  for (final action in ['select', 'edit', 'save', 'delete', 'retry', 'overwrite']) {
    testWidgets('reject stale $action even under the same name', (tester) async {
      var writes = 0;
      final library = ChatSkillLibrary(
        initial: {'One': 'First'},
        write: (_) async {
          if (++writes == 1 && action == 'retry') throw StateError('blocked');
        },
      );
      final skills = ChatSkills(library);
      final other = ChatSkills(library);
      await open(tester, skills, const Size(375, 812));
      await tap(tester, button);
      if (action != 'select' && action != 'edit') {
        await tap(tester, find.byTooltip('Edit One'));
        await tester.enterText(instructions, 'Pending');
        if (action == 'delete') await tap(tester, find.text('Delete'));
        if (action == 'retry') await tap(tester, find.text('Save'));
      }
      if (action == 'overwrite') {
        await other.save('One', 'New', replacing: 'One');
      } else {
        await other.delete('One');
        await other.save('One', 'New');
      }
      final before = writes;
      await tap(tester, switch (action) {
        'select' => find.text('One'),
        'edit' => find.byTooltip('Edit One'),
        'delete' => find.text('Delete'),
        'retry' => find.text('Retry'),
        _ => find.text('Save'),
      });
      expect(writes, before);
      expect(skills.items, {'One': 'New'});
      expect(skills.instructions, isNull);
      expect(find.text('Skills changed. Reopen Skills and try again.'), findsOneWidget);
    });
  }

  for (final editing in [false, true]) {
    testWidgets('replacing conversation rejects open action editing=$editing', (tester) async {
      final a = ChatSkills(ChatSkillLibrary(initial: {'One': 'First'}));
      final b = ChatSkills(ChatSkillLibrary(initial: {'One': 'Second'}));
      Widget app(ChatSkills skills) => MaterialApp(
        home: Scaffold(body: SkillsMenu(skills: skills)),
      );
      await tester.pumpWidget(app(a));
      await tap(tester, button);
      if (editing) {
        await tap(tester, find.byTooltip('Edit One'));
        await tester.enterText(instructions, 'Pending');
      }
      await tester.pumpWidget(app(b));
      await tap(tester, find.text(editing ? 'Save' : 'One'));
      expect(a.items, {'One': 'First'});
      expect(b.selected, isNull);
      expect(find.text('Skills changed. Reopen Skills and try again.'), findsOneWidget);
    });
  }
  testWidgets('device saves survive a fresh store', (tester) async {
    final root = (await tester.runAsync(() => Directory.systemTemp.createTemp('skills-ui-')))!;
    addTearDown(() => root.delete(recursive: true));
    final store = SettingsStore(directory: root.path);
    await tester.runAsync(store.load);
    await open(tester, ChatSkills(store.skills), const Size(375, 812));
    await create(tester, submit: false);
    final save = tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Save'));
    await tester.runAsync(() async {
      save.onPressed!();
      await store.pendingSaves;
      expect((await SettingsStore(directory: root.path).load()).chatSkills, {'One': 'First'});
    });
    await tester.pumpAndSettle();
    expect(find.byType(AlertDialog), findsNothing);
  });
}
