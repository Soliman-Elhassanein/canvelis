import 'dart:ui' as ui;

import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/kit/menus.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/floating_embeds.dart' show settings;
import '../../support/text_boxes.dart' show keep, loadTextFonts, openCanvas;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
    await (FontLoader('InstrumentSerif')..addFont(rootBundle.load('assets/fonts/InstrumentSerif-Regular.ttf'))).load();
  });

  final draft = find.byKey(const ValueKey('assistant-draft'));
  final frame = find.byKey(const ValueKey('assistant-frame'));
  final card = find.byKey(const ValueKey('assistant-card'));
  final resize = find.byKey(const ValueKey('assistant-resize'));
  final scale = find.byKey(const ValueKey('assistant-scale'));
  final edge = find.byKey(const ValueKey('assistant-draft-edge'));
  final pill = find.byKey(const ValueKey('embed-pill-assistant'));
  final face = find.byKey(const ValueKey('embed-pill-face-assistant'));
  final skills = find.byTooltip('Skills');

  Future<void> tap(WidgetTester tester, Finder finder) async {
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> drag(WidgetTester tester, Finder finder, Offset by) async {
    await tester.drag(finder, by, kind: ui.PointerDeviceKind.mouse);
    await tester.pumpAndSettle();
  }

  Future<void> start(WidgetTester tester, Size size) async {
    await openCanvas(tester, size: size, settings: settings);
    await tap(tester, find.byTooltip('Assistant'));
  }

  Future<void> place(WidgetTester tester, String placement, Offset by) async {
    if (placement == 'docked') return;
    await drag(tester, find.text('Assistant'), by);
    if (placement == 'pinned') await tap(tester, find.byTooltip('Pin to canvas'));
  }

  for (final size in [const Size(820, 1024), const Size(1440, 900)]) {
    for (final placement in ['docked', 'floating', 'pinned']) {
      testWidgets('dragging the lower right corner changes both sides while $placement at ${size.width}', (tester) async {
        await start(tester, size);
        await place(tester, placement, const Offset(-260, 60));
        await drag(tester, resize, const Offset(-60, -140));
        final small = tester.getRect(frame);
        expect(small.width, closeTo(320, .01));
        await drag(tester, resize, const Offset(140, 70));
        final grown = tester.getRect(frame);
        expect(grown.width, closeTo(460, .01));
        expect(grown.height, closeTo(small.height + 70, .01));
        expect(grown.right, lessThanOrEqualTo(size.width));
        if (placement != 'docked') expect(grown.topLeft, offsetMoreOrLessEquals(small.topLeft, epsilon: .01));
        expect(scale, placement == 'docked' ? findsNothing : findsOneWidget);
        await keep(tester, 'frame-$placement-${size.width}');
        expect(core.debugSessionStats().strokeCount, BigInt.zero);
      });
    }
  }

  testWidgets('a docked panel keeps growing away from the screen edge', (tester) async {
    await start(tester, const Size(1440, 900));
    final docked = tester.getRect(frame);
    await drag(tester, resize, const Offset(60, 0));
    await drag(tester, resize, const Offset(60, 0));
    final grown = tester.getRect(frame);
    expect(grown.width, closeTo(docked.width + 120, .01));
    expect(grown.right, closeTo(docked.right, .01));
    for (var i = 0; i < 3; i++) {
      await drag(tester, resize, const Offset(900, 0));
    }
    expect(tester.getRect(frame).left, greaterThanOrEqualTo(0));
    expect(tester.takeException(), isNull);
  });

  for (final placement in ['floating', 'pinned']) {
    testWidgets('the lower left arrow scales the $placement panel around its right edge', (tester) async {
      await start(tester, const Size(1440, 900));
      await place(tester, placement, const Offset(-300, 90));
      await drag(tester, resize, const Offset(-60, -140));
      final before = tester.getRect(card);
      final words = tester.getRect(draft);
      await drag(tester, scale, Offset(before.width * .25, -before.height * .25));
      final after = tester.getRect(card);
      expect(after.topRight, offsetMoreOrLessEquals(before.topRight, epsilon: .01));
      expect(after.width, closeTo(before.width * .75, .1));
      expect(after.height / after.width, closeTo(before.height / before.width, .001));
      expect(tester.getRect(draft).height, closeTo(words.height * .75, .1));
      await drag(tester, scale, const Offset(900, -900));
      expect(tester.getRect(card).shortestSide, greaterThanOrEqualTo(95.9));
      await drag(tester, scale, const Offset(-2000, 2000));
      if (placement == 'floating') {
        expect((Offset.zero & const Size(1440, 900)).contains(tester.getRect(frame).topLeft), isTrue);
        expect((Offset.zero & const Size(1440, 900)).contains(tester.getRect(frame).bottomRight), isTrue);
      }
      expect(tester.takeException(), isNull);
    });
  }

  for (final width in [375.0, 820.0, 1440.0]) {
    testWidgets('the panel wears the shared embed pill, corners and outline at $width', (tester) async {
      await start(tester, Size(width, 812));
      expect(find.byType(EmbedPill), findsOneWidget);
      expect(tester.getSize(face).height, 38);
      expect(tester.getRect(pill).bottom, lessThanOrEqualTo(tester.getRect(card).top));
      BoxDecoration outer() => tester.widget<Container>(card).decoration! as BoxDecoration;
      expect(outer().borderRadius, const BorderRadius.all(pillRadius));
      expect(tester.widget<Container>(card).foregroundDecoration, BrandTokens.of(tester.element(card)).pillOutline);
      expect(tester.getCenter(resize), offsetMoreOrLessEquals(tester.getBottomLeft(card) + Offset(tester.getSize(card).width, 0), epsilon: .01));
      await keep(tester, 'pill-open-$width');
      await tester.tapAt(const Offset(40, 300));
      await tester.pumpAndSettle();
      expect(tester.getSize(face), const Size(40, 5));
      expect(find.byType(EmbedCornerMark), findsNothing);
      expect(draft, findsOneWidget);
      await keep(tester, 'pill-closed-$width');
      await tap(tester, pill);
      expect(find.byTooltip('Minimize assistant').hitTestable(), findsOneWidget);
      await place(tester, 'floating', const Offset(-20, -60));
      for (final label in ['Pin to canvas', 'Dock assistant', 'Minimize assistant']) {
        expect(find.byTooltip(label).hitTestable(), findsOneWidget);
      }
      for (final corner in EmbedCorner.values) {
        expect(
          tester.getCenter(corner == EmbedCorner.lowerLeft ? scale : resize),
          offsetMoreOrLessEquals(EmbedCornerMark.centered(corner, tester.getRect(card)).center, epsilon: .01),
        );
      }
      await keep(tester, 'pill-floating-$width');
      await tap(tester, find.byTooltip('Minimize assistant'));
      expect(draft, findsNothing);
      expect(pill, findsNothing);
    });

    testWidgets('dragging the writing edge grows and shrinks the draft within the panel at $width', (tester) async {
      await start(tester, Size(width, 812));
      await tester.enterText(draft, 'Keep typing');
      final field = tester.widget<TextField>(draft);
      expect(field.focusNode!.hasFocus, isTrue);
      final before = tester.getRect(draft);
      final model = find.byKey(const ValueKey('assistant-model'));
      await drag(tester, edge, const Offset(0, -60));
      final grown = tester.getRect(draft);
      expect(grown.height, closeTo(before.height + 60, .01));
      expect(grown.bottom, closeTo(before.bottom, .01));
      expect(field.focusNode!.hasFocus, isTrue);
      final input = find.descendant(of: draft, matching: find.byType(EditableText));
      final editable = tester.state<EditableTextState>(input).renderEditable;
      final line = editable.getLocalRectForCaret(const TextPosition(offset: 0));
      expect(editable.localToGlobal(line.topLeft).dy, greaterThanOrEqualTo(grown.top + 4));
      await keep(tester, 'writing-$width');
      await drag(tester, edge, const Offset(0, -2000));
      expect(tester.getRect(draft).height, greaterThan(grown.height));
      expect(tester.getRect(model).top, greaterThanOrEqualTo(tester.getRect(card).top));
      await drag(tester, resize, const Offset(0, -2000));
      expect(tester.getRect(model).top, greaterThanOrEqualTo(tester.getRect(card).top));
      await drag(tester, edge, const Offset(0, 2000));
      expect(tester.getRect(draft).height, 56);
      expect(field.controller!.text, 'Keep typing');
      expect(tester.takeException(), isNull);
      expect(core.debugSessionStats().strokeCount, BigInt.zero);
    });
  }

  testWidgets('a canceled writing edge drag restores the draft height and keeps focus', (tester) async {
    await start(tester, const Size(1440, 900));
    await tester.enterText(draft, 'Keep typing');
    final gesture = await tester.startGesture(tester.getCenter(edge), kind: ui.PointerDeviceKind.mouse);
    await gesture.moveBy(const Offset(0, -80));
    await tester.pump();
    expect(tester.getRect(draft).height, 136);
    await gesture.cancel();
    await tester.pump();
    expect(tester.getRect(draft).height, 56);
    expect(tester.widget<TextField>(draft).focusNode!.hasFocus, isTrue);
  });

  testWidgets('the panel handle and resize arrow step from assistive technology', (tester) async {
    final semantics = tester.ensureSemantics();
    await start(tester, const Size(1440, 900));
    await place(tester, 'floating', const Offset(-300, 60));
    Future<void> act(String label, ui.SemanticsAction action) async {
      final node = tester.getSemantics(find.bySemanticsLabel(label));
      expect(node.getSemanticsData().hasAction(action), isTrue, reason: label);
      node.owner!.performAction(node.id, action);
      await tester.pumpAndSettle();
    }

    final before = tester.getSize(frame);
    await act('Resize assistant', ui.SemanticsAction.increase);
    expect(tester.getSize(frame).width, closeTo(before.width + 24, .01));
    await act('Resize assistant, keeping its shape', ui.SemanticsAction.decrease);
    expect(tester.getSize(frame).width, lessThan(before.width + 24));
    await act('Resize writing area', ui.SemanticsAction.increase);
    expect(tester.getSize(draft).height, greaterThan(60));
    await act('Hide actions for Assistant', ui.SemanticsAction.tap);
    expect(find.byTooltip('Minimize assistant'), findsNothing);
    await act('Show actions for Assistant', ui.SemanticsAction.tap);
    expect(find.byTooltip('Minimize assistant'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('choosing a skill opens below its button and keeps the panel controls', (tester) async {
    await start(tester, const Size(1440, 900));
    await place(tester, 'floating', const Offset(-200, 40));
    final button = tester.getRect(skills);
    await tap(tester, skills);
    final item = find.byType(KitMenuItem<VoidCallback>);
    expect(tester.getRect(item.first).top, greaterThanOrEqualTo(button.bottom));
    await keep(tester, 'skills-below');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(item, findsNothing);
    expect(find.byTooltip('Dock assistant'), findsOneWidget);
  });
}
