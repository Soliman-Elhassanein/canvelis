import 'dart:io';

import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/pump.dart';
import 'support/text_boxes.dart';

const _rect = [40.0, 90.0, 480.0, 400.0];
const _settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

class _Page extends SealedPage {
  _Page(super.code);

  @override
  void resize(int width, int height, double scale) {}
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await frames(tester);
}

Future<void> _add(WidgetTester tester) async {
  await tester.ensureVisible(find.byKey(const ValueKey('dock-more-options')));
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('dock-more-options')));
  await frames(tester);
  await _tap(tester, 'Add visual');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  for (final width in [375, 820, 1280]) {
    testWidgets('write, save and switch visual versions at $width', (tester) async {
      final pages = <_Page>[];
      await openCanvas(tester, size: Size(width.toDouble(), 812), settings: _settings, startVisual: (code) {
        final page = _Page(code);
        pages.add(page);
        return page;
      });
      await _add(tester);
      expect(find.text('Paste code'), findsOneWidget);
      expect(pages, isEmpty);
      final id = core.listEmbeds().single.id;
      for (final code in ['first', 'second']) {
        await tester.enterText(find.byType(TextField), code);
        await tester.pump();
        await _tap(tester, 'Save and run');
        expect(core.visual(id: id)!.$1, code);
        await _tap(tester, 'Done');
        expect(pages.last.disposed, isTrue);
        if (code == 'first') {
          await tester.tap(find.byTooltip('See the code'));
          await frames(tester);
        }
      }
      await tester.tap(find.byTooltip('Previous version'));
      await frames(tester);
      expect(core.visual(id: id), ('first', 0, 2));
      expect(pages.length, 3);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
      tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await frames(tester);
      expect(pages.last.disposed, isTrue);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  testWidgets('consent is local to the exact code and only one page stays open', (tester) async {
    core.newCanvas();
    final a = core.addVisual(name: 'First', code: 'a', rect: _rect);
    final b = core.addVisual(name: 'Second', code: 'b', rect: [600, 90, 480, 400]);
    final pages = <_Page>[];
    await openCanvas(tester, blank: false, settings: _settings, startVisual: (code) {
      expectSync(pages.every((page) => page.disposed), isTrue);
      final page = _Page(code);
      pages.add(page);
      return page;
    });
    final windows = tester.widget<VisualBox>(find.byType(VisualBox).first).windows;
    expect(pages, isEmpty);
    await tester.tap(find.byType(VisualBox).first);
    await frames(tester);
    await _tap(tester, 'Not now');
    expect(pages, isEmpty);
    windows.use(a);
    await frames(tester);
    await _tap(tester, 'Run it');
    expect(pages.length, 1);
    windows.use(b);
    await frames(tester);
    expect(pages.single.disposed, isTrue);
    await _tap(tester, 'Run it');
    expect(pages.length, 2);
    windows.use(a);
    await frames(tester);
    expect(pages.length, 3);
    expect(DeviceSettings.fromJson(windows.prefs.settings.toJson()).visualHashes, windows.prefs.settings.visualHashes);
    expect(core.setVisualCode(id: a, code: 'a '), isTrue);
    windows.use(a);
    await frames(tester);
    expect(find.text('Run it'), findsOneWidget);
    await _tap(tester, 'Not now');
    expect(core.copyFloatingEmbed(id: a, cut: false), isTrue);
    core.paste(x: 480, y: 550);
    coreChanged(tester);
    await frames(tester);
    core.undo();
    coreChanged(tester);
    await frames(tester);
    expect(pages.length, 3);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a pinned visual rests when it leaves the viewport and cannot approve changed code', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    final id = core.addVisual(name: 'Pinned', code: 'first', rect: _rect);
    expect(core.pinEmbed(id: id, shown: _rect), isTrue);
    final pages = <_Page>[];
    await openCanvas(tester, blank: false, settings: _settings, startVisual: (code) {
      final page = _Page(code);
      pages.add(page);
      return page;
    });
    final box = find.byType(VisualBox);
    final windows = tester.widget<VisualBox>(box).windows;
    await tester.tapAt(tester.getCenter(box));
    await frames(tester);
    expect(windows.asking, isTrue);
    expect(core.setVisualCode(id: id, code: 'changed'), isTrue);
    windows.confirm(id);
    await frames(tester);
    expect(pages, isEmpty);
    windows.use(id);
    await frames(tester);
    await tester.tapAt(tester.getCenter(find.text('Run it')));
    await frames(tester);
    expect(pages.single.disposed, isFalse);
    core.pan(dx: 5000, dy: 0);
    coreChanged(tester);
    await frames(tester);
    expect(pages.single.disposed, isTrue);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('leaving the canvas closes the running visual', (tester) async {
    final pages = <_Page>[];
    await openCanvas(tester, settings: _settings, startVisual: (code) {
      final page = _Page(code);
      pages.add(page);
      return page;
    });
    await _add(tester);
    await tester.enterText(find.byType(TextField), 'sample');
    await tester.pump();
    await _tap(tester, 'Save and run');
    expect(pages.single.disposed, isFalse);
    await tester.pumpWidget(const SizedBox());
    expect(pages.single.disposed, isTrue);
  }, skip: !Platform.isLinux);

  testWidgets('twenty resting visuals open no page and request no redraw', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    for (var i = 0; i < 20; i++) {
      final rect = [10.0 + i % 5 * 240, 50.0 + i ~/ 5 * 180, 220.0, 160.0];
      final id = core.addVisual(name: 'Visual', code: 'test', rect: rect);
      expect(core.pinEmbed(id: id, shown: rect, width: 440), isTrue);
    }
    final records = RunRecords(recordFrameMemory: false);
    await openCanvas(tester, blank: false, settings: _settings, records: records, startVisual: (_) => fail('Started a page'));
    expect(find.byType(VisualBox), findsNWidgets(20));
    await frames(tester, 25);
    final before = records.totalFrames;
    await tester.pump(const Duration(seconds: 3));
    expect(records.totalFrames, before);
    expect(tester.binding.hasScheduledFrame, isFalse);
    await tester.pumpWidget(const SizedBox());
  });
}
