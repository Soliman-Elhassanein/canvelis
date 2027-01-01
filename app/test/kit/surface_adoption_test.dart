import 'package:canvelis/embeds/pdf_password.dart';
import 'package:canvelis/embeds/pdf_window.dart';
import 'package:canvelis/kit/buttons.dart';
import 'package:canvelis/kit/chip.dart';
import 'package:canvelis/kit/dialog.dart';
import 'package:canvelis/screens/assistant_writing.dart';
import 'package:canvelis/screens/new_canvas_screen.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show SpaceKind;
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

Widget _app(Widget body, {ThemeData? theme}) =>
    MaterialApp(theme: theme ?? CanvelisTheme.light(), home: Scaffold(body: Center(child: body)));

Widget _writing({VoidCallback? inspect, VoidCallback? remove, ValueChanged<Object>? ask}) => _app(AssistantWriting(
  name: 'Text box · selection',
  onInspect: inspect,
  onRemove: remove ?? () {},
  onAsk: (action) => ask?.call(action),
  answered: false,
));

Future<void> _openSetup(WidgetTester tester, Size size, {ThemeData? theme}) async {
  tester.view
    ..devicePixelRatio = 1
    ..physicalSize = size;
  addTearDown(tester.view.reset);
  await tester.pumpWidget(_app(
    theme: theme,
    Builder(builder: (context) => ElevatedButton(
      onPressed: () => showNewCanvasScreen(
        context: context,
        settings: const DeviceSettings(setupDefaults: CanvasSetupDefaults(spaceKind: SpaceKind.pages)),
        viewportWidth: size.width,
      ),
      child: const Text('Setup'),
    )),
  ));
  await tester.tap(find.text('Setup'));
  await tester.pumpAndSettle();
}

void main() {
  testWidgets('a writing chip with nothing to inspect cannot fire', (tester) async {
    final handle = tester.ensureSemantics();
    final chip = find.byType(KitChip);
    var removed = 0;
    await tester.pumpWidget(_writing(remove: () => removed++));
    await tester.tap(find.text('Text box · selection'));
    await tester.pumpAndSettle();
    expect(widgetIn<InputChip>(tester, chip).onPressed, isNull);
    expect(tester.getSemantics(find.text('Text box · selection')), isNot(isSemantics(hasTapAction: true)));
    expect(removed, 0);
    await tester.tap(find.byTooltip('Remove Text box · selection'));
    expect(removed, 1);

    var inspected = 0;
    await tester.pumpWidget(_writing(inspect: () => inspected++));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Text box · selection'));
    expect(inspected, 1);
    handle.dispose();
  });

  testWidgets('one tap on a writing action asks once', (tester) async {
    final asked = <Object>[];
    await tester.pumpWidget(_writing(ask: asked.add));
    final explain = find.byKey(const ValueKey('writing-Explain'));
    expect(tester.widget(explain), isA<KitAction>());
    await tester.tap(explain);
    expect(asked, hasLength(1));
  });

  for (final size in const [Size(375, 740), Size(820, 1180), Size(1280, 900)]) {
    testWidgets('the page button speaks its name once and still shows its tooltip at ${size.width.toInt()}', (tester) async {
      final handle = tester.ensureSemantics();
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(_app(PdfPageButton(page: 2, total: 12, go: (_) {})));
      final page = find.descendant(of: find.byKey(const ValueKey('pdf-page')), matching: find.byType(TextButton));
      expect(tester.getSemantics(page), isSemantics(
        label: 'Page 3 of 12. Go to page', isButton: true, hasTapAction: true));
      expect(find.semantics.byPredicate((node) => node.tooltip.isNotEmpty), findsNothing);
      expect(find.byTooltip('Go to page'), findsOneWidget);
      handle.dispose();
    });

    testWidgets('orientation buttons name themselves once at ${size.width.toInt()}', (tester) async {
      final handle = tester.ensureSemantics();
      await _openSetup(tester, size);
      final portrait = find.byKey(const ValueKey('setup-orient-portrait'));
      final landscape = find.byKey(const ValueKey('setup-orient-landscape'));
      await tester.ensureVisible(portrait);
      await tester.pumpAndSettle();
      void expectSelected({required bool wide}) {
        for (final (button, name, selected) in [(portrait, 'Portrait', !wide), (landscape, 'Landscape', wide)]) {
          expect(tester.widget<KitIconAction>(button).label, isNull);
          expect(find.ancestor(of: button, matching: find.byTooltip(name)), findsOneWidget);
          expect(find.descendant(of: button, matching: find.byType(Tooltip)), findsNothing);
          expect(find.bySemanticsLabel('$name orientation'), findsOneWidget);
          expect(find.bySemanticsLabel(name), findsNothing);
          expect(tester.getSemantics(button),
              isSemantics(label: '$name orientation', tooltip: name, isButton: true, isSelected: selected));
        }
      }
      expectSelected(wide: false);
      await tester.tap(landscape);
      await tester.pumpAndSettle();
      expectSelected(wide: true);
      await tester.tap(portrait);
      await tester.pumpAndSettle();
      expectSelected(wide: false);
      handle.dispose();
    });
  }

  for (final palette in AppPalette.presets) {
    for (final brightness in Brightness.values) {
      testWidgets('${palette.name} ${brightness.name} reaches a dialog and an embed control', (tester) async {
        final theme = CanvelisTheme.forPalette(palette, brightness);
        final fill = BrandTokens.resolve(palette, brightness).actionFill;
        Color? painted(Finder owner) =>
            tester.widget<Material>(find.descendant(of: owner, matching: find.byType(Material)).first).color;
        await _openSetup(tester, const Size(1280, 900), theme: theme);
        expect(find.byType(KitDialog), findsOneWidget);
        expect(painted(find.byKey(const ValueKey('setup-create-button'))), fill);

        await tester.pumpWidget(const SizedBox());
        final typed = <String>[];
        await tester.pumpWidget(_app(theme: theme, PdfPasswordField(wrong: false, onTyped: typed.add)));
        final open = find.widgetWithText(KitAction, 'Open');
        expect(painted(open), fill);
        await tester.tap(open);
        expect(typed, isEmpty);
        await tester.enterText(find.byKey(const ValueKey('pdf-password')), 'field');
        await tester.tap(open);
        expect(typed, ['field']);
      });
    }
  }
}
