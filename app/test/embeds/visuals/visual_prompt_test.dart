import 'dart:async';
import 'dart:io';
import 'dart:ui' show PointerDeviceKind;

import 'package:canvelis/ai/answer.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/embeds/floating_layer.dart' show FloatingLayer;
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/embeds/visual_prompt.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/gestures.dart' show PointerScrollEvent;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pills.dart';
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

const _settings = DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'});
const _words = 'Make a counter';
const _code =
    '<!doctype html><html><body style="display:grid;place-items:center;background:#fffcf5"><button style="margin-top:70px;padding:16px;font-size:24px;border-radius:12px;background:#19213e;color:white" onclick="this.innerText=+this.innerText+1">0</button></body></html>';

class _Client extends AiClient {
  late StreamController<VisualEvent> stream;
  late VisualRequest request;
  int calls = 0;
  AiFault? checkFault;
  late Future<String?> Function(String) check;
  @override
  Future<void> checkKey(AiService service, String key, {String? address, Future<void>? cancel}) async {
    expect(key, 'fake-secret');
    expect(address, isNull);
    if (checkFault case final fault?) throw fault;
  }

  @override
  Stream<VisualEvent> generate(
    VisualRequest request, {
    String key = '',
    String? address,
    Future<String?> Function(String)? checkPage,
  }) {
    check = checkPage!;
    expect(key, 'fake-secret');
    expect(address, isNull);
    calls++;
    this.request = request;
    stream = StreamController();
    return stream.stream;
  }
}

class _Page extends SealedPage {
  _Page(super.code);
  @override
  void resize(int width, int height, double scale) {}
}

class _HelperPage extends SealedPage {
  _HelperPage(super.code) : super(program: Platform.environment['VISUAL_TEST_HELPER']);

  Size? natural;

  @override
  void onVisualEvent(Map<String, Object?> event) {
    if (event case {'naturalWidth': final num width, 'naturalHeight': final num height}) {
      natural = Size(width.toDouble(), height.toDouble());
    }
    super.onVisualEvent(event);
  }
}

final _started = <SealedPage>[];

Future<void> _close(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox());
  expect(_started.where((page) => !page.disposed), isEmpty);
  var stopped = false;
  unawaited(Future.wait([for (final page in _started) page.stopped]).then((_) => stopped = true));
  await pumpUntil(tester, () => stopped, waitingFor: 'the helpers to stop');
}

Future<void> _tap(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await frames(tester);
  await tester.tapAt(tester.getCenter(button));
  await frames(tester);
}

void _joined(WidgetTester tester) {
  final box = tester.getRect(find.byType(VisualBox));
  final prompt = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
  expect(prompt.top, closeTo(box.bottom, .01));
  expect(prompt.left, closeTo(box.left, .01));
  expect(prompt.width, closeTo(box.width, .01));
}

Future<_Client> _open(
  WidgetTester tester,
  int width, {
  DeviceSettings settings = _settings,
  bool saved = true,
  bool floating = false,
  bool dark = false,
  double scale = 1,
  SealedPage Function(String)? start,
}) async {
  const channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');
  String? value = saved ? 'fake-secret' : null;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
    if (call.method == 'write') value = call.arguments['value'];
    if (call.method == 'delete') value = null;
    return call.method == 'read' ? value : null;
  });
  final helper = Platform.environment['VISUAL_TEST_HELPER'];
  await openCanvas(
    tester,
    size: Size(width.toDouble(), 812),
    settings: settings,
    dark: dark,
    uiScale: scale,
    startVisual: (code) {
      final page = start?.call(code) ?? (helper == null ? _Page(code) : SealedPage(code, program: helper));
      _started.add(page);
      return page;
    },
  );
  await _tap(tester, find.byKey(const ValueKey('dock-more-options')));
  await _tap(tester, find.text('Add visual'));
  if (floating) {
    final id = core.listEmbeds().single.id;
    expect(core.floatEmbed(id: id), isTrue);
    coreChanged(tester);
    await frames(tester);
  }
  final client = _Client();
  tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft.client = client;
  return client;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
    await (FontLoader('InstrumentSerif')..addFont(rootBundle.load('assets/fonts/InstrumentSerif-Regular.ttf'))).load();
    await (FontLoader('Roboto')..addFont(rootBundle.load('assets/fonts/InstrumentSans-SemiBold.ttf'))).load();
  });

  setUp(() {
    _started.clear();
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      ..setMockMethodCallHandler(SystemChannels.platform, (_) async => null)
      ..setMockMethodCallHandler(SystemChannels.scribe, (_) async => false);
  });

  final send = find.byTooltip('Generate visual');
  final words = find.byKey(const ValueKey('visual-words'));
  final paste = find.text('Paste code');
  final codeField = find.byKey(const ValueKey('visual-code'));
  Future<void> finished(WidgetTester tester) async {
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
  }

  const pasted = '<html>\n  <body>test</body>\n\n</html>\n';
  for (final width in [375, 1280]) {
    for (final floating in [false, true]) {
      testWidgets('draft fits three lines and errors at $width floating $floating', (tester) async {
        debugDisableShadows = false;
        final client = await _open(tester, width, floating: floating);
        final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
        final undo = core.debugSessionStats().undoLen;
        final visual = find.byType(VisualBox);
        final initial = tester.getRect(visual);
        List<double> saved() {
          final frame = core.frame(width: width.toDouble(), height: 812, frameIntervalUs: BigInt.zero);
          return floating ? frame.floatingEmbeds.single.rect : frame.pinnedEmbeds.single.rect;
        }
        final original = saved();
        await tester.enterText(words, 'Draw the sun\nabove the sea\nwith a sailboat');
        await frames(tester);
        final taller = tester.getRect(visual);
        expect(taller.height, greaterThan(initial.height));
        await _tap(tester, send);
        client.stream.addError(AiFault.quota);
        await frames(tester);
        final error = find.textContaining('account has no money');
        final failed = tester.getRect(visual);
        expect(failed.height, greaterThan(taller.height));
        expect(tester.getTopLeft(words).dy, greaterThan(failed.top));
        expect(tester.getBottomLeft(error).dy, lessThan(failed.bottom));
        await keep(tester, 'long-error-$width-${floating ? 'floating' : 'pinned'}');
        draft.scriptError = 'Line one\nLine two\nLine three';
        draft.changed();
        await frames(tester);
        final longest = tester.getRect(visual);
        expect(saved(), original);
        expect(tester.getBottomLeft(find.text(draft.scriptError!)).dy, lessThan(longest.bottom));
        await openPill(tester, draft.target);
        final handle = find.byKey(ValueKey(floating ? 'floating-resize' : 'pinned-resize-${draft.target}'));
        expect((tester.getCenter(handle) - longest.bottomRight).distance, lessThan(1));
        await _tap(tester, gripOf(draft.target));
        await _tap(tester, send);
        await _tap(tester, find.text('Stop'));
        await tester.enterText(words, 'Sunset');
        await frames(tester);
        expect(tester.getRect(visual), initial);
        expect(core.debugSessionStats().undoLen, undo);
        debugDisableShadows = true;
        await _close(tester);
      }, skip: !Platform.isLinux);
    }
  }

  testWidgets('an offscreen answer keeps its layer below a later visual', (tester) async {
    final client = await _open(tester, 820);
    final id = core.listEmbeds().single.id;
    await tester.enterText(words, _words);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await frames(tester);
    final next = core.addVisualDraft(rect: [180, 260, 360, 216]);
    core.pan(dx: -1400, dy: 0);
    coreChanged(tester);
    await frames(tester);
    expect(client.stream.hasListener, isTrue);
    client.stream.add(VisualAnswer(_code, null, null, null));
    await frames(tester);
    core.pan(dx: 1400, dy: 0);
    coreChanged(tester);
    await frames(tester);
    expect(core.listEmbeds().map((item) => item.id), [next, id]);
    expect(core.visual(id: id)!.$1, _code);
    core.undo();
    expect(core.listEmbeds().single.id, id);
    core.undo();
    expect(core.listEmbeds(), isEmpty);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('new visual stays readable at quarter zoom, appears on the map and deletes', (tester) async {
    await openCanvas(tester, size: const Size(375, 812), settings: _settings);
    core.zoomAt(x: 180, y: 406, factor: .25);
    coreChanged(tester);
    await frames(tester);
    await _tap(tester, find.byKey(const ValueKey('dock-more-options')));
    await _tap(tester, find.text('Add visual'));
    final box = tester.getRect(find.byType(VisualBox));
    expect(box.width, closeTo(340, 1));
    expect(box.left, greaterThan(0));
    expect(box.right, lessThan(375));
    expect(core.minimapUpdate(aspect: 1, knownInkRev: BigInt.zero).snapshot!.strokes, hasLength(1));
    await key(tester, LogicalKeyboardKey.escape);
    await key(tester, LogicalKeyboardKey.delete);
    expect(core.listEmbeds(), isEmpty);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('draft handles resize while pasting, typing and generating', (tester) async {
    final client = await _open(tester, 375);
    final id = core.listEmbeds().single.id;
    final box = find.byType(VisualBox);
    for (final field in [paste, words, find.text('Stop')]) {
      if (field == words) {
        await tester.enterText(words, _words);
      } else if (field != paste) {
        await _tap(tester, send);
      }
      await frames(tester);
      await openPill(tester, id);
      for (final side in ['scale', 'resize']) {
        final grip = find.byKey(ValueKey('pinned-$side-$id'));
        expect(grip, findsOneWidget);
        for (final control in [field, if (send.evaluate().isNotEmpty) send]) {
          expect(tester.getRect(grip).overlaps(tester.getRect(control)), isFalse);
        }
      }
    }
    final before = tester.getSize(box);
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(0, 60));
    await frames(tester);
    final resized = tester.getSize(box);
    expect(resized.height, greaterThan(before.height));
    client.stream.add(VisualAnswer(_code, null, null, null));
    await frames(tester);
    expect(tester.getSize(box), resized);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('resized floating draft margin draws once and releases a cancelled pen for retry', (tester) async {
    await _open(tester, 1280, floating: true);
    await _tap(tester, find.byTooltip('Pen'));
    final id = core.listEmbeds().single.id;
    expect(core.moveFloatingEmbed(id: id, rect: [240, 130, 490, 380], width: 560, commit: true), isTrue);
    coreChanged(tester);
    await frames(tester);
    final card = find.byType(VisualBox);
    final prompt = find.byType(VisualPrompt);
    final center = tester.getCenter(card);
    final bottom = tester.getRect(card).bottomCenter;
    final promptBottom = tester.getRect(prompt).bottomCenter;
    expect(bottom.dy, greaterThan(promptBottom.dy));
    final margin = (bottom + promptBottom) / 2;
    const pen = PointerDeviceKind.stylus;
    const delta = Offset(65, 0);
    await tester.dragFrom(margin, delta, kind: pen);
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    final held = TestPointer(98, pen);
    await tester.sendEventToBinding(held.down(margin));
    await tester.sendEventToBinding(held.move(margin - delta));
    await tester.pump();
    expect(core.gestureActive(), isTrue);
    await tester.sendEventToBinding(const PointerCancelEvent(pointer: 98, kind: PointerDeviceKind.touch));
    await tester.pump();
    expect(core.gestureActive(), isFalse);
    final before = core.debugSessionStats().strokeCount;
    await tester.dragFrom(margin, const Offset(0, -120), kind: pen);
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, before + BigInt.one);
    expect(tester.getCenter(card), center);
    await tester.tapAt(tester.getCenter(paste), kind: pen);
    await frames(tester);
    expect(codeField, findsOneWidget);
    expect(core.debugSessionStats().strokeCount, before + BigInt.one);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('pen draws from blank floating draft space and taps its controls without ink', (tester) async {
    await _open(tester, 1280, floating: true);
    await _tap(tester, find.byTooltip('Pen'));
    final box = find.byType(VisualPrompt);
    final center = tester.getCenter(box);
    final blank = tester.getTopLeft(box) + const Offset(8, 8);
    const pen = PointerDeviceKind.stylus;
    await tester.dragFrom(blank, const Offset(70, 40), kind: pen);
    await frames(tester);
    expect(tester.getCenter(box), center);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    await tester.tapAt(tester.getCenter(paste), kind: pen);
    await frames(tester);
    expect(codeField, findsOneWidget);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('pen moves a floating visual by its pill and grip only', (tester) async {
    await _open(tester, 1280, floating: true);
    final id = core.listEmbeds().single.id;
    final box = find.byType(VisualPrompt);
    final center = tester.getCenter(box);
    const delta = Offset(30, 15);
    const pen = PointerDeviceKind.stylus;
    await tester.drag(pillOf(id), delta, kind: pen);
    await frames(tester);
    expect(tester.getCenter(box), center + delta);
    await tester.tapAt(tester.getCenter(pillOf(id)), kind: pen);
    await frames(tester);
    await tester.drag(gripOf(id), -delta, kind: pen);
    await frames(tester);
    expect(tester.getCenter(box), center);
    expect(core.debugSessionStats().strokeCount, BigInt.zero);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('reopened pinned draft takes pen on controls and leaves blank space for ink', (tester) async {
    final client = await _open(tester, 1280);
    final bytes = await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16)));
    await _close(tester);
    await tester.runAsync(() => core.openDocument(bytes: bytes!));
    await openCanvas(tester, blank: false, settings: _settings);
    final prompt = find.byType(VisualPrompt);
    final draft = tester.widget<VisualPrompt>(prompt).draft..client = client;
    const pen = PointerDeviceKind.stylus;
    final blank = tester.getTopLeft(prompt) + const Offset(8, 8);
    await tester.dragFrom(blank, const Offset(65, 0), kind: pen);
    await frames(tester);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    final view = core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).viewRevision;
    Future<void> tapPen(Finder target) async {
      await tester.tapAt(tester.getCenter(target), kind: pen);
      await frames(tester);
    }
    await tapPen(paste);
    expect(codeField, findsOneWidget);
    await tapPen(find.text('Describe'));
    await tapPen(words);
    expect(draft.wordsFocus.hasFocus, isTrue);
    await tester.enterText(words, _words);
    await tapPen(send);
    expect(client.calls, 1);
    await tapPen(find.text('Stop'));
    expect(client.stream.hasListener, isFalse);
    expect(core.debugSessionStats().strokeCount, BigInt.one);
    expect(core.frame(width: 1280, height: 800, frameIntervalUs: BigInt.zero).viewRevision, view);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final reopen in [true, false]) {
    testWidgets('canvas draft follows the view through generation, reopen $reopen', (tester) async {
      final client = await _open(tester, 820);
      final item = core.listEmbeds().single;
      final box = find.byType(VisualPrompt);
      await tester.enterText(words, _words);
      for (final factor in [.5, 2.0]) {
        final center = tester.getCenter(box);
        final width = tester.getTopRight(box).dx - tester.getTopLeft(box).dx;
        core.zoomAt(x: center.dx, y: center.dy, factor: factor);
        core.pan(dx: 40, dy: 0);
        coreChanged(tester);
        await frames(tester);
        expect(tester.getCenter(box).dx, closeTo(center.dx + 40, 1));
        expect(tester.getTopRight(box).dx - tester.getTopLeft(box).dx, closeTo(width * factor, 1));
        if (factor == .5) await _tap(tester, send);
      }
      expect(find.text('Stop'), findsOneWidget);
      expect(item.floating, isFalse);
      if (reopen) {
        final bytes = await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16)));
        await _close(tester);
        await tester.runAsync(() => core.openDocument(bytes: bytes!));
        expect(core.listEmbeds().single.damaged, isFalse);
        expect(core.visual(id: item.id)!.$1, '');
        expect(client.stream.hasListener, isFalse);
        return;
      }
      final before = tester.getRect(find.byType(VisualBox));
      client.stream.add(VisualAnswer(_code, null, null, null));
      await frames(tester);
      expect(tester.getRect(find.byType(VisualBox)), before);
      expect(core.listEmbeds().single.layerIndex, item.layerIndex);
      core.undo();
      expect(core.listEmbeds(), isEmpty);
      core.redo();
      expect(core.visual(id: item.id)!.$1, _code);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  Future<void> openEditor(WidgetTester tester, int width, {bool code = true}) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': pasted};
      if (call.method == 'Clipboard.hasStrings') return {'value': true};
      return null;
    });
    await _open(tester, width, floating: true);
    await finished(tester);
    if (code) {
      await revealControl(tester, find.byTooltip('See the code'));
      await _tap(tester, find.byTooltip('See the code'));
      await tester.enterText(field, '');
    }
  }

  Future<void> closeSettings(WidgetTester tester, int width) async {
    if (width == 375) await _tap(tester, find.byTooltip('Back'));
    await _tap(tester, find.byTooltip('Close'));
  }

  testWidgets('entry names, line cap and keyboard setup', (tester) async {
    final client = await _open(tester, 375, saved: false);
    expect(find.bySemanticsLabel(RegExp('Describe a visual')), findsWidgets);
    await _tap(tester, paste);
    expect(find.bySemanticsLabel(RegExp('Paste HTML / CSS / JS')), findsWidgets);
    expect(send, findsOneWidget);
    await tester.enterText(codeField, 'abc');
    await frames(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await frames(tester);
    expect(find.text('abc'), findsOneWidget);
    expect(tester.widget<TextField>(codeField).focusNode!.hasFocus, isFalse);
    await _tap(tester, find.text('Describe'));
    await tester.enterText(words, 'one\ntwo\nthree');
    await frames(tester);
    final height = tester.getSize(words).height;
    await tester.enterText(words, 'one\ntwo\nthree\nfour');
    await frames(tester);
    expect(tester.getSize(words).height, height);
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    await frames(tester);
    expect(find.text('What is sent'), findsOneWidget);
    expect(client.calls, 0);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('keyboard focus returns to a parked entry before submitting', (tester) async {
    await _open(tester, 820);
    final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
    await _tap(tester, paste);
    await tester.enterText(codeField, '<p>Words</p>');
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    windows.closePrompt();
    await frames(tester);
    tester.widget<TextField>(codeField).focusNode!.requestFocus();
    await frames(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await frames(tester);
    expect(core.visual(id: core.listEmbeds().single.id)!.$1, '<p>Words</p>');
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('empty pinned visual keeps the entry and the words', (tester) async {
    await _open(tester, 820, floating: true);
    final id = core.listEmbeds().single.id;
    await tester.enterText(words, _words);
    expect(core.pinEmbed(id: id, shown: [12, 200, 360, 200]), isTrue);
    coreChanged(tester);
    await frames(tester);
    expect(gripOf(id), findsNothing);
    expect(pillOf(id), findsOneWidget);
    expect(paste, findsOneWidget);
    expect(find.text(_words), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('phone first layout keeps 340 wide and fits the bar', (tester) async {
    await _open(tester, 375, floating: true);
    final id = core.listEmbeds().single.id;
    final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
    await _tap(tester, paste);
    await tester.enterText(codeField, '<div>test</div>');
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
    windows.page!.onVisualEvent({'event': 'alive', 'naturalWidth': 600, 'naturalHeight': 220});
    await frames(tester);
    expect(tester.getSize(find.byKey(ValueKey('floating-picture-$id'))), const Size(340, 220));
    await _close(tester);
  }, skip: !Platform.isLinux);

  const undisturbed = '<script>let quiet;const rest=()=>{clearTimeout(quiet);quiet=setTimeout(()=>{'
      'throw Error(`height \${innerHeight} style \${document.documentElement.getAttribute("style")}`)},800)};'
      'rest();addEventListener("resize",rest)</script>';
  const sizeCanvas = 'const c=document.querySelector("canvas"),size=()=>{c.width=innerWidth;c.height=innerHeight};size();';
  const canvas = '<body style="margin:0"><canvas style="display:block"></canvas>';
  for (final (name, code, fills, checked) in [
    ('content as tall as its box', '<html style="color: red"><body style="margin:0"><div style="height:151px">Words</div>', false, true),
    ('a full viewport block', '<html style="color: red"><body style="margin:0"><div style="height:100vh">Words</div>', true, true),
    ('a full height body', '<html style="color: red; height: 100%"><body style="margin:0;height:100%">Words', true, true),
    ('a centered page', '<html style="color: red"><body style="margin:0;min-height:100vh;display:grid;place-items:center">Words', true, true),
    ('a partly stretched page', '<html style="color: red"><body style="margin:0"><div style="height:calc(50vh + 75px)">Words</div>', true, true),
    ('a canvas sized once', '$canvas<script>$sizeCanvas</script>', true, false),
    ('a canvas sized after a pause', '$canvas<script>${sizeCanvas}let t;onresize=()=>{clearTimeout(t);t=setTimeout(size,250)}</script>', true, false),
  ]) {
    test('first layout tells $name from its box', () async {
      final page = _HelperPage(checked ? '$code$undisturbed' : code)..resize(360, 151, 1);
      addTearDown(() {
        page.dispose();
        return page.stopped;
      });
      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 300 && !done() && page.trouble == null; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 20));
        }
        expect(page.trouble, isNull);
        expect(done(), isTrue);
      }

      await until(() => !page.loading);
      Size? fitted;
      page.fit(680, (width, height) => fitted = Size(width, height));
      await until(() => fitted != null);
      expect(page.natural, fills ? Size.zero : const Size(340, 151));
      expect(fitted, page.natural);
      if (checked) {
        await until(() => page.error != null);
        expect(page.error, contains('height 151 style color: red'));
      }
    }, skip: !Platform.isLinux || !Platform.environment.containsKey('VISUAL_TEST_HELPER'));
  }

  for (final width in [375, 820, 1280]) {
    for (final dark in [false, true]) {
      testWidgets('paste menu fits rendered page at $width dark $dark', (tester) async {
        debugDisableShadows = false;
        late _HelperPage page;
        await _open(tester, width, saved: false, dark: dark, floating: true, start: (code) => page = _HelperPage(code));
        final name = '$width-${dark ? 'dark' : 'light'}';
        final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
        await tester.enterText(words, 'Make a counter');
        await _tap(tester, send);
        expect(find.text('What is sent'), findsOneWidget);
        await keep(tester, 'service-$name');
        await closeSettings(tester, width);
        expect(find.text('Make a counter'), findsOneWidget);
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') return {'text': _code};
          if (call.method == 'Clipboard.hasStrings') return {'value': true};
          return null;
        });
        await tester.longPressAt(tester.getTopLeft(words) + const Offset(18, 12));
        await frames(tester);
        await _tap(tester, find.text('Paste'));
        final id = core.listEmbeds().single.id;
        expect(core.visual(id: id)!.$1, _code);
        for (var i = 0; i < 500 && windows.page?.picture.value == null && windows.failure == null; i++) {
          await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
          await tester.pump();
        }
        await pumpUntil(tester, () => page.natural != null || windows.failure != null, waitingFor: 'the helper to measure the page');
        await settle(tester);
        expect(windows.failure, isNull);
        expect(page.natural!.width, 340);
        expect(page.natural!.height, closeTo(150, 1));
        expect(tester.getSize(find.byKey(ValueKey('floating-picture-$id'))).width, 340);
        expect(tester.getSize(find.byKey(ValueKey('floating-picture-$id'))).height, closeTo(151, 1));
        await keep(tester, 'counter-$name');
        debugDisableShadows = true;
        await _close(tester);
      }, skip: !Platform.isLinux || !Platform.environment.containsKey('VISUAL_TEST_HELPER'));

      testWidgets('empty entry, Escape, retry and Stop at $width dark $dark', (tester) async {
        debugDisableShadows = false;
        final client = await _open(tester, width, dark: dark,
            settings: _settings.copyWith(aiService: AiService.openRouter, aiModel: 'deepseek/deepseek-v4.1-flash'));
        final name = '$width-${dark ? 'dark' : 'light'}';
        final box = find.byType(VisualPrompt);
        expect(tester.getSize(box).width, width == 375 ? 340 : 360);
        expect(tester.getSize(box).height, lessThan(170));
        expect(find.byType(TextField), findsOneWidget);
        expect(paste, findsOneWidget);
        expect(find.text('What is sent'), findsNothing);
        await keep(tester, 'entry-$name');
        await tester.enterText(words, 'Draw a sunset');
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await frames(tester);
        expect(tester.widget<TextField>(words).focusNode!.hasFocus, isFalse);
        expect(find.text('Draw a sunset'), findsOneWidget);
        await _tap(tester, words);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await frames(tester);
        expect(find.textContaining('tokens'), findsNothing);
        expect(find.text('Stop'), findsOneWidget);
        expect(paste, findsNothing);
        expect(codeField, findsNothing);
        const caption = 'OpenRouter · deepseek-v4.1-flash';
        expect(find.text(caption), findsOneWidget);
        client.stream.add(VisualProgress(2140, estimated: true));
        await tester.pump(const Duration(seconds: 90));
        await frames(tester);
        expect(find.text('Working · 90 s · about 2,140 tokens'), findsOneWidget);
        await keep(tester, 'working-$name');
        client.stream.addError(AiFault.offline);
        await frames(tester);
        expect(find.textContaining('No connection'), findsOneWidget);
        expect(find.text('Draw a sunset'), findsOneWidget);
        expect(paste, findsOneWidget);
        await keep(tester, 'failed-$name');
        await _tap(tester, send);
        expect(client.calls, 2);
        await _tap(tester, find.text('Stop'));
        expect(find.text('Draw a sunset'), findsOneWidget);
        expect(paste, findsOneWidget);
        await _tap(tester, send);
        client.stream.add(VisualAnswer(_code, 10, 2140, .02));
        await frames(tester);
        expect(find.text('What should change?'), findsOneWidget);
        expect(find.text(caption), findsOneWidget);
        expect(find.byTooltip('Close prompt'), findsOneWidget);
        expect(find.text('What is sent'), findsNothing);
        expect(find.text('Change it'), findsNothing);
        for (final button in [send, words, find.byTooltip('Close prompt')]) {
          expect(tester.getRect(button).shortestSide, greaterThanOrEqualTo(43.99));
        }
        if (Platform.environment.containsKey('VISUAL_TEST_HELPER')) {
          final windows = tester.widget<VisualPrompt>(box).windows;
          await pumpUntil(tester, () => windows.page?.picture.value != null || windows.failure != null);
          await settle(tester);
          expect(windows.failure, isNull);
        }
        await keep(tester, 'panel-$name');
        await tester.enterText(words, 'Make it green');
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await key(tester, LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        expect(client.calls, 3);
        expect(tester.widget<TextField>(words).controller!.text, 'Make it green\n');
        await key(tester, LogicalKeyboardKey.enter);
        expect(client.request.code, _code);
        expect(client.calls, 4);
        client.stream.add(VisualProgress(2140, estimated: false));
        await frames(tester);
        expect(find.textContaining('2,140 tokens'), findsOneWidget);
        expect(find.byType(LinearProgressIndicator), findsNothing);
        expect(find.byTooltip('Close prompt'), findsNothing);
        await keep(tester, 'changing-$name');
        client.stream.addError(AiFault.wrongKey);
        await frames(tester);
        expect(find.text('AI settings'), findsOneWidget);
        expect(find.textContaining('Make it green'), findsOneWidget);
        await _tap(tester, find.text('AI settings'));
        expect(find.byKey(const ValueKey('settings-page-ai')), findsOneWidget);
        debugDisableShadows = true;
        await _close(tester);
      }, skip: !Platform.isLinux);
    }
  }

  for (final kind in [PointerDeviceKind.touch, PointerDeviceKind.mouse, PointerDeviceKind.stylus]) {
    testWidgets('drag empty space and delete the visual by $kind', (tester) async {
      await _open(tester, 1280, floating: true);
      final box = find.byType(VisualPrompt);
      final center = tester.getCenter(box);
      final from = tester.getTopLeft(box) + const Offset(8, 8);
      const delta = Offset(90, 45);
      await tester.dragFrom(from, delta, kind: kind);
      await frames(tester);
      expect(tester.getCenter(box), kind == PointerDeviceKind.stylus ? center : center + delta);
      await tester.tapAt(from + delta, kind: kind);
      await frames(tester);
      final id = core.listEmbeds().single.id;
      if (kind == PointerDeviceKind.stylus) {
        for (final target in [pillOf(id), pillButton(id, 'More'), find.text('Delete')]) {
          await tester.tapAt(tester.getCenter(target), kind: kind);
          await settlePill(tester);
        }
      } else {
        await pillAction(tester, id, 'Delete');
      }
      expect(core.listEmbeds(), isEmpty);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('touch deletes a floating visual after the stylus palm rejection window', (tester) async {
    await _open(tester, 1280, floating: true);
    final id = core.listEmbeds().single.id;
    final box = find.byType(VisualPrompt);
    final center = tester.getCenter(box);
    final from = tester.getTopLeft(box) + const Offset(8, 8);
    final to = from + const Offset(90, 45);
    await press(tester, from, to: to, kind: PointerDeviceKind.stylus);
    expect(tester.getCenter(box), center);
    await press(tester, to, kind: PointerDeviceKind.stylus);
    for (final target in [pillOf(id), pillButton(id, 'More'), find.text('Delete')]) {
      await press(tester, tester.getCenter(target), kind: PointerDeviceKind.touch);
    }
    expect(core.listEmbeds(), isEmpty);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final manual in [true, false]) {
    testWidgets('first answer fits once and respects a custom size $manual', (tester) async {
      final client = await _open(tester, 1280, floating: true);
      final id = core.listEmbeds().single.id;
      final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
      await tester.enterText(words, _words);
      await _tap(tester, send);
      const chosen = [240.0, 130.0, 490.0, 380.0];
      if (manual) {
        expect(core.moveFloatingEmbed(id: id, rect: chosen, width: 560, commit: true), isTrue);
        coreChanged(tester);
        await frames(tester);
      }
      client.stream.add(VisualAnswer(_code, null, null, null));
      await frames(tester);
      windows.page!.onVisualEvent({'event': 'alive', 'naturalWidth': 710, 'naturalHeight': 630});
      await frames(tester);
      core.FloatingEmbedOut item() => core.frame(width: 1280, height: 812, frameIntervalUs: BigInt.zero).floatingEmbeds.single;
      final first = item().rect.toList();
      if (manual) {
        expect(first, chosen);
        expect(item().pageWidth, 560);
      } else {
        expect(first.sublist(2), [680, 520]);
      }
      windows.page!.onVisualEvent({'event': 'alive', 'naturalWidth': 360, 'naturalHeight': 190});
      await frames(tester);
      expect(item().rect.toList(), first);
      _joined(tester);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('typed code checks bytes, runs on Enter and falls back after a second', (tester) async {
    await _open(tester, 1280, floating: true);
    final id = core.listEmbeds().single.id;
    await _tap(tester, paste);
    await tester.enterText(codeField, 'á' * 100001);
    await tester.testTextInput.receiveAction(TextInputAction.done);
    await frames(tester);
    expect(find.textContaining('200 KB'), findsOneWidget);
    expect(core.visual(id: id)!.$1, isEmpty);
    await tester.enterText(codeField, '<p>Test</p>');
    expect(core.visual(id: id)!.$1, isEmpty);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await frames(tester, 13);
    expect(core.visual(id: id)!.$1, '<p>Test</p>');
    expect(tester.getSize(find.byKey(ValueKey('floating-picture-$id'))), const Size(420, 271));
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final floating in [false, true]) {
    testWidgets('reopened draft accepts touch while drawing, floating $floating', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => call.method == 'read' ? 'fake-secret' : null,
      );
      core.newCanvas();
      core.frame(width: 820, height: 812, frameIntervalUs: BigInt.zero);
      final id = core.addVisualDraft(rect: [180, 260, 360, 216]);
      if (floating) expect(core.floatEmbed(id: id), isTrue);
      final bytes = await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16)));
      core.newCanvas();
      await tester.runAsync(() => core.openDocument(bytes: bytes!));
      await openCanvas(tester, size: const Size(820, 812), blank: false, settings: _settings, startVisual: _Page.new);
      final box = tester.getRect(find.byType(VisualBox));
      expect(box.height, 216);
      for (final control in [find.ancestor(of: paste, matching: find.byWidgetPredicate((w) => w is TextButton)), send]) {
        final bounds = tester.getRect(control);
        expect(bounds.shortestSide, greaterThanOrEqualTo(48));
        expect(bounds.intersect(box), bounds);
      }
      final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
      draft.client = _Client();
      await _tap(tester, paste);
      expect(codeField, findsOneWidget);
      await _tap(tester, find.text('Describe'));
      await key(tester, LogicalKeyboardKey.escape);
      await _tap(tester, words);
      expect(draft.wordsFocus.hasFocus, isTrue);
      await tester.enterText(words, _words);
      await _tap(tester, send);
      expect(draft.busy, isTrue);
      await _tap(tester, find.text('Stop'));
      expect(draft.busy, isFalse);
      await _tap(tester, paste);
      expect(codeField, findsOneWidget);
      expect(tester.widget<TextField>(codeField).focusNode!.hasFocus, isTrue);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData' ? {'text': pasted} : null);
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(core.visual(id: id)!.$1, pasted);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  test('entry text contrasts with the surface in every theme', () {
    for (final palette in AppPalette.presets) {
      for (final mode in Brightness.values) {
        final t = BrandTokens.resolve(palette, mode);
        for (final color in [t.ink, t.ink2, t.danger]) {
          final ratio = (color.computeLuminance() + .05) / (t.surface.computeLuminance() + .05);
          expect(ratio < 1 ? 1 / ratio : ratio, greaterThanOrEqualTo(4.5), reason: '${palette.name} $mode');
        }
      }
    }
  });

  for (final source in ['body { color: red; }', 'document.body.textContent = "Hi";']) {
    testWidgets('paste runs $source from the description', (tester) async {
      await _open(tester, 820);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
          (call) async => call.method == 'Clipboard.getData' ? {'text': source} : null);
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(core.visual(id: core.listEmbeds().single.id)!.$1, source);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('paste distinguishes words from code and keeps both drafts', (tester) async {
    var reads = 0;
    String? clipboard;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method != 'Clipboard.getData') return null;
      reads++;
      if (clipboard == null) throw PlatformException(code: 'denied');
      return {'text': clipboard};
    });
    await _open(tester, 820);
    expect(reads, 0);
    await tester.enterText(words, 'Draw');
    await _tap(tester, paste);
    expect(tester.widget<TextField>(codeField).focusNode!.hasFocus, isTrue);
    await tester.enterText(codeField, '<div>');
    await _tap(tester, find.text('Describe'));
    clipboard = ' Smile (happy)';
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    clipboard = ' and ';
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    clipboard = 'draw(sunset)';
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(find.text('Draw Smile (happy) and draw(sunset)'), findsOneWidget);
    await _tap(tester, paste);
    expect(find.text('<div>'), findsOneWidget);
    await _tap(tester, find.text('Describe'));
    clipboard = pasted;
    await _tap(tester, paste);
    expect(core.visual(id: core.listEmbeds().single.id)!.$1, pasted);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('empty visual has one field and paste runs the original multiline code', (tester) async {
    await _open(tester, 1280, floating: true);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData' ? {'text': pasted} : null);
    expect(find.byType(VisualBox), findsOneWidget);
    expect(find.text('Describe a visual...'), findsOneWidget);
    await _tap(tester, words);
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    await frames(tester);
    expect(core.visual(id: core.listEmbeds().single.id)!.$1, pasted);
    expect(find.byType(VisualBox), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final code in [true, false]) {
    testWidgets('paste after selecting the visual again with code editor $code', (tester) async {
      await openEditor(tester, 1280, code: code);
      await _tap(tester, find.byTooltip('Select'));
      await press(tester, const Offset(150, 380));
      final titleTarget = tester.getCenter(pillOf(core.listEmbeds().single.id));
      await press(tester, titleTarget, to: titleTarget + const Offset(30, 20));
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(tester.widget<TextField>(field).controller!.text, pasted);
      expect(core.listEmbeds(), hasLength(1));
      await _close(tester);
    }, skip: !Platform.isLinux);

    testWidgets('paste into a selected pinned visual with code editor $code', (tester) async {
      await openEditor(tester, 1280, code: code);
      await _tap(tester, find.byTooltip('Select'));
      final id = core.listEmbeds().single.id;
      expect(core.pinEmbed(id: id, shown: [300, 100, 560, 300]), isTrue);
      core.selectEmbeds(ids: [id]);
      coreChanged(tester);
      await frames(tester);
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(tester.widget<TextField>(field).controller!.text, pasted);
      expect(core.listEmbeds(), hasLength(1));
      await _close(tester);
    }, skip: !Platform.isLinux);

    testWidgets('visual field menu pastes with code editor $code', (tester) async {
      await openEditor(tester, 1280, code: code);
      await tester.longPressAt(tester.getTopLeft(field) + const Offset(18, 12));
      await frames(tester);
      await _tap(tester, find.text('Paste'));
      expect(tester.widget<TextField>(field).controller!.text, pasted);
      expect(core.listEmbeds(), hasLength(1));
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('paste on the canvas leaves the unselected visual alone', (tester) async {
    await openEditor(tester, 1280);
    await _tap(tester, find.byTooltip('Select'));
    await press(tester, const Offset(150, 380));
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(core.listEmbeds(), hasLength(2));
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final width in [375, 820, 1280]) {
    for (final code in [true, false]) {
      testWidgets('visual paste and undo at $width with code editor $code', (tester) async {
        await openEditor(tester, width, code: code);
        final editor = tester.widget<EditableText>(find.byType(EditableText));
        expect(editor.focusNode.hasFocus, isTrue);
        await frames(tester);
        await key(tester, LogicalKeyboardKey.keyV, control: true);
        expect(editor.controller.text, pasted);
        await key(tester, LogicalKeyboardKey.keyZ, control: true);
        expect(editor.controller.text, isEmpty);
        expect(core.listEmbeds(), hasLength(1));
        await _close(tester);
      }, skip: !Platform.isLinux);
    }
  }

  for (final width in [375, 820, 1280]) {
    testWidgets('prompt follows pinned zoom at $width', (tester) async {
      await _open(tester, width, floating: true);
      await finished(tester);
      _joined(tester);
      final id = core.listEmbeds().single.id;
      expect(core.pinEmbed(id: id, shown: [10, 100, width == 375 ? 350 : 560, 300]), isTrue);
      for (final factor in [1.0, .6, 2.0]) {
        core.zoomAt(x: 180, y: 300, factor: factor);
        coreChanged(tester);
        await frames(tester);
        _joined(tester);
      }
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  for (final width in [375, 1280]) {
    testWidgets('prompt, key, generation and undo at $width', (tester) async {
      final client = await _open(tester, width, saved: false);
      final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
      final id = core.listEmbeds().single.id;
      Future<void> shot(String name) => keep(tester, '$name-$width');
      Future<void> tap(String label) => _tap(tester, find.text(label));
      expect(find.textContaining('Binary search'), findsNothing);
      await shot('empty');
      await tester.enterText(words, _words);
      await _tap(tester, send);
      expect(find.byKey(const ValueKey('settings-page-ai')), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, ' fake-secret ');
      expect(find.textContaining('may cost a second request'), findsOneWidget);
      expect(find.textContaining('64,000 tokens'), findsOneWidget);
      expect(find.textContaining('Anthropic keeps requests for 30 days'), findsOneWidget);
      expect(find.text('What is sent'), findsOneWidget);
      expect(find.textContaining('the answer and error go back'), findsOneWidget);
      await tap('Check and save');
      expect(find.text('Key saved'), findsOneWidget);
      await closeSettings(tester, width);
      expect(find.text(_words), findsOneWidget);
      expect(windows.prefs.settings.toJson().toString(), isNot(contains('fake-secret')));
      await _tap(tester, send);
      await tester.pump(const Duration(seconds: 72));
      await frames(tester);
      expect(find.textContaining('72 s'), findsOneWidget);
      expect(find.textContaining('Working'), findsOneWidget);
      await tap('Stop');
      expect(client.stream.hasListener, isFalse);
      await _tap(tester, send);
      client.stream.add(VisualProgress(120, estimated: true));
      await frames(tester);
      expect(find.textContaining('about 120'), findsOneWidget);
      await shot('waiting');
      client.stream.add(VisualFixing());
      await frames(tester);
      expect(find.textContaining('Fixing the answer'), findsOneWidget);
      expect(find.textContaining('about 120'), findsOneWidget);
      await shot('fixing');
      await tap('Stop');
      expect(client.stream.hasListener, isFalse);
      client.stream.add(VisualAnswer('late', 1, 1, null));
      await frames(tester);
      expect(core.visual(id: id)!.$1, '');
      for (final fault in AiFault.values) {
        await _tap(tester, send);
        client.stream.addError(fault);
        await frames(tester);
        expect(find.text(_words), findsOneWidget);
        expect(windows.prompt!.fault, fault);
        if (fault == AiFault.wrongKey) {
          await _tap(tester, send);
          await tap('Change');
          await tester.enterText(find.byType(TextField).last, 'fake-secret');
          await tap('Check and save');
          await closeSettings(tester, width);
          expect(windows.prompt!.fault, isNull);
        }
        if (fault == AiFault.capped) {
          expect(
            find.textContaining('Anthropic cut the answer short. Try again or pick another model.'),
            findsOneWidget,
          );
        }
        if (fault == AiFault.quota) await shot('fault');
      }
      expect(client.calls, AiFault.values.length + 2);
      await _tap(tester, send);
      client.stream.add(VisualAnswer(_code, 1000, 1800, .04));
      await frames(tester);
      expect(core.visual(id: id)!.$1, _code);
      expect(windows.page, isNotNull);
      if (Platform.environment.containsKey('VISUAL_TEST_HELPER')) {
        await pumpUntil(tester, () => windows.page?.picture.value != null || windows.failure != null);
        await settle(tester);
      }
      expect(find.textContaining(r'$0.04'), findsNothing);
      await shot('done');
      await _tap(tester, find.byTooltip('Close prompt'));
      await revealControl(tester, find.byTooltip('Change it'));
      windows.ask(id);
      await frames(tester);
      windows.prompt!.client = client;
      await tester.enterText(find.byType(TextField), 'Count in twos');
      await frames(tester);
      await shot('change');
      await _tap(tester, send);
      expect(client.request.code, _code);
      client.stream.add(VisualAnswer('second', null, null, null));
      await frames(tester);
      expect(core.visual(id: id), ('second', 1, 2));
      expect(find.textContaining('cost not known'), findsNothing);
      await _tap(tester, find.byTooltip('Undo'));
      expect(core.visual(id: id)!.$1, _code);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('discard a broken page and keep only the checked repair', (tester) async {
    final pages = <_Page>[];
    final client = await _open(
      tester,
      820,
      start: (code) {
        final page = _Page(code);
        pages.add(page);
        return page;
      },
    );
    final windows = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).windows;
    final id = core.listEmbeds().single.id;
    await tester.enterText(words, _words);
    await _tap(tester, send);
    final first = client.check('<html>broken</html>');
    pages.single.onVisualEvent({'event': 'error', 'text': 'ReferenceError: missing'});
    expect(await first, 'ReferenceError: missing');
    expect(pages.single.disposed, isTrue);
    expect(core.visual(id: id)!.$1, isEmpty);
    client.stream.add(VisualFixing());
    await frames(tester);
    final second = client.check(_code);
    pages.last.onVisualEvent({'event': 'alive', 'top': 0, 'end': 0});
    expect(await second, isNull);
    client.stream.add(VisualAnswer(_code, 1, 1, .06));
    await frames(tester);
    expect(core.visual(id: id), (_code, 0, 1));
    expect(pages, hasLength(2));
    expect(windows.page, same(pages.last));
    expect(find.textContaining(r'$0.06'), findsNothing);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('a script error in the repair keeps the original words and page', (tester) async {
    late _Page page;
    final client = await _open(tester, 820, start: (code) => page = _Page(code));
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, _words);
    await _tap(tester, send);
    client.stream.add(VisualFixing());
    await frames(tester);
    final check = client.check('<html>broken</html>');
    page.onVisualEvent({'event': 'error', 'text': 'ReferenceError: missing'});
    expect(await check, 'ReferenceError: missing');
    client.stream.addError(AiFault.malformed);
    await frames(tester);
    expect(find.textContaining('ReferenceError: missing'), findsOneWidget);
    expect(find.text(_words), findsOneWidget);
    expect(core.visual(id: id)!.$1, _code);
    expect(page.disposed, isTrue);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('Stop discards the page being checked during repair', (tester) async {
    late _Page page;
    final client = await _open(tester, 375, start: (code) => page = _Page(code));
    await tester.enterText(words, _words);
    await _tap(tester, send);
    client.stream.add(VisualFixing());
    await frames(tester);
    final check = client.check(_code);
    await _tap(tester, find.text('Stop'));
    await check;
    expect(page.disposed, isTrue);
    expect(client.stream.hasListener, isFalse);
    expect(find.text(_words), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('keep a change that arrives during a stroke', (tester) async {
    final client = await _open(tester, 820);
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, 'make it green');
    await _tap(tester, send);
    core.pointerDown(id: BigInt.one, x: 12, y: 20, tUs: BigInt.one);
    expect(core.gestureActive(), isTrue);
    const green = '<html>green</html>';
    client.stream.add(VisualAnswer(green, null, null, null));
    unawaited(client.stream.close());
    await frames(tester);
    expect(core.visual(id: id)!.$1, _code);
    core.pointerUp(id: BigInt.one, tUs: BigInt.two);
    coreChanged(tester);
    await frames(tester);
    expect(core.visual(id: id), (green, 1, 2));
    expect(client.calls, 1);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('a changed version keeps the words and explains the conflict', (tester) async {
    final client = await _open(tester, 820);
    final id = core.listEmbeds().single.id;
    await tester.enterText(words, _words);
    await _tap(tester, send);
    expect(core.setVisualCode(id: id, code: _code), isTrue);
    client.stream.add(VisualAnswer('<html>late</html>', null, null, null));
    await frames(tester);
    expect(core.visual(id: id)!.$1, _code);
    expect(find.textContaining('The visual changed'), findsOneWidget);
    expect(find.text(_words), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final dark in [false, true]) {
    testWidgets('floating prompt scales with the box in dark mode $dark', (tester) async {
      await _open(tester, 1280, saved: false, dark: dark, floating: true);
      await finished(tester);
      final id = core.listEmbeds().single.id;
      double? ratio;
      for (final width in [560.0, 280.0, 140.0]) {
        expect(core.moveFloatingEmbed(id: id, rect: [300, 150, width, width * .75], width: 560, commit: true), isTrue);
        coreChanged(tester);
        await frames(tester);
        _joined(tester);
        final box = tester.getRect(find.byType(VisualBox));
        final button = tester.getRect(find.text('AI settings'));
        ratio ??= button.height / box.width;
        expect(button.height / box.width, closeTo(ratio, .0001));
        expect(find.text('AI settings').hitTestable(), findsOneWidget);
        await keep(tester, 'prompt-${dark ? 'dark' : 'light'}-${box.width.round()}');
      }
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('small visual keeps its whole prompt on screen', (tester) async {
    await _open(tester, 820, floating: true);
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    expect(core.pinEmbed(id: id, shown: [610, 350, 150, 200]), isTrue);
    coreChanged(tester);
    await frames(tester);
    final panel = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
    _joined(tester);
    expect(panel.right, lessThanOrEqualTo(820));
    expect(panel.top, closeTo(tester.getBottomLeft(find.byType(VisualBox)).dy, .01));
    expect(tester.getBottomRight(find.byTooltip('Close prompt')).dy, lessThanOrEqualTo(panel.bottom));
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('the floating panel fits after an error at maximum scale', (tester) async {
    final client = await _open(tester, 375, scale: maxUiScale, floating: true);
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, 'make it green');
    await _tap(tester, send);
    client.stream.addError(AiFault.incomplete);
    await frames(tester);
    final panel = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
    expect(panel.left, greaterThanOrEqualTo(0));
    expect(panel.right, lessThanOrEqualTo(375));
    expect(panel.bottom, lessThanOrEqualTo(812));
    expect(tester.getBottomRight(find.byTooltip('Close prompt')).dy, lessThanOrEqualTo(panel.bottom));
    expect(find.text('make it green'), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('a scaled down box leaves room for the change panel', (tester) async {
    final client = await _open(tester, 820, scale: maxUiScale, floating: true);
    final id = core.listEmbeds().single.id;
    expect(core.moveFloatingEmbed(id: id, rect: [360, 110, 150, 180], width: 560, commit: true), isTrue);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(words, _words);
    await _tap(tester, send);
    client.stream.add(VisualAnswer(_code, null, null, null));
    await frames(tester);
    final panel = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
    expect(tester.getBottomRight(find.byTooltip('Close prompt')).dy, lessThanOrEqualTo(panel.bottom));
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('keyboard leaves the phone prompt reachable', (tester) async {
    await _open(tester, 375);
    await tester.enterText(words, _words);
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await frames(tester);
    expect(tester.getBottomRight(find.byType(VisualPrompt)).dy, lessThanOrEqualTo(472));
    await tester.tapAt(tester.getCenter(send));
    await frames(tester);
    expect(find.text('Stop'), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  testWidgets('undoing something else leaves the request running', (tester) async {
    final client = await _open(tester, 1280);
    await tester.enterText(words, _words);
    await _tap(tester, send);
    core.addVisual(name: 'Other', code: 'sample', rect: [20, 20, 200, 80]);
    coreChanged(tester);
    await frames(tester);
    await _tap(tester, find.byTooltip('Undo'));
    expect(core.listEmbeds(), hasLength(1));
    expect(client.stream.hasListener, isTrue);
    expect(find.text('Stop'), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final width in [375, 820, 1280]) {
    for (final dark in [false, true]) {
      testWidgets('AI settings preserve the prompt and pasted key at $width dark $dark', (tester) async {
        final client = await _open(tester, width, saved: false, dark: dark)..checkFault = AiFault.offline;
        Future<void> shot(String name) => keep(tester, '$name-$width-${dark ? 'dark' : 'light'}');
        Future<void> tap(String label) => _tap(tester, find.text(label));
        if (width == 375) await shot('prompt');
        await tester.enterText(words, _words);
        await frames(tester);
        expect(find.byType(TextField), findsOneWidget);
        expect(find.text('Make it'), findsNothing);
        await shot('box-empty');
        await _tap(tester, send);
        expect(find.byKey(const ValueKey('settings-page-ai')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byType(VisualPrompt),
            matching: find.byWidgetPredicate((w) => w is TextField && w.obscureText),
          ),
          findsNothing,
        );
        if (width != 375) await shot('ai-empty');
        final fields = find.descendant(
          of: find.byKey(const ValueKey('settings-page-ai')),
          matching: find.byType(TextField),
        );
        await tester.enterText(fields.first, 'example-model');
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
          if (call.method == 'Clipboard.getData') return {'text': 'fake-secret'};
          return null;
        });
        await _tap(tester, fields.last);
        await key(tester, LogicalKeyboardKey.keyV, control: true);
        await tap('Check and save');
        expect(find.textContaining('No connection'), findsOneWidget);
        await shot('ai-fault');
        client.checkFault = null;
        await tap('Check and save');
        expect(find.text('Key saved'), findsOneWidget);
        await shot('ai-saved');
        await closeSettings(tester, width);
        expect(core.listEmbeds(), hasLength(1));
        expect(find.text(_words), findsOneWidget);
        await shot('box-ready');
        expect(find.text('example-model'), findsNothing);
        await _tap(tester, send);
        expect(client.request.prompt, _words);
        expect(client.request.model, 'example-model');
        expect(client.request.service, AiService.claude);
        client.stream.addError(AiFault.wrongKey);
        await frames(tester);
        await _tap(tester, send);
        expect(find.text('Key saved'), findsOneWidget);
        await closeSettings(tester, width);
        expect(find.textContaining('Change the key'), findsOneWidget);
        await _close(tester);
      }, skip: !Platform.isLinux);
    }
  }

  for (final dark in [false, true]) {
    testWidgets('phone system back leaves AI edits unsaved dark $dark', (tester) async {
      await _open(tester, 375, saved: false, dark: dark);
      await _tap(tester, send);
      await frames(tester);
      expect(find.byType(VisualPrompt), findsNothing);
      await keep(tester, 'ai-empty-375-${dark ? 'dark' : 'light'}');
      await _tap(tester, find.text('Other'));
      expect(find.text('Service address'), findsOneWidget);
      await tester.binding.handlePopRoute();
      await frames(tester);
      expect(find.byKey(const ValueKey('settings-tab-ai')), findsOneWidget);
      await tester.binding.handlePopRoute();
      await frames(tester);
      expect(send, findsOneWidget);
      expect(tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft.prefs.settings.aiService, AiService.claude);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('remove the key without losing the draft', (tester) async {
    final client = await _open(tester, 820);
    await tester.enterText(words, _words);
    final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
    draft.fault = AiFault.wrongKey;
    await _tap(tester, send);
    for (final label in ['Remove']) {
      await _tap(tester, find.text(label));
    }
    expect(find.text('Key saved'), findsNothing);
    await closeSettings(tester, 820);
    expect(send, findsOneWidget);
    expect(client.calls, 0);
    expect(tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft.words.text, _words);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final earlyPan in [false, true]) {
    testWidgets('opening a draft reveals a tall pinned prompt once unless panned early $earlyPan', (tester) async {
      await _open(tester, 820, floating: true);
      await finished(tester);
      await _tap(tester, find.byTooltip('Close prompt'));
      final id = core.listEmbeds().single.id;
      expect(core.pinEmbed(id: id, shown: [110, 110, 420, 650]), isTrue);
      coreChanged(tester);
      await frames(tester);
      final area = tester.widget<FloatingLayer>(find.byType(FloatingLayer).first).area;
      final visual = find.byType(VisualBox);
      final bottom = tester.getBottomLeft(visual).dy;
      expect(bottom, greaterThan(area.bottom - 20));
      await revealControl(tester, find.byTooltip('Change it'));
      tester.widget<VisualBox>(visual).windows.ask(id);
      if (earlyPan) {
        await tester.pump();
        core.pan(dx: 0, dy: -25);
        coreChanged(tester);
      }
      await frames(tester);
      _joined(tester);
      final panel = find.byKey(const ValueKey('visual-prompt'));
      final shown = tester.getRect(panel);
      if (earlyPan) {
        expect(shown.top, closeTo(bottom - 25, .5));
      } else {
        expect(shown.bottom, inInclusiveRange(area.bottom - 1, area.bottom));
        expect(shown.top, greaterThanOrEqualTo(area.top));
      }
      core.pan(dx: 0, dy: 360);
      coreChanged(tester);
      await frames(tester);
      expect(tester.getRect(panel).top, closeTo(shown.top + 360, .5));
      _joined(tester);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('pinned prompt stays joined through hand, touch, trackpad and wheel input', (tester) async {
    final client = await _open(tester, 820, floating: true);
    await finished(tester);
    final id = core.listEmbeds().single.id;
    expect(core.pinEmbed(id: id, shown: [100, 100, 470, 490]), isTrue);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(words, _words);
    await _tap(tester, find.byTooltip('Hand'));
    const at = Offset(640, 230);
    final box = find.byType(VisualBox);
    for (final kind in [PointerDeviceKind.mouse, PointerDeviceKind.touch]) {
      final before = tester.getTopLeft(box);
      final pointer = await tester.startGesture(at, kind: kind);
      await pointer.moveBy(const Offset(0, 110));
      await frames(tester);
      expect(tester.getTopLeft(box).dy, greaterThan(before.dy + 90));
      await pointer.up();
      await frames(tester);
      _joined(tester);
    }
    final beforePad = tester.getTopLeft(box);
    final pad = TestPointer(9, PointerDeviceKind.trackpad);
    await tester.sendEventToBinding(pad.panZoomStart(at));
    await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -120)));
    await tester.sendEventToBinding(pad.panZoomEnd());
    await frames(tester);
    _joined(tester);
    expect(tester.getTopLeft(box).dy, lessThan(beforePad.dy - 100));
    final width = tester.getRect(box).width;
    await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, -120)));
    await frames(tester);
    expect(tester.getRect(box).width, greaterThan(width));
    _joined(tester);
    final position = tester.getTopLeft(box);
    await tester.enterText(words, 'one\ntwo');
    await frames(tester);
    expect(tester.getTopLeft(box), position);
    final draft = tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft;
    await draft.send(core.visual(id: id)!);
    await frames(tester);
    expect(tester.getTopLeft(box), position);
    client.stream.addError(AiFault.offline);
    await frames(tester);
    expect(tester.getTopLeft(box), position);
    expect(find.text('one\ntwo'), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  for (final empty in [false, true]) {
    testWidgets('pinned visual allows a full pan with empty box $empty', (tester) async {
      await _open(tester, 820, floating: true);
      if (!empty) await finished(tester);
      final id = core.listEmbeds().single.id;
      expect(core.pinEmbed(id: id, shown: [100, 50, 500, 540]), isTrue);
      coreChanged(tester);
      await frames(tester);
      await tester.enterText(words, _words);
      await frames(tester);
      final start = tester.getCenter(words);
      core.pan(dx: 25, dy: 360);
      coreChanged(tester);
      await frames(tester);
      expect(tester.getCenter(words), offsetMoreOrLessEquals(start + const Offset(25, 360), epsilon: .01));
      core.pan(dx: -25, dy: -360);
      coreChanged(tester);
      await frames(tester);
      expect(tester.getCenter(words), offsetMoreOrLessEquals(start, epsilon: .01));
      expect(find.text(_words), findsOneWidget);
      core.pan(dx: -1000, dy: -1300);
      coreChanged(tester);
      await frames(tester);
      core.pan(dx: 1000, dy: 1300);
      coreChanged(tester);
      await frames(tester);
      expect(find.text(_words), findsOneWidget);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  for (final width in [375, 1280]) {
    testWidgets('minimap receives a tap over a pinned prompt at $width', (tester) async {
      await _open(tester, width, floating: true);
      await finished(tester);
      final id = core.listEmbeds().single.id;
      expect(core.pinEmbed(id: id, shown: [10, 110, 340, 330]), isTrue);
      coreChanged(tester);
      await frames(tester);
      final expand = find.byKey(const ValueKey('minimap-expand'));
      final target = tester.getCenter(expand);
      final offset = target - tester.getCenter(field);
      core.pan(dx: offset.dx, dy: offset.dy);
      coreChanged(tester);
      await frames(tester);
      expect(tester.getRect(field).contains(target), isTrue);
      await keep(tester, 'overlap-$width');
      await tester.tapAt(target);
      await frames(tester);
      expect(find.byKey(const ValueKey('minimap-collapse')), findsOneWidget);
      await _close(tester);
    }, skip: !Platform.isLinux);
  }

  testWidgets('pinned prompt moves above the phone keyboard and stays joined when narrow', (tester) async {
    await _open(tester, 375, floating: true);
    await finished(tester);
    final id = core.listEmbeds().single.id;
    expect(core.pinEmbed(id: id, shown: [12, 200, 350, 350]), isTrue);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, _words);
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await frames(tester);
    _joined(tester);
    expect(tester.getBottomRight(find.byType(VisualPrompt)).dy, lessThanOrEqualTo(472));
    core.zoomAt(x: 180, y: 150, factor: .4);
    coreChanged(tester);
    await frames(tester);
    _joined(tester);
    expect(find.text(_words), findsOneWidget);
    await _close(tester);
  }, skip: !Platform.isLinux);

  test('custom service settings round trip without a key', () {
    const options = DeviceSettings(aiService: AiService.ollama, aiModel: 'example', aiAddress: 'http://localhost:8000/v1');
    final settings = DeviceSettings.fromJson(options.toJson()).copyWith(penPopupShown: true);
    expect(settings.aiService, AiService.ollama);
    expect(settings.aiAddress, options.aiAddress);
    expect(settings.aiModel, 'example');
  });

  for (final leave in [false, true]) {
    testWidgets('late answer after ${leave ? 'leaving' : 'deletion'}', (tester) async {
      final client = await _open(tester, 820);
      await tester.enterText(words, _words);
      await _tap(tester, send);
      final id = core.listEmbeds().single.id;
      if (leave) {
        await _close(tester);
        core.newCanvas();
        core.addVisual(name: 'Another', code: '', rect: [20, 50, 400, 300]);
      } else {
        expect(core.deleteEmbed(id: id), isTrue);
        coreChanged(tester);
        await frames(tester);
      }
      expect(client.stream.hasListener, isFalse);
      client.stream.add(VisualAnswer('late', 1, 1, null));
      await frames(tester);
      expect(core.visual(id: id)?.$1, isNot('late'));
      await _close(tester);
    }, skip: !Platform.isLinux);
  }
}
