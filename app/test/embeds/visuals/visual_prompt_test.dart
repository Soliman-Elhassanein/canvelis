import 'dart:async';
import 'dart:io';

import 'package:canvelis/ai/answer.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/embeds/visual_box.dart';
import 'package:canvelis/embeds/visual_prompt.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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

Future<void> _tap(WidgetTester tester, Finder button) async {
  await tester.ensureVisible(button);
  await frames(tester);
  await tester.tap(button);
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
  bool saved = true,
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
    settings: _settings,
    dark: dark,
    uiScale: scale,
    startVisual: start ?? (helper == null ? _Page.new : (code) => SealedPage(code, program: helper)),
  );
  await _tap(tester, find.byKey(const ValueKey('dock-more-options')));
  await _tap(tester, find.text('Add visual'));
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

  const pasted = '<html>\n  <body>test</body>\n\n</html>\n';

  Future<void> openEditor(WidgetTester tester, int width, {bool code = true}) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.getData') return {'text': pasted};
      if (call.method == 'Clipboard.hasStrings') return {'value': true};
      return null;
    });
    await _open(tester, width);
    if (code) await _tap(tester, find.text('Paste code'));
  }

  for (final code in [true, false]) {
    testWidgets('paste after selecting the visual again with code editor $code', (tester) async {
      await openEditor(tester, 1280, code: code);
      await _tap(tester, find.byTooltip('Select'));
      await press(tester, const Offset(150, 380));
      final grip = tester.getCenter(find.byKey(ValueKey('floating-grip-${core.listEmbeds().single.id}')));
      await press(tester, grip, to: grip + const Offset(30, 20));
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      expect(tester.widget<TextField>(field).controller!.text, pasted);
      expect(core.listEmbeds(), hasLength(1));
      await tester.pumpWidget(const SizedBox());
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
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);

    testWidgets('visual field menu pastes with code editor $code', (tester) async {
      await openEditor(tester, 1280, code: code);
      await tester.longPressAt(tester.getTopLeft(field) + const Offset(18, 12));
      await frames(tester);
      await _tap(tester, find.text('Paste'));
      expect(tester.widget<TextField>(field).controller!.text, pasted);
      expect(core.listEmbeds(), hasLength(1));
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  testWidgets('paste on the canvas leaves the unselected visual alone', (tester) async {
    await openEditor(tester, 1280);
    await _tap(tester, find.byTooltip('Select'));
    await press(tester, const Offset(150, 380));
    await key(tester, LogicalKeyboardKey.keyV, control: true);
    expect(tester.widget<TextField>(field).controller!.text, isEmpty);
    expect(core.listEmbeds(), hasLength(2));
    await tester.pumpWidget(const SizedBox());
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
        await tester.pumpWidget(const SizedBox());
      }, skip: !Platform.isLinux);
    }
  }

  for (final width in [375, 820, 1280]) {
    testWidgets('prompt follows pinned zoom at $width', (tester) async {
      await _open(tester, width);
      _joined(tester);
      final id = core.listEmbeds().single.id;
      expect(core.pinEmbed(id: id, shown: [10, 100, width == 375 ? 350 : 560, 300]), isTrue);
      for (final factor in [1.0, .6, 2.0]) {
        core.zoomAt(x: 180, y: 300, factor: factor);
        coreChanged(tester);
        await frames(tester);
        _joined(tester);
      }
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  Future<void> closeSettings(WidgetTester tester, int width) async {
    if (width == 375) await _tap(tester, find.byTooltip('Back'));
    await _tap(tester, find.byTooltip('Close'));
  }

  for (final width in [375, 1280]) {
    testWidgets('prompt, key, generation and undo at $width', (tester) async {
      final client = await _open(tester, width, saved: false);
      final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
      final id = core.listEmbeds().single.id;
      Future<void> shot(String name) => keep(tester, '$name-$width');
      Future<void> tap(String label) => _tap(tester, find.text(label));
      expect(find.textContaining('Binary search'), findsNothing);
      await shot('empty');
      await tester.enterText(find.byType(TextField), _words);
      await tap('AI settings');
      expect(find.byKey(const ValueKey('settings-page-ai')), findsOneWidget);
      await tester.enterText(find.byType(TextField).last, ' fake-secret ');
      await tap('Check and save');
      expect(find.text('Key saved'), findsOneWidget);
      await closeSettings(tester, width);
      expect(find.text(_words), findsOneWidget);
      expect(windows.prefs.settings.toJson().toString(), isNot(contains('fake-secret')));
      expect(find.textContaining('may cost a second request'), findsOneWidget);
      await tap('What is sent');
      expect(find.textContaining('the answer and error go back'), findsOneWidget);
      await shot('sent');
      await tap('Less');
      await tap('Make it');
      await tester.pump(const Duration(seconds: 72));
      await frames(tester);
      expect(find.textContaining('72 s'), findsOneWidget);
      expect(find.textContaining('is working'), findsOneWidget);
      expect(find.text('Working on your visual…'), findsOneWidget);
      await tap('Stop');
      expect(client.stream.hasListener, isFalse);
      await tap('Make it');
      client.stream.add(VisualProgress(120, estimated: true));
      await frames(tester);
      expect(find.textContaining('about 120'), findsOneWidget);
      await shot('waiting');
      client.stream.add(VisualFixing());
      await frames(tester);
      expect(find.textContaining('is fixing the answer'), findsOneWidget);
      expect(find.text('Fixing the answer…'), findsOneWidget);
      expect(find.textContaining('about 120'), findsNothing);
      await shot('fixing');
      await tap('Stop');
      expect(client.stream.hasListener, isFalse);
      client.stream.add(VisualAnswer('late', 1, 1, null));
      await frames(tester);
      expect(core.visual(id: id)!.$1, '');
      for (final fault in AiFault.values) {
        await tap(windows.prompt!.fault == null ? 'Make it' : 'Try again');
        client.stream.addError(fault);
        await frames(tester);
        expect(find.text(_words), findsOneWidget);
        expect(windows.prompt!.fault, fault);
        if (fault == AiFault.wrongKey) {
          await tap('Change the key');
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
      await tap('Try again');
      client.stream.add(VisualAnswer(_code, 1000, 1800, .04));
      await frames(tester);
      expect(core.visual(id: id)!.$1, _code);
      expect(windows.page, isNotNull);
      if (Platform.environment.containsKey('VISUAL_TEST_HELPER')) {
        await pumpUntil(tester, () => windows.page?.picture.value != null || windows.failure != null);
        await settle(tester);
      }
      expect(find.textContaining(r'$0.04'), findsOneWidget);
      await shot('done');
      await _tap(tester, find.byTooltip('Close prompt'));
      await _tap(tester, find.byTooltip('Change it'));
      windows.prompt!.client = client;
      await tester.enterText(find.byType(TextField), 'Count in twos');
      await frames(tester);
      await shot('change');
      await tap('Change it');
      expect(client.request.code, _code);
      client.stream.add(VisualAnswer('second', null, null, null));
      await frames(tester);
      expect(core.visual(id: id), ('second', 1, 2));
      expect(find.textContaining('cost not known'), findsOneWidget);
      await _tap(tester, find.byTooltip('Undo'));
      expect(core.visual(id: id)!.$1, _code);
      await tester.pumpWidget(const SizedBox());
      await tester.pump(const Duration(seconds: 4));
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
    final windows = tester.widget<VisualBox>(find.byType(VisualBox)).windows;
    final id = core.listEmbeds().single.id;
    await tester.enterText(field, _words);
    await _tap(tester, find.text('Make it'));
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
    expect(find.textContaining(r'$0.06'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a script error in the repair keeps the original words and page', (tester) async {
    late _Page page;
    final client = await _open(tester, 820, start: (code) => page = _Page(code));
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, _words);
    await _tap(tester, find.text('Change it'));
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
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('Stop discards the page being checked during repair', (tester) async {
    late _Page page;
    final client = await _open(tester, 375, start: (code) => page = _Page(code));
    await tester.enterText(field, _words);
    await _tap(tester, find.text('Make it'));
    client.stream.add(VisualFixing());
    await frames(tester);
    final check = client.check(_code);
    await _tap(tester, find.text('Stop'));
    await check;
    expect(page.disposed, isTrue);
    expect(client.stream.hasListener, isFalse);
    expect(find.text(_words), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('keep a change that arrives during a stroke', (tester) async {
    final client = await _open(tester, 820);
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, 'make it green');
    await _tap(tester, find.text('Change it'));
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
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a changed version keeps the words and explains the conflict', (tester) async {
    final client = await _open(tester, 820);
    final id = core.listEmbeds().single.id;
    await tester.enterText(field, _words);
    await _tap(tester, find.text('Make it'));
    expect(core.setVisualCode(id: id, code: _code), isTrue);
    client.stream.add(VisualAnswer('<html>late</html>', null, null, null));
    await frames(tester);
    expect(core.visual(id: id)!.$1, _code);
    expect(find.textContaining('The visual changed'), findsOneWidget);
    expect(find.text(_words), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  for (final dark in [false, true]) {
    testWidgets('floating prompt scales with the box in dark mode $dark', (tester) async {
      await _open(tester, 1280, saved: false, dark: dark);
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
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  testWidgets('small visual keeps its whole prompt on screen', (tester) async {
    await _open(tester, 820);
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    expect(core.pinEmbed(id: id, shown: [610, 350, 150, 200]), isTrue);
    coreChanged(tester);
    await frames(tester);
    await _tap(tester, find.text('What is sent'));
    final panel = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
    _joined(tester);
    expect(panel.right, lessThanOrEqualTo(820));
    expect(panel.top, closeTo(tester.getBottomLeft(find.byType(VisualBox)).dy, .01));
    expect(tester.getBottomRight(find.textContaining('64,000 tokens')).dy, lessThanOrEqualTo(panel.bottom));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('the last line of the floating note fits after an error at maximum scale', (tester) async {
    final client = await _open(tester, 375, scale: maxUiScale);
    final id = core.listEmbeds().single.id;
    core.setVisualCode(id: id, code: _code);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, 'make it green');
    await _tap(tester, find.text('Change it'));
    client.stream.addError(AiFault.incomplete);
    await frames(tester);
    final panel = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
    expect(panel.left, greaterThanOrEqualTo(0));
    expect(panel.right, lessThanOrEqualTo(375));
    expect(panel.bottom, lessThanOrEqualTo(812));
    expect(tester.getBottomRight(find.textContaining('Goes to')).dy, lessThanOrEqualTo(panel.bottom));
    expect(find.text('make it green'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('a scaled down box leaves room for the expanded note', (tester) async {
    final client = await _open(tester, 820, scale: maxUiScale);
    final id = core.listEmbeds().single.id;
    expect(core.moveFloatingEmbed(id: id, rect: [360, 110, 150, 180], width: 560, commit: true), isTrue);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(field, _words);
    await _tap(tester, find.text('Make it'));
    client.stream.add(VisualAnswer(_code, null, null, null));
    await frames(tester);
    await _tap(tester, find.text('What is sent'));
    final panel = tester.getRect(find.byKey(const ValueKey('visual-prompt')));
    expect(tester.getBottomRight(find.textContaining('64,000 tokens')).dy, lessThanOrEqualTo(panel.bottom));
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('keyboard leaves the phone prompt reachable', (tester) async {
    await _open(tester, 375);
    await tester.enterText(find.byType(TextField), _words);
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await frames(tester);
    _joined(tester);
    expect(tester.getBottomRight(find.byType(VisualPrompt)).dy, lessThanOrEqualTo(472));
    expect(find.text('Make it').hitTestable(), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('undoing something else leaves the request running', (tester) async {
    final client = await _open(tester, 1280);
    await tester.enterText(find.byType(TextField), _words);
    await _tap(tester, find.text('Make it'));
    core.addVisual(name: 'Other', code: 'sample', rect: [20, 20, 200, 80]);
    coreChanged(tester);
    await frames(tester);
    await _tap(tester, find.byTooltip('Undo'));
    expect(core.listEmbeds(), hasLength(1));
    expect(client.stream.hasListener, isTrue);
    expect(find.text('Stop'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  for (final width in [375, 820, 1280]) {
    for (final dark in [false, true]) {
      testWidgets('AI settings preserve the prompt and pasted key at $width dark $dark', (tester) async {
        final client = await _open(tester, width, saved: false, dark: dark)..checkFault = AiFault.offline;
        Future<void> shot(String name) => keep(tester, '$name-$width-${dark ? 'dark' : 'light'}');
        Future<void> tap(String label) => _tap(tester, find.text(label));
        if (width == 375) await shot('prompt');
        await tester.enterText(find.byType(TextField), _words);
        await frames(tester);
        expect(find.byType(TextField), findsOneWidget);
        expect(find.text('Make it'), findsNothing);
        await shot('box-empty');
        await tap('AI settings');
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
        await tap('example-model');
        await tap('OpenAI');
        await closeSettings(tester, width);
        await tap('Make it');
        expect(client.request.prompt, _words);
        expect(client.request.model, 'example-model');
        expect(client.request.service, AiService.claude);
        client.stream.addError(AiFault.wrongKey);
        await frames(tester);
        await tap('Change the key');
        expect(find.text('Key saved'), findsOneWidget);
        await closeSettings(tester, width);
        expect(find.text('Change the key'), findsOneWidget);
        await tester.pumpWidget(const SizedBox());
      }, skip: !Platform.isLinux);
    }
  }

  for (final dark in [false, true]) {
    testWidgets('phone system back leaves AI edits unsaved dark $dark', (tester) async {
      await _open(tester, 375, saved: false, dark: dark);
      await _tap(tester, find.text('AI settings'));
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
      expect(find.text('AI settings'), findsOneWidget);
      expect(tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft.prefs.settings.aiService, AiService.claude);
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }

  testWidgets('remove the key without losing the draft', (tester) async {
    final client = await _open(tester, 820);
    await tester.enterText(find.byType(TextField), _words);
    for (final label in ['Claude Opus 5.6', 'Remove']) {
      await _tap(tester, find.text(label));
    }
    expect(find.text('Key saved'), findsNothing);
    await closeSettings(tester, 820);
    expect(find.text('AI settings'), findsOneWidget);
    expect(client.calls, 0);
    expect(tester.widget<VisualPrompt>(find.byType(VisualPrompt)).draft.words.text, _words);
    await tester.pumpWidget(const SizedBox());
  }, skip: !Platform.isLinux);

  testWidgets('pinned prompt moves above the phone keyboard and stays joined when narrow', (tester) async {
    await _open(tester, 375);
    final id = core.listEmbeds().single.id;
    expect(core.pinEmbed(id: id, shown: [12, 200, 350, 350]), isTrue);
    coreChanged(tester);
    await frames(tester);
    await tester.enterText(find.byType(TextField), _words);
    tester.view.viewInsets = const FakeViewPadding(bottom: 340);
    await frames(tester);
    _joined(tester);
    expect(tester.getBottomRight(find.byType(VisualPrompt)).dy, lessThanOrEqualTo(472));
    core.zoomAt(x: 180, y: 150, factor: .4);
    coreChanged(tester);
    await frames(tester);
    _joined(tester);
    expect(find.text(_words), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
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
      await tester.enterText(find.byType(TextField), _words);
      await _tap(tester, find.text('Make it'));
      final id = core.listEmbeds().single.id;
      if (leave) {
        await tester.pumpWidget(const SizedBox());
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
      await tester.pumpWidget(const SizedBox());
    }, skip: !Platform.isLinux);
  }
}
