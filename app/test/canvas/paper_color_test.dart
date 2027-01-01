import 'package:canvelis/screens/paper_color.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final size in const [Size(375, 740), Size(820, 1180), Size(1280, 900)]) {
    testWidgets('color squares pick by position and take no focus at ${size.width.toInt()}', (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      final picked = <int>[];
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: Center(child: SizedBox(
        width: 340,
        child: PaperColorRow(pattern: false, value: 0xffffffff, defaultColor: 0xffffffff, colors: const [],
            onAdd: null, onChanged: picked.add),
      )))));
      for (final (x, y, color) in const [(0, 4, 0xffff0000), (0, 12, 0xffffffff), (12, 12, 0xff000000)]) {
        await tester.tap(find.byTooltip('Paper color'));
        await tester.pumpAndSettle();
        final squares = find.ancestor(of: find.byType(GestureDetector), matching: find.byType(ClipRRect)).first;
        expect(find.descendant(of: squares, matching: find.byType(GestureDetector)), findsNWidgets(169));
        expect(find.descendant(of: squares, matching: find.byType(Focus)), findsNothing);
        final grid = tester.getRect(squares);
        final focus = FocusManager.instance.primaryFocus;
        await tester.tapAt(grid.topLeft + Offset((x + .5) * grid.width / 13, (y + .5) * grid.height / 13));
        await tester.pumpAndSettle();
        expect(FocusManager.instance.primaryFocus, same(focus));
        await tester.tap(find.text('Apply'));
        await tester.pumpAndSettle();
        expect(picked.last, color);
      }
      expect(picked, hasLength(3));
    });
  }
}
