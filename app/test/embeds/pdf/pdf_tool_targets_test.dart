import 'package:canvelis/embeds/pdf_tool_button.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  for (final (size, platform, side) in [
    (const Size(300, 640), TargetPlatform.android, 48.0),
    (const Size(375, 812), TargetPlatform.android, 48.0),
    (const Size(820, 1180), TargetPlatform.windows, 48.0),
    (const Size(1180, 820), TargetPlatform.iOS, 48.0),
    (const Size(1280, 800), TargetPlatform.linux, 32.0),
  ]) {
    testWidgets('PDF Hand and Highlighter hit targets at $size on $platform', (tester) async {
      tester.view
        ..devicePixelRatio = 1
        ..physicalSize = size;
      addTearDown(tester.view.reset);
      var selected = PdfTool.select;
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light().copyWith(platform: platform),
        home: Scaffold(
          body: Align(
            alignment: Alignment.topRight,
            child: PdfToolButton(
              reading: null,
              choice: (tool: selected, choose: (next) => selected = next),
            ),
          ),
        ),
      ));
      for (final tool in [PdfTool.hand, PdfTool.highlighter]) {
        await tester.tap(find.byKey(const ValueKey('pdf-tool')));
        await tester.pumpAndSettle();
        final menu = tester.getRect(find.byKey(const ValueKey('pdf-row-menu')));
        expect(menu.intersect(Offset.zero & size), menu);
        final button = find.byWidgetPredicate((widget) => widget is IconButton && widget.tooltip == tool.label);
        final bounds = tester.getRect(button);
        expect(bounds.size, Size.square(side));
        expect(tester.getSize(find.byWidget(tester.widget<IconButton>(button).icon)), const Size.square(24));
        await tester.tapAt(bounds.centerLeft + const Offset(2, 0));
        await tester.pumpAndSettle();
        expect(selected, tool);
      }
    });
  }
}
