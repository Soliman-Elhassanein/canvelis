import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/failure_log.dart';
import 'package:canvelis/canvas/adapters/local_store_io.dart' as platform;
import 'package:canvelis/feedback/feedback_client.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/failure_log.dart';

const _reviewedLog = '2026-01-01T00:00:00Z development linux [redacted-v2]\nUncaught error: StateError\n\n';

Future<Uint8List> _noise(int side) async {
  final random = Random(17);
  final pixels = Uint8List(side * side * 4);
  for (var i = 0; i < pixels.length; i++) {
    pixels[i] = i % 4 == 3 ? 255 : random.nextInt(256);
  }
  final buffer = await ui.ImmutableBuffer.fromUint8List(pixels);
  final descriptor = ui.ImageDescriptor.raw(buffer, width: side, height: side, pixelFormat: ui.PixelFormat.rgba8888);
  final codec = await descriptor.instantiateCodec();
  final image = (await codec.getNextFrame()).image;
  final bytes = await image.toByteData(format: ui.ImageByteFormat.png);
  image.dispose();
  codec.dispose();
  descriptor.dispose();
  buffer.dispose();
  return bytes!.buffer.asUint8List();
}

Future<bool> _sendB(String folder, Uri url) => Isolate.run(() async {
  platform.useAppDirectories(data: folder, cache: null);
  return FeedbackClient(endpoint: url).send(FeedbackDraft(type: FeedbackType.feature, message: 'B'));
});

Future<int> _unrelatedPid() async {
  final process = await Process.start('cat', const []);
  addTearDown(() async {
    await process.stdin.close();
    await process.exitCode;
  });
  return process.pid;
}

final class _ClaimedFile implements File {
  _ClaimedFile(this.file, this.onClaim);

  final File file;
  final Future<void> Function() onClaim;

  @override
  Future<File> rename(String newPath) async {
    final moved = await file.rename(newPath);
    await onClaim();
    return moved;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  late Directory data;
  late HttpServer server;
  late Uri endpoint;
  late List<Map<String, dynamic>> received;
  late List<String?> keys;
  late FeedbackClient client;
  late int status;
  late String response;
  Future<void> Function()? beforeReply;

  setUp(() async {
    data = await Directory.systemTemp.createTemp('feedback-');
    startTestLog(data.path);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    endpoint = Uri.parse('http://127.0.0.1:${server.port}/feedback');
    client = FeedbackClient(endpoint: endpoint);
    status = 201;
    response = '{"ok":true}';
    received = [];
    keys = [];
    beforeReply = null;
    server.listen((request) async {
      expect(request.method, 'POST');
      expect(request.uri.path, '/feedback');
      expect(request.headers.contentType?.mimeType, 'application/json');
      keys.add(request.headers.value('Idempotency-Key'));
      received.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>);
      await beforeReply?.call();
      request.response.statusCode = status;
      if (status == 307) request.response.headers.set('location', endpoint.toString());
      request.response.write(response);
      await request.response.close();
    });
  });

  tearDown(() async {
    await server.close(force: true);
    await data.delete(recursive: true);
  });

  test('only a manual send includes the exact preview, with an optional reply address', () async {
    logFailure('Saving the canvas failed', StateError('private canvas'));
    final preview = await client.previewLog();
    expect(preview, contains('Saving the canvas failed'));
    expect(preview, isNot(contains('private canvas')));
    logFailure('Later failure');
    expect(received, isEmpty);
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Ink', log: preview,
        email: 'reply@example.test')), isTrue);
    expect(await client.send(FeedbackDraft(type: FeedbackType.feature, message: 'Pens')), isTrue);
    expect(received, [
      {'type': 'bug', 'message': 'Ink', 'log': preview, 'email': 'reply@example.test', 'images': []},
      {'type': 'feature', 'message': 'Pens', 'images': []},
    ]);
  });

  test('encoding rejects unrecognized lines even after a valid header', () async {
    final malformed = _reviewedLog.replaceFirst('Uncaught error', 'Unexpected value');
    await expectLater(client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Test', log: malformed)),
        throwsFormatException);
    expect(received, isEmpty);
    expect(data.listSync(), isEmpty);
  });

  test('legacy stack labels stay out of previews, restored drafts and requests', () async {
    const legacy = '2026-01-02T03:04:05Z development linux\nUncaught error in private.canvas\n'
        '#0  /home/private.canvas (package:canvelis/main.dart:1:2)\n\n';
    await File('${data.path}/failures.log').writeAsString(legacy);
    await File('${data.path}/feedback-draft.json').writeAsString(jsonEncode({
      'type': 'bug', 'message': 'Keep me', 'images': [], 'log': legacy,
    }));
    final restored = (await client.loadDraft())!;
    expect(restored.message, 'Keep me');
    expect(restored.log, isNull);
    expect(await client.previewLog(), isEmpty);
    await expectLater(client.send(FeedbackDraft(type: restored.type, message: restored.message, log: legacy)),
        throwsFormatException);
    expect(received, isEmpty);
    logFailure('Saving the canvas failed', StateError('private.canvas'));
    final preview = await client.previewLog();
    expect(preview, contains('Saving the canvas failed'));
    expect(preview, isNot(contains('private.canvas')));
    expect(await client.send(FeedbackDraft(type: restored.type, message: restored.message, log: preview, retryOf: restored)), isTrue);
    expect(received.single['log'], preview);
  });

  test('an older acknowledgement cannot clear a newer offline draft', () async {
    final offline = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = endpoint.replace(port: offline.port);
    await offline.close();
    final folder = data.path;
    beforeReply = () async {
      final delivered = await _sendB(folder, url);
      expect(delivered, isFalse);
      expect((await client.loadDraft())!.message, 'B');
    };
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'A')), isTrue);
    expect((await client.loadDraft())!.message, 'B');
  });

  test('a delayed failure survives a newer successful report', () async {
    beforeReply = () async {
      beforeReply = null;
      expect(await _sendB(data.path, endpoint), isTrue);
      status = 500;
    };
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'A')), isFalse);
    final restarted = FeedbackClient(endpoint: endpoint);
    final pending = (await restarted.loadDraft())!;
    expect(pending.message, 'A');
    expect(received.map((item) => item['message']), ['A', 'B']);
    status = 201;
    expect(await restarted.send(pending), isTrue);
    expect(await restarted.loadDraft(), isNull);
    expect(received.map((item) => item['message']), ['A', 'B', 'A']);
  });

  test('discarding the loaded draft cannot remove a later offline report', () async {
    status = 500;
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'A')), isFalse);
    final stale = FeedbackClient(endpoint: endpoint);
    expect((await stale.loadDraft())!.message, 'A');
    expect(await _sendB(data.path, endpoint), isFalse);
    await stale.discardDraft();
    expect((await client.loadDraft())!.message, 'B');
    await client.discardDraft();
    expect(await client.loadDraft(), isNull);
    expect(received, hasLength(2));
  });

  test('independent offline reports can each be recovered and explicitly retried', () async {
    status = 500;
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'A')), isFalse);
    expect(await _sendB(data.path, endpoint), isFalse);
    final restarted = FeedbackClient(endpoint: endpoint);
    status = 201;
    final seen = <String>{};
    for (var i = 0; i < 2; i++) {
      final pending = (await restarted.loadDraft())!;
      seen.add(pending.message);
      expect(received, hasLength(2 + i));
      expect(await restarted.send(pending), isTrue);
    }
    expect(seen, {'A', 'B'});
    expect(await restarted.loadDraft(), isNull);
  });

  test('an edited retry replaces its saved report and removes withdrawn log consent', () async {
    status = 500;
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'First', log: _reviewedLog)), isFalse);
    final editor = FeedbackClient(endpoint: endpoint);
    final original = (await editor.loadDraft())!;
    expect(original.log, _reviewedLog);
    status = 201;
    expect(await editor.send(FeedbackDraft(type: original.type, message: 'Edited', retryOf: original)), isTrue);
    expect(received.last, {'type': 'bug', 'message': 'Edited', 'images': []});
    expect(await client.loadDraft(), isNull);
    expect(data.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('a lost acknowledgement reuses the key until the submitted payload changes', () async {
    response = '';
    final first = FeedbackDraft(type: FeedbackType.bug, message: 'Report', log: _reviewedLog);
    expect(await client.send(first), isFalse);
    expect(keys.single, matches(RegExp(r'^[0-9a-f]{32}$')));
    final restarted = FeedbackClient(endpoint: endpoint);
    final retry = (await restarted.loadDraft())!;
    expect(await restarted.send(retry), isFalse);
    expect(keys.last, keys.first);
    response = '{"ok":true}';
    final edit = FeedbackDraft(type: retry.type, message: retry.message, retryOf: retry);
    expect(await restarted.send(edit), isTrue);
    expect(keys.last, isNot(keys.first));
    expect(received.last, {'type': 'bug', 'message': 'Report', 'images': []});
    expect(await restarted.loadDraft(), isNull);
  });

  test('a failed send remains recoverable after temporary directory write denial', () async {
    final folder = Directory('${data.path}/feedback-drafts');
    status = 500;
    beforeReply = () async {
      expect((await Process.run('chmod', ['500', folder.path])).exitCode, 0);
    };
    try {
      expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Offline')), isFalse);
    } finally {
      await Process.run('chmod', ['700', folder.path]);
    }
    beforeReply = null;
    status = 201;
    final restored = (await FeedbackClient(endpoint: endpoint).loadDraft())!;
    expect(restored.message, 'Offline');
    expect(await client.send(restored), isTrue);
    expect(keys.last, keys.first);
    expect(await client.loadDraft(), isNull);
  });

  test('a failed publication releases the edited report in the same process', () async {
    status = 500;
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Old', log: _reviewedLog)), isFalse);
    final original = (await client.loadDraft())!;
    final folder = Directory('${data.path}/feedback-drafts');
    final saved = folder.listSync().whereType<File>().single;
    final edit = FeedbackDraft(type: original.type, message: 'Edited', retryOf: original);
    final outer = Zone.current;
    final claim = _ClaimedFile(saved, () async {
      expect(await FeedbackClient(endpoint: endpoint).loadDraft(), isNull);
      expect((await Process.run('chmod', ['500', folder.path])).exitCode, 0);
    });
    try {
      expect(await IOOverrides.runZoned(() => client.send(edit),
          createFile: (path) => path == saved.path ? claim : outer.run(() => File(path))), isFalse);
    } finally {
      await Process.run('chmod', ['700', folder.path]);
    }
    expect(received, hasLength(1));
    final recovered = (await client.loadDraft())!;
    expect(recovered.message, 'Edited');
    expect(recovered.log, isNull);
    status = 201;
    expect(await client.send(recovered), isTrue);
    expect(received.last.containsKey('log'), isFalse);
    expect(await client.loadDraft(), isNull);
    expect(data.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('an interrupted edit recovers the new message without the withdrawn log', () async {
    final owner = await _unrelatedPid();
    final staging = await Directory('${data.path}/feedback-drafts/edit-$owner-test').create(recursive: true);
    await File('${staging.path}/draft').writeAsString(jsonEncode({
      'version': 2, 'draft': {'type': 'bug', 'message': 'Edited', 'images': []},
    }));
    await File('${staging.path}/previous').writeAsString(jsonEncode({
      'version': 2, 'draft': {'type': 'bug', 'message': 'Old', 'images': [], 'log': 'private'},
    }));
    final recovered = (await client.loadDraft())!;
    expect(recovered.message, 'Edited');
    expect(recovered.log, isNull);
    expect(received, isEmpty);
    expect(await client.send(recovered), isTrue);
    expect(received.single.containsKey('log'), isFalse);
    expect(await client.loadDraft(), isNull);
    expect(data.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('a previous client interrupted after claiming also recovers the staged edit', () async {
    final folder = await Directory('${data.path}/feedback-drafts').create();
    final staging = await Directory('${data.path}/feedback-random').create();
    await File('${staging.path}/draft').writeAsString(jsonEncode({
      'version': 2, 'draft': {'type': 'bug', 'message': 'Edited', 'images': []},
    }));
    final owner = await _unrelatedPid();
    await File('${folder.path}/123-feedback-random.sending-$owner').writeAsString(jsonEncode({
      'version': 2, 'draft': {'type': 'bug', 'message': 'Old', 'images': [], 'log': 'private'},
    }));
    final restored = (await client.loadDraft())!;
    expect(restored.message, 'Edited');
    expect(restored.log, isNull);
    expect(received, isEmpty);
    await client.discardDraft();
    expect(data.listSync(recursive: true).whereType<File>(), isEmpty);
  });

  test('a new report is independent even if its fields match a loaded one', () async {
    status = 500;
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Same')), isFalse);
    final first = (await client.loadDraft())!;
    status = 201;
    expect(await client.send(FeedbackDraft(type: first.type, message: first.message)), isTrue);
    expect(keys.last, isNot(keys.first));
    expect((await client.loadDraft())!.message, first.message);
    expect(await client.send(first), isTrue);
    expect(await client.loadDraft(), isNull);
  });

  test('two clients cannot retry the same saved revision during or after delivery', () async {
    status = 500;
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Once')), isFalse);
    final other = FeedbackClient(endpoint: endpoint);
    final first = (await client.loadDraft())!;
    final second = (await other.loadDraft())!;
    status = 201;
    beforeReply = () async {
      beforeReply = null;
      expect(await other.send(second), isFalse);
      expect(await FeedbackClient(endpoint: endpoint).loadDraft(), isNull);
    };
    expect(await client.send(first), isTrue);
    expect(await other.send(second), isFalse);
    expect(await other.loadDraft(), isNull);
    expect(received, hasLength(2));
  });

  test('an interrupted Linux submission can be recovered without automatic delivery', () async {
    final folder = await Directory('${data.path}/feedback-drafts').create();
    await File('${folder.path}/interrupted.sending-999999999').writeAsString(jsonEncode({
      'type': 'bug', 'message': 'Unconfirmed', 'images': [],
    }));
    final pending = (await client.loadDraft())!;
    expect(pending.message, 'Unconfirmed');
    expect(received, isEmpty);
    expect(await client.send(pending), isTrue);
    expect(await client.loadDraft(), isNull);
  });

  test('package traversal and canvas paths never reach storage, preview or submission', () async {
    const location = 'package:canvelis/../../home/Jane/private.cnvl:1:2';
    const old = '2026-01-02T03:04:05Z development linux [redacted-v2]\nStateError\n#0 ($location)\n\n';
    logFailure('Saving the canvas failed', StateError('private'), StackTrace.fromString(
        '#0  open ($location)\n#1  open (package:canvelis/../../home/Jane/private.dart:1:2)\n'
        '#2  open (package:canvelis/private.cnvl:1:2)\n#3  open (package:canvelis/main.dart:1:2)'));
    await failuresWritten();
    final file = File('${data.path}/failures.log');
    expect(await file.readAsString(), isNot(contains('private')));
    await file.writeAsString(old, mode: FileMode.append);
    final preview = await client.previewLog();
    expect(preview, matches(RegExp(r'#3 \(app:[0-9a-f]{12}:1:2\)')));
    expect(preview, isNot(contains('private')));
    await expectLater(client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Test', log: old)),
        throwsFormatException);
    expect(received, isEmpty);
  });

  test('a read-only directory at acknowledgement cannot leave delivered bytes for retry', () async {
    final pending = Directory('${data.path}/feedback-drafts');
    beforeReply = () async {
      expect((await Process.run('chmod', ['500', pending.path])).exitCode, 0);
    };
    try {
      expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Delivered')), isTrue);
      expect(await client.loadDraft(), isNull);
      expect(pending.listSync().whereType<File>().every((file) => file.lengthSync() == 0), isTrue);
    } finally {
      await failuresWritten();
      await Process.run('chmod', ['700', pending.path]);
    }
  });

  test('a failed draft rename leaves no temporary report', () async {
    final obstruction = await File('${data.path}/feedback-drafts').create();
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Private')), isFalse);
    expect(data.listSync(recursive: true).map((entry) => entry.path), [obstruction.path]);
    expect(received, isEmpty);
  });

  test('the inflated PNG limit includes one filter byte per scanline', () {
    expect(FeedbackImage.fitsRgba(8192, 4096), isFalse);
    expect(FeedbackImage.fitsRgba(8191, 4096), isTrue);
  });

  test('PNG text metadata is stripped before preview and submission', () async {
    final png = await _noise(8);
    final text = ascii.encode('tEXtLocation\x00private place');
    var crc = 0xffffffff;
    for (final byte in text) {
      crc ^= byte;
      for (var i = 0; i < 8; i++) {
        crc = (crc >> 1) ^ (crc.isOdd ? 0xedb88320 : 0);
      }
    }
    final tagged = Uint8List.fromList([
      ...png.take(33),
      0, 0, 0, text.length - 4,
      ...text,
      ...(ByteData(4)..setUint32(0, crc ^ 0xffffffff)).buffer.asUint8List(),
      ...png.skip(33),
    ]);
    final image = await FeedbackImage.fromBytes(tagged);
    expect(latin1.decode(image.png), isNot(contains('private place')));
    expect(() => image.png[0] = 0, throwsUnsupportedError);
    expect(received, isEmpty);
    expect(await client.send(FeedbackDraft(type: FeedbackType.bug, message: 'Image', images: [image])), isTrue);
    expect(received.single['images'], [base64Encode(image.png)]);
  });

  test('an offline report survives restart and is only retried on demand', () async {
    final offline = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final url = endpoint.replace(port: offline.port);
    await offline.close();
    final image = await FeedbackImage.fromBytes(await _noise(8));
    for (final type in FeedbackType.values) {
      final draft = FeedbackDraft(type: type, message: 'Try again', images: List.filled(4, image),
          email: 'reply@example.test', log: _reviewedLog);
      expect(await FeedbackClient(endpoint: url).send(draft), isFalse);
      final restored = (await FeedbackClient(endpoint: endpoint).loadDraft())!;
      expect(restored.type, type);
      expect(restored.message, draft.message);
      expect(restored.email, draft.email);
      expect(restored.log, draft.log);
      expect(restored.images, hasLength(4));
      expect(received, isEmpty);
      expect(await client.send(restored), isTrue);
      expect(received.single['images'], List.filled(4, base64Encode(image.png)));
      expect(await client.loadDraft(), isNull);
      received.clear();
    }
  });

  test('concurrent sends cannot replace a pending draft or duplicate delivery', () async {
    final draft = FeedbackDraft(type: FeedbackType.bug, message: 'Once');
    final sending = client.send(draft);
    expect(await FeedbackClient(endpoint: endpoint).send(draft), isFalse);
    expect(await sending, isTrue);
    expect(received, hasLength(1));
  });

  test('redirects, rate limits and unconfirmed deliveries preserve drafts', () async {
    var draft = FeedbackDraft(type: FeedbackType.bug, message: 'Retry');
    for (final code in [307, 429, 500, 200, 201]) {
      status = code;
      if (code == 201) response = '{"ok":false}';
      expect(await client.send(draft), isFalse);
      draft = (await client.loadDraft())!;
      expect(draft.message, 'Retry');
      expect(received, hasLength(1));
      received.clear();
    }
    await client.discardDraft();
    expect(await client.loadDraft(), isNull);
  });

  test('invalid messages, logs, images and combined request sizes never reach the receiver', () async {
    final image = await FeedbackImage.fromBytes(await _noise(8));
    for (final draft in [
      FeedbackDraft(type: FeedbackType.bug, message: '  \n'),
      FeedbackDraft(type: FeedbackType.bug, message: 'x' * 10001),
      FeedbackDraft(type: FeedbackType.bug, message: 'x', log: 'a' * (1 << 20) + 'é'),
      FeedbackDraft(type: FeedbackType.bug, message: 'x', images: List.filled(5, image)),
      FeedbackDraft(type: FeedbackType.bug, message: 'x', log: '\n' * (1 << 20),
          images: List.filled(4, await FeedbackImage.fromBytes(await _noise(1208)))),
    ]) {
      await expectLater(client.send(draft), throwsFormatException);
    }
    await expectLater(FeedbackImage.fromBytes(Uint8List(8)), throwsFormatException);
    await expectLater(FeedbackImage.fromBytes(await _noise(1400)), throwsFormatException);
    expect(received, isEmpty);
    expect(await client.loadDraft(), isNull);
  });

  test('only numeric loopback endpoints at the feedback route are accepted', () {
    for (final url in ['http://example.test/feedback', 'http://127.0.0.1/other',
        'http://127.0.0.1@remote.test/feedback', 'http://127.0.0.1/feedback?send=1']) {
      expect(() => FeedbackClient(endpoint: Uri.parse(url)), throwsArgumentError);
    }
  });
}
