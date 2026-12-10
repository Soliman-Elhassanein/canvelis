import 'dart:async';

import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/screens/canvas_dock.dart';

/// Color and brush of every committed run, in draw order.
List<(int, bool)> committedRuns(Size size) {
  core.invalidateTiles();
  final frame = core.frame(width: size.width, height: size.height, frameIntervalUs: BigInt.from(16_667));
  return [
    for (final tile in frame.tiles)
      for (final run in tile.changedStyles ?? const <Never>[]) (run.color, run.isHighlighter),
  ];
}

Finder get popover => find.byType(DrawingStylePopover);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late DeviceSettings saved;

  Future<void> open(WidgetTester tester, Size size, DeviceSettings settings, {ThemeData? theme}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    saved = settings;
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: CanvasScreen(
        inkLayer: false,
        settings: settings,
        onUpdateSettings: (next) async => saved = next,
      ),
    ));
    await tester.pump();
  }

  Future<void> draw(WidgetTester tester, Offset from, Offset to) async {
    final gesture = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
    await tester.pump();
    await gesture.moveTo(Offset.lerp(from, to, 0.5)!);
    await tester.pump();
    await gesture.moveTo(to);
    await tester.pump();
    await gesture.up();
    await tester.pump();
  }

  const settings = DeviceSettings(penPopupShown: true, defaultToolPosition: ToolPosition.left);
  const desktop = Size(1440, 900);

  testWidgets('one tap switches tools, a second opens the controls, drawing closes them and still draws',
    (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(popover, findsNothing, reason: 'the first tap only selects the tool');
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(popover, findsOneWidget);
    expect(find.text('Highlighter color'), findsOneWidget);

    await tester.tap(find.byTooltip('Blue'));
    await tester.pump();
    expect(popover, findsOneWidget, reason: 'choosing a color keeps the controls open');
    await draw(tester, const Offset(700, 450), const Offset(900, 450));
    expect(popover, findsNothing);
    expect(committedRuns(desktop), [(0xFF38BDF8, true)], reason: 'the stroke that closed the controls is drawn');

    await tester.pump(const Duration(milliseconds: 500));
    expect(saved.highlighterColor, 0xFF38BDF8);
    expect((saved.penColor, saved.penWidth), (0xFF202020, 3.0), reason: 'the pen keeps its own choice');
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('each tool keeps its own color and size across switches and a restart', (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('Red'));
    await tester.pump();
    await tester.tap(find.byTooltip('1.5 px'));
    await tester.pump();
    expect(find.text('1.5 px'), findsOneWidget, reason: 'the slider value shows the chosen size');

    await tester.tap(find.byTooltip('Highlighter'));
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(find.text('Yellow'), findsOneWidget);
    await tester.tap(find.byTooltip('40 px'));
    await tester.pump();
    await tester.tap(find.byTooltip('Eraser'));
    await tester.pump();
    expect(popover, findsNothing, reason: 'choosing the eraser closes the controls');
    await tester.tap(find.byTooltip('Pen'));
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.text('Red'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 500));
    expect((saved.penColor, saved.penWidth), (0xFFD93025, 1.5));
    expect((saved.highlighterColor, saved.highlighterWidth), (0xFFF5C518, 40.0));

    final restarted = saved;
    await tester.pumpWidget(const SizedBox.shrink());
    final semantics = tester.ensureSemantics();
    await open(tester, desktop, restarted);
    expect(find.bySemanticsLabel(RegExp(r'^Pen, Red, 1\.5 px')), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp(r'^Highlighter, Yellow, 40 px')), findsOneWidget);
    await draw(tester, const Offset(700, 450), const Offset(900, 450));
    expect(committedRuns(desktop), [(0xFFD93025, false)]);
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the newest brush choice wins even when an older save finishes last', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = desktop;
    addTearDown(tester.view.reset);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final pending = <Completer<void>>[];
    var shown = settings;
    late StateSetter rebuild;
    await tester.pumpWidget(MaterialApp(home: StatefulBuilder(builder: (context, setState) {
      rebuild = setState;
      return CanvasScreen(
        inkLayer: false,
        settings: shown,
        onUpdateSettings: (next) async {
          final done = Completer<void>();
          pending.add(done);
          await done.future;
          rebuild(() => shown = next);
          return next;
        },
      );
    })));
    await tester.pump();
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    await tester.tap(find.byTooltip('Red'));
    await tester.pump(const Duration(milliseconds: 450));
    await tester.tap(find.byTooltip('Blue'));
    await tester.pump(const Duration(milliseconds: 450));
    while (pending.isNotEmpty) {
      pending.removeLast().complete();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 1));
    }
    expect(shown.penColor, 0xFF1E64E8, reason: 'the last save holds the last choice');
    expect(find.text('Blue'), findsOneWidget);
    await draw(tester, const Offset(700, 450), const Offset(900, 450));
    expect(committedRuns(desktop), [(0xFF1E64E8, false)]);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('the highlighter controls choose what overlapping highlights do', (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(find.text('When highlighters overlap'), findsNothing, reason: 'pen controls have no overlap choice');
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.tap(find.byTooltip('Highlighter'));
    await tester.pump();
    expect(find.text('When highlighters overlap'), findsOneWidget);
    expect(find.text('Blend together'), findsOneWidget);
    await tester.tap(find.text('Blend together'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('Get darker').last);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    expect(popover, findsOneWidget, reason: 'choosing from the list keeps the controls open');
    expect(find.text('Get darker'), findsOneWidget);
    expect(saved.highlighterOverlap, HighlighterOverlap.darken);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('a tap outside the controls closes them', (tester) async {
    await open(tester, desktop, settings);
    await tester.tap(find.byTooltip('Pen'));
    await tester.pump();
    expect(popover, findsOneWidget);
    await tester.tap(find.byTooltip('More'));
    await tester.pump();
    expect(popover, findsNothing);
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('controls fit every screen and dock edge with 48 px targets, tooltips and labels',
    (tester) async {
    final semantics = tester.ensureSemantics();
    const sizes = [Size(375, 740), Size(820, 1180), Size(1180, 820), Size(1440, 900)];
    for (final size in sizes) {
      for (final position in ToolPosition.values) {
        for (final (tool, theme) in [
          ('Pen', CanvelisTheme.light()),
          ('Pen', CanvelisTheme.dark()),
          ('Highlighter', CanvelisTheme.light()),
        ]) {
          await open(tester, size, DeviceSettings(penPopupShown: true, defaultToolPosition: position), theme: theme);
          await tester.tap(find.byTooltip(tool));
          if (tool == 'Highlighter') await tester.tap(find.byTooltip(tool));
          await tester.pump();
          final where = '$size ${position.name} $tool ${theme.brightness.name}';
          expect(tester.takeException(), isNull, reason: where);
          final box = tester.getRect(popover);
          final dock = tester.getRect(find.byType(CanvasDock));
          final top = tester.getRect(
            find.descendant(of: find.byType(CanvasTopBar), matching: find.byType(Material)).first);
          expect(Offset.zero & size, _contains(box), reason: '$where popover $box');
          expect(box.overlaps(dock), isFalse, reason: '$where popover $box dock $dock');
          expect(box.overlaps(top), isFalse, reason: '$where popover $box top bar $top');

          final targets = [
            ...find.descendant(of: popover, matching: find.byType(InkResponse)).evaluate(),
            ...find.descendant(of: popover, matching: find.byType(OutlinedButton)).evaluate(),
          ];
          expect(targets.length, (tool == 'Pen' ? 7 : 5) + 4 + 1, reason: '$where: colors, sizes and +');
          expect(find.descendant(of: popover, matching: find.byTooltip('Add a color')), findsOneWidget, reason: where);
          expect(find.bySemanticsLabel('Add a ${tool.toLowerCase()} color'), findsOneWidget, reason: where);
          for (final target in targets) {
            final rect = tester.getRect(find.byWidget(target.widget));
            expect(rect.width >= 48 && rect.height >= 48, isTrue, reason: '$where target $rect');
          }
          final presets = tool == 'Pen' ? DrawingPresets.pen : DrawingPresets.highlighter;
          for (final (name, _) in presets.colors) {
            expect(find.descendant(of: popover, matching: find.byTooltip(name)), findsOneWidget, reason: where);
            expect(find.bySemanticsLabel('$tool color $name'), findsOneWidget, reason: where);
          }
          expect(find.bySemanticsLabel(RegExp('^$tool, .* px, tap again for color and size')),
            findsOneWidget, reason: where);
        }
      }
    }
    semantics.dispose();
    await tester.pumpWidget(const SizedBox.shrink());
  });
}

Matcher _contains(Rect inner) => predicate<Rect>(
  (outer) => outer.left <= inner.left && outer.top <= inner.top &&
    outer.right >= inner.right && outer.bottom >= inner.bottom,
  'contains $inner');
