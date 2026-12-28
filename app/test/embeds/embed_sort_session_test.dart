import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart' show press;
import '../support/floating_embeds.dart' as fixture;
import '../support/pump.dart' show coreChanged;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets(
    'Embeds keeps sort through Hide and popup Escape, resets on Close and inspector Escape',
    (tester) => fixture.onLinux(() async {
      await fixture.openCanvas(tester);
      await fixture.addImage(tester, zoom: 1);
      final id = await fixture.floatAt(tester, 320, 250);
      core.clearSelection();
      coreChanged(tester);
      await tester.pump();
      final items = core.listEmbeds();
      final picture = items.singleWhere((item) => item.id == id);
      final window = find.byKey(ValueKey('floating-picture-$id'));

      Finder row(int id) => find.byKey(ValueKey('embed-list-row-$id'));
      Future<void> tap(Finder target) async {
        expect(target.hitTestable(), findsOneWidget);
        await tester.tap(target);
        await tester.pumpAndSettle();
      }

      void expectOrder({required bool reversed}) {
        final label = reversed ? 'Back to front' : 'Front to back';
        expect(find.byTooltip('Sort embeds: $label'), findsOneWidget);
        final first = reversed ? items.last : items.first;
        final last = reversed ? items.first : items.last;
        expect(
          tester.getTopLeft(row(first.id)).dy,
          lessThan(tester.getTopLeft(row(last.id)).dy),
        );
      }

      Future<void> reverse() async {
        await tap(find.text('Sort'));
        await tap(find.text('Back to front'));
        expectOrder(reversed: true);
      }

      Future<void> reopen() async {
        expect(row(id), findsNothing);
        await tap(find.byTooltip('Embeds'));
        expectOrder(reversed: false);
      }

      await reopen();
      await reverse();
      expect(window, findsOneWidget);
      await tap(find.descendant(
        of: row(id),
        matching: find.byTooltip('Hide ${picture.name}'),
      ));
      expect(window, findsNothing);
      expectOrder(reversed: true);
      await tap(find.byTooltip('Close embeds'));
      await reopen();
      await reverse();
      await tap(find.text('Sort'));
      expect(find.text('Front to back'), findsOneWidget);
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      expect(find.text('Front to back'), findsNothing);
      expectOrder(reversed: true);
      await press(tester, LogicalKeyboardKey.escape);
      await tester.pumpAndSettle();
      await reopen();
    }),
  );
}
