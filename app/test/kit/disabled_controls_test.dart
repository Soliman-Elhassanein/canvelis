import 'package:canvelis/kit/buttons.dart';
import 'package:canvelis/kit/chip.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

Widget app(Widget body) => MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: Center(child: body)));

void main() {
  testWidgets('a chip without a press is disabled and can still be removed', (tester) async {
    final handle = tester.ensureSemantics();
    var pressed = 0;
    var removed = 0;
    Widget chip(VoidCallback? press) =>
        app(KitChip('Notes', width: 200, press: press, remove: () => removed++, removeLabel: 'Remove Notes'));
    await tester.pumpWidget(chip(null));
    await tester.tap(find.text('Notes'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(pressed, 0);
    expect(tester.getSemantics(find.text('Notes')), isNot(isSemantics(hasTapAction: true)));
    await tester.tap(find.byTooltip('Remove Notes'));
    expect(removed, 1);
    await tester.pumpWidget(chip(() => pressed++));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Notes'));
    expect(pressed, 1);
    expect(tester.getSemantics(find.text('Notes')), isSemantics(hasTapAction: true));
    handle.dispose();
  });

  testWidgets('an icon action takes its tooltip and spoken name from its caller', (tester) async {
    final handle = tester.ensureSemantics();
    var pressed = 0;
    Widget button(VoidCallback? press) => app(Tooltip(
      message: 'Portrait',
      excludeFromSemantics: true,
      child: Semantics(
        button: true, selected: true, enabled: press != null, label: 'Portrait orientation', excludeSemantics: true, onTap: press,
        child: KitIconAction(Icons.crop_portrait, null, press, selected: true),
      ),
    ));
    await tester.pumpWidget(button(() => pressed++));
    expect(find.byType(Tooltip), findsOneWidget);
    expect(find.byTooltip('Portrait'), findsOneWidget);
    expect(tester.getSemantics(find.byType(KitIconAction)),
        isSemantics(label: 'Portrait orientation', tooltip: '', isButton: true, isSelected: true, hasTapAction: true));
    await tester.tap(find.byType(KitIconAction));
    expect(pressed, 1);
    await tester.pumpWidget(button(null));
    await tester.tap(find.byType(KitIconAction));
    await tester.pump();
    expect(pressed, 1);
    expect(tester.getSemantics(find.byType(KitIconAction)),
        isSemantics(label: 'Portrait orientation', isEnabled: false, hasTapAction: false));
    handle.dispose();
  });

  testWidgets('a labelled icon action keeps its tooltip while disabled', (tester) async {
    await tester.pumpWidget(app(const KitIconAction(Icons.undo, 'Undo', null)));
    expect(find.byTooltip('Undo'), findsOneWidget);
    expect(tester.widget<IconButton>(find.byType(IconButton)).onPressed, isNull);
  });
}
