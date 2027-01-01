import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/kit/buttons.dart';
import 'package:canvelis/kit/dialog.dart';
import 'package:canvelis/kit/menus.dart';
import 'package:canvelis/kit/surfaces.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/canvas_dock.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, Tool;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

ThemeData themed(BrandTokens tokens) {
  final base = CanvelisTheme.light();
  return base.copyWith(extensions: [tokens], iconButtonTheme: IconButtonThemeData(style: base.iconButtonTheme.style!.copyWith(
    backgroundColor: WidgetStateProperty.resolveWith((states) => states.contains(WidgetState.selected) ? tokens.selected : null),
  )));
}

CanvasDock dock({bool canUndo = true, bool open = true, VoidCallback? undo, VoidCallback? more}) => CanvasDock(
  position: ToolPosition.bottom, selectedTool: Tool.draw, canUndo: canUndo, canRedo: false,
  onSelectTool: (_) {}, onUndo: undo ?? () {}, onRedo: () {}, pen: const (0xff202020, 3), highlighter: const (0xffffff00, 20),
  handSelected: false, handKeys: '', onSelectHand: () {}, moreOptionsOpen: open, onMoreOptions: more ?? () {},
);

Widget pill() => SizedBox(width: 600, height: 260, child: EmbedPill(
  id: 7, kind: EmbedKind.image, open: true, title: const EmbedTitle(name: 'Notes', onRename: null),
  rect: const Rect.fromLTWH(180, 90, 240, 160), area: const Rect.fromLTWH(0, 0, 600, 260),
  toggle: () {}, drag: (child) => child, pin: (pinned: true, press: () {}),
));

Widget app(Widget body, {ThemeData? theme}) =>
    MaterialApp(theme: theme ?? CanvelisTheme.light(), home: Scaffold(body: Center(child: body)));

Color? fill(WidgetTester tester, String tip) => tester.widget<Material>(find.descendant(
  of: find.ancestor(of: find.byTooltip(tip), matching: find.byType(KitIconAction)), matching: find.byType(Material),
).first).color;

void main() {
  testWidgets('the toolbar and an embed bar share one button and one theme token', (tester) async {
    final both = Column(mainAxisSize: MainAxisSize.min, children: [dock(), pill()]);
    await tester.pumpWidget(app(both));
    await tester.pumpAndSettle();
    expect(fill(tester, 'More options'), BrandTokens.light.selected);
    expect(fill(tester, 'Float on screen'), BrandTokens.light.selected);
    const changed = Color(0xff00ffcc);
    await tester.pumpWidget(app(both, theme: themed(BrandTokens.light.copyWith(selected: changed))));
    await tester.pumpAndSettle();
    expect(fill(tester, 'More options'), changed);
    expect(fill(tester, 'Float on screen'), changed);
  });

  for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch, PointerDeviceKind.stylus]) {
    testWidgets('a toolbar press by ${kind.name} acts once and a disabled one never acts', (tester) async {
      var undo = 0;
      await tester.pumpWidget(app(dock(undo: () => undo++)));
      await tester.tap(find.byTooltip('Undo'), kind: kind);
      await tester.tap(find.byTooltip('Redo'), kind: kind);
      await tester.pump();
      expect(undo, 1);
      final held = await tester.startGesture(tester.getCenter(find.byTooltip('Undo')), kind: kind);
      await tester.pump();
      await tester.pumpWidget(app(dock(canUndo: false, undo: () => undo++)));
      await held.up();
      await tester.pump();
      expect(undo, 1, reason: 'undo was disabled before the release');
    });
  }

  testWidgets('a held selection action never becomes another one', (tester) async {
    tester.view..physicalSize = const Size(800, 600)..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final calls = <String>[];
    Widget bar({required bool image, required bool rows}) => app(SelectionActionBar(
      count: 1, twoRows: rows, hasEmbed: image, onFloat: image ? () => calls.add('float') : null, onRename: image ? () => calls.add('rename') : null,
      onLayer: (_) => calls.add('layer'), onClone: () => calls.add('clone'), onCut: () => calls.add('cut'),
      onCopy: () => calls.add('copy'), onDelete: () => calls.add('delete'),
    ));
    for (final (rows, tip) in [
      for (final rows in [false, true])
        for (final tip in ['Float on screen', 'Rename', 'Clone (Ctrl+D)', 'Cut (Ctrl+X)']) (rows, tip),
    ]) {
      calls.clear();
      await tester.pumpWidget(bar(image: true, rows: rows));
      final held = await tester.startGesture(tester.getCenter(find.byTooltip(tip)));
      await tester.pump();
      await tester.pumpWidget(bar(image: false, rows: rows));
      await held.up();
      await tester.pump();
      expect(calls.where((call) => !tip.toLowerCase().startsWith(call)), isEmpty, reason: 'held $tip, two rows: $rows');
    }
  });

  testWidgets('labelled buttons keep their tone, danger colour, size and disabled state', (tester) async {
    var presses = 0;
    await tester.pumpWidget(app(Column(children: [
      for (final tone in KitTone.values) ...[
        KitAction('On ${tone.name}', () => presses++, tone: tone, danger: true, size: const Size(90, 50), tooltip: 'Tip ${tone.name}'),
        KitAction('Off ${tone.name}', null, tone: tone, icon: const Icon(Icons.add)),
      ],
    ])));
    for (final (tone, type) in [(KitTone.filled, FilledButton), (KitTone.outlined, OutlinedButton), (KitTone.text, TextButton)]) {
      final button = find.widgetWithText(type, 'On ${tone.name}');
      expect(tester.getSize(button).height, 50);
      expect(find.byTooltip('Tip ${tone.name}'), findsOneWidget);
      final style = tester.widget<ButtonStyleButton>(button).style!;
      final color = tone == KitTone.filled ? style.backgroundColor : style.foregroundColor;
      expect(color!.resolve({}), BrandTokens.light.danger);
      await tester.tap(button);
      await tester.tap(find.text('Off ${tone.name}'));
    }
    expect(presses, 3);
  });

  for (final (theme, tokens) in [(CanvelisTheme.light(), BrandTokens.light), (CanvelisTheme.dark(), BrandTokens.dark)]) {
    testWidgets('the recording stop button looks as it did, ${theme.brightness.name}', (tester) async {
      const icon = Icon(Icons.stop_rounded);
      final raw = FilledButton.icon(
        style: FilledButton.styleFrom(backgroundColor: tokens.danger, foregroundColor: tokens.onDanger, minimumSize: const Size(0, 48)),
        onPressed: () {}, icon: icon, label: const Text('Recording · Stop'),
      );
      final kit = KitAction('Recording · Stop', () {}, tone: KitTone.filled, danger: true, size: const Size(0, 48),
          style: FilledButton.styleFrom(foregroundColor: tokens.onDanger), icon: icon);
      Future<(Size, List<Object?>)> look(Widget button) async {
        await tester.pumpWidget(app(button, theme: theme));
        await tester.pumpAndSettle();
        final filled = find.bySubtype<FilledButton>();
        final style = tester.widget<FilledButton>(filled).style!;
        return (tester.getSize(filled), [
          for (final states in [<WidgetState>{}, {WidgetState.hovered}, {WidgetState.pressed}, {WidgetState.disabled}]) ...[
            style.backgroundColor?.resolve(states), style.foregroundColor?.resolve(states),
            style.iconColor?.resolve(states), style.overlayColor?.resolve(states),
          ],
          tester.widget<Material>(find.descendant(of: filled, matching: find.byType(Material))).color,
          tester.renderObject<RenderParagraph>(find.text('Recording · Stop')).text.style,
        ]);
      }
      final (size, colors) = await look(raw);
      final (kitSize, kitColors) = await look(kit);
      expect(kitSize, size);
      expect(kitColors, colors);
    });
  }

  testWidgets('a question answers yes, no or nothing and gives focus back', (tester) async {
    final answers = <bool?>[];
    final opener = FocusNode();
    addTearDown(opener.dispose);
    await tester.pumpWidget(app(Builder(builder: (context) => KitAction('Ask', () async => answers.add(await askKit(
      context, title: const Text('Close?'), content: const Text('Now'), yes: 'Close',
    )), focus: opener))));
    for (final end in ['Close', 'Cancel', null]) {
      opener.requestFocus();
      await tester.tap(find.text('Ask'));
      await tester.pumpAndSettle();
      expect(opener.hasPrimaryFocus, isFalse);
      end == null ? await tester.sendKeyEvent(LogicalKeyboardKey.escape) : await tester.tap(find.widgetWithText(KitAction, end));
      await tester.pumpAndSettle();
      expect(opener.hasPrimaryFocus, isTrue);
    }
    expect(answers, [true, false, null]);
  });

  testWidgets('a menu opens at its anchor at once, skips disabled items and returns the choice', (tester) async {
    String? choice;
    final anchor = GlobalKey();
    await tester.pumpWidget(app(Builder(builder: (context) => SizedBox(key: anchor, width: 80, height: 40, child: KitAction('Open', () async {
      choice = await showKitMenu<String>(
        context: context, from: anchor.currentContext!.findRenderObject()! as RenderBox, at: const Offset(10, 20) & Size.zero,
        items: const [
          KitMenuItem(value: 'off', enabled: false, child: Text('Off')),
          KitMenuItem(value: 'on', child: Text('On')),
        ],
      );
    })))));
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.pump();
    final menu = tester.getTopLeft(find.ancestor(of: find.text('Off'), matching: find.byType(SingleChildScrollView)));
    expect(menu, tester.getTopLeft(find.byKey(anchor)) + const Offset(10, 20));
    expect(tester.getSize(find.byType(KitMenuItem<String>).first).height, 32);
    await tester.tap(find.text('Off'));
    await tester.pump();
    expect(find.text('On'), findsOneWidget);
    await tester.tap(find.text('On'));
    await tester.pumpAndSettle();
    expect(choice, 'on');
  });

  testWidgets('the toolbar and tool options sit on the same surface', (tester) async {
    await tester.pumpWidget(app(Column(mainAxisSize: MainAxisSize.min, children: [
      dock(),
      SelectModePopover(onClose: () {}, mode: const DeviceSettings().selectMode, onChanged: (_) {}),
    ])));
    for (final owner in [CanvasDock, SelectModePopover]) {
      expect(find.descendant(of: find.byType(owner), matching: find.byType(KitPanel)), findsOneWidget);
    }
  });
}
