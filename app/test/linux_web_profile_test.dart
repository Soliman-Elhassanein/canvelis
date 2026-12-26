import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  final program = Platform.environment['CANVELIS_WEB'];

  test('a second Linux helper cannot take the profile or lose the first login', () async {
    final profile = await Directory.systemTemp.createTemp();
    addTearDown(() => profile.delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final signedIn = Completer<void>();
    final restored = Completer<bool>();
    server.listen((request) {
      final response = request.response..headers.contentType = ContentType.html;
      switch (request.uri.path) {
        case '/login':
          response.write("<script>document.cookie = 'login=local; Max-Age=600'; fetch('/saved')</script>");
        case '/saved':
          signedIn.complete();
        case '/read':
          restored.complete(request.cookies.any((cookie) => cookie.name == 'login' && cookie.value == 'local'));
      }
      response.close();
    });

    Future<Process> start([String? path]) async {
      final process = await Process.start(program!, [profile.path, 'en-US,en']);
      process.stderr.drain<void>();
      final ready = Completer<void>();
      process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
        if (path != null && jsonDecode(line)['event'] == 'ready') ready.complete();
      });
      if (path != null) {
        await ready.future.timeout(const Duration(seconds: 5));
        process.stdin.writeln(jsonEncode({
          'id': 1, 'do': 'open', 'url': 'http://127.0.0.1:${server.port}/$path',
          'width': 400, 'height': 300, 'scale': 1,
        }));
      }
      return process;
    }

    final first = await start('login');
    await signedIn.future;
    final second = await start();
    await second.stdin.close();
    expect(await second.exitCode, 24);
    await Future<void>.delayed(const Duration(seconds: 3));
    await first.stdin.close();
    final exit = await first.exitCode;
    final reopened = await start('read');
    final kept = await restored.future;
    await reopened.stdin.close();
    expect(await reopened.exitCode, 0);
    expect((exit, kept), (0, true));
  }, skip: program == null);
}
