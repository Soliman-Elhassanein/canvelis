import 'package:canvelis/kit/controls.dart';
import 'package:canvelis/kit/panel.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

PanelButton button(String id, [String? label]) => PanelButton(id: id, label: label ?? id, icon: Icons.content_copy);

class _Host {
  final menu = MenuController();
  final sibling = MenuController();
  final presses = <PanelPress>[];
  final text = TextEditingController(text: 'Field notes');
  var controls = <PanelControl>[];
  var version = panelVersion;
  late StateSetter _set;

  Future<void> show(WidgetTester tester) async {
    addTearDown(text.dispose);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
      body: StatefulBuilder(builder: (context, set) {
        _set = set;
        return Column(children: [
          TextField(controller: text),
          for (final (id, controller) in [('first', menu), ('second', sibling)])
            SizedBox(width: 36, height: 38, child: KitMenu(
              key: ValueKey(id),
              controller: controller,
              onPress: presses.add,
              describe: (_) => PanelDescription(
                version: id == 'first' ? version : panelVersion, id: id,
                controls: id == 'first' ? controls : [button('safe', 'Safe')],
              ),
            )),
        ]);
      }),
    )));
  }

  void change(List<PanelControl> next, {int version = panelVersion}) => _set(() {
    controls = next;
    this.version = version;
  });
}

Finder more(String id) => find.descendant(of: find.byKey(ValueKey(id)), matching: find.byTooltip('More'));

String? focused() => switch (FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<MenuItemButton>()?.child) {
  Text(:final data) => data,
  _ => null,
};

void main() {
  testWidgets('a press names its panel and control, whatever the labels say', (tester) async {
    final host = _Host()..controls = [button('a', 'Same'), button('b', 'Same')];
    await host.show(tester);
    await tester.tap(more('first'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Same').last);
    await tester.pumpAndSettle();
    expect(host.presses, [(panel: 'first', control: 'b')]);
    expect(host.menu.isOpen, isFalse);
  });

  for (final (name, next, expected) in [
    ('reordered', [button('b'), button('a'), button('c')], ['a']),
    ('renamed', [button('a', 'Renamed'), button('b'), button('c')], ['a']),
    ('removed', [button('b'), button('c')], <String>[]),
  ]) {
    testWidgets('a press held while its control is $name never reaches another one', (tester) async {
      final host = _Host()..controls = [button('a'), button('b'), button('c')];
      await host.show(tester);
      await tester.tap(more('first'));
      await tester.pumpAndSettle();
      final finger = await tester.startGesture(tester.getCenter(find.text('a')));
      await tester.pump();
      host.change(next);
      await tester.pumpAndSettle();
      await finger.up();
      await tester.pumpAndSettle();
      expect(host.presses.map((press) => press.control), expected);
    });
  }

  testWidgets('an open menu keeps its focus and scroll when controls are added and renamed', (tester) async {
    final host = _Host()..controls = [for (var i = 0; i < 40; i++) button('id$i', 'Item $i')];
    await host.show(tester);
    await tester.tap(more('first'));
    await tester.pumpAndSettle();
    Focus.of(tester.element(find.text('Item 30'))).requestFocus();
    await Scrollable.ensureVisible(tester.element(find.text('Item 30')));
    await tester.pumpAndSettle();
    expect(focused(), 'Item 30');
    final scroll = Scrollable.of(tester.element(find.text('Item 30'))).position;
    final at = scroll.pixels;
    expect(at, greaterThan(0));
    host.change([for (var i = 0; i < 41; i++) button('id$i', 'Renamed $i')]);
    await tester.pumpAndSettle();
    expect(host.menu.isOpen, isTrue);
    expect(focused(), 'Renamed 30');
    expect(Scrollable.of(tester.element(find.text('Renamed 30'))).position.pixels, at);
    host.change([for (var i = 40; i >= 0; i--) button('id$i', 'Renamed $i'), button('new', 'New')]);
    await tester.pumpAndSettle();
    expect(focused(), 'Renamed 30');
  });

  for (final (name, controls, version) in [
    ('repeated id', [button('a'), button('a')], panelVersion),
    ('newer version', [button('a')], panelVersion + 1),
  ]) {
    testWidgets('a $name removes only its own menu and a valid one brings it back', (tester) async {
      final host = _Host()..controls = [button('a')];
      await host.show(tester);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      host.text.selection = const TextSelection(baseOffset: 2, extentOffset: 7);
      await tester.pump();
      host.menu.open();
      await tester.pumpAndSettle();
      expect(find.text('a'), findsOneWidget);

      host.change(controls, version: version);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isA<FormatException>().having((e) => e.message, 'message', startsWith('Panel first: ')));
      expect(find.text('a'), findsNothing);
      expect(more('first'), findsNothing);
      expect(host.text.selection, const TextSelection(baseOffset: 2, extentOffset: 7));
      expect(tester.state<EditableTextState>(find.byType(EditableText)).widget.focusNode.hasFocus, isTrue);

      host.change(controls, version: version);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull, reason: 'one report for one problem');

      await tester.tap(more('second'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Safe'));
      await tester.pumpAndSettle();
      expect(host.presses, [(panel: 'second', control: 'safe')]);

      host.change([button('a')]);
      await tester.pumpAndSettle();
      await tester.tap(more('first'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('a'));
      await tester.pumpAndSettle();
      expect(host.presses.last, (panel: 'first', control: 'a'));
    });
  }
}
