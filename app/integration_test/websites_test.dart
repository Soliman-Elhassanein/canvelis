import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/local_store_io.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/embeds/web_window.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pills.dart';
import '../test/support/pump.dart';

Offset _pagePoint(WidgetTester tester, Offset at) {
  final area = tester.widget<WebPageArea>(find.byType(WebPageArea));
  final box = tester.renderObject<RenderBox>(find.byKey(area.tab.viewKey));
  return box.localToGlobal(at);
}

const _page = '''
<!doctype html><meta name="viewport" content="width=device-width"><title>Notes</title>
<body style="margin:0;font:20px sans-serif;height:4000px">
<input id="words" style="position:absolute;left:20px;top:20px;width:280px;height:48px;font-size:20px">
<button id="voice" style="position:absolute;left:20px;top:90px;width:140px;height:48px">Voice</button>
<a id="next" href="/next" target="_blank" style="position:absolute;left:180px;top:90px;width:120px;height:48px">Next</a>
<button id="copy" style="position:absolute;left:20px;top:160px;width:140px;height:48px">Copy</button>
<script>
const say = (what) => fetch('/said?' + encodeURIComponent(what));
words.oninput = () => say('typed ' + words.value);
voice.onclick = () => navigator.mediaDevices.getUserMedia({audio: true}).then(() => say('heard'), (error) => say('refused ' + error.name));
copy.onclick = () => navigator.clipboard.writeText('from the page');
onscroll = () => { if (scrollY > 40) { onscroll = null; say('scrolled'); } };
addEventListener('pagehide', () => navigator.sendBeacon('/said?gone'));
say('ready');
</script>''';

const _next = '''
<!doctype html><meta name="viewport" content="width=device-width">
<body style="margin:0;font:20px sans-serif;height:4000px"><h1>Next page</h1>
<input id="words" style="position:absolute;left:20px;top:90px;width:200px;height:40px">
<button id="count" style="position:absolute;left:20px;top:220px;width:140px;height:48px">Count</button>
<script>
const say = (what) => fetch('/said?' + encodeURIComponent(what));
words.oninput = () => say('typed ' + words.value);
let presses = 0;
onresize = () => say('wide ' + innerWidth);
onscroll = () => say('at ' + Math.round(scrollY));
count.onclick = () => say('press ' + ++presses + ' at ' + Math.round(scrollY));
say('next');
</script>''';

const _passkeys = '''
<!doctype html><meta name="viewport" content="width=device-width">
<body style="margin:0;font:20px sans-serif">
<input id="words" style="position:absolute;left:20px;top:20px;width:120px;height:40px">
<button id="passkey" style="position:absolute;left:160px;top:20px;width:120px;height:40px">Passkey</button>
<a href="/later" style="position:absolute;left:300px;top:20px;width:80px;height:40px">Later</a>
<script>
const place = top === self ? location.pathname : 'frame';
const say = (what) => fetch('/said?' + encodeURIComponent(place + ' ' + what));
words.oninput = () => say('typed ' + words.value);
passkey.onclick = () => navigator.credentials.get({publicKey: {challenge: new Uint8Array(32)}}).catch((error) => say('refused ' + error.name));
if (top === self) document.body.insertAdjacentHTML('beforeend', '<iframe src="/framed" style="position:absolute;left:0;top:100px;width:400px;height:200px;border:0"></iframe>');
say('ready, passkeys ' + typeof PublicKeyCredential);
</script>''';

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  late HttpServer server;
  late Directory data;
  final said = <String>[];

  setUpAll(() async {
    await RustLib.init();
    data = await Directory.systemTemp.createTemp('canvelis-websites');
    useAppDirectories(data: data.path, cache: data.path);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response;
      if (request.uri.path == '/said') {
        said.add(Uri.decodeComponent(request.uri.query));
      } else {
        response.headers.contentType = ContentType.html;
        response.write(switch (request.uri.path) {
          '/next' => _next,
          '/passkeys' || '/later' || '/framed' => _passkeys,
          _ => _page,
        });
      }
      await response.close();
    });
  });

  tearDownAll(() async {
    await server.close(force: true);
    await data.delete(recursive: true);
  });

  Future<void> until(WidgetTester tester, String what, bool Function() met) async {
    final end = DateTime.now().add(const Duration(seconds: 10));
    while (!met()) {
      if (DateTime.now().isAfter(end)) fail('$what never came; the page said $said');
      await tester.pump(const Duration(milliseconds: 50));
    }
  }

  var clipboard = '';
  setUp(() => binding.defaultBinaryMessenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    switch (call.method) {
      case 'Clipboard.setData':
        clipboard = (call.arguments as Map)['text'] as String;
      case 'Clipboard.getData':
        return {'text': clipboard};
    }
    return null;
  }));

  testWidgets('a passkey is refused at once and the page still takes typing', (tester) async {
    core.loadScene(seed: BigInt.one, strokes: 20);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(inkLayer: false, settings: DeviceSettings()),
    ));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('dock-add-website')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.enterText(find.byKey(const ValueKey('web-address-field')), 'localhost:${server.port}/passkeys');
    await tester.tap(find.text('Add'));
    await until(tester, 'the page', () => said.any((what) => what.startsWith('/passkeys ready')));

    Future<void> press(Offset at) async {
      await tester.tapAt(_pagePoint(tester, at), kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 300));
    }

    Future<void> askThenType(String place, Offset corner) async {
      await until(tester, place, () => said.any((what) => what.startsWith('$place ready')));
      await tester.pump(const Duration(milliseconds: 500));
      await press(corner + const Offset(220, 40));
      await tester.pump(const Duration(seconds: 1));
      await press(corner + const Offset(80, 40));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(tester, 'a letter typed after the passkey', () => said.contains('$place typed a'));
      expect(said, containsAll(['$place ready, passkeys undefined', '$place refused NotAllowedError']));
    }

    await askThenType('/passkeys', Offset.zero);
    await askThenType('frame', const Offset(0, 100));
    await press(const Offset(340, 30));
    await askThenType('/later', Offset.zero);

    core.setFloatingEmbedState(id: core.listEmbeds().single.id, state: core.FloatingState.closed);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
    said.clear();
  }, skip: !Platform.isLinux);

  testWidgets('a website is added, used and closed without touching the canvas', (tester) async {
    core.loadScene(seed: BigInt.one, strokes: 20);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: const CanvasScreen(inkLayer: false, settings: DeviceSettings()),
    ));
    await tester.pump(const Duration(milliseconds: 500));
    Size size() => tester.view.physicalSize / tester.view.devicePixelRatio;
    String view() => [
      core.zoomReadout(),
      for (final tile in core.frame(width: size().width, height: size().height, frameIntervalUs: BigInt.zero).tiles)
        (tile.id, tile.transform.scale, (tile.transform.translateX - size().width / 2).round(), (tile.transform.translateY - size().height / 2).round()),
    ].toString();
    final before = view();
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.tap(find.byKey(const ValueKey('dock-add-website')));
    await tester.pump(const Duration(milliseconds: 500));
    await tester.enterText(find.byKey(const ValueKey('web-address-field')), '127.0.0.1:${server.port}');
    await tester.tap(find.text('Add'));
    await until(tester, 'the page', () => said.contains('ready'));
    final window = find.byType(WebWindow);
    await tester.pump(const Duration(milliseconds: 500));

    final desktop = Platform.isLinux || Platform.isWindows || Platform.isMacOS;
    final kind = desktop ? PointerDeviceKind.mouse : PointerDeviceKind.touch;
    Future<void> press(Offset at) async {
      await tester.tapAt(_pagePoint(tester, at), kind: kind);
      await tester.pump(const Duration(milliseconds: 300));
    }

    if (Platform.isLinux) {
      await press(const Offset(100, 44));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(tester, 'a typed letter', () => said.contains('typed a'));
      clipboard = 'مرحبا';
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await until(tester, 'pasted text', () => said.contains('typed aمرحبا'));
      await press(const Offset(90, 184));
      await until(tester, 'copied text', () => clipboard == 'from the page');
    }

    await press(const Offset(90, 114));
    await until(tester, 'the microphone question', () => find.text('Block').evaluate().isNotEmpty);
    await tester.tap(find.text('Block'));
    await until(tester, 'the refusal', () => said.contains('refused NotAllowedError'));
    await tester.pump(const Duration(milliseconds: 300));

    if (desktop) {
      final mouse = TestPointer(7, PointerDeviceKind.mouse)..hover(_pagePoint(tester, const Offset(200, 300)));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 200)));
    } else {
      await tester.dragFrom(_pagePoint(tester, const Offset(200, 300)), const Offset(0, -200));
    }
    await until(tester, 'scrolling', () => said.contains('scrolled'));
    if (desktop) {
      final mouse = TestPointer(7, PointerDeviceKind.mouse)..hover(_pagePoint(tester, const Offset(200, 300)));
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -400)));
    } else {
      await tester.dragFrom(_pagePoint(tester, const Offset(200, 150)), const Offset(0, 300));
    }
    await tester.pump(const Duration(seconds: 1));
    await press(const Offset(210, 104));
    await until(tester, 'a link that opens in the same window', () => said.contains('next'));
    final id = core.listEmbeds().single.id;
    await until(tester, 'the saved address', () => core.webAddress(id: id) == 'http://127.0.0.1:${server.port}/next');

    expect(view(), before);

    await openPill(tester, id);
    expect(find.byKey(ValueKey('embed-title-$id')), findsOneWidget);
    await pillAction(tester, id, 'Pin to canvas');
    await until(tester, 'the pinned picture', () => !core.listEmbeds().single.floating);
    final codec = await ui.instantiateImageCodec(core.imageAssetBytes(assetId: core.listEmbeds().single.assetId)!);
    final picture = (await codec.getNextFrame()).image;
    final pixels = (await picture.toByteData())!.buffer.asUint32List();
    expect(pixels.toSet().length, greaterThan(2), reason: 'the heading of the page is in the picture');
    await tester.pump(const Duration(milliseconds: 500));

    core.EmbedFrame card() => core.frame(width: size().width, height: size().height, frameIntervalUs: BigInt.zero).pinnedEmbeds.single;
    Future<void> pressOnPage(double x, double y) async {
      final core.EmbedFrame(:pictureRect, :pageZoom) = card();
      await tester.tapAt(pictureRect.topLeft + Offset(x, y) * pageZoom, kind: kind);
      await tester.pump(const Duration(milliseconds: 300));
    }

    Offset fromMiddle() => card().pictureRect.topLeft - size().center(Offset.zero);

    final still = card();
    final place = fromMiddle();
    final asset = still.assetId;
    await pressOnPage(90, 244);
    await until(tester, 'a press on the page in place', () => said.contains('press 1 at 0'));
    if (Platform.isLinux) {
      await pressOnPage(100, 110);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await until(tester, 'a letter typed in place', () => said.contains('typed a'));
    }
    final presses = [2, 3, 4];
    for (final (index, zoom) in [.5, 2.0, 1.0].indexed) {
      final center = card().pictureRect.center;
      core.zoomAt(x: center.dx, y: center.dy, factor: zoom / card().pageZoom);
      coreChanged(tester);
      await tester.pump(const Duration(milliseconds: 500));
      await pressOnPage(90, 244);
      await until(tester, 'a press at zoom $zoom', () => said.contains('press ${presses[index]} at 0'));
    }
    final wide = card().pageWidth.round();
    said.clear();
    await openPill(tester, id);
    await tester.drag(find.byKey(ValueKey('pinned-resize-$id')), const Offset(-40, 0), kind: kind);
    await until(tester, 'the page laid out narrower', () => said.contains('wide ${wide - 40}'));
    core.undo();
    coreChanged(tester);
    await until(tester, 'the page laid out as before', () => said.last == 'wide $wide');
    expect((card().pictureRect.size - still.pictureRect.size as Offset).distance, lessThan(1));
    await tester.tapAt(Offset(card().pictureRect.right + 30, card().pictureRect.center.dy), kind: kind);
    expect((fromMiddle() - place).distance, lessThan(1));
    expect((card().pictureRect.size - still.pictureRect.size as Offset).distance, lessThan(1));
    await tester.pump(const Duration(milliseconds: 500));
    expect(card().assetId, asset, reason: 'leaving the page takes no picture');
    if (desktop) {
      final resting = view();
      final mouse = TestPointer(7, PointerDeviceKind.mouse)..hover(card().pictureRect.center);
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, 200)));
      await until(tester, 'scrolling without a press', () => said.last.startsWith('at ') && said.last != 'at 0');
      await tester.sendEventToBinding(mouse.scroll(const Offset(0, -400)));
      await until(tester, 'scrolling back to the top', () => said.last == 'at 0');
      expect(find.byKey(const ValueKey('pinned-ring')), findsNothing, reason: 'the page never came into use');
      expect(view(), resting);
    }
    core.selectEmbeds(ids: [id]);
    coreChanged(tester);
    await pillAction(tester, id, 'Float on screen');
    await until(tester, 'the floating page', () => window.evaluate().isNotEmpty);
    await tester.pump(const Duration(milliseconds: 500));
    if (Platform.isLinux) {
      await tester.tapAt(_pagePoint(tester, const Offset(100, 110)), kind: kind);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
      await until(tester, 'the words typed before', () => said.any((what) => what.startsWith('typed') && what.length == 8));
    }
    await tester.tapAt(_pagePoint(tester, const Offset(90, 244)), kind: kind);
    await until(tester, 'the presses counted before', () => said.contains('press 5 at 0'));
    expect(said, isNot(contains('next')), reason: 'the page never loaded again');

    said.clear();
    var pressed = 5;
    for (final by in [.6, 1.5]) {
      await openPill(tester, id);
      final from = tester.getRect(window);
      final page = tester.getSize(window);
      await tester.drag(find.byKey(const ValueKey('floating-scale')), (from.bottomLeft - from.topRight) * (by - 1), kind: kind);
      await tester.pump(const Duration(milliseconds: 500));
      final scaled = tester.getRect(window);
      final zoom = scaled.width / page.width;
      expect(scaled.width / from.width, closeTo(by, .01));
      expect(tester.getSize(window), page);
      await tester.tapAt(_pagePoint(tester, const Offset(90, 244)), kind: kind);
      pressed++;
      await until(tester, 'a press on the page at scale $zoom', () => said.contains('press $pressed at 0'));
      if (Platform.isLinux) {
        await tester.tapAt(_pagePoint(tester, const Offset(100, 110)), kind: kind);
        await tester.pump(const Duration(milliseconds: 300));
        said.clear();
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await until(tester, 'a letter typed at scale $zoom', () => said.any((what) => what.startsWith('typed')));
      }
    }
    expect(said.where((what) => what.startsWith('wide')), isEmpty, reason: 'the page never reflows');

    await openPill(tester, id);
    await tester.tap(find.byKey(const ValueKey('web-address')));
    await tester.pump(const Duration(milliseconds: 300));
    await tester.enterText(find.byKey(const ValueKey('web-address-field')), 'http://127.0.0.1:9/');
    await tester.testTextInput.receiveAction(TextInputAction.go);
    await until(tester, 'the unreachable message', () => find.textContaining("can't reach").evaluate().isNotEmpty);
    expect(core.webAddress(id: id), 'http://127.0.0.1:${server.port}/next');

    core.setFloatingEmbedState(id: id, state: core.FloatingState.closed);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 1));
  });
}
