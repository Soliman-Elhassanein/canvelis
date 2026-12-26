import 'dart:async';

import 'package:canvelis/canvas/adapters/helper_page.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/adapters/web_helper.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/adapters/windows_web_page.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/web_address.dart';
import 'package:canvelis/embeds/embed_bar.dart';
import 'package:canvelis/embeds/embed_title.dart';
import 'package:canvelis/embeds/web_tab.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/embeds/web_windows.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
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

import 'support/frames.dart';
import 'support/pump.dart';

class _Page extends WebPage {
  _Page(super.address);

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
  final said = <(String, Map<String, Object?>)>[];

  Iterable<Map<String, Object?>> told(String what) => [for (final (kind, values) in said) if (kind == what) values];

  @override
  int open(void Function(WebEvent event) hear, Map<String, Object?> page) {
    said.add(('open', page));
    return 1;
  }

  @override
  void tell(int id, String what, [Map<String, Object?> values = const {}]) => said.add((what, values));

  @override
  void close(int id) {}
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
  var _lastId = 0;
  var starts = 0;
  var failStart = false;
  Completer<void>? holdStart;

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
        _messenger.setMockMethodCallHandler(page, (call) async {
          if (call.method == 'loadUrl') loaded.add(call.arguments as String);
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
      await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: WebWindow(tab: tab, accepts: (_) => true, title: _title('a.example'))));
    }

    testWidgets('the address shrinks to a button first, then Back and Forward go, and the name stays', (tester) async {
      await show(tester);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      for (final (width, address, steps) in [(820.0, true, true), (560.0, true, true), (375.0, false, true), (300.0, false, false)]) {
        tester.view.physicalSize = Size(width, 600);
        await tester.pump();
        await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(child: Column(children: [
          WebBar(tab: tab, title: _title('A very long name that has to end in dots before it reaches the buttons of the bar')),
        ]))));
        expect(tester.getSize(find.byType(EmbedTitle)).width, greaterThan(100), reason: '$width');
        expect(tester.getSize(find.byKey(const ValueKey('web-address'))).width, address ? greaterThan(100) : 48, reason: '$width');
        expect(find.byTooltip('Back'), steps ? findsOneWidget : findsNothing, reason: '$width');
      }
      await tester.tap(find.byKey(const ValueKey('web-address')));
      await tester.pump();
      expect(find.byType(EmbedTitle), findsNothing, reason: 'the address needs the room while it is typed');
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
      Positioned.fromRect(
        rect: const Offset(20, 30) & const Size(300, 240.5) * zoom,
        child: scaledWindow(context, shown: const Size(300, 240.5) * zoom, width: 300, pixelRatio: 2, pdf: false,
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
      final at = const Offset(20, 30) + const Offset(120, 49 + 60) * zoom;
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
    expect(tester.getRect(find.byType(EmbedBar)).contains(field.center), isTrue, reason: 'the caret and the keyboard follow the bar');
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
      expect(page, const Size(560, 420.5));
      final corner = find.byKey(const ValueKey('floating-scale'));
      final grip = find.byKey(ValueKey('floating-grip-$id'));
      final before = tester.getRect(find.byType(WebWindow));
      final (cornerSize, gripSize) = (tester.getRect(corner).size, tester.getRect(grip).size);
      final hold = await tester.startGesture(tester.getCenter(corner), kind: PointerDeviceKind.mouse);
      for (var step = 1; step <= 7; step++) {
        final from = tester.getCenter(corner);
        await hold.moveBy(Offset(before.width, -before.height) / 20);
        await tester.pump();
        expect(tester.getCenter(corner) - from, within(distance: .01, from: Offset(before.width, -before.height) / 20));
        expect(tester.getSize(find.byType(WebWindow)), page);
        expect(tester.getRect(find.byType(EmbedBar)).height, closeTo(49 * uiScale * (1 - step / 20), .01));
      }
      await hold.up();
      await tester.pump();
      final after = tester.getRect(find.byType(WebWindow));
      expect(after.size, within(distance: .01, from: before.size * .65), reason: '$uiScale');
      expect(after.topRight, offsetMoreOrLessEquals(before.topRight, epsilon: .01));
      expect(tester.getSize(find.byType(WebWindow)), page);
      expect(tester.widget<WebWindow>(find.byType(WebWindow)).zoom, closeTo(.65, 1e-4), reason: 'the page is told the scale it is drawn at');
      expect(tester.getRect(corner).size, within(distance: .01, from: cornerSize));
      expect(tester.getRect(grip).size, within(distance: .01, from: gripSize));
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
    final grip = find.byKey(ValueKey('floating-grip-$id'));
    await tester.tap(grip);
    await tester.pump(const Duration(milliseconds: 100));
    await tester.tap(grip);
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.byTooltip('Clone (Ctrl+D)'), findsOneWidget);
    await tester.tap(find.byTooltip('Pin to canvas'));
    await tester.pump();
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
        home: WebWindow(tab: tab, accepts: (_) => true, title: _title('a.example')),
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
  });
}
