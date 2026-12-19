import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'embed_floating_layer_test.dart' as fixture;
import 'embed_minimized_button_test.dart' show floatAt;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'Close keeps its place in Embeds and Open restores the chosen rect',
    (tester) async {
      await fixture.onLinux(() async {
        await fixture.openCanvas(tester);
        await tester.tap(find.byTooltip('Select'));
        final first = await floatAt(tester, 320, 250);
        final second = await floatAt(tester, 530, 330);
        final shown = fixture.pictureRect(tester, second);
        await tester.tapAt(shown.center);
        await tester.tapAt(shown.center);
        await tester.pump();
        await tester.tap(find.byTooltip('Close (stays in Embeds)'));
        await tester.pump();
        expect(find.byKey(ValueKey('floating-picture-$second')), findsNothing);
        await tester.tap(find.byTooltip('More options'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));
        await tester.tap(find.text('Embeds').last);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 250));

        final firstRow = find.byKey(ValueKey('embed-list-row-$first'));
        final secondRow = find.byKey(ValueKey('embed-list-row-$second'));
        expect(
          tester.getTopLeft(secondRow).dy,
          lessThan(tester.getTopLeft(firstRow).dy),
        );
        expect(
          find.descendant(
            of: secondRow,
            matching: find.text('Floating · closed'),
          ),
          findsOneWidget,
        );
        final name = core.listEmbeds().first.name;
        await tester.tap(
          find.descendant(
            of: secondRow,
            matching: find.byTooltip('Open $name'),
          ),
        );
        await tester.pump();
        await tester.tap(find.byTooltip('Close embeds'));
        await tester.pump();
        expect(fixture.pictureRect(tester, second), shown);
        expect(core.listEmbeds().map((item) => item.id), [second, first]);
      });
    },
  );
}
