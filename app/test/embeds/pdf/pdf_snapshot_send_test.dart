import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/ai/service.dart';
import 'package:canvelis/embeds/pdf_pages_view.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show MethodChannel;
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';

class _Local extends HttpOverrides {
  _Local(this.port);

  final int port;

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      _Client(super.createHttpClient(context)..findProxy = (_) => 'DIRECT', port);
}

class _Client implements HttpClient {
  _Client(this.client, this.port);

  final HttpClient client;
  final int port;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      client.openUrl(method, Uri.http('127.0.0.1:$port', url.path));

  @override
  void close({bool force = false}) => client.close(force: force);

  @override
  set userAgent(String? value) => client.userAgent = value;

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('${invocation.memberName}');
}

Future<List<int>> _pixels(Uint8List data) async {
  final codec = await ui.instantiateImageCodec(data);
  try {
    final image = (await codec.getNextFrame()).image;
    try {
      final pixels = (await image.toByteData(format: ui.ImageByteFormat.rawRgba))!;
      return [image.width, image.height, ...Uint8List.sublistView(pixels)];
    } finally {
      image.dispose();
    }
  } finally {
    codec.dispose();
  }
}

void main() {
  setUpPdfWindows();

  testWidgets('remove stale text, send only reviewed large PDF pixels and revoke before reply', (tester) async {
    final bodies = <Map>[];
    final release = Completer<void>();
    final server = (await tester.runAsync(() async {
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      local.listen((request) async {
        try {
          bodies.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
          await release.future;
          request.response.write(
            '{"choices":[{"index":0,"finish_reason":"stop","message":{"role":"assistant","content":"Late answer"}}],'
            '"usage":{"prompt_tokens":10,"completion_tokens":5,"total_tokens":15}}',
          );
          await request.response.close();
        } on SocketException {
          return;
        }
      });
      return local;
    }))!;
    final previous = HttpOverrides.current;
    HttpOverrides.global = _Local(server.port);
    addTearDown(() async {
      HttpOverrides.global = previous;
      if (!release.isCompleted) release.complete();
      await server.close(force: true);
    });
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        reads++;
        return 'local-key';
      },
    );
    final raw = file().readAsStringSync(encoding: latin1);
    file('large').writeAsStringSync(raw.replaceFirst('startxref', '%${' ' * 524288}\nstartxref'), encoding: latin1);
    for (final (index, name) in ['reading', 'large'].indexed) {
      core.addPdf(
        name: name,
        original: false,
        link: '$name.pdf',
        pages: const [(0, 1)],
        rect: [20.0 + index * 360, 180, 325, 475],
      );
    }
    await open(
      tester,
      plain: true,
      size: const Size(1280, 800),
      settings: DeviceSettings(canvasFolder: folder.path, aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
    );
    Future<void> tap(Finder target) async {
      await tester.tap(target.hitTestable());
      await wait(tester);
    }

    await tap(find.byTooltip('Assistant'));
    final draft = find.byKey(const ValueKey('assistant-draft'));
    await tester.enterText(draft, 'Compare');
    await tap(find.byTooltip('Pick from canvas'));
    final pages = tester.widgetList<PdfPagesView>(find.byType(PdfPagesView)).map((view) {
      final reader = view.reading;
      final box = reader.viewKey.currentContext!.findRenderObject()! as RenderBox;
      final page = pdfPageRect(reader.scroll!.visible.first, reader.pixelRatio);
      return box.localToGlobal(page.topLeft) & page.size;
    }).toList()..sort((a, b) => a.left.compareTo(b.left));
    Future<void> drag(Rect page, int top, int bottom) async {
      Offset at(int x, int y) => page.topLeft + Offset(x * page.width / 440, y * page.height / 600);
      final gesture = await tester.startGesture(at(38, top), kind: ui.PointerDeviceKind.mouse);
      await gesture.moveTo(at(212, bottom));
      await gesture.up();
      await wait(tester);
    }

    await tap(find.text('PDF text'));
    await drag(pages.first, 55, 55);
    await tap(find.text('Add excerpt'));
    await tap(find.text('Crop'));
    await drag(pages.last, 43, 65);
    final preview = tester.widget<Image>(find.byKey(const ValueKey('pdf-snapshot')));
    final reviewed = (preview.image as MemoryImage).bytes;
    file('large').deleteSync();
    await tap(find.text('Add snapshot'));
    await tap(find.text('Done'));
    expect(find.byType(InputChip), findsNWidgets(2));
    file().writeAsStringSync(raw.replaceFirst('Page 1 of', 'Page 9 of'), encoding: latin1);
    final before = reads;
    await tap(find.byTooltip('Send'));
    expect(reads, before);
    expect(find.textContaining('Remove or reselect the linked PDF text'), findsWidgets);
    expect(bodies, isEmpty);
    expect(find.byType(InputChip), findsNWidgets(2));
    await tap(find.byTooltip('Inspect context'));
    await tap(find.text('Remove').last);
    const label = 'large.pdf · p. 1 · snapshot';
    expect(find.text(label), findsOneWidget);
    await tap(find.byTooltip('Retry'));
    await pumpWork(tester, () => bodies.isNotEmpty);
    final parts = bodies.single['messages'].last['content'] as List;
    expect(parts, hasLength(3));
    expect(parts[1]['text'], label);
    expect(jsonEncode(bodies), isNot(contains('reading.pdf')));
    final uri = Uri.parse(parts.last['image_url']['url']);
    final sent = uri.data!.contentAsBytes();
    await tester.runAsync(() async {
      expect(await _pixels(sent), orderedEquals(await _pixels(reviewed)));
    });
    await tap(find.byType(InputChip));
    await tap(find.text('Remove'));
    expect(find.byType(InputChip), findsNothing);
    release.complete();
    await wait(tester);
    expect(find.textContaining('Late answer', findRichText: true), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'Compare');
    expect(bodies, hasLength(1));
    await close(tester);
  });
}
