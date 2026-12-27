import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/failure_log.dart' show failuresWritten;
import 'package:canvelis/updates/install_kind.dart';
import 'package:canvelis/updates/update_service.dart';
import 'package:canvelis/updates/update_state.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/failure_log.dart';

String _sha256(List<int> bytes) {
  final dir = Directory.systemTemp.createTempSync('canvelis-sha-');
  final file = File('${dir.path}/f')..writeAsBytesSync(bytes);
  final out = Process.runSync('sha256sum', [file.path]).stdout as String;
  dir.deleteSync(recursive: true);
  return out.split(' ').first;
}

class _Host {
  _Host._(this._server);

  final HttpServer _server;
  String version = '0.3.0';
  List<int> payload = List.generate(300000, (i) => i % 251);
  bool signatureValid = true;
  int listStatus = 200;
  bool hang = false;
  int fileStatus = 200;
  bool cutFile = false;
  bool hangFile = false;
  Set<String> brokenTls = {};
  int requests = 0;
  String? lastRange;

  static Future<_Host> start() async {
    final host = _Host._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));
    host._server.listen(host._handle);
    return host;
  }

  String get base => 'http://127.0.0.1:${_server.port}/';
  Uri get listUrl => _url('latest.json');
  Uri get signatureUrl => _url('latest.json.minisig');

  Uri _url(String name) => Uri.parse('$base$name').replace(scheme: brokenTls.contains(name) ? 'https' : 'http');

  String listJson({String? sha, int? size}) => jsonEncode({
        'schema': 1,
        'version': version,
        'published': '2026-12-20',
        'notesUrl': 'https://github.com/Soliman-Elhassanein/canvelis/releases/tag/v$version',
        'files': {
          'linux-appimage': {
            'url': '${_url('Canvelis-x86_64.AppImage')}',
            'size': size ?? payload.length,
            'sha256': sha ?? _sha256(payload),
          },
        },
      });

  String? listOverride;

  Future<void> _handle(HttpRequest request) async {
    requests++;
    if (hang) return;
    final path = request.uri.path;
    final response = request.response;
    if (path == '/latest.json') {
      response.statusCode = listStatus;
      response.write(listOverride ?? listJson());
    } else if (path == '/latest.json.minisig') {
      response.write(signatureValid ? 'good' : 'bad');
    } else if (path == '/Canvelis-x86_64.AppImage') {
      if (hangFile) return;
      lastRange = request.headers.value(HttpHeaders.rangeHeader);
      var from = 0;
      if (lastRange != null) {
        from = int.parse(RegExp(r'bytes=(\d+)-').firstMatch(lastRange!)!.group(1)!);
        response.statusCode = HttpStatus.partialContent;
      }
      final body = payload.sublist(from);
      if (cutFile) {
        final socket = await response.detachSocket(writeHeaders: false);
        socket.write('HTTP/1.1 200 OK\r\nContent-Length: ${body.length}\r\n\r\n');
        socket.add(body.sublist(0, body.length ~/ 2));
        await socket.close();
        return;
      }
      if (fileStatus != 200) response.statusCode = fileStatus;
      response.add(body);
    } else {
      response.statusCode = 404;
    }
    await response.close();
  }

  Future<void> close() => _server.close(force: true);
}

void main() {
  setUpAll(() => RustLib.init());

  late Directory root;
  late _Host host;
  late UpdateStateStore store;
  late DateTime now;

  UpdateService service({
    String running = '0.2.0',
    InstallKind kind = InstallKind.linuxAppImage,
    bool Function(List<int>, String)? verifySignature,
    Future<bool> Function(String, int, String)? verifyFile,
  }) => UpdateService(
        kind: kind,
        stateStore: store,
        downloadFolder: '${root.path}/apps',
        runningVersion: running,
        clock: () => now,
        releaseListUrl: host.listUrl,
        releaseSignatureUrl: host.signatureUrl,
        verifySignature: verifySignature ?? (data, signature) => signature == 'good',
        verifyFile: verifyFile,
        testDownloadBase:
            host.brokenTls.contains('Canvelis-x86_64.AppImage') ? host.base.replaceFirst('http', 'https') : host.base,
        checkBudget: const Duration(seconds: 2),
      );

  setUp(() async {
    root = Directory.systemTemp.createTempSync('canvelis-update-service-');
    store = UpdateStateStore('${root.path}/updates');
    host = await _Host.start();
    now = DateTime(2026, 12, 20, 9);
  });

  tearDown(() async {
    await host.close();
    await failuresWritten();
    root.deleteSync(recursive: true);
  });

  group('checking', () {
    test('a newer signed release is available', () async {
      final result = await service().check();
      expect(result, isA<UpdateAvailable>());
      expect((result as UpdateAvailable).version, '0.3.0');
      expect(service().shouldInstallAutomatically(result), isTrue);
    });

    test('the same or an older release means up to date', () async {
      expect(await service(running: '0.3.0').check(), isA<UpdateUpToDate>());
      expect(await service(running: '0.10.0').check(), isA<UpdateUpToDate>());
    });

    test('a list whose signature fails is refused, whatever it says', () async {
      host.signatureValid = false;
      final result = await service().check();
      expect(result, isA<UpdateFailed>());
      expect((result as UpdateFailed).problem, UpdateProblem.unverified);
    });

    test('a signed list that breaks the rules is refused', () async {
      host.listOverride = host.listJson(sha: 'nothex');
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.unverified);
    });

    test('no network answers "offline"; a missing list answers "unavailable"', () async {
      final offline = service();
      await host.close();
      expect((await offline.check() as UpdateFailed).problem, UpdateProblem.offline);
      host = await _Host.start();
      host.listStatus = 404;
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.unavailable);
    });

    test('a host that never answers gives up within the check budget', () async {
      host.hang = true;
      final watch = Stopwatch()..start();
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.offline);
      expect(watch.elapsed, lessThan(const Duration(seconds: 4)));
    });

    test('a rolled-back version is offered, but never installed automatically', () async {
      store.saveSync(const UpdateState(rolledBack: ['0.3.0']));
      final updater = service();
      final result = await updater.check();
      expect((result as UpdateAvailable).skippedAfterFailure, isTrue);
      expect(updater.status.value, isA<UpdateIdle>());
      expect(updater.shouldInstallAutomatically(result), isFalse);
      await updater.check(manual: true);
      expect((updater.status.value as UpdateAvailable).skippedAfterFailure, isTrue);
    });

    test('copies that cannot update themselves are never installed automatically', () async {
      final guided = service(kind: InstallKind.linuxDeb);
      expect(guided.shouldInstallAutomatically(await guided.check()), isFalse);
    });

    test('a development build does not check at all', () async {
      expect(await service(kind: InstallKind.development).check(), isA<UpdateNotAvailableHere>());
      expect(host.requests, 0);
    });
  });

  group('the daily rule', () {
    test('due when never checked, after a day, or when the clock went back', () async {
      final s = service();
      expect(s.autoCheckDue(), isTrue);
      await s.check();
      expect(s.autoCheckDue(), isFalse);
      now = now.add(const Duration(hours: 23));
      expect(s.autoCheckDue(), isFalse);
      now = now.add(const Duration(hours: 2));
      expect(s.autoCheckDue(), isTrue);
      now = DateTime(2026, 12, 1);
      expect(s.autoCheckDue(), isTrue, reason: 'a clock set backwards must not block checks');
    });

    test('a manual check does not move the daily schedule', () async {
      await service().check(manual: true);
      expect(store.loadSync().lastCheck, isNull);
    });

    test('an app left open for three days checks once a day', () async {
      final s = service();
      var checks = 0;
      for (var hour = 0; hour < 72; hour++) {
        if (s.autoCheckDue()) {
          await s.check();
          checks++;
        }
        now = now.add(const Duration(hours: 1));
      }
      expect(checks, 3);
    });
  });

  group('downloading', () {
    test('downloads, checks and records the file as ready', () async {
      final s = service();
      await s.check();
      final seen = <double>[];
      s.status.addListener(() {
        if (s.status.value case UpdateDownloading(:final fraction)) seen.add(fraction);
      });
      final result = await s.download();
      expect(result, isA<UpdateReady>());
      final path = (result as UpdateReady).path;
      expect(File(path).readAsBytesSync(), host.payload);
      expect(path, startsWith('${root.path}/apps/'), reason: 'next to the AppImage, so it can be renamed into place');
      expect(store.loadSync().ready?.version, '0.3.0');
      expect(seen.last, closeTo(1, 0.01));
    });

    test('a download cut halfway resumes where it stopped', () async {
      final s = service();
      await s.check();
      Directory('${root.path}/apps').createSync();
      File('${root.path}/apps/Canvelis-x86_64.AppImage.download.part')
          .writeAsBytesSync(host.payload.sublist(0, host.payload.length ~/ 2));
      final result = await s.download();
      expect(result, isA<UpdateReady>());
      expect(host.lastRange, 'bytes=${host.payload.length ~/ 2}-');
      expect(File((result as UpdateReady).path).readAsBytesSync(), host.payload);
    });

    test('a file that does not match its listed hash is deleted and never marked ready', () async {
      host.listOverride = host.listJson(sha: 'b' * 64);
      final s = service();
      await s.check();
      final result = await s.download();
      expect((result as UpdateFailed).problem, UpdateProblem.unverified);
      expect(store.loadSync().ready, isNull);
      expect(Directory('${root.path}/apps').listSync(), isEmpty);
    });

    test('a file larger than listed is refused', () async {
      host.listOverride = host.listJson(size: 1000);
      final s = service();
      await s.check();
      expect(await s.download(), isA<UpdateFailed>());
      expect(store.loadSync().ready, isNull);
    });

    test('a later check reports a finished download as ready', () async {
      final s = service();
      await s.check();
      await s.download();
      expect(await service().check(), isA<UpdateReady>());
    });
  });

  group('a problem never leaves an update stuck', () {
    late String data;

    setUp(() {
      data = '${root.path}/log';
      startTestLog(data);
    });

    const package = 'Canvelis-x86_64.AppImage';
    Matcher failedWith(UpdateProblem problem) =>
        isA<UpdateFailed>().having((failed) => failed.problem, 'problem', problem);

    test('a refused secure connection on either request of a check is a connection problem', () async {
      for (final broken in [
        {'latest.json', 'latest.json.minisig'},
        {'latest.json'},
        {'latest.json.minisig'},
      ]) {
        host.brokenTls = broken;
        final s = service();
        expect(await s.check(), failedWith(UpdateProblem.offline), reason: '$broken');
        expect(s.status.value, failedWith(UpdateProblem.offline), reason: '$broken');
        final before = host.requests;
        expect(await s.check(), failedWith(UpdateProblem.offline), reason: '$broken');
        expect(broken.length == 2 || host.requests > before, isTrue, reason: 'a second try asks again');
      }
      expect(await logged(data), isEmpty);
    });

    test('a refused secure connection during a download is a connection problem', () async {
      host.brokenTls = {package};
      final s = service();
      await s.check();
      expect(await s.download(), failedWith(UpdateProblem.offline));
      expect(s.status.value, failedWith(UpdateProblem.offline));
      expect(await s.check(), isA<UpdateAvailable>(), reason: 'another try is allowed');
      expect(await logged(data), isEmpty);
    });

    test('a download whose host never answers gives up', () async {
      host.hangFile = true;
      final s = service();
      await s.check();
      expect(await s.download().timeout(const Duration(seconds: 6)), failedWith(UpdateProblem.offline));
      host.hangFile = false;
      expect(await s.download(), isA<UpdateReady>());
      expect(await logged(data), isEmpty);
    });

    test('an unexpected error ends the check or the download, is logged, and allows another try', () async {
      var broken = true;
      final s = service(
        verifySignature: (_, _) => broken ? throw StateError('private') : true,
        verifyFile: (_, _, _) async => broken ? throw ArgumentError('private') : true,
      );
      expect(await s.check(), failedWith(UpdateProblem.unavailable));
      expect(s.status.value, failedWith(UpdateProblem.unavailable));
      broken = false;
      expect(await s.check(), isA<UpdateAvailable>());
      broken = true;
      expect(await s.download(), failedWith(UpdateProblem.unavailable));
      expect(s.status.value, failedWith(UpdateProblem.unavailable));
      broken = false;
      expect(await s.download(), isA<UpdateReady>());
      expect(await logged(data),
          ['Checking for updates failed: StateError', 'Downloading an update failed: ArgumentError']);
    });

    test('a check still answers when its date cannot be saved', () async {
      Directory('${store.folder}/state.json.tmp').createSync(recursive: true);
      final s = service();
      expect(await s.check(), isA<UpdateAvailable>());
      expect(s.status.value, isA<UpdateAvailable>());
    });

    test('a download that cannot be recorded is not called ready', () async {
      final s = service();
      await s.check();
      Directory('${store.folder}/state.json.tmp').createSync();
      expect(await s.download(), failedWith(UpdateProblem.unavailable));
      Directory('${store.folder}/state.json.tmp').deleteSync();
      expect(await s.download(), isA<UpdateReady>());
    });

    test('a folder that turns read-only after half a download ends it', () async {
      final apps = '${root.path}/apps';
      final s = service();
      await s.check();
      Directory(apps).createSync();
      File('$apps/$package.download.part').writeAsBytesSync(host.payload.sublist(0, 1000));
      Process.runSync('chmod', ['500', apps]);
      addTearDown(() => Process.runSync('chmod', ['700', apps]));
      expect(await s.download(), failedWith(UpdateProblem.unavailable));
      expect(s.status.value, failedWith(UpdateProblem.unavailable));
      Process.runSync('chmod', ['700', apps]);
      expect(await s.download(), isA<UpdateReady>());
    });
  });

  group('the failure log', () {
    late String data;

    setUp(() {
      data = '${root.path}/Jane Doe';
      startTestLog(data);
    });

    Future<UpdateProblem?> download() async {
      final s = service();
      expect(await s.check(), isA<UpdateAvailable>());
      final result = await s.download();
      return result is UpdateFailed ? result.problem : null;
    }

    void expectPrivate() {
      final log = File('$data/failures.log').readAsStringSync();
      for (final word in ['Jane', '127.0.0.1', '://', 'AppImage', '0.3.0', root.path]) {
        expect(log, isNot(contains(word)));
      }
    }

    test('has a bad signature and a list that breaks the rules', () async {
      host.signatureValid = false;
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.unverified);
      host
        ..signatureValid = true
        ..listOverride = host.listJson(sha: 'nothex');
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.unverified);
      expect(await logged(data),
          ['Verifying the signature of the update list failed', 'Reading the update list failed']);
      expectPrivate();
    });

    test('has a bad checksum', () async {
      host.listOverride = host.listJson(sha: 'b' * 64);
      expect(await download(), UpdateProblem.unverified);
      expect(await logged(data), ['Verifying a downloaded update failed']);
      expectPrivate();
    });

    test('has a download that breaks off, is refused or cannot be written', () async {
      host.cutFile = true;
      expect(await download(), UpdateProblem.unavailable);
      host
        ..cutFile = false
        ..fileStatus = 503;
      Directory('${root.path}/apps').deleteSync(recursive: true);
      expect(await download(), UpdateProblem.unavailable);
      host.fileStatus = 200;
      Process.runSync('chmod', ['500', '${root.path}/apps']);
      addTearDown(() => Process.runSync('chmod', ['700', '${root.path}/apps']));
      expect(await download(), UpdateProblem.unavailable);
      Process.runSync('chmod', ['700', '${root.path}/apps']);
      expect(await logged(data), [
        'Downloading an update failed: HttpException',
        'Downloading an update failed: 503',
        'Downloading an update failed: PathAccessException 13',
      ]);
      expectPrivate();
    });

    test('has nothing about being offline or a server that is not there', () async {
      final s = service();
      expect(await s.check(), isA<UpdateAvailable>());
      await host.close();
      expect((await s.download() as UpdateFailed).problem, UpdateProblem.offline);
      expect((await s.check() as UpdateFailed).problem, UpdateProblem.offline);
      host = await _Host.start();
      host.listStatus = 404;
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.unavailable);
      host
        ..listStatus = 200
        ..hang = true;
      expect((await service().check() as UpdateFailed).problem, UpdateProblem.offline);
      expect(await logged(data), isEmpty);
    });
  });
}
