import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/service.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/map_loopback.dart';
import '../../support/pump.dart';
import '../../support/text_boxes.dart';

void main() {
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  final draft = find.byKey(const ValueKey('assistant-draft'));
  final send = find.byTooltip('Send');

  testWidgets('More exposes the map menu above an open assistant on a tall phone', (tester) async {
    await openCanvas(
      tester,
      size: const Size(375, 900),
      settings: const DeviceSettings(
        aiService: AiService.openAI,
        aiModel: 'gpt-4.1-mini',
        penPopupShown: true,
        seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
      ),
    );
    await tester.tap(find.byTooltip('Assistant'));
    await frames(tester);
    expect(draft, findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pumpAndSettle();
    final row = find.text('Add mind map');
    expect(row.hitTestable(), findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    final choice = find.byKey(const ValueKey('map-ask'));
    await tester.ensureVisible(choice);
    await tester.pumpAndSettle();
    expect(choice.hitTestable(), findsOneWidget);
    await tester.tap(choice);
    await settle(tester);
    expect(find.text('New mind map'), findsOneWidget);
    expect(draft, findsOneWidget);
    expect(core.listEmbeds(), isEmpty);
  });

  testWidgets('Cancel on a map preview keeps the branch targeted for a retry', (tester) async {
    final requests = <Map>[];
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.method == 'GET') {
          request.response.statusCode = 404;
          await request.response.close();
          return;
        }
        requests.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
        final response = request.response..persistentConnection = false;
        response.write(jsonEncode({
          'choices': [
            {
              'index': 0,
              'finish_reason': 'tool_calls',
              'message': {
                'role': 'assistant',
                'content': null,
                'tool_calls': [
                  {
                    'type': 'function',
                    'id': 'one',
                    'function': {
                      'name': 'propose_map',
                      'arguments': '{"changes":[{"action":"root","target":0,"heading":"Heart"}]}',
                    },
                  },
                ],
              },
            },
          ],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
        }));
        await response.close();
      });
      return server;
    }))!;
    final previous = HttpOverrides.current;
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
    });
    HttpOverrides.global = MapLoopback(server.port);
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => 'local-key',
    );
    await openCanvas(
      tester,
      size: const Size(820, 900),
      settings: const DeviceSettings(
        aiService: AiService.openAI,
        aiModel: 'gpt-4.1-mini',
        penPopupShown: true,
        seenHints: {'penMenuHint', 'pinchExit'},
      ),
    );
    await tester.tap(find.byTooltip('Assistant'));
    await frames(tester);
    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await tester.pump();
    await tester.tap(find.text('Add mind map'));
    await tester.pump();
    final choice = find.byKey(const ValueKey('map-ask'));
    await tester.ensureVisible(choice);
    await tester.pump();
    await tester.tap(choice);
    await settle(tester);
    expect(find.text('New mind map'), findsOneWidget);
    expect(core.listEmbeds(), isEmpty);
    await tester.enterText(draft, 'Draft a map about blood flow');
    await tester.pump();
    await tester.tap(send);
    await pumpUntilFound(tester, find.text('Review map changes'));
    expect(core.listEmbeds(), isEmpty);
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    expect(find.text('Review map changes'), findsNothing);
    expect(find.text('New mind map'), findsOneWidget);
    expect(find.byTooltip('Cancel map request'), findsOneWidget);
    await tester.enterText(draft, 'Second try');
    await tester.pump();
    await tester.tap(send);
    await pumpUntilFound(tester, find.text('Review map changes'));
    expect(requests, hasLength(2));
    await tester.tap(find.text('Cancel'));
    await settle(tester);
    await tester.tap(find.byTooltip('Cancel map request'));
    await settle(tester);
    expect(find.text('New mind map'), findsNothing);
    expect(find.text('Assistant'), findsOneWidget);
    expect(core.listEmbeds(), isEmpty);
  });
}
