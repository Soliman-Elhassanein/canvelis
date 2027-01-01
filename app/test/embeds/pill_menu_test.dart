import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pills.dart';

class _Pill {
  _Pill({required this.actions, this.kind = EmbedKind.mindMap, this.name = 'Plan', this.minimize, this.pinned, this.tools, this.width = 800});

  List<PillAction> actions;
  final EmbedKind kind;
  String name;
  final VoidCallback? minimize;
  bool? pinned;
  final Widget? tools;
  final double width;
  int pins = 0;
  int dismissed = 0;
  late StateSetter _set;

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
      body: StatefulBuilder(builder: (context, set) {
        _set = set;
        return EmbedPill(
          id: 1, title: EmbedTitle(name: name, onRename: (_) {}), kind: kind,
          rect: const Rect.fromLTWH(60, 200, 180, 20), area: Rect.fromLTWH(0, 0, width, 600),
          open: true, toggle: () => dismissed++, drag: (child) => child, minimize: minimize, tools: tools,
          pin: switch (pinned) {
            null => null,
            final pinned => (pinned: pinned, press: () => pins++),
          },
          actions: (_) => actions,
        );
      }),
    )));
    await openSettings(tester, 1);
  }

  void rename(String next) => _set(() => name = next);

  void change(List<PillAction> next, {bool? pinned}) => _set(() {
    actions = next;
    this.pinned = pinned;
  });
}

class _Tool extends StatefulWidget {
  const _Tool();

  @override
  State<_Tool> createState() => _ToolState();
}

class _ToolState extends State<_Tool> {
  int presses = 0;

  @override
  Widget build(BuildContext context) => PillTools.of(context)!.extra
      ? MenuItemButton(closeOnActivate: false, onPressed: () => setState(() => presses++), child: Text('Tool $presses'))
      : const SizedBox.shrink();
}

void main() {
  final pressed = <String>[];
  PillAction action(IconData icon, String label, [String? name]) => (icon, label, () => pressed.add(name ?? label));
  setUp(pressed.clear);

  Future<void> pressAcross(WidgetTester tester, String label, VoidCallback update) async {
    final finger = await tester.startGesture(tester.getCenter(find.text(label)));
    await tester.pump();
    update();
    await settlePill(tester);
    await finger.up();
    await settlePill(tester);
  }

  testWidgets('a held action keeps its press when renamed and moved, and drops it when removed', (tester) async {
    final pill = _Pill(actions: [action(Icons.content_cut, 'Cut'), action(Icons.content_copy, 'Copy')]);
    await pill.open(tester);
    await pressAcross(tester, 'Cut', () => pill.change([
      action(Icons.content_copy, 'Kopieren', 'Copy'), action(Icons.content_cut, 'Ausschneiden', 'Cut'),
    ]));
    expect(pressed, ['Cut']);

    await openSettings(tester, 1);
    await pressAcross(tester, 'Kopieren', () => pill.change([action(Icons.content_cut, 'Cut')]));
    expect(pressed, ['Cut']);
  });

  testWidgets('equal labels and equal icons still press their own action', (tester) async {
    final pill = _Pill(actions: [
      action(Icons.content_cut, 'Same', 'cut'), action(Icons.content_copy, 'Same', 'copy'),
      action(Icons.article_outlined, 'One'), action(Icons.article_outlined, 'Two'), action(Icons.article_outlined, 'Three'),
    ]);
    await pill.open(tester);
    await tester.tap(find.text('Same').last);
    await settlePill(tester);
    await openSettings(tester, 1);
    await tester.tap(find.text('Two'));
    await settlePill(tester);
    expect(pressed, ['copy', 'Two']);
    await openSettings(tester, 1);
    await pressAcross(tester, 'One', () => pill.change(
        [action(Icons.article_outlined, 'Two'), action(Icons.article_outlined, 'Three')]));
    expect(pressed, ['copy', 'Two']);
  });

  testWidgets('a held pin press survives its label and icon changing', (tester) async {
    final pill = _Pill(kind: EmbedKind.visual, pinned: true, width: 240, tools: const _Tool(),
        actions: [action(Icons.library_add, 'Clone')]);
    await pill.open(tester);
    await pressAcross(tester, 'Float on screen', () => pill.change(
        [action(Icons.library_add, 'Clone'), action(Icons.article_outlined, 'New')], pinned: false));
    expect(pill.pins, 1);
    expect(pressed, isEmpty);
  });

  testWidgets('tools in an open menu keep their state, and the menu is part of the pill', (tester) async {
    final pill = _Pill(kind: EmbedKind.visual, tools: const _Tool(), actions: [action(Icons.library_add, 'Clone')]);
    await pill.open(tester);
    await tester.tap(find.text('Tool 0'));
    await settlePill(tester);
    pill.change([action(Icons.article_outlined, 'New'), action(Icons.library_add, 'Clone'), action(Icons.content_cut, 'Cut')]);
    await settlePill(tester);
    expect(find.text('Cut'), findsOneWidget);
    expect(find.text('Tool 1'), findsOneWidget);
    expect(pill.dismissed, 0);
  });

  testWidgets('a map shows and speaks no pin or minimize, and an open menu follows its heading', (tester) async {
    final heading = 'Plan ' * 2000;
    final semantics = tester.ensureSemantics();
    final pill = _Pill(name: heading, actions: [action(Icons.library_add, 'Clone'), action(Icons.delete_outline, 'Delete')]);
    await pill.open(tester);
    expect(tester.takeException(), isNull);
    expect(tester.widgetList<MenuItemButton>(find.byType(MenuItemButton)).map((item) => (item.child as Text).data), ['Clone', 'Delete']);
    expect(find.bySemanticsLabel('Clone $heading'), findsOneWidget);
    for (final item in ['Clone', 'Delete']) {
      expect(tester.getSize(find.widgetWithText(MenuItemButton, item)).width, 200);
    }
    for (final missing in ['Minimize to Embeds', 'Pin to canvas', 'Float on screen']) {
      expect(find.byTooltip(missing), findsNothing);
      expect(find.bySemanticsLabel(missing), findsNothing);
    }
    pill.rename('Trip');
    await settlePill(tester);
    expect(find.bySemanticsLabel('Clone Trip'), findsOneWidget);
    expect(find.bySemanticsLabel('Delete Trip'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('minimize closes the menu and runs once', (tester) async {
    final pill = _Pill(kind: EmbedKind.text, actions: [action(Icons.delete_outline, 'Delete')], minimize: () => pressed.add('minimize'));
    await pill.open(tester);
    final more = tester.element(find.widgetWithIcon(IconButton, Icons.more_horiz));
    await tester.tap(find.byTooltip('Minimize to Embeds'));
    await settlePill(tester);
    expect(tester.element(find.widgetWithIcon(IconButton, Icons.more_horiz)), same(more));
    expect(find.byType(MenuItemButton), findsNothing);
    expect(pressed, ['minimize']);
  });
}
