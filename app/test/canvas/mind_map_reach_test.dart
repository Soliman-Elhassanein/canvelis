import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart' show CanvasPainter;
import 'package:canvelis/embeds/map_control.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/zoom_label.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/map_canvas.dart';
import '../support/memory_store.dart';
import '../support/pump.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final add = find.byTooltip('Add child');
  final collapse = find.byTooltip('Collapse branch');
  final expand = find.byTooltip('Expand branch');
  final surface = find.byWidgetPredicate((widget) => widget is CustomPaint && widget.painter is CanvasPainter);

  BigInt revision(Size size) => RustEngine().frame(size.width, size.height, 0).assistantRevision!;

  core.MindMapOut mapOf(int id, Size size) => core.mindMap(id: id, revision: revision(size))!;

  void change(int id, Size size, core.MapEditIn edit) {
    final turn = core.beginMindMapEdit(id: id, revision: revision(size))!;
    expect(core.editMindMap(turn: turn, edits: [edit], images: []), isNotNull);
  }

  Future<void> named(WidgetTester tester, Size size, String heading) async {
    await blankMap(tester, size);
    await tester.enterText(mapEditor, heading);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
  }

  Future<int> foldedMap(WidgetTester tester, Size size, Offset at) async {
    final id = core.addMindMap(revision: revision(size), name: 'Second', at: (at.dx, at.dy))!;
    final root = mapOf(id, size).root;
    change(id, size, core.MapEditIn(kind: core.MapEditKind.heading, topic: root, text: 'Second'));
    change(
      id,
      size,
      core.MapEditIn(kind: core.MapEditKind.insert, parent: root, index: 0, side: core.BranchSide.right),
    );
    change(id, size, core.MapEditIn(kind: core.MapEditKind.collapse, topic: root, collapsed: true));
    coreChanged(tester);
    await settle(tester);
    return id;
  }

  for (final size in const [Size(375, 740), Size(820, 1100), Size(1280, 800)]) {
    group('at ${size.width}', () {
      testWidgets('one click on another map count saves the draft and expands', (tester) async {
        await named(tester, size, 'First');
        final first = core.listEmbeds().single.id;
        final second = await foldedMap(tester, size, Offset(size.width * .45, size.height * .72));
        await doubleTapAt(tester, tester.getCenter(mapTopic));
        await tester.enterText(mapEditor, 'Changed');
        await tester.pump();
        await tester.tap(expand);
        await settle(tester);
        expect(mapOf(first, size).topics.single.heading, 'Changed');
        expect(mapOf(second, size).topics, hasLength(2));
        expect(find.text('Could not apply this map change.'), findsNothing);
        expect(mapEditor, findsNothing);
        core.undo();
        expect(mapOf(second, size).topics, hasLength(1));
        expect(mapOf(first, size).topics.single.heading, 'Changed');
      });

      testWidgets('a selected topic keeps + and its fold control clear of every panel', (tester) async {
        await named(tester, size, 'Trip');
        final id = core.listEmbeds().single.id;
        await tester.tap(add);
        await settle(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        Rect rootBox() {
          final card = shownCard(size);
          final map = mapOf(id, size);
          final scale = card.width / map.bounds.$3;
          final root = map.topics.firstWhere((topic) => topic.id == map.root).rect;
          return (card.topLeft + Offset(root.$1 - map.bounds.$1, root.$2 - map.bounds.$2) * scale) &
              Size(root.$3, root.$4) * scale;
        }

        final middle = Offset(size.width * .5, size.height * .6) - rootBox().center;
        core.pan(dx: middle.dx, dy: middle.dy);
        coreChanged(tester);
        await settle(tester);
        await tester.tapAt(rootBox().center);
        await settle(tester);
        var checked = 0;
        Future<void> sweep(Finder fold) async {
          for (var y = 70.0; y < size.height - 70; y += 45) {
            for (var x = 20.0; x < size.width - 10; x += 45) {
              final shift = Offset(x, y) - rootBox().center;
              core.pan(dx: shift.dx, dy: shift.dy);
              coreChanged(tester);
              await tester.pump(const Duration(milliseconds: 20));
              await tester.pump(const Duration(milliseconds: 20));
              final box = tester.getRect(mapTopic);
              expect((box.center - Offset(x, y)).distance, lessThan(2));
              final canvas = tester.renderObject(surface.first);
              if (!tester.hitTestOnBinding(box.center).path.any((entry) => entry.target == canvas)) continue;
              checked++;
              expect(add.hitTestable(), findsOneWidget, reason: '+ with the topic at $x, $y');
              expect(fold.hitTestable(), findsOneWidget, reason: 'fold with the topic at $x, $y');
              final faces = [for (final control in [add, fold]) MapControl.faceAt(tester.getCenter(control))];
              for (final label in find.byType(ZoomLabel).evaluate()) {
                final box = label.renderObject! as RenderBox;
                if (!faces.any((box.localToGlobal(Offset.zero) & box.size).overlaps)) continue;
                var painted = true;
                for (RenderObject child = box; child.parent is RenderObject; child = child.parent!) {
                  painted = painted && child.parent!.paintsChild(child);
                }
                expect(painted, isFalse, reason: 'a zoom label covers a control with the topic at $x, $y');
              }
            }
          }
        }

        await sweep(collapse);
        change(id, size, core.MapEditIn(kind: core.MapEditKind.collapse, topic: mapOf(id, size).root, collapsed: true));
        coreChanged(tester);
        await settle(tester);
        await sweep(expand);
        expect(checked, greaterThan(40));
      });

      testWidgets('a new map beside the palette or rail opens clear of both', (tester) async {
        for (final at in [Offset(size.width - 75, size.height * .45), Offset(90, size.height * .24 + 190)]) {
          await armMap(tester, size);
          await tester.tapAt(at);
          await settle(tester);
          await settle(tester);
          expect(mapEditor, findsOneWidget);
          final box = tester.getRect(mapTopic);
          final canvas = tester.renderObject(surface.first);
          for (final corner in [box.topLeft, box.topRight, box.bottomLeft, box.bottomRight]) {
            final inside = Offset.lerp(corner, box.center, .06)!;
            expect(
              tester.hitTestOnBinding(inside).path.any((entry) => entry.target == canvas),
              isTrue,
              reason: '$inside is covered after a click at $at',
            );
          }
          expect(add.hitTestable(), findsOneWidget);
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await settle(tester);
          await tester.pumpWidget(const SizedBox());
        }
      });

      for (final paged in [false, true]) {
        testWidgets('a new map keeps + at its edge and adds a child, paged $paged', (tester) async {
          void expectUsualPlace() {
            final box = tester.getRect(mapTopic);
            expect(add.hitTestable(), findsOneWidget);
            expect((tester.getCenter(add) - box.centerRight - const Offset(5, 0)).distance, lessThan(1));
          }

          await blankMap(tester, size, paged: paged);
          await tester.enterText(mapEditor, 'Journey plan');
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await settle(tester);
          expectUsualPlace();
          await tester.tap(add);
          await settle(tester);
          await tester.enterText(mapEditor, 'Child one');
          await tester.sendKeyEvent(LogicalKeyboardKey.escape);
          await settle(tester);
          final map = shownMap(size);
          final child = map.topics.singleWhere((topic) => topic.heading == 'Child one');
          expect(map.topics.singleWhere((topic) => topic.heading == 'Journey plan').children, [child.id]);
          expect(add.hitTestable(), findsOneWidget);
          if (size.width > 375) expectUsualPlace();
        });
      }

      testWidgets('Move heading shifts a mixed topic heading once, then drags move the topic again', (tester) async {
        await named(tester, size, 'Trip');
        await openTopicMenu(tester);
        expect(find.text('Move heading'), findsNothing);
        await tester.tap(find.text('Rename topic'));
        await settle(tester);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        final pen = await tester.startGesture(tester.getCenter(mapTopic), kind: PointerDeviceKind.stylus);
        await pen.moveBy(const Offset(24, 0));
        await pen.up();
        await settle(tester);
        final before = shownMap(size).topics.single;
        final card = shownCard(size);
        await chooseTopicAction(tester, 'Move heading');
        await tester.dragFrom(tester.getCenter(mapTopic), const Offset(20, 16), kind: PointerDeviceKind.mouse);
        await settle(tester);
        final after = shownMap(size).topics.single;
        expect(after.centered, isFalse);
        expect(after.headingAt.$2 - before.headingAt.$2, greaterThan(5));
        expect(after.items.single.content.ink!.points, before.items.single.content.ink!.points);
        expect((shownCard(size).topLeft - card.topLeft).distance, lessThan(1));
        await tester.dragFrom(tester.getRect(mapTopic).centerLeft + const Offset(14, 0), const Offset(0, 40), kind: PointerDeviceKind.mouse);
        await settle(tester);
        expect(shownMap(size).topics.single.headingAt, after.headingAt);
        expect((shownCard(size).topLeft - card.topLeft - const Offset(0, 40)).distance, lessThan(2));
      });
    });
  }

  testWidgets('a double tap on a tiny topic edits it and adds no child', (tester) async {
    const size = Size(375, 740);
    await named(tester, size, 'Trip');
    final mouse = TestPointer(9, PointerDeviceKind.mouse)..hover(tester.getCenter(mapTopic));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 420)));
    await settle(tester);
    expect(tester.getRect(mapTopic).width, lessThan(32));
    await doubleTapAt(tester, tester.getCenter(mapTopic));
    expect(shownMap(size).topics, hasLength(1));
    expect(tester.widget<TextField>(mapEditor).controller!.text, 'Trip');
  });

  const desk = Size(1280, 800);

  testWidgets('text typed after an autosave is kept when another map count is clicked', (tester) async {
    final autosave = Autosave(MemoryStore());
    await blankMap(tester, desk, autosave: autosave);
    final first = core.listEmbeds().single.id;
    final second = await foldedMap(tester, desk, const Offset(560, 620));
    await tester.enterText(mapEditor, 'Saved');
    await autosave.saveNow();
    await tester.enterText(mapEditor, 'Saved and more');
    await tester.tap(expand);
    await settle(tester);
    expect(mapOf(first, desk).topics.single.heading, 'Saved and more');
    expect(mapOf(second, desk).topics, hasLength(2));
    await autosave.flush();
  });

  testWidgets('a map that changes before the saved frame is not folded by the old click', (tester) async {
    await named(tester, desk, 'First');
    final second = await foldedMap(tester, desk, const Offset(560, 620));
    await doubleTapAt(tester, tester.getCenter(mapTopic));
    await tester.enterText(mapEditor, 'Changed');
    await tester.pump();
    await tester.tap(expand);
    final root = mapOf(second, desk).root;
    change(second, desk, core.MapEditIn(kind: core.MapEditKind.heading, topic: root, text: 'Newer'));
    await settle(tester);
    expect(mapOf(second, desk).topics, hasLength(1));
    await tester.tap(expand);
    await settle(tester);
    expect(mapOf(second, desk).topics, hasLength(2));
  });

  testWidgets('a press elsewhere before the saved frame drops the waiting count click', (tester) async {
    await named(tester, desk, 'First');
    final second = await foldedMap(tester, desk, const Offset(560, 620));
    await doubleTapAt(tester, tester.getCenter(mapTopic));
    await tester.enterText(mapEditor, 'Changed');
    await tester.pump();
    await tester.tap(expand);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await settle(tester);
    expect(mapOf(second, desk).topics, hasLength(1));
  });

  testWidgets('Escape puts Move heading away and a stylus tap leaves the heading alone', (tester) async {
    await named(tester, desk, 'Trip');
    final pen = await tester.startGesture(tester.getCenter(mapTopic), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(24, 0));
    await pen.up();
    await settle(tester);
    final before = shownMap(desk).topics.single.headingAt;
    await chooseTopicAction(tester, 'Move heading');
    await tester.tapAt(tester.getCenter(mapTopic), kind: PointerDeviceKind.stylus);
    await settle(tester);
    expect(shownMap(desk).topics.single.centered, isTrue);
    await chooseTopicAction(tester, 'Move heading');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    expect(mapTopic, findsOneWidget);
    await tester.dragFrom(tester.getCenter(mapTopic), const Offset(0, 50), kind: PointerDeviceKind.mouse);
    await settle(tester);
    expect(shownMap(desk).topics.single.headingAt, before);
    expect(shownMap(desk).topics.single.centered, isTrue);
  });
}
