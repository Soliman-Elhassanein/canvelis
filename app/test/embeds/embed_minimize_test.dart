import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart' show command;
import '../support/floating_embeds.dart' as fixture;
import '../support/pills.dart';
import '../support/pump.dart';

Future<void> showFromEmbeds(WidgetTester tester, int id) async {
  final name = core.listEmbeds().singleWhere((item) => item.id == id).name;
  await command(tester, 'Embeds');
  final row = find.byKey(ValueKey('embed-list-row-$id'));
  final show = find.descendant(of: row, matching: find.byTooltip('Show $name'));
  expect(find.descendant(of: show, matching: find.byIcon(Icons.visibility_off_outlined)), findsOneWidget);
  await tester.tap(show);
  await tester.pumpAndSettle();
  expect(find.descendant(of: row, matching: find.byTooltip('Hide $name')), findsOneWidget);
  await tester.tap(find.byTooltip('Close embeds'));
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('pinned More minimizes beside Delete without removing the embed', (tester) => fixture.onLinux(() async {
    await fixture.openCanvas(tester);
    final id = await fixture.addImage(tester);
    await openPill(tester, id);
    await tester.tap(pillButton(id, 'More'));
    await settlePill(tester);
    expect(find.text('Rename'), findsNothing);
    final minimize = find.byTooltip('Minimize to Embeds');
    expect(tester.getCenter(minimize).dy, closeTo(tester.getCenter(find.text('Delete')).dy, 1));
    await tester.tap(minimize);
    await settlePill(tester);
    final item = core.listEmbeds().single;
    expect(item.id, id);
    expect(item.state, core.FloatingState.minimized);
    expect(find.byTooltip('Restore ${item.name}'), findsNothing);
    await showFromEmbeds(tester, id);
    expect(find.byKey(ValueKey('floating-picture-$id')), findsOneWidget);
  }));

  testWidgets(
    'Embeds restores only the chosen minimized picture without a tray',
    (tester) async {
      await fixture.onLinux(() async {
        await fixture.openCanvas(tester);
        await tester.tap(find.byTooltip('Select'));
        final first = await fixture.floatAt(tester, 320, 250);
        final chosen = fixture.pictureRect(tester, first);
        await tester.tapAt(chosen.center);
        await tester.tapAt(chosen.center);
        await tester.pump();
        await pillAction(tester, first, 'Minimize to Embeds');
        await tester.pump();
        expect(find.byKey(ValueKey('floating-picture-$first')), findsNothing);
        await showFromEmbeds(tester, first);
        expect(fixture.pictureRect(tester, first), chosen);

        final second = await fixture.floatAt(tester, 520, 360);
        for (final id in [first, second]) {
          core.setFloatingEmbedState(
            id: id,
            state: core.FloatingState.minimized,
          );
        }
        coreChanged(tester);
        await tester.pump();
        expect(find.byTooltip('2 minimized pictures'), findsNothing);
        await showFromEmbeds(tester, first);
        expect(fixture.pictureRect(tester, first), chosen);
        expect(core.listEmbeds().singleWhere((item) => item.id == second).state, core.FloatingState.minimized);
      });
    },
  );

  testWidgets(
    'opening another image on a phone minimizes the first and rotations preserve its rect',
    (tester) async {
      await fixture.onLinux(() async {
        const portrait = Size(375, 740);
        await fixture.openCanvas(tester, size: portrait);
        await tester.tap(find.byTooltip('Select'));
        final first = await fixture.floatImage(
          tester,
          at: const Offset(180, 300),
        );
        final chosen = fixture.pictureRect(tester, first);
        final second = await fixture.floatImage(
          tester,
          zoom: 1,
          at: const Offset(240, 500),
        );
        expect(find.byKey(ValueKey('floating-picture-$first')), findsNothing);
        await showFromEmbeds(tester, first);
        expect(find.byKey(ValueKey('floating-picture-$second')), findsNothing);
        final restored = fixture.pictureRect(tester, first);
        expect(restored, chosen);

        for (var i = 0; i < 10; i++) {
          tester.view.physicalSize = const Size(740, 375);
          await tester.pump();
          tester.view.physicalSize = portrait;
          await tester.pump();
          expect(fixture.pictureRect(tester, first), restored);
        }
      });
    },
  );

  testWidgets(
    'Undo restores a floating picture and minimizes the other on a phone',
    (tester) async {
      await fixture.onLinux(() async {
        await fixture.openCanvas(tester);
        await tester.tap(find.byTooltip('Select'));
        final first = await fixture.floatImage(tester);
        final second = await fixture.floatImage(tester, zoom: 1, at: const Offset(950, 670));
        expect(core.pinEmbed(id: first, shown: [120, 220, 128, 96]), isTrue);
        tester.view.physicalSize = const Size(375, 740);
        await tester.pump();
        expect(
          find.byKey(ValueKey('floating-picture-$second')),
          findsOneWidget,
        );

        await tester.tap(find.byTooltip('Undo'));
        await tester.pump();
        expect(find.byKey(ValueKey('floating-picture-$first')), findsOneWidget);
        expect(find.byKey(ValueKey('floating-picture-$second')), findsNothing);
        expect(
          core.listEmbeds().firstWhere((item) => item.id == second).state,
          core.FloatingState.minimized,
        );
      });
    },
  );
}
