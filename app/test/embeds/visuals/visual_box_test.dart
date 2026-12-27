import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/embeds/helper_page_view.dart';
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/embeds/visual_prompt.dart';
import 'package:canvelis/records.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

const _rect = [40.0, 90.0, 480.0, 400.0];
const _settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});

class _Page extends SealedPage {
  _Page(super.code);

  @override
  void resize(int width, int height, double scale) {}
}

class _StuckPage extends _Page {
  _StuckPage(super.code);

  @override
  Future<void> get stopped => Completer<void>().future;
}

Future<void> _tap(WidgetTester tester, String text) async {
  await tester.tap(find.text(text));
  await frames(tester);
}

Future<void> _add(WidgetTester tester, {bool code = true}) async {
  await tester.ensureVisible(find.byKey(const ValueKey('dock-more-options')));
  await tester.pump();
  await tester.tap(find.byKey(const ValueKey('dock-more-options')));
  await frames(tester);
  await _tap(tester, 'Add visual');
  if (!code) return;
  await tester.tapAt(tester.getCenter(find.text('Paste code')));
  await frames(tester);
}

Future<int> _pinned(WidgetTester tester, int width) async {
  core.newCanvas();
  core.frame(width: width.toDouble(), height: 812, frameIntervalUs: BigInt.zero);
  final rect = [16.0, 108.0, width == 375 ? 343.0 : 560.0, 365.0];
  final id = core.addVisual(name: 'Test', code: 'sample', rect: rect);
  expect(core.pinEmbed(id: id, shown: rect), isTrue);
  await openCanvas(tester, size: Size(width.toDouble(), 812), blank: false, settings: _settings, startVisual: _Page.new);
  return id;
}

void _clearCorners(WidgetTester tester, int id) {
  final buttons = find.descendant(of: find.byType(VisualBox), matching: find.bySubtype<ButtonStyleButton>());
  expect(buttons, findsWidgets);
  for (final corner in ['resize', 'scale']) {
    final handle = tester.getRect(find.byKey(ValueKey('pinned-$corner-$id')));
    for (final button in buttons.evaluate()) {
      expect(handle.overlaps(tester.getRect(find.byWidget(button.widget))), isFalse, reason: corner);
    }
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  testWidgets('a focused pinned visual leaves area copy to the canvas', (tester) async {
    final id = await _pinned(tester, 820);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
    windows.use(id);
    windows.confirm(id);
    await frames(tester);
    windows.focus.requestFocus();
    await tester.pump();
    expect(windows.focus.hasPrimaryFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await frames(tester);
    expect(find.text('Drag to screenshot'), findsOneWidget);
    expect(windows.focus.hasPrimaryFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await frames(tester);
    expect(find.text('Drag to screenshot'), findsNothing);
    expect(windows.page, isNotNull);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a selected empty visual takes text but leaves a PNG on the canvas', (tester) async {
    var picture = true;
    tester.binding.defaultBinaryMessenger
      ..setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'),
          (call) async => call.method == 'isAvailable' ? true : [picture ? 'image/png' : 'text/plain'])
      ..setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.hasStrings') return {'value': !picture};
        if (call.method == 'Clipboard.getData' && !picture) return {'text': 'draw waves'};
        return null;
      });
    await openCanvas(tester, settings: _settings, startVisual: _Page.new);
    await _add(tester, code: false);
    final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
    await key(tester, LogicalKeyboardKey.escape);
    expect(draft.wordsFocus.hasFocus, isFalse);
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(draft.wordsFocus.hasFocus, isFalse);
    picture = false;
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(draft.words.text, 'draw waves');
    expect(draft.wordsFocus.hasFocus, isTrue);
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a focused visual leaves PNG paste to the canvas without accepting clipboard text', (tester) async {
    final page = _Page('test');
    final focus = FocusNode();
    addTearDown(page.dispose);
    addTearDown(focus.dispose);
    var pastes = 0;
    var format = 'text/plain';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'),
        (_) async => [format]);
    await tester.pumpWidget(MaterialApp(home: Actions(
      actions: {PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: (_) => pastes++)},
      child: HelperPageView(page: page, focus: focus, accepts: (_) => true, zoom: 1),
    )));
    focus.requestFocus();
    await tester.pump();
    for (final mime in ['text/plain', 'image/png']) {
      format = mime;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(pastes, mime == 'image/png' ? 1 : 0);
    }
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('phone visual keeps Use and Change in the bar and switches versions in More', (tester) async {
    final id = await _pinned(tester, 375);
    expect(core.addVisualVersion(id: id, code: 'second'), isTrue);
    coreChanged(tester);
    await openPill(tester, id);
    expect(find.text('Use'), findsOneWidget);
    expect(pillButton(id, 'Change it'), findsOneWidget);
    expect(pillButton(id, 'Previous version'), findsNothing);
    await openSettings(tester, id);
    expect(find.text('Next version'), findsOneWidget);
    await tester.tap(find.text('Previous version'));
    await frames(tester);
    expect(core.visual(id: id), ('sample', 0, 2));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a narrow visual keeps its title and version controls inside the bar', (tester) async {
    for (final width in [375.0, 820.0, 1280.0]) {
      core.newCanvas();
      core.frame(width: width, height: 812, frameIntervalUs: BigInt.zero);
      const rect = [80.0, 120.0, 340.0, 420.0];
      final id = core.addVisual(name: 'Demo', code: 'first', rect: rect);
      expect(core.addVisualVersion(id: id, code: 'second'), isTrue);
      expect(core.pinEmbed(id: id, shown: rect), isTrue);
      expect(core.resizePinnedEmbed(id: id, rect: [80, 180, 116, 360], width: 340, commit: true), isTrue);
      await openCanvas(tester, size: Size(width, 812), blank: false, settings: _settings, startVisual: _Page.new);
      await openPill(tester, id);
      for (final item in [find.text('Demo'), find.byTooltip('Previous version'), find.byTooltip('See the code'), find.text('Use')]) {
        if (item.evaluate().isEmpty) await openSettings(tester, id);
        final bounds = tester.getRect(item);
        expect(bounds.width, greaterThan(0));
        expect(bounds.left, greaterThanOrEqualTo(0));
        expect(bounds.right, lessThanOrEqualTo(width));
      }
      await tester.pumpWidget(const SizedBox());
    }
  }, skip: !Platform.isLinux);

  testWidgets('draft survives background, panning and undo of a version', (tester) async {
    core.newCanvas();
    core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero);
    final id = core.addVisual(name: 'Draft', code: 'first', rect: _rect);
    expect(core.pinEmbed(id: id, shown: _rect), isTrue);
    expect(core.addVisualVersion(id: id, code: 'second'), isTrue);
    await openCanvas(tester, blank: false, settings: _settings, startVisual: _Page.new);
    await openPill(tester, id);
    if (find.byTooltip('See the code').evaluate().isEmpty) await openSettings(tester, id);
    await tester.tap(find.byTooltip('See the code'));
    await frames(tester);
    await tester.enterText(find.byType(TextField), 'draft');
    for (final state in [AppLifecycleState.inactive, AppLifecycleState.hidden, AppLifecycleState.paused,
        AppLifecycleState.hidden, AppLifecycleState.inactive, AppLifecycleState.resumed]) {
      tester.binding.handleAppLifecycleStateChanged(state);
    }
    await frames(tester);
    expect(find.text('draft'), findsOneWidget);
    for (final dx in [5000.0, -5000.0]) {
      core.pan(dx: dx, dy: 0);
      coreChanged(tester);
      await frames(tester);
    }
    expect(find.text('draft'), findsOneWidget);
    await tester.tap(find.byTooltip('Undo'));
    await frames(tester);
    expect(core.visual(id: id)!.$1, 'first');
    expect(find.text('draft'), findsOneWidget);
    await tester.tapAt(tester.getCenter(find.text('Save and run')));
    await frames(tester);
    expect(core.visual(id: id), ('draft', 1, 2));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('deleting the edited box discards its draft', (tester) async {
    await openCanvas(tester, settings: _settings, startVisual: _Page.new);
    await _add(tester);
    final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
    await tester.enterText(find.byKey(const ValueKey('visual-code')), 'draft');
    expect(core.deleteEmbed(id: core.listEmbeds().single.id), isTrue);
    coreChanged(tester);
    await frames(tester);
    expect(windows.prompt, isNull);
    expect(find.text('draft'), findsNothing);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('inactive keeps a visual running until hidden', (tester) async {
    await openCanvas(tester, settings: _settings, startVisual: _Page.new);
    await _add(tester);
    await tester.enterText(find.byKey(const ValueKey('visual-code')), 'sample');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
    final page = tester.widget<VisualBox>(find.byType(VisualBox)).windows.page!;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await frames(tester);
    expect(page.disposed, isFalse);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.hidden);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await frames(tester);
    expect(page.disposed, isTrue);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a visual that never stops cannot keep the app from closing', (tester) async {
    await openCanvas(tester, settings: _settings, startVisual: _StuckPage.new);
    await _add(tester);
    await tester.enterText(find.byKey(const ValueKey('visual-code')), 'sample');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
    var closed = false;
    unawaited(tester.binding.handleRequestAppExit().then((_) => closed = true));
    await tester.pump(const Duration(seconds: 3));
    await frames(tester);
    expect(closed, isTrue);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('script errors can be dismissed without closing the page', (tester) async {
    await openCanvas(tester, settings: _settings, startVisual: _Page.new);
    await _add(tester);
    await tester.enterText(find.byKey(const ValueKey('visual-code')), 'sample');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
    final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
    final page = windows.page!;
    page.onVisualEvent({'event': 'error', 'text': 'Uncaught test'});
    await frames(tester);
    expect(find.text('Uncaught test'), findsOneWidget);
    expect(page.disposed, isFalse);
    await _tap(tester, 'Dismiss');
    expect(find.text('Uncaught test'), findsNothing);
    expect(windows.page, same(page));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a crash replaces the script message and keeps restart clear of the corners', (tester) async {
    for (final width in [375, 820, 1280]) {
      final id = await _pinned(tester, width);
      final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
      windows.use(id);
      windows.confirm(id);
      await frames(tester);
      final page = windows.page!;
      page.onVisualEvent({'event': 'error', 'text': 'Uncaught test'});
      page.crash();
      await frames(tester);
      expect(page.disposed, isTrue);
      expect(find.text('Dismiss'), findsNothing);
      expect(find.text('Start over'), findsOneWidget);
      await openPill(tester, id);
      _clearCorners(tester, id);
      await tester.pumpWidget(const SizedBox());
    }
  }, skip: !Platform.isLinux);

  for (final width in [375, 820, 1280]) {
    testWidgets('visual actions clear both resize corners at $width', (tester) async {
      final id = await _pinned(tester, width);
      final box = find.byType(VisualBox);
      final windows = tester.widget<VisualBox>(box).windows;
      windows.edit(id);
      await frames(tester);
      await openPill(tester, id);
      _clearCorners(tester, id);
      await tester.tapAt(tester.getCenter(find.text('Cancel')));
      await frames(tester);
      windows.use(id);
      await frames(tester);
      await openPill(tester, id);
      _clearCorners(tester, id);
      await tester.tapAt(tester.getCenter(find.text('Run it')));
      await frames(tester);
      windows.page!.onVisualEvent({'event': 'error', 'text': 'Uncaught test'});
      await frames(tester);
      await openPill(tester, id);
      _clearCorners(tester, id);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  for (final (width, scale) in [for (final width in [375, 820, 1280]) ...[(width, 1.0), (width, .5)]]) {
    testWidgets('write, save and switch visual versions at $width and scale $scale', (tester) async {
      final pages = <_Page>[];
      await openCanvas(tester, size: Size(width.toDouble(), 812), uiScale: scale, settings: _settings, startVisual: (code) {
        final page = _Page(code);
        pages.add(page);
        return page;
      });
      await _add(tester);
      expect(find.text('Paste HTML / CSS / JS'), findsOneWidget);
      expect(pages, isEmpty);
      final id = core.listEmbeds().single.id;
      for (final code in ['first', 'second']) {
        if (code == 'first') {
          await tester.enterText(find.byKey(const ValueKey('visual-code')), code);
          await tester.testTextInput.receiveAction(TextInputAction.done);
          await frames(tester);
        } else {
          await tester.enterText(find.byType(TextField), code);
          await tester.pump();
          await _tap(tester, 'Save and run');
        }
        expect(core.visual(id: id)!.$1, code);
        await openPill(tester, id);
        await _tap(tester, 'Done');
        expect(pages.last.disposed, isTrue);
        if (code == 'first') {
          await revealControl(tester, find.byTooltip('See the code'), id: id);
          await tester.tap(find.byTooltip('See the code'));
          await frames(tester);
        }
      }
      await pillAction(tester, id, 'Previous version');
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
    await openCanvas(tester, blank: false, settings: _settings.copyWith(fingerToPan: true), startVisual: (code) {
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
    await tester.enterText(find.byKey(const ValueKey('visual-code')), 'sample');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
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
