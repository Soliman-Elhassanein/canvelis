import 'package:canvelis/kit/buttons.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/embed_access.dart' show announcements, command, press;
import '../../support/floating_embeds.dart' as fixture;
import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/text_boxes.dart' show loadTextFonts;

Finder row(String step) => find.byKey(ValueKey('layer-$step'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());
  setUpAll(loadTextFonts);

  testWidgets('the phone ink bar clears the gauge and commands use the same room', (tester) => fixture.onLinux(() async {
    await fixture.openCanvas(tester, size: const Size(375, 812));
    await tester.tap(find.byTooltip('Select'));
    await tester.pump();
    core.setTool(tool: core.Tool.draw);
    for (final x in [165.0, 205.0]) {
      core.pointerDown(id: BigInt.one, x: x, y: 390, tUs: BigInt.zero);
      core.pointerMove(id: BigInt.one, x: 375 - x, y: 430, tUs: BigInt.from(10000));
      core.pointerUp(id: BigInt.one, tUs: BigInt.from(20000));
    }
    core.setTool(tool: core.Tool.select);
    coreChanged(tester);
    await tester.pump();
    await tester.tapAt(const Offset(185, 410));
    await tester.pump();
    final bar = tester.getRect(find.byType(SelectionActionBar));
    expect(bar.overlaps(tester.getRect(find.byType(DepthGauge))), isFalse);
    await press(tester, LogicalKeyboardKey.keyK, LogicalKeyboardKey.controlLeft);
    await tester.pump(const Duration(milliseconds: 250));
    await tester.enterText(find.byType(TextField), 'Move');
    await tester.pump();
    expect(find.text('Move up'), findsNothing);
    expect(find.text('Move to top'), findsNothing);
    expect(find.text('Move to bottom'), findsOneWidget);
    await tester.tap(find.text('Move down'));
    await tester.pump(const Duration(milliseconds: 250));
    expect(core.selectionLayerRoom().above, isTrue);
  }));

  for (final size in [const Size(375, 812), const Size(820, 1180), const Size(1280, 800)]) {
    testWidgets('ink and mixed bars fit near the edges with large text at $size', (tester) => fixture.onLinux(() async {
      tester.platformDispatcher.textScaleFactorTestValue = 1.6;
      addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);
      await fixture.openCanvas(tester, size: size);
      await tester.tap(find.byTooltip('Select'));
      await tester.pump();
      final viewport = Offset.zero & size;
      for (final mixed in [false, true]) {
        for (final at in [const Offset(105, 160), Offset(size.width - 80, size.height - 155)]) {
          core.loadScene(seed: BigInt.zero, strokes: 0);
          if (mixed) await fixture.addImage(tester, zoom: 1, at: at);
          void line(core.Tool tool, Offset a, Offset b) {
            core.setTool(tool: tool);
            core.pointerDown(id: BigInt.one, x: a.dx, y: a.dy, tUs: BigInt.zero);
            core.pointerMove(id: BigInt.one, x: b.dx, y: b.dy, tUs: BigInt.from(10000));
            core.pointerUp(id: BigInt.one, tUs: BigInt.from(20000));
          }
          line(core.Tool.draw, at.translate(0, -120), at.translate(0, 120));
          line(core.Tool.draw, at.translate(-35, 0), at.translate(35, 0));
          core.setSelectMode(mode: core.SelectMode.rectangle);
          line(core.Tool.select, at.translate(-50, -40), at.translate(50, 40));
          coreChanged(tester);
          await tester.pump();
          expect(core.selectionCount(), mixed ? 2 : 1);
          final bar = tester.getRect(find.byType(SelectionActionBar));
          expect(viewport.intersect(bar), bar);
          await tester.tap(find.byTooltip('Layer: move up or down'));
          await tester.pump();
          final menu = tester.getRect(find.byType(LayerMenu));
          expect(viewport.intersect(menu), menu);
          expect(find.textContaining(mixed ? '2 items' : '1 stroke'), findsOneWidget);
          if (mixed) {
            await tester.tap(row('down'));
            await tester.pump();
            expect(core.selectionCount(), 2);
            expect(find.text('2 items · at the bottom'), findsOneWidget);
          }
          await press(tester, LogicalKeyboardKey.escape);
        }
      }
    }));
  }

  for (final size in [const Size(375, 812), const Size(820, 1180), fixture.desktop]) {
    testWidgets(
      'pinned layer menu follows touching ink at $size',
      (tester) => fixture.onLinux(() async {
        final spoken = announcements(tester);
        await fixture.openCanvas(tester, size: size);
        await tester.tap(find.byTooltip('Select'));
        await tester.pump();
        final center = size.center(Offset.zero);
        final id = await fixture.addImage(tester, at: center);
        final name = core.listEmbeds().single.name;
        Future<void> open() async {
          core.setTool(tool: core.Tool.select);
          core.selectEmbeds(ids: [id]);
          coreChanged(tester);
          await tester.pump();
          await pillAction(tester, id, 'Layer');
          await tester.pump();
        }

        Future<void> draw(int n) async {
          await press(tester, LogicalKeyboardKey.escape);
          core.setTool(tool: core.Tool.draw);
          final pen = BigInt.from(n);
          core.pointerDown(id: pen, x: center.dx - 12, y: center.dy, tUs: BigInt.zero);
          core.pointerMove(id: pen, x: center.dx + 12, y: center.dy, tUs: BigInt.from(10000));
          core.pointerUp(id: pen, tUs: BigInt.from(20000));
          await open();
        }

        void check(bool above, bool below, String place) {
          bool enabled(String step) => tester.widget<KitPress>(row(step)).press != null;
          expect(find.text('$name · $place'), findsOneWidget);
          expect((enabled('top'), enabled('bottom')), (above, below));
          expect((enabled('up'), enabled('down')), (above, below));
        }

        await open();
        expect(find.text('Nothing touches this, so there is no order to change.'), findsOneWidget);
        await draw(1);
        check(true, false, 'at the bottom');
        await tester.tap(row('top'));
        await tester.pump();
        check(false, true, 'on top');
        expect(spoken, contains('$name moved to top: on top.'));
        await draw(2);
        check(true, true, '1 of 1 from the top');
        await tester.tap(row('bottom'));
        await tester.pump();
        check(true, false, 'at the bottom');
        expect(spoken, contains('$name moved to bottom: at the bottom.'));
      }),
    );

    testWidgets(
      'layer list counts at $size',
      (tester) => fixture.onLinux(() async {
        await fixture.openCanvas(tester, size: size);
        for (var i = 0; i < 5; i++) {
          await fixture.addImage(tester, zoom: 1);
        }
        await command(tester, 'Embeds');
        for (var i = 1; i <= 5; i++) {
          expect(find.textContaining(' · $i of 5'), findsOneWidget);
        }
        expect(find.textContaining('from the top'), findsNothing);
      }),
    );

    testWidgets(
      'floating moves use overlap at $size',
      (tester) => fixture.onLinux(() async {
        await fixture.openCanvas(tester, size: size);
        for (var i = 0; i < 3; i++) {
          final id = await fixture.addImage(tester, zoom: 1);
          if (i == 0 || (i == 1 && size.width > 375)) {
            core.floatEmbed(id: id);
            core.moveFloatingEmbed(id: id, rect: [100.0 + 350 * i, 300, 180, 160], commit: true);
          }
        }
        coreChanged(tester);
        await tester.pump();
        await command(tester, 'Embeds');
        final first = core.listEmbeds().firstWhere((item) => item.floating);
        final item = find.byKey(ValueKey('embed-list-row-${first.id}'));
        await tester.tap(find.descendant(of: item, matching: find.byTooltip('Layer of ${first.name}')));
        await tester.pump();
        if (size.width == 375) {
          expect(find.text('Only one floating image can be open on a phone.'), findsOneWidget);
          await press(tester, LogicalKeyboardKey.escape);
          expect(find.textContaining(' · 1 of 2'), findsOneWidget);
          return;
        }
        bool enabled(String step) => tester.widget<KitPress>(row(step)).press != null;
        expect((enabled('top'), enabled('bottom')), (false, false));
        expect((enabled('up'), enabled('down')), (false, true));
      }),
    );
  }
}
