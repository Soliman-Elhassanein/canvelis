import 'dart:async';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/browser_excerpt.dart';
import 'package:canvelis/canvas/adapters/helper_page.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/adapters/web_blocking.dart';
import 'package:canvelis/canvas/adapters/web_helper.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/adapters/windows_web_page.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/web_address.dart';
import 'package:canvelis/embeds/embed_bar.dart';
import 'package:canvelis/embeds/embed_pill.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/web_tab.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/embeds/web_windows.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/screens/canvas_shortcuts.dart';
import 'package:canvelis/screens/depth_gauge.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:webview_windows/webview_windows.dart';

import '../../support/frames.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';

class _Page extends WebPage {
  _Page(super.address);

  BrowserExcerpt? selection;

  @override
  BrowserExcerpt? takeVerifiedSelection() {
    final result = selection;
    selection = null;
    return result;
  }

  @override
  bool choosingFiles = false;
  final asked = <String>[];
  final answers = <bool>[];

  void load(String address) {
    started();
    follow(address: address);
    follow(loading: false, canGoBack: true);
  }

  void redirect(String address) {
    started();
    follow(address: address);
  }

  void breakDown(WebTrouble trouble) => this.fail(trouble);
  void wantMicrophone() => ask(answers.add);

  @override
  void go(String address) => redirect(address);
  @override
  void back() => asked.add('back');
  @override
  void forward() => asked.add('forward');
  @override
  void reload() => asked.add('reload');
  @override
  void stop() => asked.add('stop');
  @override
  void show(bool visible) => asked.add('show $visible');
  @override
  void rest() => asked.add('rest');
  @override
  void wake() => asked.add('wake');
}

class _Helper implements WebHelper {
  @override
  bool get visual => false;

  final said = <(String, Map<String, Object?>)>[];
  late void Function(WebEvent event) hear;
  var _next = 0;

  Iterable<Map<String, Object?>> told(String what) => [for (final (kind, values) in said) if (kind == what) values];

  @override
  int open(void Function(WebEvent event) hear, Map<String, Object?> page) {
    this.hear = hear;
    said.add(('open', page));
    return ++_next;
  }

  @override
  Future<void> get idle => Future.value();

  @override
  void attach(int id, void Function(WebEvent event) hear) => throw UnsupportedError('Canvas pop-up');

  @override
  void tell(int id, String what, [Map<String, Object?> values = const {}]) => said.add((what, values));

  @override
  void close(int id) {}
}

class _FramesPage extends HelperPage {
  _FramesPage(_Helper helper) : super('about:blank', helper: helper);

  final decoding = <String, Completer<ui.Image>>{};

  @override
  Future<ui.Image> decodeFrame(String path, int width, int height, VoidCallback taken) {
    if (path.endsWith('missing')) throw StateError('read failed');
    taken();
    final result = Completer<ui.Image>();
    decoding[path] = result;
    return result.future;
  }
}

class _Sites implements MicrophoneSites {
  final allowed = <String>{};

  @override
  bool allows(String origin) => allowed.contains(origin);

  @override
  void set(String origin, {required bool allowed}) =>
      allowed ? this.allowed.add(origin) : this.allowed.remove(origin);
}

class _WindowsWebView {
  _WindowsWebView() {
    _messenger.setMockMethodCallHandler(_channel, _handle);
  }

  static const _channel = MethodChannel('io.jns.webview.win');
  static var _environmentStarted = false;

  final _messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  final _channels = <MethodChannel>[];
  final loaded = <String>[];
  final buttons = <(bool, Offset)>[];
  final moves = <Offset>[];
  final touches = <WebviewPointerEventKind>[];
  var _lastId = 0;
  var starts = 0;
  var failStart = false;
  Completer<void>? holdStart;
  final media = <String>[];
  final blocked = <String, Completer<void>>{};

  Future<Object?> _handle(MethodCall call) async {
    switch (call.method) {
      case 'initializeEnvironment':
        if (failStart) {
          starts++;
          throw PlatformException(code: 'environment_creation_failed');
        }
        if (_environmentStarted) throw PlatformException(code: 'environment_already_initialized');
        _environmentStarted = true;
        return null;
      case 'initialize':
        starts++;
        if (holdStart case final hold?) {
          holdStart = null;
          await hold.future;
        }
        if (failStart) {
          throw PlatformException(code: 'webview_creation_failed');
        }
        final id = ++_lastId;
        final page = MethodChannel('io.jns.webview.win/$id');
        final events = MethodChannel('io.jns.webview.win/$id/events');
        _channels.addAll([page, events]);
        var position = Offset.zero;
        _messenger.setMockMethodCallHandler(page, (call) async {
          if (const {'executeScript', 'suspend', 'resume'}.contains(call.method)) {
            media.add(call.method);
            await blocked[call.method]?.future;
          }
          if (call.method == 'loadUrl') loaded.add(call.arguments as String);
          if (call.method == 'setCursorPos') {
            final point = (call.arguments as List).cast<double>();
            position = Offset(point.first, point.last);
            moves.add(position);
          }
          if (call.method == 'setPointerUpdate') {
            touches.add(WebviewPointerEventKind.values[call.arguments[1] as int]);
          }
          if (call.method == 'setPointerButton') buttons.add((call.arguments['isDown'] as bool, position));
          return null;
        });
        _messenger.setMockMethodCallHandler(events, (_) async => null);
        return {'textureId': id};
      default:
        return null;
    }
  }

  void tearDown() {
    _messenger.setMockMethodCallHandler(_channel, null);
    for (final channel in _channels) {
      _messenger.setMockMethodCallHandler(channel, null);
    }
    _channels.clear();
  }
}

EmbedTitle _title(String name) => EmbedTitle(name: name, onRename: (_) {});

void main() {
  setUpAll(RustLib.init);
  setUp(() => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
      .setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null));

  testWidgets('a native action never imports the helper selection cache or event text', (tester) async {
    final helper = _Helper();
    final page = HelperPage('https://a.example/', helper: helper);
    final received = <BrowserExcerpt?>[];
    final tab = WebTab(address: page.address, start: (_) => page, sites: _Sites(), onSettled: (_) {},
        foreground: () => true, onExcerpt: received.add)..open();
    addTearDown(tab.dispose);
    page.resize(100, 80, 1);
    expect(helper.told('open').single['selectionAction'], isTrue);
    helper.hear({'event': 'state', 'loading': false, 'back': false, 'forward': false});
    helper.hear({'event': 'selection', 'text': 'hidden'});
    expect(received, isEmpty);
    void action(int press) => helper.hear({'event': 'selectionAction', 'press': press, 'text': 'forged'});
    int press() {
      page.tell('press', {'button': 1, 'up': false, 'menuGesture': true});
      return helper.told('press').last['selectionPress']! as int;
    }
    action(1);
    page.tell('press', {'button': 1, 'up': false});
    expect(helper.told('press').last.containsKey('selectionPress'), isFalse);
    action(1);
    final changed = press();
    helper.hear({'event': 'selection', 'text': 'replaced'});
    action(changed);
    final reload = press();
    page.reload();
    action(reload);
    final hidden = press();
    page.show(false);
    page.show(true);
    action(hidden);
    final old = press();
    final current = press();
    action(old);
    expect(received, isEmpty);
    action(current);
    action(current);
    expect(received, [null]);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(
      child: PillTools(extra: true, child: WebBar(tab: tab, title: _title('Site'))),
    )));
    await tester.tap(find.byTooltip('Add selection to assistant'));
    expect(received, [null, null]);
    expect(helper.said.map((pair) => pair.$1), [
      'open', 'press', 'press', 'press', 'reload', 'press', 'hide', 'hide', 'press', 'press',
    ]);
  });

  testWidgets('a background tab cannot take a selection and a same-address reload revokes it', (tester) async {
    final previous = tester.binding.lifecycleState;
    addTearDown(() {
      if (previous == null) {
        tester.binding.resetInternalState();
      } else {
        tester.binding.handleAppLifecycleStateChanged(previous);
      }
    });
    final page = _Page('https://a.example/');
    var shown = false;
    var released = 0;
    final received = <BrowserExcerpt?>[];
    final tab = WebTab(address: page.address, start: (_) => page, sites: _Sites(), onSettled: (_) {},
        foreground: () => shown, onExcerpt: received.add)..open();
    addTearDown(tab.dispose);
    page.load(page.address);
    page.selection = BrowserExcerpt('selected', () => true, () => released++);
    tab.requestExcerpt();
    expect(received, [null]);
    shown = true;
    if (previous == null) {
      tab.requestExcerpt();
      expect(received, [null, null]);
      expect(page.selection, isNotNull);
      received.removeLast();
    }
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    page.onSelectionAction!();
    expect(received, [null]);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    page.onSelectionAction!();
    expect(received, [null, null]);
    expect(page.selection, isNotNull);
    tab.requestExcerpt();
    expect(received.last!.valid, isTrue);
    page.load(page.address);
    expect(received.last!.valid, isFalse);
    expect(released, 1);
  });

  testWidgets('one decode runs while the newest shared frame waits and each owner is acknowledged once', (tester) async {
    final helper = _Helper();
    final page = _FramesPage(helper)..resize(1, 1, 1);
    void frame(String name) => helper.hear({'event': 'frame', 'memory': '/$name', 'width': 1, 'height': 1});
    final first = (await tester.runAsync(() => createTestImage()))!;
    final last = first.clone();
    final lateImage = first.clone();
    frame('missing');
    await tester.pump();
    expect(helper.told('taken'), hasLength(1));
    frame('a');
    frame('b');
    frame('c');
    expect(page.decoding.keys, ['/dev/shm/a']);
    expect(helper.told('taken'), hasLength(3));
    page.decoding.values.first.complete(first);
    await tester.pump();
    expect(page.picture.value, same(first));
    expect(page.decoding.keys.last, '/dev/shm/c');
    page.decoding.values.last.complete(last);
    await tester.pump();
    expect(first.debugDisposed, isTrue);
    expect(page.picture.value, same(last));
    frame('d');
    frame('e');
    page.dispose();
    expect(last.debugDisposed, isTrue);
    expect(helper.told('taken'), hasLength(6));
    page.decoding.values.last.complete(lateImage);
    await tester.pump();
    expect(lateImage.debugDisposed, isTrue);
    expect(helper.told('taken'), hasLength(6));
  });

  testWidgets('a crashed helper cannot replace the restarted page with a late image', (tester) async {
    final helper = _Helper();
    final page = _FramesPage(helper)..resize(1, 1, 1);
    addTearDown(page.dispose);
    final old = (await tester.runAsync(() => createTestImage()))!;
    final next = old.clone();
    helper.hear({'event': 'frame', 'memory': '/old', 'width': 1, 'height': 1});
    helper.hear({'event': 'broken', 'trouble': WebTrouble.crashed});
    page.go('about:blank');
    helper.hear({'event': 'frame', 'memory': '/new', 'width': 1, 'height': 1});
    page.decoding.values.first.complete(old);
    await tester.pump();
    expect(page.picture.value, isNull);
    expect(old.debugDisposed, isTrue);
    page.decoding.values.last.complete(next);
    await tester.pump();
    expect(page.picture.value, same(next));
    expect(helper.told('taken'), hasLength(2));
  });

  test('typed addresses become safe web addresses', () {
    expect(webAddress(' chatgpt.com '), 'https://chatgpt.com');
    expect(webAddress('HTTP://Example.com/a?b=c#d'), 'http://example.com/a?b=c#d');
    expect(webAddress('localhost:8080/x'), 'http://localhost:8080/x');
    expect(webAddress('192.168.1.4'), 'http://192.168.1.4');
    expect(webAddress('https://me:secret@example.com/'), 'https://example.com/');
    expect(webAddress('youtube'), 'https://duckduckgo.com/?q=youtube');
    expect(webAddress('1+1 & more?'), 'https://duckduckgo.com/?q=1%2B1+%26+more%3F');
    expect(webAddress('javascript:alert(1)'), startsWith('https://duckduckgo.com/?q='));
    for (final wrong in ['', 'file:///etc/passwd', 'https://']) {
      expect(webAddress(wrong), isNull, reason: wrong);
    }
    expect(webSite('https://www.example.com/a'), 'example.com');
    expect(webSite(webAddress('مثال.example')!), 'مثال.example');
  });

  test('only YouTube embed addresses get the app Referer', () {
    for (final embed in [
      'https://www.youtube.com/embed/dQw4w9WgXcQ',
      'https://youtube.com/embed/dQw4w9WgXcQ?start=10#t=5',
      'https://www.youtube-nocookie.com/embed/dQw4w9WgXcQ',
      'https://youtube-nocookie.com/embed/dQw4w9WgXcQ',
      'HTTPS://WWW.YOUTUBE.COM/embed/dQw4w9WgXcQ',
      'https://www.youtube.com:443/embed/dQw4w9WgXcQ',
      'https://www.youtube.com/embed/?list=PL123',
    ]) {
      expect(webReferer(embed), 'https://com.canvelis.canvelis/', reason: embed);
    }
    for (final other in [
      'https://www.youtube.com/watch?v=dQw4w9WgXcQ',
      'https://www.youtube.com/embed',
      'https://www.youtube.com/embedded/dQw4w9WgXcQ',
      'https://www.youtube.com/embed/../watch?v=dQw4w9WgXcQ',
      'https://www.youtube.com/embed/%2e%2e/watch?v=dQw4w9WgXcQ',
      'https://www.youtube.com//embed/dQw4w9WgXcQ',
      'https://youtube.com.example.org/embed/dQw4w9WgXcQ',
      'https://www.youtube-nocookie.com.example.org/embed/dQw4w9WgXcQ',
      'https://notyoutube.com/embed/dQw4w9WgXcQ',
      'https://sub.youtube.com/embed/dQw4w9WgXcQ',
      'https://www.youtube.com@example.org/embed/dQw4w9WgXcQ',
      'https://user:pass@www.youtube.com/embed/dQw4w9WgXcQ',
      'http://www.youtube.com/embed/dQw4w9WgXcQ',
      'https://www.youtube.com:8443/embed/dQw4w9WgXcQ',
      'https://example.com/embed/dQw4w9WgXcQ',
      'https://www.youtube.com/?next=/embed/dQw4w9WgXcQ',
      'https://www.youtube.com/#/embed/dQw4w9WgXcQ',
      '',
      'about:blank',
      'javascript:alert(1)',
    ]) {
      expect(webReferer(other), isNull, reason: other);
    }
  });

  test('HelperPage passes the app Referer only for YouTube embeds', () {
    const referer = 'https://com.canvelis.canvelis/';
    const embed = 'https://www.youtube.com/embed/dQw4w9WgXcQ';
    final helper = _Helper();
    final page = HelperPage(embed, helper: helper);
    addTearDown(page.dispose);
    page.resize(400, 300, 1);
    expect(helper.told('open').last, containsPair('referer', referer));

    helper.hear({'event': 'failed'});
    page.reload();
    expect(helper.told('go').last, {'url': embed, 'referer': referer});

    helper.hear({'event': 'started'});
    helper.hear({'event': 'crashed'});
    page.reload();
    expect(helper.told('go').last, {'url': embed, 'referer': referer});

    helper.hear({'event': 'started'});
    page.reload();
    expect(helper.told('go').last, {'url': embed, 'referer': referer});

    helper.hear({'event': 'broken', 'trouble': WebTrouble.crashed});
    page.reload();
    expect(helper.told('open').last, containsPair('referer', referer));

    page.go('https://www.youtube-nocookie.com/embed/abc');
    expect(helper.told('go').last, {'url': 'https://www.youtube-nocookie.com/embed/abc', 'referer': referer});

    page.go('https://www.youtube.com/watch?v=abc');
    expect(helper.told('go').last, isNot(contains('referer')));

    final beforeReload = helper.told('go').length;
    page.reload();
    expect(helper.told('go'), hasLength(beforeReload));
    expect(helper.told('reload'), hasLength(1));

    final plainHelper = _Helper();
    final plain = HelperPage('https://a.example/', helper: plainHelper);
    addTearDown(plain.dispose);
    plain.resize(400, 300, 1);
    expect(plainHelper.told('open').last, isNot(contains('referer')));
  });

  group('a website window', () {
    late _Page page;
    late _Sites sites;
    late List<String> saved;
    late WebTab tab;

    Future<void> show(WidgetTester tester) async {
      sites = _Sites();
      saved = [];
      tab = WebTab(address: 'https://a.example/', start: (address) => page = _Page(address), sites: sites, onSettled: saved.add);
      addTearDown(tab.dispose);
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(child: Column(children: [
        PillTools(extra: false, child: WebBar(tab: tab, title: _title('a.example'))),
        PillTools(extra: true, child: WebBar(tab: tab, title: _title('a.example'))),
        Expanded(child: WebWindow(tab: tab, accepts: (_) => true, title: _title('a.example'))),
      ]))));
    }

    for (final microphone in [false, true]) {
      testWidgets('pinned website ${microphone ? 'microphone' : 'blocking'} menu follows bar zoom', (tester) async {
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await show(tester);
        if (microphone) {
          sites.allowed.add('https://a.example');
          tab.open();
        } else {
          webBlocking.toggle(1);
          addTearDown(() {
            if (webBlocking.allows('a.example')) webBlocking.toggleHost('a.example');
            webBlocking.toggle(1);
          });
        }
        final button = microphone ? find.byIcon(Icons.mic_none) : find.byTooltip('Website blocking');
        final label = microphone ? 'Stop allowing the microphone' : 'Turn off blocking for a.example';
        late double normalWidth;
        for (final (zoom, width) in [(1.0, 1280.0), (.5, 820.0), (.25, 375.0)]) {
          tester.view.physicalSize = Size(width, 700);
          final bar = Rect.fromLTWH(50, 140, 300, 48);
          await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(
            body: Stack(children: [
              Positioned.fromRect(rect: bar, child: PillTools(extra: true, child: WebBar(tab: tab, title: _title('a.example'), start: ([address]) {}))),
            ]),
          )));
          await tester.pumpAndSettle();
          await tester.tap(button);
          await tester.pumpAndSettle();
          final item = find.byType(MenuItemButton);
          expect(find.text(label), findsOneWidget);
          if (zoom == 1) normalWidth = tester.getRect(item).width;
          expect(tester.getRect(item).width, closeTo(normalWidth, .01));
          expect(tester.getRect(item).height / tester.getSize(item).height, closeTo(1, .001));
          final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
          await mouse.addPointer(location: Offset.zero);
          await mouse.moveTo(tester.getCenter(item));
          await tester.pumpAndSettle();
          await mouse.removePointer();
          await tester.sendKeyEvent(zoom == .25 ? LogicalKeyboardKey.enter : LogicalKeyboardKey.escape);
          await tester.pumpAndSettle();
          expect(item, findsNothing);
          expect(microphone ? sites.allowed.isEmpty : webBlocking.allows('a.example'), zoom == .25);
        }
      }, skip: !microphone && !includesBlocking);
    }

    testWidgets('the shield gives the address its room back when all switches are off', (tester) async {
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      try {
        await show(tester);
        for (final width in [375.0, 410.0, 820.0, 1280.0]) {
          tester.view.physicalSize = Size(width, 700);
          await tester.pump();
          final address = find.byKey(const ValueKey('web-address'));
          final room = tester.getSize(address).width;
          expect(find.byTooltip('Website blocking'), findsNothing);
          webBlocking.toggle(1);
          await tester.pump();
          expect(find.byTooltip('Website blocking'), includesBlocking ? findsOneWidget : findsNothing);
          if (includesBlocking && width == 410) expect(tester.getSize(address).width, room);
          webBlocking.toggle(1);
          await tester.pump();
          expect(find.byTooltip('Website blocking'), findsNothing);
          expect(tester.getSize(address).width, room);
        }
      } finally {
        if (webBlocking.enabled) webBlocking.toggle(1);
      }
    }, variant: TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.android, TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.iOS}));

    testWidgets('the shield follows the current host after a redirect', (tester) async {
      webBlocking.toggle(1);
      try {
        await show(tester);
        await tester.tap(find.text('Open a.example'));
        await tester.pump();
        await tester.tap(find.byTooltip('Website blocking'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Turn off blocking for a.example'));
        await tester.pumpAndSettle();
        expect(webBlocking.allows('a.example'), isTrue);
        page.redirect('https://b.example/');
        await tester.pump();
        await tester.tap(find.byTooltip('Website blocking'));
        await tester.pumpAndSettle();
        expect(find.text('Turn off blocking for b.example'), findsOneWidget);
      } finally {
        if (webBlocking.allows('a.example')) webBlocking.toggleHost('a.example');
        webBlocking.toggle(1);
      }
    }, variant: TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.android, TargetPlatform.windows, TargetPlatform.macOS, TargetPlatform.iOS}), skip: !includesBlocking);

    testWidgets('the address button, Back, Forward and title stay visible at every width', (tester) async {
      await show(tester);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final width in [820.0, 560.0, 375.0, 300.0]) {
        tester.view.physicalSize = Size(width, 600);
        await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(child: EmbedPill(
          id: 1, title: _title('A very long name that has to end in dots before it reaches the buttons of the bar'),
          rect: Rect.fromLTWH(10, 100, width - 20, 400), area: Rect.fromLTWH(0, 0, width, 600),
          open: true, toggle: () {}, drag: (child) => child, pin: (pinned: false, press: () {}),
          actions: (_) => [], kind: core.EmbedKind.web, tools: WebBar(tab: tab, title: _title('Site')),
        ))));
        await settlePill(tester);
        expect(tester.getSize(find.byType(EmbedTitle)).width, greaterThan(88), reason: '$width');
        expect(find.byKey(const ValueKey('web-address')), findsOneWidget);
        expect(find.byTooltip('Back'), findsOneWidget, reason: '$width');
        expect(find.byTooltip('Forward'), findsOneWidget, reason: '$width');
      }
      await tester.tap(find.byKey(const ValueKey('web-address')));
      await tester.pump();
      expect(find.byType(EmbedTitle), findsOneWidget);
      expect(find.byType(TextField), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump();
      expect(find.byType(EmbedTitle), findsOneWidget);
    });

    testWidgets('waits to be opened, then saves only addresses that loaded', (tester) async {
      await show(tester);
      expect(tab.page, isNull);
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      page.redirect('https://login.example/?token=1');
      expect(saved, isEmpty);
      page.load('https://a.example/home');
      expect(saved.toSet(), {'https://a.example/home'});
      page.redirect('https://gone.example/');
      page.breakDown(WebTrouble.unreachable);
      expect(saved.toSet(), {'https://a.example/home'});
      await tester.pump();
      expect(find.textContaining("can't reach gone.example"), findsOneWidget);
      await tester.tap(find.text('Try again'));
      expect(page.asked, ['reload']);
    });

    testWidgets('asks once for the microphone, remembers the site and takes it back', (tester) async {
      await show(tester);
      tab.open();
      page.load('https://a.example/voice');
      page.wantMicrophone();
      await tester.pump();
      await tester.tap(find.text('Block'));
      await tester.pump();
      expect(page.answers, [false]);
      expect(sites.allowed, isEmpty);
      page.wantMicrophone();
      await tester.pump();
      await tester.tap(find.text('Allow'));
      await tester.pump();
      expect(page.answers, [false, true]);
      expect(sites.allowed, {'https://a.example'});
      page.wantMicrophone();
      expect(page.answers, [false, true, true]);
      page.load('https://b.example/');
      page.wantMicrophone();
      expect(page.answers, hasLength(3), reason: 'another site asks for itself');
      page.load('https://a.example/voice');
      expect(page.answers.last, isFalse, reason: 'leaving the page refuses its question');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.mic_none));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Stop allowing the microphone'));
      await tester.pump();
      expect(sites.allowed, isEmpty);
      expect(page.asked, ['reload']);
    });

    testWidgets('its address can be changed', (tester) async {
      await show(tester);
      tab.open();
      page.load('https://a.example/');
      await tester.pump();
      await tester.tap(find.byKey(const ValueKey('web-address')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('web-address-field')), 'file:///etc/passwd');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      expect(tab.address, 'https://a.example/');
      await tester.enterText(find.byKey(const ValueKey('web-address-field')), 'b.example');
      await tester.testTextInput.receiveAction(TextInputAction.go);
      await tester.pump();
      expect(tab.address, 'https://b.example');
    });
  });

  testWidgets('a Linux website owns the cursor only during its current hover', (tester) async {
    final helper = _Helper();
    final tab = WebTab(address: 'https://a.example/', start: (address) => HelperPage(address, helper: helper), sites: _Sites(), onSettled: (_) {});
    addTearDown(tab.dispose);
    tab.open();
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: MouseRegion(
      cursor: SystemMouseCursors.grab,
      child: Center(child: SizedBox.square(dimension: 200, child: WebPageArea(tab: tab, accepts: (_) => true, zoom: 1))),
    )));
    final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
    final inside = tester.getCenter(find.byType(WebPageArea));
    const outside = Offset(10, 10);
    await mouse.addPointer(location: outside);
    MouseCursor? current() => tester.binding.mouseTracker.debugDeviceActiveCursor(1);
    Future<void> cursor(String name) async {
      helper.hear({'event': 'cursor', 'name': name});
      await tester.pump();
    }

    await mouse.moveTo(inside);
    await cursor('click');
    expect(current(), SystemMouseCursors.click);
    await cursor('text');
    expect(current(), SystemMouseCursors.text);
    await mouse.moveTo(outside);
    await tester.pump();
    expect(helper.told('move').last, containsPair('left', true));
    expect(current(), SystemMouseCursors.grab);
    await cursor('click');
    await mouse.moveTo(inside);
    await tester.pump();
    expect(current(), SystemMouseCursors.basic);
    tab.focus.requestFocus();
    await tester.pump();
    await cursor('none');
    expect(current(), SystemMouseCursors.none);
    tab.focus.unfocus();
    await tester.pump();
    await cursor('click');
    expect(current(), SystemMouseCursors.basic);
    await mouse.moveTo(inside + const Offset(1, 0));
    await cursor('click');
    expect(current(), SystemMouseCursors.click);
    addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await cursor('text');
    expect(current(), SystemMouseCursors.basic);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await mouse.moveTo(inside);
    await cursor('text');
    expect(current(), SystemMouseCursors.text);
    await tester.pumpWidget(const SizedBox());
    expect(helper.told('move').last, containsPair('left', true));
    await mouse.removePointer();
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  for (final hoverFirst in [true, false]) {
    testWidgets('a Linux website tracks drag exit and reentry with initial hover $hoverFirst', (tester) async {
      final helper = _Helper();
      final tab = WebTab(address: 'https://a.example/', start: (address) => HelperPage(address, helper: helper), sites: _Sites(), onSettled: (_) {});
      addTearDown(tab.dispose);
      tab.open();
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: MouseRegion(
        cursor: SystemMouseCursors.grab,
        child: Center(child: SizedBox.square(dimension: 200, child: WebPageArea(tab: tab, accepts: (_) => true, zoom: 1))),
      )));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      final inside = tester.getCenter(find.byType(WebPageArea));
      const outside = Offset(10, 10);
      MouseCursor? current() => tester.binding.mouseTracker.debugDeviceActiveCursor(1);
      Future<void> cursor(String name) async {
        helper.hear({'event': 'cursor', 'name': name});
        await tester.pump();
      }

      await mouse.addPointer(location: outside);
      if (hoverFirst) {
        await mouse.moveTo(inside);
        await cursor('click');
        expect(current(), SystemMouseCursors.click);
      }
      await mouse.down(inside);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await mouse.moveTo(outside);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      final leave = helper.told('move').where((move) => move['left'] == true).single;
      expect(leave['held'], (1 << 4) | (1 << 1));
      await cursor('none');
      expect(current(), SystemMouseCursors.grab);
      await mouse.moveTo(inside);
      await tester.pump();
      expect(current(), SystemMouseCursors.basic);
      expect(helper.told('move').last, containsPair('held', 1 << 4));
      await cursor('click');
      expect(current(), SystemMouseCursors.click);
      await mouse.up();
      await tester.pump();
      expect(current(), SystemMouseCursors.click);
      await cursor('text');
      expect(current(), SystemMouseCursors.text);
      expect(helper.told('press').map((press) => press['up']), [false, true]);
      await mouse.removePointer();
      await tester.pumpWidget(const SizedBox());
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  }

  testWidgets('a focused Linux website leaves a PNG paste to the canvas and keeps text', (tester) async {
    final helper = _Helper();
    final tab = WebTab(address: 'https://a.example/', start: (address) => HelperPage(address, helper: helper), sites: _Sites(), onSettled: (_) {});
    addTearDown(tab.dispose);
    tab.open();
    var image = true;
    var pastes = 0;
    var areas = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('canvelis/clipboard'),
        (_) async => [image ? 'image/png' : 'text/plain']);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData' && !image ? {'text': 'words'} : null);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Actions(
      actions: {PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: (_) => pastes++)},
      child: CanvasShortcuts(
        bindings: const {},
        areaKeys: const [SingleActivator(LogicalKeyboardKey.keyC, control: true, shift: true)],
        onAreaKey: () => areas++,
        child: WebWindow(tab: tab, accepts: (_) => true, title: _title('a.example')),
      ),
    )));
    tab.focus.requestFocus();
    await tester.pump();
    expect(tab.focus.hasPrimaryFocus, isTrue);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    expect(areas, 1);
    for (final png in [true, false]) {
      image = png;
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(pastes, 1);
    }
    expect(helper.told('insert').single, {'text': 'words'});
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a scaled Linux page keeps its size, is drawn sharp, and hears the pointer in its own units', (tester) async {
    tester.view
      ..physicalSize = const Size(1000, 800)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    final helper = _Helper();
    final tab = WebTab(address: 'https://a.example/', start: (address) => HelperPage(address, helper: helper), sites: _Sites(), onSettled: (_) {});
    addTearDown(tab.dispose);
    tab.open();
    Future<void> show(double zoom) => tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Builder(builder: (context) => Stack(children: [
      Positioned(left: 260, top: 338, width: 220, height: 48, child: Material(child: PillTools(extra: false, child: WebBar(tab: tab, title: _title('Site'))))),
      Positioned.fromRect(
        rect: const Offset(20, 30) & const Size(300, 191.5) * zoom,
        child: scaledWindow(context, shown: const Size(300, 191.5) * zoom, width: 300, pixelRatio: 2, pdf: false,
            child: WebWindow(tab: tab, accepts: (_) => true, title: _title('a.example'), zoom: zoom)),
      ),
    ]))));
    await show(1);
    expect(helper.said.single.$2, {'url': 'https://a.example/', 'width': 300, 'height': 192, 'scale': 2.0});
    for (final zoom in [.9, .77, .6, .31, 1.3, 1.5]) {
      await show(zoom);
      for (var waited = 0; waited < 50 && (helper.told('size').lastOrNull?['scale'] as double?)?.toStringAsFixed(6) != (2 * zoom).toStringAsFixed(6); waited++) {
        await tester.pump(const Duration(milliseconds: 10));
      }
      expect(helper.told('size').last, {'width': 300, 'height': 192, 'scale': closeTo(2 * zoom, 1e-9)});
      final at = const Offset(20, 30) + const Offset(120, 60) * zoom;
      final mouse = TestPointer(3, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.hover(at));
      expect(helper.told('move').last, containsPair('x', 120));
      expect(helper.told('move').last, containsPair('y', 60));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 40)));
      expect(helper.told('wheel').last, allOf(containsPair('x', 120), containsPair('y', 60)));
      await tester.tapAt(at, kind: PointerDeviceKind.mouse);
      expect(helper.told('press').last, allOf(containsPair('x', 120), containsPair('y', 60)));
      await tester.tapAt(at);
      expect(helper.told('touch').last, allOf(containsPair('x', closeTo(120, 1e-6)), containsPair('y', closeTo(60, 1e-6))));
    }
    expect(helper.told('size').map((size) => (size['width'], size['height'])).toSet(), {(300, 192)}, reason: 'the page never reflows');
    await tester.tap(find.byKey(const ValueKey('web-address')));
    await tester.pump();
    final field = tester.getRect(find.byType(EditableText));
    expect(tester.getRect(find.byType(WebBar)).contains(field.center), isTrue, reason: 'the caret and the keyboard follow the bar');
    await tester.pumpWidget(const SizedBox());
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('shared pictures count live websites and close resting ones on warning', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final engine = RustEngine();
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [100, 100, 400, 300])!;
    final windows = WebWindows(engine: engine, controller: CanvasController(engine), start: _Page.new,
        sites: _Sites(), accepts: (_) => true, frames: Frames());
    final tab = windows.tab(id)..open();
    windows.follow(core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero).floatingEmbeds);
    await tester.pumpWidget(Center(child: SizedBox(key: tab.viewKey, width: 100, height: 80)));
    final ratio = tester.view.devicePixelRatio;
    expect(windows.memory.used, (100 * ratio).ceil() * (80 * ratio).ceil() * 4);
    windows.memory.relieve(hidden: false);
    expect(tab.live, isTrue);
    tab.rest();
    windows.memory.relieve(hidden: false);
    expect(tab.page, isNull);
    expect(windows.memory.used, 0);
    tab.open();
    final choosing = tab.page! as _Page;
    choosing.choosingFiles = true;
    windows.memory.relieve(hidden: true);
    windows.memory.resume();
    expect(tab.page, same(choosing));
    choosing.choosingFiles = false;
    windows.memory.relieve(hidden: true);
    expect(tab.page, isNull);
    windows.memory.resume();
    expect(tab.live, isTrue);
    await tester.pumpWidget(const SizedBox());
    windows.dispose();
  });

  testWidgets('a minimized website keeps running and a closed one ends', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final engine = RustEngine();
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [100, 100, 400, 300])!;
    late _Page page;
    final windows = WebWindows(engine: engine, controller: CanvasController(engine), start: (address) => page = _Page(address),
        sites: _Sites(), accepts: (_) => true, frames: Frames());
    (windows.window(id, _title('a.example'), 1) as WebWindow).tab.open();
    List<core.FloatingEmbedOut> embeds() =>
        core.frame(width: 800, height: 600, frameIntervalUs: BigInt.zero).floatingEmbeds;
    core.setFloatingEmbedState(id: id, state: core.FloatingState.minimized);
    windows.follow(embeds());
    expect(page.asked, ['show false']);
    expect(page.disposed, isFalse);
    core.setFloatingEmbedState(id: id, state: core.FloatingState.closed);
    windows.follow(embeds());
    await tester.pumpWidget(const SizedBox());
    expect(page.disposed, isTrue);
    windows.dispose();
  });

  testWidgets('the lower left corner scales a website with its bar at every UI scale, and its page never reflows', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 900)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    for (final uiScale in const [.75, 1.0, 1.25]) {
      await tester.pumpWidget(const SizedBox());
      core.loadScene(seed: BigInt.zero, strokes: 0);
      final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [300, 150, 560, 420.5])!;
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
          builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!),
          home: const CanvasScreen(inkLayer: false, settings: DeviceSettings())));
      await tester.pump();
      final page = tester.getSize(find.byType(WebWindow));
      expect(page, const Size(560, 371.5));
      await openPill(tester, id);
      final corner = find.byKey(const ValueKey('floating-scale'));
      final before = tester.getRect(find.byType(WebWindow));
      final cornerSize = tester.getRect(corner).size;
      final hold = await tester.startGesture(tester.getCenter(corner), kind: PointerDeviceKind.mouse);
      for (var step = 1; step <= 7; step++) {
        final from = tester.getCenter(corner);
        await hold.moveBy(Offset(before.width, -before.height) / 20);
        await tester.pump();
        expect(tester.getCenter(corner) - from, within(distance: .01, from: Offset(before.width, -before.height) / 20));
        expect(tester.getSize(find.byType(WebWindow)), page);
        expect(tester.getRect(faceOf(id)).height, closeTo(38 * uiScale, .01));
      }
      await hold.up();
      await tester.pump();
      final after = tester.getRect(find.byType(WebWindow));
      expect(after.size, within(distance: .01, from: before.size * .65), reason: '$uiScale');
      expect(after.topRight, offsetMoreOrLessEquals(before.topRight, epsilon: .01));
      expect(tester.getSize(find.byType(WebWindow)), page);
      expect(tester.widget<WebWindow>(find.byType(WebWindow)).zoom, closeTo(.65, 1e-4), reason: 'the page is told the scale it is drawn at');
      expect(tester.getRect(corner).size, within(distance: .01, from: cornerSize));
      expect(gripOf(id), findsOneWidget);
      core.undo();
      coreChanged(tester);
      await tester.pump();
      expect(tester.getRect(find.byType(WebWindow)), before);
    }
    await tester.pumpWidget(const SizedBox());
  });

  testWidgets('on a phone the zoom gauge makes room for an open website, which is pinned only once it shows a page', (tester) async {
    tester.view
      ..physicalSize = const Size(375, 760)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(),
        home: const CanvasScreen(inkLayer: false, settings: DeviceSettings())));
    await tester.pump();
    expect(find.byType(DepthGauge), findsOneWidget);
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [10, 100, 350, 400])!;
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.dark(),
        home: const CanvasScreen(inkLayer: false, settings: DeviceSettings())));
    await tester.pump();
    expect(find.text('Open a.example'), findsOneWidget);
    expect(find.byType(DepthGauge), findsNothing);
    await openSettings(tester, id);
    expect(find.text('Clone'), findsOneWidget);
    await tester.tap(find.descendant(of: pillOf(id), matching: find.byIcon(Icons.more_horiz)));
    await settlePill(tester);
    await tester.tap(pillButton(id, 'Pin to canvas'));
    await settlePill(tester);
    expect(find.text('Open a.example first, then pin it.'), findsOneWidget);
    expect(core.listEmbeds().single.floating, isTrue);
    await tester.pumpWidget(const SizedBox());
  });

  group('a Windows website', () {
    late _WindowsWebView windows;
    late WebTab tab;
    late bool closed;

    Future<void> show(WidgetTester tester) async {
      windows = _WindowsWebView();
      closed = false;
      addTearDown(windows.tearDown);
      tab = WebTab(address: 'https://a.example/', start: WindowsWebPage.new, sites: _Sites(), onSettled: (_) {});
      addTearDown(() {
        if (!closed) tab.dispose();
      });
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: Material(child: Column(children: [
          PillTools(extra: false, child: WebBar(tab: tab, title: _title('a.example'))),
          Expanded(child: WebWindow(tab: tab, accepts: (_) => true, title: _title('a.example'))),
        ])),
      ));
    }

    Future<void> finish(WidgetTester tester) async {
      await tester.pumpWidget(const SizedBox());
      closed = true;
      tab.dispose();
      await tester.pump();
    }

    Future<void> typeAddress(WidgetTester tester, String address) async {
      await tester.tap(find.byKey(const ValueKey('web-address')));
      await tester.pump();
      await tester.enterText(find.byKey(const ValueKey('web-address-field')), address);
      await tester.testTextInput.receiveAction(TextInputAction.go);
    }

    testWidgets('wake cancels a late quiet and follows an already started suspend', (tester) async {
      await show(tester);
      tab.open();
      await tester.pump();
      await tester.pump();
      final quiet = windows.blocked['executeScript'] = Completer<void>();
      tab.rest();
      await tester.pump();
      tab.wake();
      quiet.complete();
      await tester.pump();
      expect(windows.media, isNot(contains('suspend')));
      windows.media.clear();
      final suspend = windows.blocked['suspend'] = Completer<void>();
      tab.rest();
      await tester.pump();
      tab.wake();
      await tester.pump();
      expect(windows.media, ['executeScript', 'suspend']);
      suspend.complete();
      await tester.pump();
      expect(windows.media, ['executeScript', 'suspend', 'resume']);
      expect(tab.live, isTrue);
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('restarts and opens a new address typed after failing to start', (tester) async {
      await show(tester);
      windows.failStart = true;
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      await tester.pump();
      expect(windows.starts, 1);
      expect(find.textContaining('Microsoft Edge WebView2'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.byTooltip('Reload'), findsOneWidget);
      expect(find.byTooltip('Stop loading'), findsNothing);
      expect(windows.loaded, isEmpty);

      final hold = Completer<void>();
      windows
        ..failStart = false
        ..holdStart = hold;
      await typeAddress(tester, 'b.example');
      await tester.pump();
      expect(find.textContaining('Microsoft Edge WebView2'), findsNothing);
      expect(find.text('Try again'), findsNothing);
      expect(windows.starts, 2);

      hold.complete();
      await tester.pump();
      await tester.pump();
      expect(find.byType(Webview), findsOneWidget);
      expect(find.text('Try again'), findsNothing);
      expect(windows.loaded, ['https://b.example']);
      expect(tab.address, 'https://b.example');
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('brings back the notice and Reload when the restart after typing a new address fails too', (tester) async {
      await show(tester);
      windows.failStart = true;
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      await tester.pump();
      expect(windows.starts, 1);
      expect(find.textContaining('Microsoft Edge WebView2'), findsOneWidget);
      expect(find.byTooltip('Reload'), findsOneWidget);
      expect(find.byTooltip('Stop loading'), findsNothing);

      await typeAddress(tester, 'b.example');
      await tester.pump();
      await tester.pump();
      expect(windows.starts, 2);
      expect(find.textContaining('Microsoft Edge WebView2'), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      expect(find.byTooltip('Stop loading'), findsNothing);
      expect(find.byTooltip('Reload'), findsOneWidget);
      expect(windows.loaded, isEmpty);
      expect(tab.address, 'https://b.example');
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('opens a new address typed while starting without starting twice', (tester) async {
      await show(tester);
      final hold = Completer<void>();
      windows.holdStart = hold;
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      await tester.pump();
      expect(windows.starts, 1);

      await typeAddress(tester, 'b.example');
      await tester.pump();
      expect(windows.starts, 1);

      hold.complete();
      await tester.pump();
      await tester.pump();
      expect(windows.loaded, ['https://b.example']);
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('Try again restarts and opens the original address after failing to start', (tester) async {
      await show(tester);
      windows.failStart = true;
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      await tester.pump();
      expect(windows.starts, 1);
      expect(find.text('Try again'), findsOneWidget);

      windows.failStart = false;
      await tester.tap(find.text('Try again'));
      await tester.pump();
      await tester.pump();
      expect(windows.starts, 2);
      expect(find.text('Try again'), findsNothing);
      expect(windows.loaded, ['https://a.example/']);
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('clicks without hover reach WebView2 at the local press and release positions', (tester) async {
      await show(tester);
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      await tester.pump();
      final origin = tester.getTopLeft(find.byType(Webview));
      const down = Offset(680, 32);
      const up = Offset(681, 32);
      final mouse = TestPointer(7, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(mouse.down(origin + down));
      await tester.sendEventToBinding(mouse.up().copyWith(position: origin + up));
      expect(windows.buttons, [(true, down), (false, up)]);
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('the first real hover after touch reaches WebView2 without a click', (tester) async {
      await show(tester);
      await tester.tap(find.text('Open a.example'));
      await tester.pump();
      await tester.pump();
      final origin = tester.getTopLeft(find.byType(Webview));
      final mouse = TestPointer(7, PointerDeviceKind.mouse);
      final stylus = TestPointer(8, PointerDeviceKind.stylus, 2);
      for (final pointer in [mouse, stylus]) {
        await tester.tapAt(origin + const Offset(120, 160), kind: PointerDeviceKind.touch);
        await tester.sendEventToBinding(mouse.hover(origin + const Offset(120, 160)).copyWith(synthesized: true));
        await tester.sendEventToBinding(pointer.hover(origin + const Offset(680, 32)));
      }
      const tap = [WebviewPointerEventKind.down, WebviewPointerEventKind.up];
      expect(windows.touches, [...tap, ...tap]);
      expect(windows.moves, const [Offset(680, 32), Offset(680, 32)]);
      expect(windows.buttons, isEmpty);
      await finish(tester);
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
  });
}
