import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/web_address.dart';
import 'package:canvelis/canvas/render/embed_images.dart';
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
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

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

class _Sites implements MicrophoneSites {
  final allowed = <String>{};

  @override
  bool allows(String origin) => allowed.contains(origin);

  @override
  void set(String origin, {required bool allowed}) =>
      allowed ? this.allowed.add(origin) : this.allowed.remove(origin);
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
      for (final (width, address, steps) in [(820.0, true, true), (560.0, true, true), (375.0, false, true), (330.0, false, false)]) {
        tester.view.physicalSize = Size(width, 600);
        await tester.pump();
        await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Material(child: Column(children: [
          WebBar(tab: tab, title: _title('A very long name that has to end in dots before it reaches the buttons of the bar'),
              pinned: width == 330 ? PinnedUse(on: false, start: ([_]) async {}, leave: () {}) : null),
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

  testWidgets('a minimized website keeps running and a closed one ends', (tester) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    const engine = RustEngine();
    final id = core.addWeb(name: 'a.example', address: 'https://a.example/', rect: [100, 100, 400, 300])!;
    late _Page page;
    final windows = WebWindows(engine: engine, controller: CanvasController(engine), start: (address) => page = _Page(address),
        sites: _Sites(), accepts: (_) => true, images: EmbedImages((_) => null), refresh: () {});
    (windows.window(id, _title('a.example')) as WebWindow).tab.open();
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
}
