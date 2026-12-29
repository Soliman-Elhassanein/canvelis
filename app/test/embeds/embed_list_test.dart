import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/floating_embeds.dart' as fixture;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'Hide closes in place and Show restores the chosen rect in one press',
    (tester) async {
      await fixture.onLinux(() async {
        await fixture.openCanvas(tester);
        await tester.tap(find.byTooltip('Select'));
        final first = await fixture.floatAt(tester, 320, 250);
        final second = await fixture.floatAt(tester, 530, 330);
        final shown = fixture.pictureRect(tester, second);
        await tester.tapAt(shown.center);
        await tester.tapAt(shown.center);
        await tester.pump();
        await tester.tap(find.byTooltip('Embeds'));
        await tester.pumpAndSettle();
        final name = core.listEmbeds().first.name;
        final secondRow = find.byKey(ValueKey('embed-list-row-$second'));
        Finder eye(String action, IconData icon) {
          final button = find.descendant(of: secondRow, matching: find.byTooltip('$action $name'));
          expect(find.descendant(of: button, matching: find.byIcon(icon)), findsOneWidget);
          return button;
        }
        await tester.tap(eye('Hide', Icons.visibility_outlined));
        await tester.pumpAndSettle();
        expect(find.byKey(ValueKey('floating-picture-$second')), findsNothing);

        final firstRow = find.byKey(ValueKey('embed-list-row-$first'));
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
        await tester.tap(eye('Show', Icons.visibility_off_outlined));
        await tester.pump();
        expect(eye('Hide', Icons.visibility_outlined), findsOneWidget);
        await tester.tap(find.byTooltip('Close embeds'));
        await tester.pump();
        expect(fixture.pictureRect(tester, second), shown);
        expect(core.listEmbeds().map((item) => item.id), [second, first]);
      });
    },
  );
}
