import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/page_presses.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/memory_store.dart';
import 'support/pump.dart';
import 'support/web_pages.dart';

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
        expect(_ring, findsOneWidget);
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
        await tester.pump();
        core.redo();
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

  testWidgets('keys and the wheel go to the page until the canvas is pressed or Escape', (tester) async {
    final canvas = WebCanvas(tester);
    await canvas.show();
    await canvas.pin('a.example', _place);
    Future<void> wheel() async {
      await tester.sendEventToBinding(const PointerScrollEvent(position: _onPage, scrollDelta: Offset(0, 40)));
      await tester.pump();
    }
    Offset place() => canvas.frame.pinnedEmbeds.single.pictureRect.topLeft;
    Future<void> scrollsCanvas(String reason) async {
      final before = place();
      await wheel();
      final moved = place() - before;
      expect(moved.distance, greaterThan(1), reason: reason);
      core.pan(dx: -moved.dx, dy: -moved.dy);
      await tester.pump();
    }
    await scrollsCanvas('a page at rest leaves the wheel to the canvas');
    expect(canvas.pages, isEmpty);
    await canvas.press(_onPage);
    final page = canvas.pages.single..loaded();
    await tester.pump();
    for (final leave in ['press', 'escape']) {
      page.helper.told.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      final before = place();
      await wheel();
      expect(page.all('key'), isNotEmpty, reason: leave);
      expect(page.all('wheel'), hasLength(1), reason: leave);
      expect(place(), before);
      expect(_ring, findsOneWidget);
      if (leave == 'escape') {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      } else {
        await canvas.press(_outside);
      }
      await tester.pump();
      expect(_ring, findsNothing, reason: leave);
      page.helper.told.clear();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      expect(page.all('key'), isEmpty, reason: leave);
      await scrollsCanvas('$leave gives the wheel back to the canvas');
      expect(page.all('wheel'), isEmpty, reason: leave);
      final drawn = strokes();
      await canvas.press(_outside);
      expect(strokes(), drawn, reason: 'the canvas shortcut picked Select');
      expect(page.playing, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyP);
      await canvas.press(_onPage);
      await tester.pump();
    }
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
      final title = tester.getCenter(find.byType(EmbedTitle)) / scale;
      await canvas.stroke([title, title + const Offset(20, 10), title + const Offset(70, 50)]);
      expect(card().selected, isTrue);
      expect(card().pictureRect.topLeft - before.topLeft, within(distance: 1, from: const Offset(70, 50)));
      expect(find.byTooltip('Float on screen'), findsOneWidget);
      core.undo();
      await tester.pump();
      expect(card().pictureRect.topLeft, within(distance: 1, from: before.topLeft), reason: 'a move is one undo step');
      await canvas.tool('Select');
      core.clearSelection();
      final outer = card().card(canvas.viewport).outerRect.inflate(20);
      await canvas.stroke([outer.topLeft, outer.topRight, outer.bottomRight, outer.bottomLeft, outer.topLeft]);
      expect(card().selected, isTrue, reason: 'a lasso that starts outside picks the website');
      await canvas.stroke([before.center, before.center + const Offset(0, 20), before.center + const Offset(0, 60)]);
      expect(card().pictureRect.topLeft - before.topLeft, within(distance: 1, from: const Offset(0, 60)),
          reason: 'its move handle moves it');
      expect(canvas.pages.single.playing, isTrue);
      await tester.tap(find.byTooltip('Float on screen'));
      await tester.pump();
      await tester.pump();
      expect(core.listEmbeds().single.floating, isTrue);
      expect(canvas.pages.single.playing, isTrue);
      core.undo();
      await tester.pump();
      await tester.pump();
      expect(core.listEmbeds().single.floating, isFalse);
      core.selectEmbeds(ids: [id]);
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
        tester.binding.scheduleFrame();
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
    expect(_ring, findsOneWidget);
    expect(pen, findsOneWidget);
    expect(find.byType(DepthGauge), findsNothing);
    await canvas.press(const Offset(200, 600), kind: PointerDeviceKind.touch);
    await tester.pump();
    expect(_ring, findsNothing);
    expect(canvas.pages.single.playing, isTrue);
    expect(find.byType(DepthGauge), findsOneWidget);
    await canvas.close();
  }, variant: onLinux);

  testWidgets('leaving a page and saving renew its picture, without an undo step and without a loop of saves', (tester) async {
    final store = MemoryStore();
    final autosave = Autosave(store);
    final canvas = WebCanvas(tester);
    await canvas.show(autosave: autosave);
    final id = await canvas.pin('a.example', _place);
    await canvas.press(_onPage);
    final page = canvas.pages.single..loaded();
    await page.draw(tester, const Color(0xFFCC3333));
    int asset() => core.listEmbeds().firstWhere((embed) => embed.id == id).assetId;
    final first = asset();
    final undo = core.debugSessionStats().undoLen;
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await pumpUntil(tester, () => asset() != first, waitingFor: 'the picture after the page was left');
    expect(core.debugSessionStats().undoLen, undo);
    await pumpUntil(tester, () => store.saved > 0 && !autosave.dirty, waitingFor: 'the save');
    final saves = store.saved;
    final left = asset();
    await page.draw(tester, const Color(0xFF33CC33));
    await tester.pump(const Duration(seconds: 3));
    expect((store.saved, autosave.dirty), (saves, false), reason: 'a page that moves does not change the canvas');
    int? saved;
    store.onSave = () => saved ??= asset();
    await canvas.stroke([_outside, _outside + const Offset(60, 0)]);
    await pumpUntil(tester, () => saved != null, waitingFor: 'the save after a stroke');
    expect(saved, isNot(left), reason: 'the saved canvas holds the page as it looks now');
    expect(page.playing, isTrue);
    await tester.pump(const Duration(seconds: 3));
    expect(autosave.dirty, isFalse);
    await canvas.close();
  }, variant: onLinux);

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
