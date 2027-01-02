import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/service.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/openrouter_reply.dart';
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

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('ordinary chat corrects a malformed map and offers one native approval at $width', (tester) async {
      final bodies = <Map>[];
      var additions = 0;
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final response = request.response..persistentConnection = false;
          if (request.method == 'GET') {
            response.write(jsonEncode({'data': [
              {'id': openRouterModel, 'supported_parameters': ['tools']},
            ]}));
          } else {
            final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
            bodies.add(body);
            if (body['stream'] == true) {
              response.write(openRouterStream('An explanation'));
            } else if (!body.containsKey('tools')) {
              response.write(jsonEncode({
                'choices': [
                  {'index': 0, 'finish_reason': 'stop', 'message': {'role': 'assistant', 'content': 'Private summary'}},
                ],
                'usage': {'prompt_tokens': 40, 'completion_tokens': 10, 'total_tokens': 50},
              }));
            } else if (jsonDecode(body['messages'].last['content'])['branch'] != null) {
              additions++;
              final heading = switch (jsonDecode(body['messages'].last['content'])['question']) {
                'Add "Code" under "Tickets"' => 'Code',
                'Add "Rename" under "Tickets"' => 'Rename',
                _ => 'Pass',
              };
              response.write(openRouterMap([
                {'action': 'add', 'target': mapAlias(body), 'heading': heading},
                if (additions == 1) {'action': 'add', 'target': -1, 'heading': 'Unrequested'},
              ], id: 'add$additions'));
            } else if (jsonEncode(body).contains('Spain') || jsonEncode(body).contains('from this branch')) {
              response.write(openRouterMap([
                {'action': 'root', 'target': 0, 'heading': 'Spain'},
              ]));
            } else {
              response.write(openRouterMap([
                {'action': 'root', 'target': 0, 'heading': 'Journey'},
                {'action': 'add', 'target': bodies.length == 1 ? -2 : -1, 'heading': 'Tickets'},
              ], id: 'step${bodies.length}'));
            }
          }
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
        size: Size(width, 900),
        settings: const DeviceSettings(
          aiService: AiService.openRouter,
          aiModel: openRouterModel,
          penPopupShown: true,
          seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
      );
      await tester.tap(find.byTooltip('Assistant'));
      await frames(tester);
      Future<void> ask(String text) async {
        await tester.enterText(draft, text);
        await tester.pump();
        await tester.tap(send);
      }
      await ask('Create a mind map with two nodes as a test');
      await pumpUntilFound(tester, find.byType(NativeMapPreview));
      expect(bodies, hasLength(2));
      expect(bodies.last['max_tokens'], 4096 - 120);
      expect(jsonEncode(bodies.last), isNot(contains('Tickets')));
      expect(core.listEmbeds(), isEmpty);
      expect(tester.widget<NativeMapPreview>(find.byType(NativeMapPreview)).preview.topics, hasLength(2));
      await tester.ensureVisible(find.text('Apply'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply'));
      await settle(tester);
      expect(core.listEmbeds(), hasLength(1));
      await ask('Create a new Visual for neural networks');
      await pumpUntilFound(tester, find.text('An explanation'));
      expect(bodies.last.containsKey('tools'), isFalse);
      expect(jsonEncode(bodies.last), isNot(contains('Journey')));
      expect(core.listEmbeds(), hasLength(1));
      if (width == 1280) {
        Future<Map> next(String question) async {
          final count = bodies.length;
          if (find.byTooltip('Retry').evaluate().isEmpty) {
            await ask(question);
          } else {
            await tester.enterText(draft, question);
            await tester.pump();
            await tester.tap(find.byTooltip('Retry'));
          }
          await pumpUntil(tester, () => bodies.length > count && find.byTooltip('Stop').evaluate().isEmpty);
          return bodies.last;
        }

        final read = await next('Summarize this selected branch');
        expect(jsonEncode(read), contains('Tickets'));
        expect(read.containsKey('tools'), isFalse);
        for (final text in [
          'What does the map function do in Dart?',
          'How do I add a node to the map?',
          'What is a mind map? Do not read this branch.',
          'What does my current branch mean in Git?',
          'Add a child process in Linux',
        ]) {
          final plain = await next(text);
          expect(plain['stream'], isTrue);
          expect(jsonEncode(plain), contains('An explanation'));
          expect(jsonEncode(plain), isNot(contains('Private summary')));
          expect(jsonEncode(plain), isNot(contains('Tickets')));
          expect(jsonEncode(plain), isNot(contains('Journey')));
          expect(plain.containsKey('tools'), isFalse);
        }
        await next('Explain photosynthesis');
        for (final ambiguous in [
          'Explain this topic',
          'Turn this topic into a mind map',
          'Create a map from this node with two children',
          'Add two children named "Pass" under "Tickets"',
        ]) {
          final count = bodies.length;
          await tester.enterText(draft, ambiguous);
          await tester.pump();
          await tester.tap(send.evaluate().isEmpty ? find.byTooltip('Retry') : send);
          await settle(tester);
          expect(find.byTooltip('Retry'), findsOneWidget);
          expect(bodies, hasLength(count));
        }
        final before = core.debugSessionStats().undoLen;
        final add = await next('Add "Pass" under "Tickets"');
        expect(additions, 2);
        expect(jsonDecode(add['messages'].last['content'])['branch'].single[2], 'Tickets');
        expect(jsonEncode(add), isNot(contains('Journey')));
        expect(jsonEncode(add), isNot(contains('Unrequested')));
        expect(core.debugSessionStats().undoLen, before);
        await tester.ensureVisible(find.text('Apply'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Apply'));
        await settle(tester);
        expect(core.debugSessionStats().undoLen, before + BigInt.one);
        final applied = await next('Summarize this map');
        final rows = jsonDecode(applied['messages'].last['content'])['branch'] as List;
        expect(rows.map((row) => row[2]), ['Journey', 'Tickets', 'Pass']);
        expect(rows.last[1], rows[1][0]);
        for (final name in ['Code', 'Rename']) {
          final quoted = await next('Add "$name" under "Tickets"');
          expect(quoted.containsKey('tools'), isTrue);
          expect(jsonDecode(quoted['messages'].last['content'])['branch'].single[2], 'Tickets');
          final proposed = tester.widget<NativeMapPreview>(find.byType(NativeMapPreview)).preview;
          expect(proposed.topics.map((topic) => topic.heading), contains(name));
          await tester.ensureVisible(find.text('Cancel'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Cancel'));
          await settle(tester);
          expect(core.debugSessionStats().undoLen, before + BigInt.one);
        }
        final copy = await next('Add a new mind map from this branch');
        final prompt = jsonDecode(copy['messages'].last['content']);
        expect(prompt['branch'], isNull);
        expect(prompt['source'].last[2], 'Pass');
        await tester.ensureVisible(find.text('Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cancel'));
        await settle(tester);
        final separate = await next('Create a map of Spain without using this branch.');
        final data = jsonDecode(separate['messages'].last['content']) as Map;
        expect(data['branch'], isNull);
        expect(data.containsKey('source'), isFalse);
        expect(jsonEncode(separate), isNot(contains('Tickets')));
        expect(find.text('Review map changes'), findsOneWidget);
        await tester.ensureVisible(find.text('Cancel'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Cancel'));
        await settle(tester);
        final fresh = await next('Create a map of the tree of life');
        expect(fresh.containsKey('tools'), isTrue);
        expect(jsonEncode(fresh), isNot(contains('Tickets')));
        expect(jsonEncode(fresh), isNot(contains('Journey')));
        expect(core.listEmbeds(), hasLength(1));
      }
      expect(tester.takeException(), isNull);
    });
  }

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
