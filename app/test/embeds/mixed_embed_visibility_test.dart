import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pdf_windows.dart' as pdf;
import '../support/pump.dart' show coreChanged;
import '../support/text_boxes.dart' show frames, loadTextFonts;

void main() {
  pdf.setUpPdfWindows();
  setUpAll(loadTextFonts);

  for (final width in [375, 820, 1280]) {
    testWidgets('sorted eyes and Go to distinguish a same-name PDF and recorder at $width', (tester) async {
      final document = pdf.add();
      final name = core.listEmbeds().single.name;
      expect(core.setFloatingEmbedState(id: document, state: core.FloatingState.minimized), isTrue);
      await pdf.open(tester, size: Size(width.toDouble(), 800), settings: DeviceSettings(
        canvasFolder: pdf.folder.path, penPopupShown: true, floatingPaletteVisible: false,
      ));
      try {
        final recorder = core.addRecorder()!;
        expect(core.renameEmbed(id: recorder, name: name), isTrue);
        expect(core.setFloatingEmbedState(id: recorder, state: core.FloatingState.minimized), isTrue);
        coreChanged(tester);
        await frames(tester);

        Finder row(int id) => find.byKey(ValueKey('embed-list-row-$id'));
        Finder action(int id, String label) => find.descendant(of: row(id), matching: find.byTooltip('$label $name'));
        final box = find.byKey(ValueKey('pinned-recorder-$recorder'));

        Future<void> tap(Finder target) async {
          expect(target.hitTestable(), findsOneWidget);
          await tester.tap(target);
          await frames(tester);
        }

        Future<void> openList() async {
          if (width == 375) {
            await tap(find.byKey(const ValueKey('dock-more-options')));
            await tap(find.byKey(const ValueKey('dock-embeds')));
          } else {
            await tap(find.byTooltip('Embeds'));
          }
        }

        void expectState(core.FloatingState documentState, core.FloatingState? recorderState, {int selected = 0}) {
          final items = core.listEmbeds();
          expect(items.map((item) => item.id), [document, recorder]);
          expect(items.first.floating, isTrue);
          expect(items.first.state, documentState);
          expect(items.last.floating, isFalse);
          expect(items.last.state, recorderState);
          expect(pdf.window(document), documentState == core.FloatingState.open ? findsOneWidget : findsNothing);
          expect(box, recorderState == null ? findsOneWidget : findsNothing);
          expect(core.selectionCount(), selected);
        }

        void expectTypeOrder() {
          expect(find.byTooltip('Sort embeds: Type'), findsOneWidget);
          expect(tester.getTopLeft(row(recorder)).dy, lessThan(tester.getTopLeft(row(document)).dy));
        }

        void expectDefaultOrder() {
          expect(find.byTooltip('Sort embeds: Front to back'), findsOneWidget);
          expect(tester.getTopLeft(row(document)).dy, lessThan(tester.getTopLeft(row(recorder)).dy));
        }

        await openList();
        expectDefaultOrder();
        await tap(find.text('Sort'));
        await tap(find.text('Type'));
        expectState(core.FloatingState.minimized, core.FloatingState.minimized);
        expectTypeOrder();
        await tap(action(recorder, 'Show'));
        expectState(core.FloatingState.minimized, null);
        expectTypeOrder();
        await tap(action(recorder, 'Hide'));
        expectState(core.FloatingState.minimized, core.FloatingState.minimized);
        expectTypeOrder();
        await tap(action(document, 'Show'));
        expectState(core.FloatingState.open, core.FloatingState.minimized);
        expectTypeOrder();
        await tap(action(document, 'Hide'));
        expectState(core.FloatingState.closed, core.FloatingState.minimized);
        expectTypeOrder();
        await tap(action(recorder, 'Go to'));
        expectState(core.FloatingState.closed, null, selected: 1);
        if (width == 375) {
          expect(row(recorder), findsNothing);
          await openList();
          expectDefaultOrder();
        } else {
          expectTypeOrder();
        }
        await tap(action(recorder, 'Hide'));
        expectState(core.FloatingState.closed, core.FloatingState.minimized);
        await tap(action(document, 'Go to'));
        expectState(core.FloatingState.open, core.FloatingState.minimized);
        expect(row(document), width == 375 ? findsNothing : findsOneWidget);
        if (width != 375) {
          expectTypeOrder();
          await tap(find.byTooltip('Close embeds'));
          expect(row(document), findsNothing);
          await openList();
          expectDefaultOrder();
        }
      } finally {
        await pdf.close(tester);
      }
    });
  }
}
