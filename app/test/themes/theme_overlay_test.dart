import 'package:canvelis/embeds/text_typing.dart';
import 'package:canvelis/kit/instant_dropdown.dart';
import 'package:canvelis/kit/surfaces.dart';
import 'package:canvelis/screens/themes.dart';
import 'package:canvelis/screens/unsaved_leave_dialog.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const colors = (bars: 0x00ff00, desk: 0x66ff66, text: 0xff00cc, accent: 0xff00ff);
  final custom = const ThemeLibrary().customize(const AppPalette('Test', colors, colors));
  testWidgets('editing a page keeps the selection and refreshes cached text colours', (tester) async {
    final page = TypedText(
      isPage: true, text: 'Title\n> Quote', color: BrandTokens.light.ink.toARGB32(),
      background: Colors.white, size: 20, wrap: 0, width: 320,
    );
    addTearDown(page.dispose);
    page.typing.selection = const TextSelection(baseOffset: 1, extentOffset: 4);
    for (final mode in [Brightness.light, Brightness.dark]) {
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.forPalette(custom.current, mode),
        themeAnimationDuration: Duration.zero,
        home: Scaffold(body: Stack(children: [
          TextTypingField(typed: page, at: Offset.zero, scale: 1, onDone: () {}, onFull: () {}),
        ])),
      ));
      await tester.pump();
      final field = tester.state<EditableTextState>(find.byType(EditableText));
      final span = field.renderEditable.text!;
      final ink = BrandTokens.resolve(custom.current, mode).ink;
      expect(span.style!.color, ink);
      expect(span.getSpanForPosition(const TextPosition(offset: 10))!.style!.color, ink.withValues(alpha: .72));
      expect(page.typing.selection, const TextSelection(baseOffset: 1, extentOffset: 4));
    }
  });

  for (final label in ['Import…', 'Second', 'Unsaved ink', 'Card']) {
    testWidgets('$label follows the theme while open', (tester) async {
      Future<void> show(ThemeLibrary library, Brightness mode) async {
        await tester.pumpWidget(MaterialApp(
          theme: CanvelisTheme.forPalette(library.current, mode),
          themeAnimationDuration: Duration.zero,
          home: Scaffold(body: SingleChildScrollView(child: Column(children: [
            InstantDropdown<int>(value: 1, items: const [
              DropdownMenuItem(value: 1, child: Text('First')),
              DropdownMenuItem(value: 2, child: Text('Second')),
            ], onChanged: (_) {}),
            const PopoverCard(child: Text('Card')),
            Themes(settings: DeviceSettings(themes: library), save: (_) {}, onError: fail),
          ]))),
        ));
        await tester.pumpAndSettle();
      }

      await show(const ThemeLibrary(), Brightness.light);
      switch (label) {
        case 'Import…':
          await tester.tap(find.byTooltip('Theme options'));
        case 'Second':
          await tester.tap(find.text('First'));
        case 'Unsaved ink':
          askLeaveUnsaved(tester.element(find.text('First')));
      }
      await tester.pumpAndSettle();
      for (final mode in Brightness.values) {
        await show(custom, mode);
        final tokens = BrandTokens.resolve(custom.current, mode);
        final item = find.text(label);
        final surface = find.ancestor(of: item, matching: find.byType(Material)).first;
        expect(tester.widget<Material>(surface).color, tokens.surface);
        if (label == 'Second') {
          final shape = tester.widget<Material>(surface).shape! as RoundedRectangleBorder;
          expect(shape.side.color, tokens.line);
          expect(shape.borderRadius, InstantDropdown.shapeRadius);
        }
        final text = tester.widget<RichText>(find.descendant(of: item, matching: find.byType(RichText)));
        expect(text.text.style!.color, tokens.ink);
      }
    });
  }
}
