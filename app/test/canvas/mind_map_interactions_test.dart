import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/map_canvas.dart';
import '../support/pump.dart';

core.MapTopicOut named(core.MindMapOut map, String heading) => map.topics.singleWhere((t) => t.heading == heading);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final add = find.byTooltip('Add child');
  final collapse = find.byTooltip('Collapse branch');
  final expand = find.byTooltip('Expand branch');

  Future<void> child(WidgetTester tester, String heading) async {
    await tester.tap(add);
    await settle(tester);
    await tester.enterText(mapEditor, heading);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
  }

  Future<void> root(WidgetTester tester, Size size) async {
    await blankMap(tester, size);
    await tester.enterText(mapEditor, 'Japan trip');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
  }

  Future<void> zoomOutOnPhone(WidgetTester tester, Size size) async {
    if (size.width > 500) return;
    final mouse = TestPointer(9, PointerDeviceKind.mouse)..hover(tester.getCenter(mapTopic));
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, 130)));
    await settle(tester);
  }

  Offset centerOf(Size size, core.MapTopicOut topic) {
    final card = shownCard(size);
    final map = shownMap(size);
    final scale = card.width / map.bounds.$3;
    return card.topLeft +
        Offset(topic.rect.$1 - map.bounds.$1 + topic.rect.$3 / 2, topic.rect.$2 - map.bounds.$2 + topic.rect.$4 / 2) *
            scale;
  }

  for (final size in const [Size(375, 740), Size(820, 1100), Size(1280, 800)]) {
    group('at ${size.width}', () {
      testWidgets('the Mind Map tool waits for a click and centres the topic there', (tester) async {
        await armMap(tester, size);
        expect(core.listEmbeds(), isEmpty);
        final at = Offset(size.width * .36, size.height * .6);
        await tester.tapAt(at);
        await settle(tester);
        expect(core.listEmbeds(), hasLength(1));
        expect(mapEditor, findsOneWidget);
        expect((tester.getCenter(mapTopic) - at).distance, lessThan(1.5));
      });

      testWidgets('+ adds one connected child and its heading is ready to type', (tester) async {
        await root(tester, size);
        await child(tester, 'Food');
        final map = shownMap(size);
        expect(map.topics, hasLength(2));
        expect(named(map, 'Japan trip').children, [named(map, 'Food').id]);
      });

      testWidgets('one click selects and a double-click edits the text', (tester) async {
        await root(tester, size);
        final at = tester.getCenter(mapTopic);
        await tester.tapAt(at);
        await settle(tester);
        expect(mapEditor, findsNothing);
        await doubleTapAt(tester, at);
        expect(tester.widget<TextField>(mapEditor).controller!.text, 'Japan trip');
      });

      testWidgets('dragging a topic moves its branch and one Undo returns it', (tester) async {
        await root(tester, size);
        await zoomOutOnPhone(tester, size);
        await child(tester, 'Food');
        await child(tester, 'Ramen');
        await tester.tapAt(centerOf(size, named(shownMap(size), 'Food')));
        await settle(tester);
        final before = shownMap(size);
        await tester.dragFrom(tester.getCenter(mapTopic), const Offset(0, 170));
        await settle(tester);
        final after = shownMap(size);
        final food = named(after, 'Food');
        expect(food.manual, isNotNull);
        final moved = food.rect.$2 - named(before, 'Food').rect.$2;
        expect(moved, greaterThan(20));
        expect(named(after, 'Ramen').rect.$2 - named(before, 'Ramen').rect.$2, closeTo(moved, 1));
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await settle(tester);
        expect(named(shownMap(size), 'Food').manual, isNull);
        expect(named(shownMap(size), 'Food').rect, named(before, 'Food').rect);
      });

      testWidgets('dragging onto another topic changes the parent', (tester) async {
        await root(tester, size);
        await zoomOutOnPhone(tester, size);
        await child(tester, 'Food');
        await tester.tapAt(centerOf(size, named(shownMap(size), 'Japan trip')));
        await settle(tester);
        await child(tester, 'Places');
        final map = shownMap(size);
        await tester.dragFrom(
          centerOf(size, named(map, 'Places')),
          centerOf(size, named(map, 'Food')) - centerOf(size, named(map, 'Places')),
        );
        await settle(tester);
        final after = shownMap(size);
        expect(named(after, 'Food').children, [named(after, 'Places').id]);
        expect(named(after, 'Japan trip').children, [named(after, 'Food').id]);
      });

      testWidgets('dragging from + leaves a connected branch where it is dropped', (tester) async {
        await root(tester, size);
        final release = tester.getCenter(mapTopic) + const Offset(0, 170);
        await tester.dragFrom(tester.getCenter(add), release - tester.getCenter(add));
        await settle(tester);
        await tester.enterText(mapEditor, 'Travel');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        final map = shownMap(size);
        expect(named(map, 'Japan trip').children, [named(map, 'Travel').id]);
        final central = centerOf(size, named(map, 'Japan trip'));
        expect((centerOf(size, named(map, 'Travel')).dy - central.dy - 170).abs(), lessThan(3));
      });

      testWidgets('- hides the branch and its count brings it back', (tester) async {
        await root(tester, size);
        await zoomOutOnPhone(tester, size);
        await child(tester, 'Food');
        await tester.tapAt(centerOf(size, named(shownMap(size), 'Japan trip')));
        await settle(tester);
        await child(tester, 'Places');
        await tester.tapAt(centerOf(size, named(shownMap(size), 'Japan trip')));
        await settle(tester);
        expect(collapse.hitTestable(), findsOneWidget);
        await tester.tap(collapse);
        await settle(tester);
        expect(shownMap(size).topics, hasLength(1));
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await settle(tester);
        expect(mapTopic, findsNothing);
        expect(find.descendant(of: expand, matching: find.text('2')), findsOneWidget);
        await tester.tap(expand);
        await settle(tester);
        expect(shownMap(size).topics, hasLength(3));
      });

      testWidgets('right-click opens the topic actions and Delete keeps the rest connected', (tester) async {
        await root(tester, size);
        await child(tester, 'Food');
        await openTopicMenu(tester);
        for (final label in [
          'Ask AI', 'Rename topic', 'Add child', 'Add sibling', 'Paste into topic',
          'Duplicate branch', 'Both sides', 'Horizontal', 'Vertical', 'Delete branch',
        ]) {
          expect(find.text(label), findsOneWidget, reason: label);
        }
        final delete = find.text('Delete branch');
        await tester.ensureVisible(delete);
        await tester.pump();
        await tester.tap(delete);
        await settle(tester);
        expect(shownMap(size).topics.single.heading, 'Japan trip');
      });

      testWidgets('the wheel zooms and Space with a drag pans while the topic stays selected', (tester) async {
        await root(tester, size);
        final before = tester.getRect(mapTopic);
        final mouse = TestPointer(9, PointerDeviceKind.mouse)..hover(before.center);
        await tester.sendEventToBinding(mouse.scroll(const Offset(0, -60)));
        await settle(tester);
        final zoomed = tester.getRect(mapTopic);
        expect(zoomed.width, greaterThan(before.width * 1.1));
        await tester.sendKeyDownEvent(LogicalKeyboardKey.space);
        final drag = await tester.startGesture(zoomed.center, kind: PointerDeviceKind.mouse);
        await drag.moveBy(const Offset(20, 30));
        await tester.pump(const Duration(milliseconds: 32));
        await drag.moveBy(const Offset(20, 30));
        await drag.up();
        await tester.sendKeyUpEvent(LogicalKeyboardKey.space);
        await settle(tester);
        expect((tester.getRect(mapTopic).center - zoomed.center - const Offset(40, 60)).distance, lessThan(1.5));
        expect(shownMap(size).topics, hasLength(1));
      });

      testWidgets('one embed pill sits above the whole map and no topic panel opens', (tester) async {
        await root(tester, size);
        await child(tester, 'Food');
        final id = core.listEmbeds().single.id;
        final pill = find.byKey(ValueKey('embed-pill-$id'));
        expect(pill, findsOneWidget);
        expect(find.descendant(of: pill, matching: find.text('Japan trip')), findsOneWidget);
        expect(find.descendant(of: pill, matching: find.byTooltip('More')).hitTestable(), findsOneWidget);
        expect(tester.getRect(pill).bottom, lessThanOrEqualTo(tester.getRect(mapTopic).top + 1));
        expect(find.byTooltip('Map layout'), findsNothing);
      });
    });
  }

  testWidgets('Escape puts the Mind Map tool away without adding a map', (tester) async {
    const size = Size(1280, 800);
    await armMap(tester, size);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await tester.tapAt(size.center(Offset.zero), kind: PointerDeviceKind.mouse);
    await settle(tester);
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('dragging the central topic carries the whole map and Undo returns it', (tester) async {
    const size = Size(1280, 800);
    await root(tester, size);
    await child(tester, 'Food');
    final before = shownCard(size);
    await tester.dragFrom(centerOf(size, named(shownMap(size), 'Japan trip')), const Offset(-60, 90));
    await settle(tester);
    expect((shownCard(size).topLeft - before.topLeft - const Offset(-60, 90)).distance, lessThan(1));
    expect(shownMap(size).topics, hasLength(2));
    core.undo();
    expect((shownCard(size).topLeft - before.topLeft).distance, lessThan(1));
  });

  testWidgets('a cancelled drag of the central topic leaves the map in place', (tester) async {
    const size = Size(1280, 800);
    await root(tester, size);
    final before = shownCard(size);
    final drag = await tester.startGesture(tester.getCenter(mapTopic));
    await drag.moveBy(const Offset(50, 50));
    await tester.pump(const Duration(milliseconds: 32));
    await drag.cancel();
    await settle(tester);
    expect((shownCard(size).topLeft - before.topLeft).distance, lessThan(1));
  });

  testWidgets('a held finger opens the same actions and lifting it moves nothing', (tester) async {
    const size = Size(375, 740);
    await root(tester, size);
    final before = shownCard(size);
    final finger = await tester.startGesture(tester.getCenter(mapTopic));
    await tester.pump(const Duration(milliseconds: 32));
    await tester.pump(const Duration(milliseconds: 600));
    await finger.up();
    await settle(tester);
    expect(find.text('Rename topic'), findsOneWidget);
    expect(shownCard(size), before);
  });

  testWidgets('a finger that pans still works a topic', (tester) async {
    const size = Size(820, 1100);
    await blankMap(tester, size, settings: const DeviceSettings(
      penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}, fingerToPan: true,
    ));
    await tester.enterText(mapEditor, 'Japan trip');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await doubleTapAt(tester, tester.getCenter(mapTopic));
    expect(tester.widget<TextField>(mapEditor).controller!.text, 'Japan trip');
  });

  testWidgets('a stylus writes on a topic that a finger drags', (tester) async {
    const size = Size(1280, 800);
    await root(tester, size);
    final pen = await tester.startGesture(tester.getCenter(mapTopic), kind: PointerDeviceKind.stylus);
    await pen.moveBy(const Offset(24, 0));
    await pen.up();
    await settle(tester);
    expect(shownMap(size).topics.single.items.single.content.ink, isNotNull);
  });

  testWidgets('the pill deletes the whole map in one step while a topic is open', (tester) async {
    const size = Size(1280, 800);
    await root(tester, size);
    await child(tester, 'Food');
    final pill = find.byKey(ValueKey('embed-pill-${core.listEmbeds().single.id}'));
    await tester.tap(find.descendant(of: pill, matching: find.byTooltip('More')));
    await settle(tester);
    await tester.tap(find.text('Delete'));
    await settle(tester);
    expect(core.listEmbeds(), isEmpty);
    core.undo();
    expect(core.listEmbeds(), hasLength(1));
  });

  testWidgets('an eraser leaves finger panning alone over a topic', (tester) async {
    const size = Size(820, 1100);
    await blankMap(tester, size, settings: const DeviceSettings(
      penPopupShown: true, seenHints: {'penMenuHint', 'pinchExit'}, fingerToPan: true,
    ));
    await tester.enterText(mapEditor, 'Japan trip');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    final before = shownCard(size);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyE);
    await settle(tester);
    await tester.dragFrom(before.center, const Offset(40, 60));
    await settle(tester);
    expect((shownCard(size).topLeft - before.topLeft - const Offset(40, 60)).distance, lessThan(25));
    expect(shownCard(size), isNot(before));
  });

  testWidgets('a lasso selection over a topic still moves as one', (tester) async {
    const size = Size(1280, 800);
    await root(tester, size);
    final topic = tester.getRect(mapTopic);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await settle(tester);
    await drawStroke(tester, topic.topLeft - const Offset(60, 60), topic.bottomRight + const Offset(60, 60));
    await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
    await settle(tester);
    final around = topic.inflate(100);
    final lasso = await tester.startGesture(around.topLeft, kind: PointerDeviceKind.mouse);
    for (final corner in [around.topRight, around.bottomRight, around.bottomLeft, around.topLeft]) {
      await lasso.moveTo(corner);
      await tester.pump(const Duration(milliseconds: 32));
    }
    await lasso.up();
    await settle(tester);
    final before = shownCard(size);
    await tester.dragFrom(topic.center, const Offset(0, 120));
    await settle(tester);
    expect(mapTopic, findsNothing);
    expect((shownCard(size).topLeft - before.topLeft - const Offset(0, 120)).distance, lessThan(25));
  });
}
