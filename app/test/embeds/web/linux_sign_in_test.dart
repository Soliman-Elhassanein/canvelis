import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/adapters/helper_page.dart';
import 'package:canvelis/canvas/adapters/web_helper.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final program = Platform.environment['CANVELIS_WEB'];

  for (final target in ['/child', 'about:blank', '']) {
    test('a Linux sign-in pop-up opened with "$target" reaches its opener and closes', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final profile = await Directory.systemTemp.createTemp();
      addTearDown(() => profile.delete(recursive: true));
      final ready = Completer<void>();
      final received = Completer<void>();
      server.listen((request) {
        final response = request.response..headers.contentType = ContentType.html;
        switch (request.uri.path) {
          case '/':
            response.write('''<body style="margin:0"><button style="width:100px;height:100px">Open</button>
  <script>
  const drawn = () => new Promise(resolve => requestAnimationFrame(() => requestAnimationFrame(resolve)));
  document.querySelector('button').onclick = async () => {
    const child = window.open('$target');
    if ('$target' === '/child') return;
    await drawn();
    for (const url of ['file:///missing.html', 'chrome://version/', 'data:text/plain,blocked']) {
      try { child.location = url; } catch {}
      await drawn();
      if (child.location.href !== 'about:blank') return;
    }
    child.location = '/child';
  };
  onmessage = e => { if (e.origin === location.origin && e.data === 'ok') fetch('/received') };
  drawn().then(() => fetch('/ready'));
  </script>''');
          case '/child':
            response.write("<script>opener.postMessage('ok', location.origin); window.close()</script>");
          case '/ready':
            ready.complete();
          case '/received':
            received.complete();
        }
        response.close();
      });
      final helper = WebHelper(program: program, profile: profile.path);
      final page = HelperPage('http://127.0.0.1:${server.port}/', helper: helper);
      final closed = Completer<void>();
      page.onPopup = (child) {
        child.onClose = () {
          child.dispose();
          closed.complete();
        };
        child.resize(480, 550, 1);
      };
      addTearDown(() async {
        page.dispose();
        await helper.idle;
      });
      page.resize(800, 600, 1);
      await ready.future;
      page.tell('focus', {'on': true});
      page.tell('move', {'x': 30, 'y': 30});
      for (final up in [false, true]) {
        page.tell('press', {'x': 30, 'y': 30, 'button': 0, 'count': 1, 'up': up});
      }
      await Future.wait([received.future, closed.future]).timeout(const Duration(seconds: 5));
      expect(page.address, 'http://127.0.0.1:${server.port}/');
    }, skip: program == null);
  }
}
