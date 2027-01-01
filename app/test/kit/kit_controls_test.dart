import 'package:canvelis/kit/buttons.dart';
import 'package:canvelis/kit/dialog.dart';
import 'package:canvelis/kit/menus.dart';
import 'package:canvelis/kit/segments.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

const _content = SizedBox(width: 120, height: 32, child: Text('Row'));

Widget _app(Widget body, {ThemeData? theme}) =>
    MaterialApp(theme: theme ?? CanvelisTheme.light(), home: Scaffold(body: Center(child: body)));

Future<String> _spoken(WidgetTester tester, Widget body) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pumpWidget(_app(body));
  await tester.pump();
  return tester.binding.renderViews.first.owner!.semanticsOwner!.rootSemanticsNode!
      .toStringDeep(childOrder: DebugSemanticsDumpOrder.traversalOrder)
      .replaceAll(RegExp(r'#\w+'), '#');
}

void main() {
  void press() {}

  for (final (form, round, splash) in [('plain', false, null), ('round', true, null), ('splash', false, 24.0)]) {
    testWidgets('a $form press reports each tap and a disabled one reports nothing', (tester) async {
      final calls = <String>[];
      Widget row(VoidCallback? press) => _app(KitPress(
        press: press, round: round, splashRadius: splash,
        tapUp: (_) => calls.add('up'), tapCancel: () => calls.add('cancel'), child: _content,
      ));
      await tester.pumpWidget(row(() => calls.add('press')));
      await tester.tap(find.byType(KitPress));
      expect(calls, ['up', 'press']);
      final held = await tester.startGesture(tester.getCenter(find.byType(KitPress)));
      await tester.pump(kPressTimeout);
      await held.cancel();
      expect(calls, ['up', 'press', 'cancel']);
      await tester.pumpWidget(row(null));
      await tester.tap(find.byType(KitPress));
      expect(calls, ['up', 'press', 'cancel']);
    });

    testWidgets('a $form press keeps its shape and colours', (tester) async {
      const overlay = WidgetStatePropertyAll(Colors.red);
      const border = StadiumBorder();
      final radius = BorderRadius.circular(7);
      await tester.pumpWidget(_app(KitPress(
        press: press, round: round, splashRadius: splash, radius: radius, border: border, hoverColor: Colors.green,
        overlay: overlay, child: _content,
      )));
      final ink = tester.widget<InkResponse>(find.bySubtype<InkResponse>());
      expect(ink is InkWell, form == 'plain');
      expect((ink.radius, ink.borderRadius, ink.customBorder), (splash, radius, border));
      expect((ink.hoverColor, ink.overlayColor), (Colors.green, overlay));
    });
  }

  final pairs = <String, (Widget, Widget)>{
    'ink alone': (InkWell(onTap: press, child: _content), KitPress(press: press, child: _content)),
    'selected row': (
      Semantics(selected: true, child: InkWell(onTap: press, child: _content)),
      KitPress(press: press, selected: true, child: _content),
    ),
    'role only': (
      Semantics(button: true, child: InkWell(onTap: press, child: _content)),
      KitPress(press: press, button: true, child: _content),
    ),
    'expanding row': (
      Semantics(button: true, expanded: false, child: InkWell(onTap: press, child: _content)),
      KitPress(press: press, button: true, expanded: false, child: _content),
    ),
    'one of a group': (
      Semantics(button: true, inMutuallyExclusiveGroup: true, selected: true, child: InkWell(onTap: press, child: _content)),
      KitPress(press: press, button: true, grouped: true, selected: true, child: _content),
    ),
    'named tab without a spoken tap': (
      Semantics(button: true, selected: true, label: 'Pages', excludeSemantics: true, child: InkWell(onTap: press, child: _content)),
      KitPress(press: press, button: true, selected: true, label: 'Pages', child: _content),
    ),
    'named swatch under its tooltip': (
      Tooltip(message: 'Red', child: Semantics(button: true, selected: false, label: 'Pen color Red', excludeSemantics: true,
          child: InkResponse(radius: 24, onTap: press, child: _content))),
      KitPress(press: press, button: true, selected: false, label: 'Pen color Red', tooltip: 'Red', splashRadius: 24, child: _content),
    ),
    'palette colour': (
      Semantics(selected: true, child: Tooltip(message: 'Quick color Red', child: InkResponse(onTap: press, child: _content))),
      KitPress(press: press, selected: true, tooltip: 'Quick color Red', round: true, child: _content),
    ),
    'library tab': (
      Tooltip(message: 'Trash', child: Semantics(selected: true, button: true, child: InkWell(onTap: press, child: _content))),
      KitPress(press: press, button: true, selected: true, tooltip: 'Trash', child: _content),
    ),
    'enabled layer row': (
      Semantics(button: true, enabled: true, label: 'Move up', child: Tooltip(message: 'Move up', excludeFromSemantics: true,
          child: InkWell(onTap: press, child: const ExcludeSemantics(child: _content)))),
      KitPress(press: press, button: true, label: 'Move up', tooltip: 'Move up', tooltipSpoken: false, spokenPress: true,
          replace: false, child: const ExcludeSemantics(child: _content)),
    ),
    'disabled layer row': (
      Semantics(button: true, enabled: false, label: 'Move up', child: const Tooltip(message: 'Move up', excludeFromSemantics: true,
          child: InkWell(child: ExcludeSemantics(child: _content)))),
      const KitPress(press: null, button: true, label: 'Move up', tooltip: 'Move up', tooltipSpoken: false, spokenPress: true,
          replace: false, child: ExcludeSemantics(child: _content)),
    ),
    'toolbar cell': (
      Semantics(button: true, enabled: true, selected: true, expanded: false, label: 'Tools', excludeSemantics: true, onTap: press,
          child: Tooltip(message: 'Tools', child: InkWell(onTap: press, child: _content))),
      KitPress(press: press, button: true, selected: true, expanded: false, label: 'Tools', tooltip: 'Tools',
          tooltipSpoken: false, spokenPress: true, child: _content),
    ),
    'disabled toolbar cell': (
      Semantics(button: true, enabled: false, selected: false, label: 'Undo', excludeSemantics: true,
          child: const Tooltip(message: 'Undo', child: InkWell(child: _content))),
      const KitPress(press: null, button: true, selected: false, label: 'Undo', tooltip: 'Undo', tooltipSpoken: false,
          spokenPress: true, child: _content),
    ),
    'row named beside its content': (
      Semantics(button: true, enabled: true, label: 'Page 2', hint: 'Go to page 2', onTap: press, child: Tooltip(
          message: 'Go to page 2', excludeFromSemantics: true,
          child: InkWell(onTap: press, excludeFromSemantics: true, child: const ExcludeSemantics(child: _content)))),
      KitPress(press: press, button: true, label: 'Page 2', hint: 'Go to page 2', tooltip: 'Go to page 2', tooltipSpoken: false,
          spokenPress: true, replace: false, silent: true, child: const ExcludeSemantics(child: _content)),
    ),
    'labelled action with a tooltip': (
      Tooltip(message: 'Done', child: FilledButton(onPressed: press, child: const Text('Done'))),
      KitAction('Done', press, tone: KitTone.filled, tooltip: 'Done'),
    ),
    'labelled action with a silent tooltip': (
      Tooltip(message: 'Send now', excludeFromSemantics: true, child: FilledButton(onPressed: press, child: const Text('Send'))),
      KitAction('Send', press, tone: KitTone.filled, tooltip: 'Send now', tooltipSpoken: false),
    ),
    'menu action with a tooltip': (
      Tooltip(message: 'Open in the browser', child: MenuItemButton(onPressed: press, child: const Text('Open'))),
      KitMenuAction('Open', press, tooltip: 'Open in the browser'),
    ),
    'menu action with a silent tooltip': (
      Tooltip(message: 'Open in the browser', excludeFromSemantics: true,
          child: MenuItemButton(onPressed: press, child: const Text('Open'))),
      KitMenuAction('Open', press, tooltip: 'Open in the browser', tooltipSpoken: false),
    ),
    'menu action without a tooltip': (
      MenuItemButton(onPressed: press, child: const Text('Open')), KitMenuAction('Open', press)),
    'icon action': (
      IconButton(tooltip: 'Undo', onPressed: press, icon: const Icon(Icons.undo, semanticLabel: 'Undo')),
      KitIconAction(Icons.undo, 'Undo', press, spoken: 'Undo'),
    ),
    'segments': (
      SegmentedButton<bool>(showSelectedIcon: false, selected: const {true}, onSelectionChanged: (_) {}, segments: const [
        ButtonSegment(value: false, label: Text('Off')), ButtonSegment(value: true, label: Text('On')),
      ]),
      KitSegments<bool>(options: const {false: 'Off', true: 'On'}, selected: true, choose: (_) {}),
    ),
  };
  for (final MapEntry(key: name, value: (raw, kit)) in pairs.entries) {
    testWidgets('$name speaks exactly as the plain control', (tester) async {
      final handle = tester.ensureSemantics();
      final wanted = await _spoken(tester, raw);
      final size = tester.getSize(find.byWidget(raw));
      expect(await _spoken(tester, kit), wanted);
      expect(tester.getSize(find.byWidget(kit)), size);
      handle.dispose();
    });
  }

  testWidgets('segments choose one option and stop when disabled', (tester) async {
    final chosen = <String>[];
    final style = SegmentedButton.styleFrom(minimumSize: const Size(0, 48));
    Widget bar(ValueChanged<String>? choose) => _app(KitSegments<String>(
      options: const {'a': 'Swatches', 'b': 'Spectrum'}, selected: 'a', choose: choose, style: style, stretch: true));
    await tester.pumpWidget(bar(chosen.add));
    final button = tester.widget<SegmentedButton<String>>(find.bySubtype<SegmentedButton<String>>());
    expect((button.showSelectedIcon, button.style, button.expandedInsets), (false, style, EdgeInsets.zero));
    await tester.tap(find.text('Spectrum'));
    await tester.tap(find.text('Swatches'));
    expect(chosen, ['b']);
    await tester.pumpWidget(bar(null));
    await tester.tap(find.text('Spectrum'));
    expect(chosen, ['b']);
  });

  testWidgets('dialogs with and without actions match the plain ones', (tester) async {
    Future<(Size, Color?)> measure(Widget dialog) async {
      await tester.pumpWidget(_app(dialog));
      final material = find.descendant(of: find.byWidget(dialog), matching: find.byType(Material)).first;
      return (tester.getSize(material), tester.widget<Material>(material).color);
    }
    final action = TextButton(onPressed: press, child: const Text('Close'));
    expect(await measure(const KitDialog(content: Text('Body'))), await measure(const AlertDialog(content: Text('Body'))));
    expect(await measure(KitDialog(title: const Text('T'), content: const Text('Body'), actions: [action])),
        await measure(AlertDialog(title: const Text('T'), content: const Text('Body'), actions: [action])));
    expect(await measure(const KitDialog.frame(child: SizedBox(width: 300, height: 90))),
        await measure(const Dialog(child: SizedBox(width: 300, height: 90))));
  });

  testWidgets('a menu button opens at once, skips a disabled item and returns the choice', (tester) async {
    final chosen = <int>[];
    Widget menu({bool enabled = true}) => _app(KitMenuButton<int>(
      label: 'View', enabled: enabled, choose: chosen.add, icon: const Icon(Icons.more_horiz),
      items: (_) => const [KitMenuItem(value: 1, enabled: false, child: Text('Off')), KitMenuItem(value: 2, child: Text('On'))],
    ));
    await tester.pumpWidget(menu());
    await tester.tap(find.byTooltip('View'));
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('Off'));
    await tester.tap(find.text('On'));
    await tester.pump();
    await tester.pump();
    expect(chosen, [2]);
    expect(find.text('On'), findsNothing);
    await tester.pumpWidget(menu(enabled: false));
    await tester.tap(find.byTooltip('View'));
    await tester.pump();
    expect(find.text('On'), findsNothing);
  });

  testWidgets('menu actions run once, close on request and stop when disabled', (tester) async {
    final calls = <String>[];
    await tester.pumpWidget(_app(MenuAnchor(
      builder: (_, menu, _) => KitAction('Open', menu.open),
      menuChildren: [
        KitMenuAction('Stay', () => calls.add('stay'), closes: false, icon: Icons.add),
        const KitMenuAction('Off', null),
        KitMenuAction('Go', () => calls.add('go')),
      ],
    )));
    await tester.tap(find.text('Open'));
    await tester.pump();
    await tester.tap(find.text('Stay'));
    await tester.tap(find.text('Off'));
    await tester.pump();
    expect(calls, ['stay']);
    await tester.tap(find.text('Go'));
    await tester.pumpAndSettle();
    expect(calls, ['stay', 'go']);
    expect(find.text('Go'), findsNothing);
  });

  testWidgets('a focused press follows the keyboard until it is disabled', (tester) async {
    var presses = 0;
    Widget row(VoidCallback? press) => _app(KitPress(press: press, label: 'Move up', autofocus: true, child: _content));
    await tester.pumpWidget(row(() => presses++));
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await tester.pumpWidget(row(null));
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(presses, 1);
  });
}
