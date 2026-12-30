import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store_io.dart' as platform;
import 'package:canvelis/feedback/feedback_client.dart';
import 'package:canvelis/performance.dart';
import 'package:canvelis/screens/message_us.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pictures.dart';
import '../support/pump.dart';

class _LocalHttp extends HttpOverrides {}

final class _BlockedPublication implements File {
  _BlockedPublication(this.file);

  final File file;

  @override
  Future<RandomAccessFile> open({FileMode mode = FileMode.read}) => file.open(mode: mode);

  @override
  Future<File> rename(String newPath) async => throw FileSystemException('Permission denied', newPath);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

Future<void> _tap(WidgetTester tester, Finder target) async {
  await tester.pump(const Duration(milliseconds: 300));
  await tester.ensureVisible(target);
  await tester.pump();
  await tester.tap(target);
  await tester.pump();
}

void main() {
  late Directory data;

  setUp(() {
    data = Directory.systemTemp.createTempSync('message-us-');
    platform.useAppDirectories(data: data.path, cache: null);
  });

  tearDown(() {
    platform.useAppDirectories(data: null, cache: null);
    data.deleteSync(recursive: true);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('Message us opens from Settings and validates input at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      addTearDown(tester.view.reset);
      await tester.pumpWidget(MaterialApp(
        theme: width == 820 ? CanvelisTheme.dark() : CanvelisTheme.light(),
        home: Builder(builder: (context) => Scaffold(body: TextButton(
          onPressed: () => showSettingsSheet(
            context: context,
            initialSettings: const DeviceSettings(),
            viewportWidth: width,
            onSettingsChanged: (next) async => next,
            onPickFolder: () async => null,
          ),
          child: const Text('Open'),
        ))),
      ));
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(tester.getTopLeft(find.text('Message us')).dy, lessThan(tester.getTopLeft(find.text('About')).dy));
      await _tap(tester, find.text('Message us'));
      await pumpUntilFound(tester, find.text('Bug report'));
      expect(find.byTooltip('Back'), width == 375 ? findsOneWidget : findsNothing);
      expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
      expect(find.text('Nothing is sent until you tap Send.'), findsOneWidget);
      expect(tester.getSemantics(find.byType(EditableText).first).label, contains('Message'));
      expect(tester.getSemantics(find.byType(EditableText).last).label, contains('Reply email (optional)'));
      await tester.ensureVisible(find.byType(Checkbox));
      await tester.pump();
      expect(tester.getSemantics(find.byType(Checkbox)).label, contains('Include failure log'));
      await _tap(tester, find.text('Send'));
      expect(find.text('Write a message of up to 10,000 characters.'), findsOneWidget);
      await tester.enterText(find.byType(TextField).first, 'Ink');
      await tester.enterText(find.byType(TextField).last, 'missing-domain@');
      await _tap(tester, find.text('Send'));
      expect(find.text('Enter a valid reply email or leave it blank.'), findsOneWidget);
      expect(data.listSync(), isEmpty);
      if (width == 375 && const String.fromEnvironment('CANVELIS_FEEDBACK_URL').isEmpty) {
        final obstruction = File('${data.path}/feedback-drafts')..createSync();
        await tester.enterText(find.byType(TextField).last, '');
        await _tap(tester, find.text('Send'));
        await pumpUntilFound(tester, find.textContaining('Couldn’t save this message'));
        await _tap(tester, find.byTooltip('Back'));
        await _tap(tester, find.text('Message us'));
        await pumpUntilFound(tester, find.text('Retry'));
        expect(find.text('Ink'), findsOneWidget);
        obstruction.deleteSync();
        await _tap(tester, find.text('Retry'));
        await pumpUntilFound(tester, find.text('Message not sent. No local receiver is configured in this build.'));
        await _tap(tester, find.byTooltip('Back'));
        await _tap(tester, find.text('Message us'));
        await pumpUntilFound(tester, find.text('Retry'));
        expect(find.text('Ink'), findsOneWidget);
        expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('only Send delivers the preview, then an edited retry replaces the restored draft', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 800);
    addTearDown(tester.view.reset);
    final previous = HttpOverrides.current;
    HttpOverrides.global = _LocalHttp();
    addTearDown(() => HttpOverrides.global = previous);
    final reports = <Map<String, dynamic>>[];
    final release = Completer<void>();
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        reports.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map<String, dynamic>);
        if (reports.length == 1) await release.future;
        request.response.statusCode = reports.length == 1 ? 503 : 201;
        request.response.write('{"ok":true}');
        await request.response.close();
      });
      return server;
    }))!;
    addTearDown(() => server.close(force: true));
    final endpoint = Uri.parse('http://127.0.0.1:${server.port}/feedback');
    final summary = InkMeter().summary(60, InkRenderer.cpuReadback);
    final preview = '2026-01-02T03:04:05Z development linux [redacted-v2]\nSaving failed\n'
        'Live 2026-01-02T03:04:04.000Z\n${summary.description}\n\n';
    final log = File('${data.path}/failures.log')..writeAsStringSync('old entry\nprivate.canvas\n\n$preview');
    final image = File('${data.path}/image.png')..writeAsStringSync('invalid');
    var picks = 0;

    Future<void> open() async {
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: Scaffold(body: SingleChildScrollView(child: MessageUs(
          client: FeedbackClient(endpoint: endpoint),
          pickImagePath: () async {
            picks++;
            return image.path;
          },
        ))),
      ));
      await pumpUntilFound(tester, find.text('Bug report'));
    }

    await open();
    await _tap(tester, find.text('Feature request'));
    await tester.enterText(find.byType(TextField).first, 'Pens');
    await tester.enterText(find.byType(TextField).last, 'reply@example.test');
    await _tap(tester, find.byTooltip('Add image'));
    await pumpUntilFound(tester, find.text('Choose a PNG or JPEG image.'));
    image.writeAsBytesSync((await tester.runAsync(() => pngOf(1000, 1, (_) {})))!);
    for (var count = 1; count <= 4; count++) {
      await _tap(tester, find.byTooltip('Add image'));
      await pumpUntilFound(tester, find.text('Images ($count of 4)'));
    }
    final thumbnail = find.descendant(of: find.byType(Image).first, matching: find.byType(RawImage));
    await pumpUntil(tester, () => tester.widget<RawImage>(thumbnail).image != null);
    final decoded = tester.widget<RawImage>(thumbnail).image!;
    expect((decoded.width, decoded.height), (240, 1));
    await _tap(tester, find.byTooltip('Add image'));
    expect(find.text('Attach up to four images.'), findsOneWidget);
    expect(picks, 5);
    await _tap(tester, find.byTooltip('Remove image 2'));
    expect(find.text('Images (3 of 4)'), findsOneWidget);
    await _tap(tester, find.text('Preview'));
    await pumpUntilFound(tester, find.text(preview));
    await _tap(tester, find.text('Close'));
    await tester.pumpAndSettle();
    log.writeAsStringSync('');
    await _tap(tester, find.byType(Checkbox));
    expect(reports, isEmpty);
    await _tap(tester, find.text('Send'));
    await pumpUntil(tester, () => reports.isNotEmpty);
    await tester.pumpWidget(const SizedBox());
    await open();
    expect(find.text('Pens'), findsOneWidget);
    expect(find.byType(LinearProgressIndicator), findsOneWidget);
    expect(find.text('Sending…'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField).first).enabled, isFalse);
    release.complete();
    await pumpUntilFound(tester, find.text('Message not sent. Check the local receiver and try again.'));
    expect(find.text('Retry'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(reports.single['type'], 'feature');
    expect(reports.single['log'], preview);
    expect(reports.single['images'], hasLength(3));
    await tester.pumpWidget(const SizedBox());
    await open();
    expect(find.text('Pens'), findsOneWidget);
    expect(find.text('reply@example.test'), findsOneWidget);
    expect(find.text('Images (3 of 4)'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isTrue);
    await _tap(tester, find.byType(Checkbox));
    await tester.enterText(find.byType(TextField).first, 'More pens');
    final directory = '${data.path}/feedback-drafts';
    final moved = Directory(directory).renameSync('${data.path}/previous');
    final obstruction = File(directory)..createSync();
    await _tap(tester, find.text('Retry'));
    await pumpUntilFound(tester, find.textContaining('Couldn’t save this message'));
    expect(reports, hasLength(1));
    obstruction.deleteSync();
    moved.renameSync(directory);
    await tester.pumpWidget(const SizedBox());
    await open();
    expect(find.text('More pens'), findsOneWidget);
    expect(find.text('Images (3 of 4)'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
    await tester.enterText(find.byType(TextField).first, 'More pens please');
    final retry = tester.widget<FilledButton>(find.bySubtype<FilledButton>()).onPressed!;
    final outer = Zone.current;
    IOOverrides.runZoned(retry, createFile: (path) {
      final file = outer.run(() => File(path));
      return path.startsWith('$directory/edit-') && path.endsWith('/draft') ? _BlockedPublication(file) : file;
    });
    await tester.pump();
    await pumpUntilFound(tester, find.textContaining('Couldn’t save this message'));
    expect(reports, hasLength(1));
    final staging = Directory(directory).listSync().whereType<Directory>().single;
    expect(File('${staging.path}/previous').existsSync(), isTrue);
    expect(File('${staging.path}/draft').existsSync(), isTrue);
    const other = '{"type":"bug","message":"Unrelated","images":[]}';
    final unrelated = File('$directory/z.json')..writeAsStringSync(other);
    await tester.pumpWidget(const SizedBox());
    await open();
    expect(find.text('More pens please'), findsOneWidget);
    expect(find.text('Images (3 of 4)'), findsOneWidget);
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
    await tester.enterText(find.byType(TextField).first, 'More pens please!');
    await _tap(tester, find.text('Retry'));
    await pumpUntilFound(tester, find.text('Message sent to the local receiver.'));
    expect(reports, hasLength(2));
    expect(reports.last, {
      'type': 'feature',
      'message': 'More pens please!',
      'email': 'reply@example.test',
      'images': reports.first['images'],
    });
    expect(tester.widget<Checkbox>(find.byType(Checkbox)).value, isFalse);
    expect(find.text('Images (0 of 4)'), findsOneWidget);
    expect(unrelated.readAsStringSync(), other);
    expect(Directory(directory).listSync().map((entry) => entry.path), [unrelated.path]);
    unrelated.deleteSync();
    expect(await tester.runAsync(() => FeedbackClient(endpoint: endpoint).loadDraft()), isNull);
    await _tap(tester, find.text('Bug report'));
    await tester.enterText(find.byType(TextField).first, 'Missing ink');
    await _tap(tester, find.text('Send'));
    await pumpUntilFound(tester, find.text('Message sent to the local receiver.'));
    expect(reports.last, {'type': 'bug', 'message': 'Missing ink', 'images': []});
  });
}
