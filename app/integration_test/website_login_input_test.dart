import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store_io.dart';
import 'package:canvelis/canvas/adapters/web_helper.dart';
import 'package:canvelis/canvas/adapters/web_pages.dart';
import 'package:canvelis/embeds/sign_in_page.dart';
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

const _page = '''
<!doctype html><meta name="viewport" content="width=device-width,initial-scale=1">
<style>
body { margin: 16px; display: grid; grid-template-columns: 100px 100px; gap: 8px }
body > *, button { box-sizing: border-box; width: 100px; height: 48px; font: 16px sans-serif }
</style>
<button id="count">Count</button><input id="field" inputmode="none" autocomplete="off" maxlength="3">
<a id="link" href="/redirect">Continue</a><a id="blank" target="_blank" href="/blank">Blank</a>
<button id="open">Open</button>
<form method="post" action="/submit"><button id="submit" name="fixture" value="focus">Submit</button></form>
<script>
const report = event => navigator.sendBeacon('/event?' + encodeURIComponent(event));
let sequence = 0;
for (const type of ['pointerdown', 'pointerup', 'pointercancel', 'click']) {
  document.addEventListener(type, e => {
    const viewport = window.visualViewport;
    report(['input', location.pathname, ++sequence, type, e.pointerType, e.target.id || e.target.tagName,
      e.buttons, e.clientX, e.clientY, viewport.offsetLeft, viewport.offsetTop, viewport.scale, e.button].join(' '));
  }, true);
}
const field = document.querySelector('#field');
field.onfocus = () => report('focus field');
field.oninput = () => { if (field.value === 'abc') report('typed dummy token'); };
let clicks = 0;
document.querySelector('#count').onclick = () => report('count ' + ++clicks);
document.querySelector('form').onsubmit = () => {
  if (field.value === 'abc') document.querySelector('#submit').value = field.value;
  report('leaving with ' + clicks);
};
let child;
document.querySelector('#open').onclick = () => { child = window.open('/child'); };
window.onmessage = e => {
  if (e.origin !== location.origin) return;
  if (child && e.source === child && e.data === 'child') {
    report('opener received');
    child.postMessage('received', location.origin);
  }
  if (window.opener && e.source === window.opener && e.data === 'received') window.close();
};
requestAnimationFrame(() => requestAnimationFrame(() => {
  report('ready ' + location.pathname);
  if (location.pathname === '/child') {
    report(window.opener ? 'child with opener' : 'child without opener');
    if (window.opener) window.opener.postMessage('child', location.origin);
  }
}));
</script>''';

enum _Surface { settings, floating, pinned }

Future<void> _show(WidgetTester tester, _Surface surface, String address) async {
  if (surface == _Surface.settings) {
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: SignInPage(address: address, start: openWebPage),
    ));
    return;
  }
  core.loadScene(seed: BigInt.one, strokes: 0);
  core.addWeb(name: 'Local', address: address, rect: [16, 100, 320, 320]);
  await tester.pumpWidget(MaterialApp(
    theme: CanvelisTheme.light(),
    home: const CanvasScreen(inkLayer: false, settings: DeviceSettings(floatingPaletteVisible: false)),
  ));
  await tester.pump();
  await tester.tap(find.text('Open 127.0.0.1'));
  await tester.pump();
  expect(tester.widget<WebPageArea>(find.byType(WebPageArea)).tab.page, isNotNull,
      reason: 'The canvas Open button must start the website before waiting for HTTP requests');
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  const enabled = bool.fromEnvironment('CANVELIS_WEBSITE_LOGIN_INPUT');
  final supported = Platform.isAndroid || Platform.isWindows || Platform.isLinux;
  if (enabled && supported) {
    late Directory data;
    setUpAll(() async {
      await RustLib.init();
      data = await Directory.systemTemp.createTemp('canvelis-login-input');
      useAppDirectories(data: data.path, cache: data.path);
    });
    tearDownAll(() async {
      if (Platform.isLinux) await WebHelper.shared.idle;
      useAppDirectories(data: null, cache: null);
      await data.delete(recursive: true);
    });
  }

  for (final surface in _Surface.values) {
    for (final kind in [PointerDeviceKind.mouse, if (Platform.isAndroid) PointerDeviceKind.touch]) {
      testWidgets('${surface.name} website receives ${kind.name} and navigates', (tester) async {
        final events = [
          'Synthetic Flutter ${kind.name}, no physical device events',
          'DOM fields: path sequence type pointerType target buttons clientX clientY offsetLeft offsetTop scale button',
          Platform.isLinux ? 'Flutter keys forwarded to CEF' : 'Focus only, native keyboard unavailable to Flutter tester',
        ];
        (binding.reportData ??= {})['${surface.name}-${kind.name}'] = events;
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final marker = 'fixture_${DateTime.now().microsecondsSinceEpoch}';
        Cookie session(int seconds) => Cookie(marker, 'local')
          ..path = '/return'
          ..maxAge = seconds
          ..httpOnly = true;
        addTearDown(() => server.close(force: true));
        server.listen((request) async {
          final response = request.response;
          final path = request.uri.path;
          response.headers.set(HttpHeaders.cacheControlHeader, 'no-store');
          if (path == '/event') {
            events.add(Uri.decodeComponent(request.uri.query));
            response.statusCode = HttpStatus.noContent;
          } else {
            events.add('request $path');
            if (path == '/submit') {
              final body = await utf8.decoder.bind(request).join();
              final expectedBody = Platform.isLinux ? 'fixture=abc' : 'fixture=focus';
              if (request.method == 'POST' && body == expectedBody) {
                events.add('dummy form submitted');
                response.cookies.add(session(120));
                response.statusCode = HttpStatus.seeOther;
                response.headers.set(HttpHeaders.locationHeader, '/return');
              } else {
                response.statusCode = HttpStatus.badRequest;
              }
            } else if (path == '/return' || path == '/return/canvas') {
              final restored = request.cookies.any((cookie) => cookie.name == marker && cookie.value == 'local');
              events.add('${request.method} $path session ${restored ? 'present' : 'missing'}');
              if (surface != _Surface.settings || path == '/return/canvas') response.cookies.add(session(0));
              response.headers.contentType = ContentType.html;
              response.write(_page);
            } else if (path == '/redirect') {
              response.statusCode = HttpStatus.found;
              response.headers.set(HttpHeaders.locationHeader, '/next');
            } else if (const {'/', '/next', '/blank', '/child'}.contains(path)) {
              response.headers.contentType = ContentType.html;
              response.write(_page);
            } else {
              response.statusCode = HttpStatus.notFound;
            }
          }
          await response.close();
        });

        final areas = find.byType(WebPageArea);
        Future<void> until(String step, bool Function() done) async {
          final watch = Stopwatch()..start();
          while (!done()) {
            if (watch.elapsed > const Duration(seconds: 10)) {
              final addresses = tester.widgetList<WebPageArea>(areas).map((area) => area.tab.address);
              fail('Missing $step, pages $addresses, observed $events');
            }
            await tester.pump(const Duration(milliseconds: 50));
          }
        }

        Future<void> observed(String event) => until(event, () => events.contains(event));

        final expected = <String>[];
        final sequences = <String, int>{};
        Iterable<String> inputs() => events.where((e) => e.startsWith('input ')).map((e) => e.split(' ').take(6).join(' '));

        Future<void> press(String target, Offset point) async {
          final area = tester.widget<WebPageArea>(areas);
          final box = tester.renderObject<RenderBox>(find.byKey(area.tab.viewKey));
          final path = Uri.parse(area.tab.address).path;
          final start = expected.length;
          for (final type in ['pointerdown', 'pointerup', 'click']) {
            final index = sequences.update(path, (value) => value + 1, ifAbsent: () => 1);
            expected.add('input $path $index $type ${kind.name} $target');
          }
          final at = box.localToGlobal(point);
          events.add('send ${kind.name} $target $point at $at');
          await tester.tapAt(at, kind: kind);
          await until('down, up and click on $target', () => inputs().length >= expected.length);
          expect(inputs(), unorderedEquals(expected), reason: events.join('\n'));
          for (final key in expected.skip(start).take(2)) {
            final event = events.singleWhere((e) => e.startsWith('$key '));
            final [buttons, x, y, left, top, scale, button] = event.substring(key.length + 1).split(' ');
            final client = Offset(double.parse(x), double.parse(y));
            final viewport = Offset(double.parse(left), double.parse(top));
            final local = (client - viewport) * double.parse(scale);
            const roundingTolerance = 2.0;
            expect((local - point).distance, lessThanOrEqualTo(roundingTolerance),
                reason: '${surface.name} $key expected $point, got $local at $at, client $client, '
                    'viewport $viewport scale $scale, button $button buttons $buttons');
          }
        }

        final origin = 'http://127.0.0.1:${server.port}';
        try {
          await _show(tester, surface, '$origin/');
          await observed('ready /');
          await until('page settled', () => tester.widget<WebPageArea>(areas).tab.settled);
          if (surface == _Surface.pinned) {
            await pillAction(tester, core.listEmbeds().single.id, 'Pin to canvas');
            await until('pinning', () => !core.listEmbeds().single.floating);
          }
          await tester.pump(const Duration(milliseconds: 500));
          await press('count', const Offset(66, 40));
          await observed('count 1');
          await press('field', const Offset(174, 40));
          await observed('focus field');
          if (Platform.isLinux) {
            for (final key in [LogicalKeyboardKey.keyA, LogicalKeyboardKey.keyB, LogicalKeyboardKey.keyC]) {
              await tester.sendKeyEvent(key);
            }
            await observed('typed dummy token');
          }
          await press('count', const Offset(66, 40));
          await observed('count 2');
          await press('submit', const Offset(174, 152));
          await observed('leaving with 2');
          await observed('dummy form submitted');
          await observed('GET /return session present');
          await observed('ready /return');
          await until('session return address', () => tester.widget<WebPageArea>(areas).tab.address == '$origin/return');
          expect(events.where((e) => e.startsWith('count ')), unorderedEquals(['count 1', 'count 2']));

          await press('link', const Offset(66, 96));
          await observed('request /redirect');
          await observed('request /next');
          await observed('ready /next');
          await until('redirect address', () => tester.widget<WebPageArea>(areas).tab.address == '$origin/next');

          final popup = Platform.isLinux && surface == _Surface.settings;
          await press('open', const Offset(66, 152));
          await observed('ready /child');
          if (popup) {
            await observed('child with opener');
            await observed('opener received');
            await until('child closed', () => areas.evaluate().length == 1);
            expect(tester.widget<WebPageArea>(areas).tab.address, '$origin/next');
          } else {
            await observed('child without opener');
            await until('child address', () => tester.widget<WebPageArea>(areas).tab.address == '$origin/child');
          }
          await press('blank', const Offset(174, 96));
          await observed('ready /blank');
          if (popup) {
            await until('blank popup', () => areas.evaluate().length == 2);
            await tester.tap(find.byTooltip('Close'));
            await until('popup dismissed', () => areas.evaluate().length == 1);
          } else {
            await until('blank address', () => tester.widget<WebPageArea>(areas).tab.address == '$origin/blank');
          }
          if (surface == _Surface.settings) {
            await tester.pumpWidget(const SizedBox());
            await tester.pump();
            await _show(tester, _Surface.floating, '$origin/return/canvas');
            await observed('GET /return/canvas session present');
            await observed('ready /return/canvas');
          }
          expect(events.where((e) => e == 'opener received'), hasLength(popup ? 1 : 0));
          expect(inputs(), unorderedEquals(expected), reason: events.join('\n'));
        } finally {
          await tester.pumpWidget(const SizedBox());
          await tester.pump();
        }
      }, skip: !enabled || !supported);
    }
  }
}
