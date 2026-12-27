import 'dart:async';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/page_presses.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/memory_store.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/web_pages.dart';

const _place = Rect.fromLTWH(400, 150, 400, 300);

const _onPage = Offset(600, 330);
const _outside = Offset(250, 560);

final _ring = find.byKey(const ValueKey('pinned-ring'));

Future<void> main() async {
  setUpAll(RustLib.init);

  int strokes() => core.debugSessionStats().strokeCount.toInt();

  for (final scale in [1.0, 0.75]) {
    group('at a UI scale of $scale', () {
      testWidgets('a press that starts on a page goes to the page with every tool and changes nothing on the canvas', (tester) async {
        final canvas = WebCanvas(tester, uiScale: scale);
        await canvas.show();
        await canvas.pin('a.example', _place);
        expect(find.text('Use'), findsNothing);
        expect(find.text('Done'), findsNothing);
        await canvas.press(_onPage);
        final page = canvas.pages.single;
        expect(page.address, 'https://a.example/', reason: 'the first press loads a page that was not loaded yet');
        page.loaded();
        await tester.pump();
        final undo = core.debugSessionStats().undoLen;
        for (final tool in ['Pen', 'Highlighter', 'Eraser', 'Select', 'Hand']) {
          await canvas.tool(tool);
          for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.stylus, PointerDeviceKind.touch]) {
            page.helper.told.clear();
            await canvas.stroke([_onPage, _onPage + const Offset(40, 20), _outside], kind: kind);
            final touch = kind == PointerDeviceKind.touch;
            final presses = page.all(touch ? 'touch' : 'press');
            expect(touch ? presses.first['phase'] : presses.first['up'], touch ? 'down' : false, reason: '$tool $kind');
            expect(touch ? presses.last['phase'] : presses.last['up'], touch ? 'up' : true, reason: '$tool $kind');
            final at = Offset((presses.first['x']! as num).toDouble(), (presses.first['y']! as num).toDouble());
            expect(at, within(distance: 1, from: const Offset(200, 180 - embedBarHeight)), reason: 'the press keeps its place on the page');
            expect((strokes(), core.selectionCount(), core.debugSessionStats().undoLen), (0, 0, undo), reason: '$tool $kind');
          }
        }
        await canvas.close();
      }, variant: onLinux);

      testWidgets('a stroke outside is whole at once, also when it crosses the page, and the page plays on', (tester) async {
        final canvas = WebCanvas(tester, uiScale: scale);
        await canvas.show();
        await canvas.pin('a.example', _place);
        await canvas.press(_onPage);
        final page = canvas.pages.single..loaded();
        await tester.pump();
        expect(_ring, findsNothing);
        page.helper.told.clear();
        await canvas.stroke([_outside, const Offset(600, 330), const Offset(1000, 200)]);
        expect(strokes(), 1, reason: 'the first stroke after using a page is not swallowed');
        final [left, top, right, _] = canvas.frame.tiles.single.bounds;
        expect((left < 260, top < 210, right > 990), (true, true, true));
        expect(page.all('press'), isEmpty);
        expect(page.all('move'), isEmpty);
        expect(_ring, findsNothing, reason: 'the keyboard went back to the canvas');
        expect(page.playing, isTrue);
        final drawn = core.debugSessionStats().undoLen.toInt();
        await canvas.tool('Eraser');
        await canvas.press(_outside);
        expect(core.debugSessionStats().undoLen.toInt(), drawn + 1);
        core.undo();
        coreChanged(tester);
        await tester.pump();
        core.redo();
        coreChanged(tester);
        await tester.pump();
        core.pan(dx: 3000, dy: 0);
        await tester.pump(const Duration(seconds: 2));
        core.pan(dx: -3000, dy: 0);
        await tester.pump(const Duration(seconds: 2));
        expect(page.playing, isTrue);
        expect(canvas.pages, hasLength(1));
        expect(page.all('go'), isEmpty, reason: 'the page never loaded again');
        await canvas.close();
      }, variant: onLinux);
    });
  }

  testWidgets('three pages stay live and a fourth rests the one used longest ago, which wakes on the first press', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    final places = [for (final (x, y) in [(150.0, 100.0), (600.0, 100.0), (150.0, 420.0), (600.0, 420.0)]) Rect.fromLTWH(x, y, 380, 250)];
    for (final (index, place) in places.indexed) {
      await canvas.pin('$index.example', place);
    }
    for (final place in places.take(3)) {
      await canvas.press(place.center);
      canvas.pages.last.loaded();
    }
    await canvas.press(places.first.center);
    expect(canvas.pages.map((page) => page.playing), [true, true, true]);
    await canvas.press(places.last.center);
    canvas.pages.last.loaded();
    await pumpUntil(tester, () => !canvas.pages[1].playing, waitingFor: 'the second page to rest');
    expect(canvas.pages.map((page) => page.playing), [true, false, true, true]);
    final second = canvas.pages[1]..helper.told.clear();
    await canvas.press(places[1].center);
    expect(second.told.where((what) => what == 'rest' || what == 'press'), ['rest', 'press', 'press'],
        reason: 'the press that wakes a page also reaches it');
    await pumpUntil(tester, () => !canvas.pages[2].playing, waitingFor: 'the third page to rest');
    expect(canvas.pages, hasLength(4));
    expect(canvas.pages.any((page) => page.disposed), isFalse);
    await canvas.close();
  }, variant: onLinux);

  testWidgets('keys go to the page until the canvas is pressed or Escape, and the wheel goes to it either way', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    await canvas.pin('a.example', _place);
    Rect place() => canvas.frame.pinnedEmbeds.single.pictureRect;
    await canvas.wheel(_onPage);
    expect(place().width, lessThan(_place.width), reason: 'the picture of a page that never loaded has nothing to scroll');
    expect(canvas.pages, isEmpty);
    await canvas.press(place().center);
    final page = canvas.pages.single..loaded();
    await tester.pump();
    for (final leave in ['press', 'escape']) {
      page.helper.told.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      final before = place();
      await canvas.wheel(before.center);
      expect(page.all('key'), isNotEmpty, reason: leave);
      expect(page.all('wheel'), hasLength(1), reason: leave);
      expect(_ring, findsNothing);
      if (leave == 'escape') {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await canvas.press(_outside);
      }
      await tester.pump();
      expect(_ring, findsNothing, reason: leave);
      page.helper.told.clear();
      final drawn = strokes();
      await canvas.wheel(before.center);
      expect(page.all('wheel'), hasLength(1), reason: leave);
      expect(place(), before);
      expect(page.told, isNot(contains('focus')), reason: leave);
      expect(_ring, findsNothing, reason: 'the wheel does not put the page in use');
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      expect(page.all('key'), isEmpty, reason: leave);
      await canvas.press(_outside);
      expect(strokes(), drawn, reason: 'the canvas shortcut picked Select');
      expect(page.playing, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await canvas.press(place().center);
      await tester.pump();
    }
    await canvas.close();
  }, variant: onLinux);

  for (final scale in [1.0, 0.75]) {
    group('scrolling at a UI scale of $scale', () {
      late WebCanvas canvas;
      late FakePage page;

      Future<void> open(WidgetTester tester) async {
        canvas = WebCanvas(tester, uiScale: scale);
        await canvas.show();
        await canvas.pin('a.example', _place);
        await canvas.press(_onPage);
        page = canvas.pages.single..loaded();
        await canvas.press(_outside);
        page.helper.told.clear();
      }

      Rect place() => canvas.frame.pinnedEmbeds.first.pictureRect;

      Future<void> pan(WidgetTester tester, double dx) async {
        core.pan(dx: dx, dy: 0);
        coreChanged(tester);
        await tester.pump();
      }

      testWidgets('a wheel scroll stays where it began, whatever slides under the pointer', (tester) async {
        await open(tester);
        await pan(tester, 500);
        await canvas.wheel(_onPage, by: 0, after: 1000);
        await pan(tester, -500);
        final before = place();
        await canvas.wheel(_onPage + const Offset(2, 1), after: 400);
        expect(page.all('wheel'), isEmpty, reason: 'the scroll began on the canvas');
        expect(place().width, lessThan(before.width));
        await canvas.wheel(_onPage, after: 1000);
        expect(page.all('wheel'), hasLength(1), reason: 'a pause ends a scroll');
        await pan(tester, 500);
        final away = place();
        await canvas.wheel(_onPage, after: 400);
        expect(page.all('wheel'), hasLength(2), reason: 'the scroll began on the page');
        expect(place(), away);
        await canvas.wheel(_onPage + const Offset(12, 0), after: 100);
        expect(page.all('wheel'), hasLength(2), reason: 'a moved pointer begins a new scroll');
        expect(place().width, lessThan(away.width));
        await canvas.close();
      }, variant: onLinux);

      testWidgets('Ctrl with the wheel zooms the canvas, also right after a scroll on the page', (tester) async {
        await open(tester);
        await canvas.wheel(_onPage);
        final before = place();
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await canvas.wheel(_onPage);
        expect(place().width, lessThan(before.width));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        expect(page.all('wheel'), hasLength(1));
        await canvas.press(_onPage);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await canvas.wheel(_onPage);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        expect(page.all('wheel'), hasLength(2), reason: 'a page in use hears Ctrl with the wheel itself');
        await canvas.close();
      }, variant: onLinux);

      testWidgets('two fingers on a touchpad scroll the page they began on, and a pinch zooms the canvas', (tester) async {
        await open(tester);
        Future<void> gesture(List<({Offset pan, double scale})> moves, {double slide = 0}) async {
          final pad = TestPointer(7, PointerDeviceKind.trackpad);
          final at = canvas.on(_onPage);
          await tester.sendEventToBinding(pad.panZoomStart(at));
          if (slide != 0) await pan(tester, slide);
          for (final (:pan, :scale) in moves) {
            await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: pan, scale: scale));
            await tester.pump();
          }
          await tester.sendEventToBinding(pad.panZoomEnd());
          await tester.pump();
        }
        const swipe = [(pan: Offset(0, -20), scale: 1.0), (pan: Offset(0, -60), scale: 1.05), (pan: Offset(0, -90), scale: 1.0)];
        final before = place();
        await gesture(swipe);
        expect(page.all('wheel').map((wheel) => wheel['dy']).fold<num>(0, (sum, dy) => sum + (dy! as num)), closeTo(-90 / scale, 2));
        expect(place(), before);
        expect(_ring, findsNothing);
        page.helper.told.clear();
        await gesture(const [(pan: Offset(1, 0), scale: 1.05), (pan: Offset(0, -30), scale: 1.3)]);
        expect(place().width, closeTo(before.width * 1.3, 1));
        expect(page.all('wheel'), isEmpty);
        await tester.pump();
        await pan(tester, 700);
        final away = place();
        await gesture(swipe, slide: -700);
        expect(page.all('wheel'), isEmpty, reason: 'the gesture began on the canvas');
        expect(place().top, lessThan(away.top));
        await canvas.close();
      }, variant: onLinux);

      testWidgets('a picture, a bar and a floating window over a page take the wheel there', (tester) async {
        await open(tester);
        final ticket = core.beginAddImages(at: (_onPage.dx, _onPage.dy));
        final png = await webPicturePng(tester);
        final image = (await tester.runAsync(() => core.intakeBytes(bytes: png, budgetLeft: core.addBudget(ticket: ticket))))!.item!;
        expect(core.addImages(ticket: ticket, items: [image]).status, core.AddStatus.added);
        core.clearSelection();
        await canvas.press(_outside);
        var before = place();
        await canvas.wheel(_onPage);
        expect(page.all('wheel'), isEmpty, reason: 'an image has nothing to scroll');
        expect(place().width, lessThan(before.width));
        await canvas.pin('picture.example', Rect.fromLTWH(_onPage.dx - 100, _onPage.dy - 100, 200, 200));
        before = place();
        await canvas.wheel(_onPage, after: 1000);
        expect(place().width, lessThan(before.width));
        await canvas.wheel(_onPage - const Offset(0, 60), after: 1000);
        expect(page.all('wheel'), isEmpty, reason: 'the bar of the picture lies there');
        final high = core.addWeb(name: 'high.example', address: 'https://high.example/', rect: [_place.left, _place.top, 400, 300])!;
        coreChanged(tester);
        await tester.pump();
        before = place();
        await canvas.wheel(_onPage, after: 1000);
        expect(page.all('wheel'), isEmpty);
        expect(place(), before, reason: 'a floating window keeps the wheel');
        expect(core.listEmbeds().firstWhere((embed) => embed.id == high).floating, isTrue);
        await canvas.close();
      }, variant: onLinux);
    });
  }

  testWidgets('the wheel wakes a page at rest for the time it scrolls and pauses no other', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    final places = [for (final (x, y) in [(150.0, 100.0), (600.0, 100.0), (150.0, 420.0), (600.0, 420.0)]) Rect.fromLTWH(x, y, 380, 250)];
    for (final (index, place) in places.indexed) {
      await canvas.pin('$index.example', place);
      await canvas.press(place.center);
      canvas.pages.last.loaded();
    }
    final first = canvas.pages.first;
    await pumpUntil(tester, () => !first.playing, waitingFor: 'the first page to rest');
    first.helper.told.clear();
    for (var tick = 0; tick < 5; tick++) {
      await canvas.wheel(places.first.center);
      await tester.pump(const Duration(milliseconds: 300));
      expect(canvas.pages.map((page) => page.playing), everyElement(isTrue));
    }
    expect(first.all('wheel'), hasLength(5));
    expect(first.told.first, 'rest', reason: 'the page wakes before it is scrolled');
    await pumpUntil(tester, () => !first.playing, waitingFor: 'the first page to rest again');
    expect(canvas.pages.skip(1).map((page) => page.playing), everyElement(isTrue));
    await canvas.close();
  }, variant: onLinux);

  for (final scale in [1.0, 0.75]) {
    testWidgets('the middle button and a second finger over a page move the canvas at a UI scale of $scale', (tester) async {
      final canvas = WebCanvas(tester, uiScale: scale);
      await canvas.show();
      final id = await canvas.pin('a.example', _place);
      await canvas.press(_onPage);
      final page = canvas.pages.single..loaded();
      await tester.pump();
      Rect picture() => canvas.frame.pinned.firstWhere((embed) => embed.id == id).pictureRect;
      final before = picture();
      page.helper.told.clear();
      await canvas.stroke([_onPage, _onPage + const Offset(30, 0), _onPage + const Offset(60, 40)], buttons: kMiddleMouseButton);
      expect(picture().topLeft - before.topLeft, within(distance: 1, from: const Offset(60, 40)));
      expect(page.all('press'), isEmpty);
      final at = picture().center;
      final first = await canvas.down(at, kind: PointerDeviceKind.touch);
      expect(page.all('touch').map((touch) => touch['phase']), ['down']);
      final second = await canvas.down(at + const Offset(80, 0), kind: PointerDeviceKind.touch);
      expect(page.all('touch').last['phase'], 'cancel', reason: 'the page gives the first finger back');
      for (final spread in [100.0, 130.0, 160.0]) {
        await second.moveTo(canvas.on(at + Offset(spread, 0)));
        await tester.pump();
      }
      await second.up();
      await first.up();
      await tester.pump();
      expect(picture().width, greaterThan(before.width * 1.5), reason: 'two fingers zoom the canvas');
      expect(page.all('touch').map((touch) => touch['phase']), ['down', 'cancel']);
      expect(strokes(), 0);
      await canvas.close();
    }, variant: onLinux);
  }

  for (final scale in [1.0, 0.75]) {
    testWidgets('a website is selected, moved, renamed, floated and deleted without a press on its page at a UI scale of $scale', (tester) async {
      final canvas = WebCanvas(tester, uiScale: scale);
      await canvas.show();
      final id = await canvas.pin('a.example', _place);
      await canvas.press(_onPage);
      canvas.pages.single.loaded();
      await tester.pump();
      core.EmbedFrame card() => canvas.frame.pinned.firstWhere((embed) => embed.id == id);
      final before = card().pictureRect;
      await openPill(tester, id);
      final title = tester.getCenter(gripOf(id)) / scale;
      await canvas.stroke([title, title + const Offset(20, 10), title + const Offset(70, 50)]);
      expect(card().selected, isTrue);
      expect(card().pictureRect.topLeft - before.topLeft, within(distance: 1, from: const Offset(70, 50)));
      expect(find.byTooltip('Float on screen'), findsOneWidget);
      core.undo();
      coreChanged(tester);
      await tester.pump();
      expect(card().pictureRect.topLeft, within(distance: 1, from: before.topLeft), reason: 'a move is one undo step');
      await canvas.tool('Select');
      core.clearSelection();
      final outer = card().card.outerRect.inflate(20);
      await canvas.stroke([outer.topLeft, outer.topRight, outer.bottomRight, outer.bottomLeft, outer.topLeft]);
      expect(card().selected, isTrue, reason: 'a lasso that starts outside picks the website');
      await openPill(tester, id);
      final grip = tester.getCenter(gripOf(id)) / scale;
      await canvas.stroke([grip, grip + const Offset(0, 20), grip + const Offset(0, 60)]);
      expect(card().pictureRect.topLeft - before.topLeft, within(distance: 1, from: const Offset(0, 60)),
          reason: 'its move handle moves it');
      expect(canvas.pages.single.playing, isTrue);
      await tester.tap(find.byTooltip('Float on screen'));
      await tester.pump();
      await tester.pump();
      expect(core.listEmbeds().single.floating, isTrue);
      expect(canvas.pages.single.playing, isTrue);
      core.undo();
      coreChanged(tester);
      await tester.pump();
      await tester.pump();
      expect(core.listEmbeds().single.floating, isFalse);
      core.selectEmbeds(ids: [id]);
      coreChanged(tester);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.delete);
      await tester.pump();
      await tester.pump();
      expect(core.listEmbeds(), isEmpty);
      expect(canvas.pages.single.disposed, isTrue);
      await canvas.close();
    }, variant: onLinux);
  }

  testWidgets('a lower page and a page under a picture give presses there to what lies on top', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    await canvas.pin('low.example', const Rect.fromLTWH(200, 100, 400, 300));
    await canvas.pin('high.example', const Rect.fromLTWH(400, 200, 400, 300));
    await canvas.press(const Offset(300, 300));
    await canvas.press(const Offset(500, 380));
    expect(canvas.pages.map((page) => Uri.parse(page.address).host), ['low.example', 'high.example']);
    expect(find.byType(PageGate), findsOneWidget);
    await canvas.close();
  }, variant: onLinux);

  for (final paged in [false, true]) {
    testWidgets('ink and pictures over a live page show above it while drawn and after${paged ? ' on pages' : ''}', (tester) async {
      final canvas = WebCanvas(tester);
      await canvas.show(paged: paged);
      if (paged) {
        core.jumpToPage(index: 0, fitMode: 2);
        coreChanged(tester);
        await tester.pump();
      }
      await canvas.pin('low.example', _place);
      await canvas.pin('high.example', const Rect.fromLTWH(600, 250, 300, 300));
      await canvas.press(const Offset(450, 400));
      const red = Color(0xFFCC3333), green = Color(0xFF33CC33), ink = Color(0xFF202020);
      canvas.pages.single.loaded();
      await canvas.pages.single.draw(tester, red);
      await tester.pump();
      Future<Color> at(Offset point) async => (await tester.runAsync(() async {
        final image = await captureImage(tester.element(find.byType(MaterialApp)));
        final bytes = (await image.toByteData())!;
        final i = (point.dy.round() * image.width + point.dx.round()) * 4;
        return Color.fromARGB(255, bytes.getUint8(i), bytes.getUint8(i + 1), bytes.getUint8(i + 2));
      }))!;
      expect(await at(const Offset(450, 300)), red);
      for (var i = 0; i < 100 && await at(const Offset(700, 400)) != webPicture; i++) {
        await tester.pump(const Duration(milliseconds: 20));
      }
      expect(await at(const Offset(700, 400)), webPicture, reason: 'the saved picture of the higher website lies over the live page');
      final pen = await canvas.down(const Offset(300, 350));
      await pen.moveTo(const Offset(500, 350));
      await pen.moveTo(const Offset(1000, 350));
      await tester.pump();
      await tester.pump();
      for (final done in [false, true]) {
        if (done) {
          await pen.up();
          await tester.pump();
          await tester.pump();
        }
        for (final x in [350.0, 500.0, 700.0]) {
          expect(await at(Offset(x, 350)), ink, reason: 'done $done at $x');
        }
        expect(await at(const Offset(500, 300)), red);
      }
      await canvas.pages.single.draw(tester, green);
      await tester.pump();
      expect(await at(const Offset(500, 300)), green);
      expect(await at(const Offset(500, 350)), ink);
      await canvas.press(const Offset(700, 450));
      canvas.pages.last.loaded();
      await canvas.pages.last.draw(tester, red);
      await tester.pump();
      expect(await at(const Offset(700, 400)), red);
      expect(await at(const Offset(700, 350)), ink);
      await canvas.close();
    }, variant: onLinux);
  }

  testWidgets('on a phone the zoom gauge makes room while a page has the keyboard, and the toolbar stays', (tester) async {
    final canvas = WebCanvas(tester, size: const Size(375, 760));
    await canvas.show();
    await canvas.pin('a.example', const Rect.fromLTWH(0, 100, 340, 400));
    final pen = find.byTooltip('Pen').hitTestable();
    expect(pen, findsOneWidget);
    expect(find.byType(DepthGauge), findsOneWidget);
    await canvas.press(const Offset(200, 420), kind: PointerDeviceKind.touch);
    canvas.pages.single.loaded();
    await tester.pump();
    expect(_ring, findsNothing);
    expect(pen, findsOneWidget);
    expect(find.byType(DepthGauge), findsNothing);
    await canvas.press(const Offset(200, 600), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(_ring, findsNothing);
    expect(canvas.pages.single.playing, isTrue);
    expect(find.byType(DepthGauge), findsOneWidget);
    await canvas.close();
  }, variant: onLinux);

  testWidgets('leaving a page and saving take no picture of it, and its present address is saved without an undo step', (tester) async {
    final store = MemoryStore();
    final autosave = Autosave(store);
    final canvas = WebCanvas(tester);
    await canvas.show(autosave: autosave);
    final id = await canvas.pin('a.example', _place);
    await canvas.press(_onPage);
    final page = canvas.pages.single..loaded();
    await page.draw(tester, const Color(0xFFCC3333));
    await tester.pump(const Duration(seconds: 2));
    final asset = canvas.asset(id);
    final undo = core.debugSessionStats().undoLen;
    final saves = store.saved;

    page.moveTo('https://a.example/second');
    expect((core.webAddress(id: id), autosave.dirty), ('https://a.example/second', false));
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump(const Duration(seconds: 1));
    await pumpUntil(tester, () => !autosave.dirty, waitingFor: 'the save after the page was left');
    expect((store.saved, canvas.asset(id)), (saves + 1, asset));

    page.moveTo('https://a.example/third');
    await page.draw(tester, const Color(0xFF33CC33));
    await tester.pump(const Duration(seconds: 3));
    expect((store.saved, autosave.dirty), (saves + 1, false), reason: 'a page that moves on by itself does not change the canvas');

    await canvas.stroke([_outside, _outside + const Offset(60, 0)]);
    expect(core.debugSessionStats().undoLen, undo + BigInt.one, reason: 'only the stroke can be undone');
    await tester.pump(const Duration(seconds: 1));
    await pumpUntil(tester, () => !autosave.dirty, waitingFor: 'the save after a stroke');
    await tester.pump(const Duration(seconds: 3));
    expect((store.saved, canvas.asset(id), page.playing), (saves + 2, asset, true));
    expect(page.pictures, 0, reason: 'taking a picture stops the frames of every page');
    final file = (await tester.runAsync(() => core.saveDocument(canvasId: LocalStore.newCanvasId())))!;
    await canvas.close();
    await tester.runAsync(() => core.openDocument(bytes: file));
    expect(core.webAddress(id: core.listEmbeds().single.id), 'https://a.example/third');
  }, variant: onLinux);

  testWidgets('undo leaves a live page and its saved address alone, and a copy opens where the page is', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    final id = await canvas.pin('a.example', _place);
    await canvas.press(_onPage);
    final page = canvas.pages.single..loaded();
    expect(core.renameEmbed(id: id, name: 'Lecture'), isTrue);
    core.resizePinnedEmbed(id: id, rect: [_place.left, _place.top, 500, 300], width: 500, commit: true);
    page.moveTo('https://a.example/second');
    await canvas.press(_outside);
    for (final step in [LogicalKeyboardKey.keyZ, LogicalKeyboardKey.keyZ, LogicalKeyboardKey.keyY]) {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(step);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect((core.webAddress(id: id), page.disposed), ('https://a.example/second', false));
    }
    core.selectEmbeds(ids: [id]);
    expect(core.copySelection(), isTrue);
    core.paste(x: 600, y: 600);
    final copy = core.listEmbeds().firstWhere((embed) => embed.id != id).id;
    expect(core.webAddress(id: copy), 'https://a.example/second');
    await canvas.close();
  }, variant: onLinux);

  for (final quit in [false, true]) {
    testWidgets('an unfinished resize cannot hold a website snapshot open on ${quit ? 'quit' : 'Back'}', (tester) async {
      final store = MemoryStore();
      final autosave = Autosave(store);
      final canvas = WebCanvas(tester);
      var left = false;
      await canvas.show(autosave: autosave, onBack: () => left = true);
      final id = await canvas.pin('a.example', _place);
      await canvas.press(_onPage);
      canvas.pages.single.loaded();
      await canvas.press(_outside);
      await tester.pump();
      expect(core.resizePinnedEmbed(id: id, rect: [400, 150, 500, 300], width: 500, commit: false), isTrue);
      expect(core.gestureActive(), isTrue);
      autosave.edited();
      if (quit) {
        unawaited(tester.binding.handleRequestAppExit().then((_) => left = true));
      } else {
        await tester.tap(find.descendant(of: find.byType(CanvasTopBar), matching: find.byTooltip('Back')));
      }
      for (var i = 0; i < 20 && !left; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(left, isTrue);
      expect(autosave.dirty, isFalse);
      expect(store.saved, greaterThan(0));
      await canvas.close();
    }, variant: onLinux);
  }

  for (final way in ['Back', 'quitting', 'exporting', 'resting']) {
    testWidgets('$way renews the picture of a page', (tester) async {
      final store = MemoryStore();
      final autosave = Autosave(store);
      final canvas = WebCanvas(tester);
      var left = false;
      await canvas.show(autosave: autosave, onBack: () => left = true);
      final id = await canvas.pin('a.example', const Rect.fromLTWH(150, 100, 300, 200));
      await canvas.press(const Offset(300, 200));
      final page = canvas.pages.single..loaded();
      await page.draw(tester, const Color(0xFFCC3333));
      await canvas.press(_outside);
      await tester.pump(const Duration(seconds: 2));
      await pumpUntil(tester, () => !autosave.dirty, waitingFor: 'the save after pinning');
      final asset = canvas.asset(id);
      int? saved;
      store.onSave = () => saved = canvas.asset(id);
      switch (way) {
        case 'Back':
          await tester.tap(find.descendant(of: find.byType(CanvasTopBar), matching: find.byTooltip('Back')));
          await pumpUntil(tester, () => left, waitingFor: 'the canvas to close');
        case 'quitting':
          var quit = false;
          unawaited(tester.binding.handleRequestAppExit().then((_) => quit = true));
          await pumpUntil(tester, () => quit, waitingFor: 'the canvas to be saved');
        case 'exporting':
          await tester.tap(find.byTooltip('More'));
          await tester.pump(const Duration(milliseconds: 300));
          await tester.tap(find.byKey(const ValueKey('inspector-section-view')));
          await tester.pump();
          final export = find.widgetWithText(OutlinedButton, 'Export');
          await tester.ensureVisible(export);
          await tester.pump();
          await tester.tap(export);
          await pumpUntil(tester, () => find.byKey(const ValueKey('export-button')).evaluate().isNotEmpty, waitingFor: 'the export sheet');
          expect(canvas.asset(id), isNot(asset), reason: 'the export starts with the new picture');
        case 'resting':
          for (final (x, y) in [(500.0, 100.0), (850.0, 100.0), (500.0, 400.0)]) {
            final place = Rect.fromLTWH(x, y, 300, 200);
            await canvas.pin('$x-$y.example', place);
            await canvas.press(place.center);
            canvas.pages.last.loaded();
          }
          await pumpUntil(tester, () => !page.playing, waitingFor: 'the page to rest');
      }
      expect(canvas.asset(id), isNot(asset));
      if (way == 'Back' || way == 'quitting') expect(saved, canvas.asset(id), reason: 'the last save holds the new picture');
      await canvas.close();
    }, variant: onLinux);
  }

  testWidgets('a page that listens is closed when the keyboard leaves it, and none starts to listen unseen', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    await canvas.pin('a.example', _place);
    await canvas.press(_onPage);
    final heard = canvas.pages.single..loaded();
    heard.helper.hear({'event': 'microphone', 'on': true});
    await tester.pump();
    expect(heard.disposed, isFalse, reason: 'it may listen while it is used');
    await canvas.press(_outside);
    await pumpUntil(tester, () => heard.disposed, waitingFor: 'the page that listened to close');
    await canvas.press(_onPage);
    final quiet = canvas.pages.last..loaded();
    await tester.pump();
    await canvas.press(_outside);
    quiet.helper.hear({'event': 'ask'});
    expect(quiet.all('answer').single, {'allow': false}, reason: 'a page out of use may not ask');
    quiet.helper.hear({'event': 'microphone', 'on': true});
    expect(quiet.all('go').last, {'url': 'about:blank'});
    await tester.pump();
    await tester.pump();
    expect(quiet.disposed, isTrue);
    await canvas.press(_onPage);
    final gone = canvas.pages.last..loaded();
    gone.helper.hear({'event': 'microphone', 'on': true});
    await tester.pump();
    core.pan(dx: 5000, dy: 0);
    await pumpUntil(tester, () => gone.disposed, waitingFor: 'the page that listened out of view to close');
    await canvas.close();
  }, variant: onLinux);
}
