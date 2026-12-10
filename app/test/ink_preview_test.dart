import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('in dark mode only inks under 3:1 against the panel preview on paper; light mode never does', () {
    final onPaper = {
      for (final (name, value) in DrawingPresets.pen.colors)
        name: DrawingStylePopover.previewOnPaper(Color(value), BrandTokens.dark.surface),
    };
    expect(onPaper, {
      'Dark ink': true,
      'Blue': false,
      'Red': false,
      'Green': false,
      'Purple': true,
      'Orange': false,
      'White': false,
    });
    for (final (name, value) in DrawingPresets.pen.colors) {
      expect(DrawingStylePopover.previewOnPaper(Color(value), BrandTokens.light.surface), isFalse, reason: name);
    }
  });

  Future<void> open(WidgetTester tester, ThemeData theme, int color) async {
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: Scaffold(body: Center(child: DrawingStylePopover(
        presets: DrawingPresets.pen,
        color: color,
        width: 3,
        onChanged: (_, _) {},
        overlap: HighlighterOverlap.blend,
        onOverlapChanged: (_) {},
      ))),
    ));
    await tester.pumpAndSettle();
  }

  Color? fill(WidgetTester tester, Key key) =>
      (tester.widget<Container>(find.byKey(key)).decoration as BoxDecoration?)?.color;

  testWidgets('dark ink in dark mode shows its size dots and sample stroke on paper', (tester) async {
    await open(tester, CanvelisTheme.dark(), DrawingPresets.darkInk);
    for (var i = 0; i < DrawingPresets.pen.sizes.length; i++) {
      expect(fill(tester, ValueKey('size-dot-$i')), BrandTokens.dark.sheetPlain);
    }
    expect(fill(tester, const ValueKey('sample-stroke')), BrandTokens.dark.sheetPlain);

    await open(tester, CanvelisTheme.dark(), 0xFF1E64E8);
    expect(fill(tester, const ValueKey('size-dot-0')), isNull, reason: 'blue reads on the panel as it is');
    expect(fill(tester, const ValueKey('sample-stroke')), isNull);

    await open(tester, CanvelisTheme.light(), DrawingPresets.darkInk);
    expect(fill(tester, const ValueKey('size-dot-0')), isNull, reason: 'light mode is unchanged');
    expect(fill(tester, const ValueKey('sample-stroke')), isNull);
  });
}
