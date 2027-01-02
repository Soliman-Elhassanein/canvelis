import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/assistant/map_request.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/screens/assistant_chat.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_map_target.dart';
import '../../support/map_loopback.dart';
import '../../support/openrouter_reply.dart';
import '../../support/pump.dart';

void main() {
  final png = File('test/fixtures/embeds/intake/corners.png').readAsBytesSync();

  testWidgets('identity, ambiguity and disabled tools never reach the provider', (tester) async {
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        reads++;
        return null;
      },
    );
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    final canvas = FakeMapTarget('New mind map', MapRequest(null, () => true), (_) => null, (_) => false);
    const settings = DeviceSettings(aiService: AiService.google, aiModel: 'configured-model');
    await chat.send(settings, 'Who are you?', null, () {}, canvas: canvas);
    expect(chat.last?.text, allOf(contains('Canvelis'), contains('configured-model'), contains('Google')));
    await chat.send(settings, 'Add two children', null, () => fail('Keep the draft'), canvas: canvas);
    expect(chat.error, contains('Which topic'));
    await chat.send(settings, 'Create a mind map with two nodes', null, () => fail('Keep the draft'), canvas: canvas);
    expect(chat.error, contains('supports map proposals'));
    expect(chat.preview, isNull);
    expect(reads, 0);
  });

  testWidgets('a map that goes stale during media validation stops before key lookup', (tester) async {
    var reads = 0;
    final lookup = Completer<String?>();
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) {
        reads++;
        return lookup.future;
      },
    );
    var fresh = true;
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    addTearDown(() {
      chat.stop();
      if (!lookup.isCompleted) lookup.complete(null);
    });
    chat.askMap(FakeMapTarget(
      'Branch · Valves',
      MapRequest('[[7,null,"Valves",false]]', () => fresh),
      (changes) => 'Scoped preview',
      (changes) => true,
    ));
    unawaited(chat.send(const DeviceSettings(), 'Add a topic', null, () {},
        attachments: [(label: 'Crop', image: png, text: null)],
        validate: (active, handoff) async {
          fresh = false;
          handoff();
          return true;
        }));
    await tester.pump();
    await tester.pump();
    expect(reads, 0);
    expect(chat.error, contains('branch'));
    expect(chat.target, isNotNull);
    expect(chat.busy, isFalse);
  });

  testWidgets('OpenRouter refuses a map image before key lookup and keeps the branch', (tester) async {
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        reads++;
        return null;
      },
    );
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    chat.askMap(FakeMapTarget('New mind map', MapRequest(null, () => true), (_) => null, (_) => false));
    await chat.send(
      const DeviceSettings(aiService: AiService.openRouter, aiModel: 'deepseek/deepseek-v4.1-flash-1214'),
      'Map this',
      null,
      () => fail('The draft must stay'),
      attachments: [(label: 'Crop', image: png, text: null)],
      validate: (_, _) async => fail('No image may leave'),
    );
    expect(chat.error, contains('Remove the images'));
    expect(chat.target, isNotNull);
    expect(reads, 0);
  });

  testWidgets('an unexplained OpenRouter 404 names both causes and keeps the branch', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => 'local-key',
    );
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        if (request.method == 'GET') {
          request.response.write(jsonEncode({'data': [{'id': openRouterModel, 'supported_parameters': ['tools']}]}));
          await request.response.close();
          return;
        }
        await request.drain<void>();
        final response = request.response..persistentConnection = false;
        response
          ..statusCode = 404
          ..write(jsonEncode({'error': {'code': 404, 'message': 'not_found'}}));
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
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    chat.askMap(FakeMapTarget('New mind map', MapRequest(null, () => true), (_) => null, (_) => false));
    unawaited(chat.send(
      const DeviceSettings(aiService: AiService.openRouter, aiModel: 'deepseek/deepseek-v4.1-flash-1214'),
      'Map this',
      null,
      () => fail('The draft must stay'),
    ));
    await pumpUntil(tester, () => !chat.busy, waitingFor: 'the refusal');
    expect(chat.error, allOf(contains('Check its name'), contains('supports tools')));
    expect(chat.target, isNotNull);
  });

  for (final reason in ['Stop', 'account change', 'branch revocation']) {
    testWidgets('$reason during OpenRouter lookup prevents a branch POST', (tester) async {
      var account = 'local-key';
      var current = true;
      var waiting = false;
      var released = false;
      var posts = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => account,
      );
      final release = Completer<void>();
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          await request.drain<void>();
          if (request.method == 'GET') {
            waiting = true;
            await release.future;
            request.response.write(jsonEncode({'data': [
              {'id': openRouterModel, 'supported_parameters': ['tools']},
            ]}));
          } else {
            posts++;
            request.response.statusCode = 400;
          }
          try {
            await request.response.close();
          } on SocketException {
            return;
          } finally {
            released = true;
          }
        });
        return server;
      }))!;
      final previous = HttpOverrides.current;
      HttpOverrides.global = MapLoopback(server.port);
      addTearDown(() async {
        if (!release.isCompleted) release.complete();
        HttpOverrides.global = previous;
        await server.close(force: true);
      });
      final chat = AssistantChat();
      addTearDown(chat.dispose);
      chat.askMap(FakeMapTarget(
        'Branch · Private',
        MapRequest('[[7,null,"Private",false]]', () => current),
        (_) => fail('No preview after revocation'),
        (_) => fail('No change after revocation'),
      ));
      unawaited(chat.send(
        const DeviceSettings(aiService: AiService.openRouter, aiModel: openRouterModel),
        'Add a topic',
        null,
        () => fail('Keep the draft'),
      ));
      await pumpUntil(tester, () => waiting);
      if (reason == 'Stop') chat.stop();
      if (reason == 'account change') account = 'replacement-key';
      if (reason == 'branch revocation') current = false;
      release.complete();
      await pumpUntil(tester, () => released && !chat.busy);
      expect(posts, 0);
      expect(chat.preview, isNull);
    });
  }

  testWidgets('rotating the account during a text proposal prevents the paid correction', (tester) async {
    var account = 'initial-key';
    var posts = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => account,
    );
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        await request.drain<void>();
        posts++;
        account = 'rotated-key';
        request.response.write(jsonEncode({
          'choices': [
            {'index': 0, 'finish_reason': 'tool_calls', 'message': {
              'role': 'assistant', 'content': null, 'tool_calls': [
                {'id': 'one', 'type': 'function', 'function': {'name': 'propose_map', 'arguments': '{"changes":[]}'}},
              ],
            }},
          ],
          'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
        }));
        await request.response.close();
      });
      return server;
    }))!;
    final previous = HttpOverrides.current;
    HttpOverrides.global = MapLoopback(server.port);
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
    });
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    chat.askMap(FakeMapTarget('New mind map', MapRequest(null, () => true), (_) => null, (_) => false));
    unawaited(chat.send(const DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
        'Map this', null, () => fail('Keep the draft')));
    await pumpUntil(tester, () => posts > 0 && !chat.busy);
    expect(posts, 1);
    expect(chat.target, isNull);
    expect(chat.preview, isNull);
  });

  testWidgets('a failed map apply keeps the preview and the branch for a retry', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => 'local-key',
    );
    final bodies = <Map>[];
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        bodies.add(body);
        final prompt = jsonDecode(body['messages'].last['content'] as String) as Map;
        final removing = prompt['question'] == 'Delete topic "Mitral"';
        final alias = prompt['branch'][removing ? 1 : 0][0] as int;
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
                      'arguments': jsonEncode({
                        'changes': [
                          if (removing)
                            {'action': 'delete', 'target': alias, 'heading': 'Mitral'}
                          else
                            {'action': 'add', 'target': alias, 'heading': 'Leaflets'},
                        ],
                      }),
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
    var applyOk = false;
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    chat.askMap(FakeMapTarget(
      'Branch · Valves',
      MapRequest('[[7,null,"Valves",false]]', () => true),
      (changes) => 'Scoped preview',
      (changes) => applyOk,
    ));
    final accepted = <String>[];
    unawaited(chat.send(
      const DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
      'Add a topic',
      null,
      () => accepted.add('cleared'),
    ));
    await pumpUntil(tester, () => chat.preview != null, waitingFor: 'the map preview');
    expect(chat.busy, isFalse);
    expect(chat.target, isNotNull);
    expect(chat.confirmMap(), isFalse);
    expect(chat.preview, isNotNull);
    expect(chat.target, isNotNull);
    expect(accepted, ['cleared']);
    applyOk = true;
    expect(chat.confirmMap(), isTrue);
    expect(chat.preview, isNull);
    expect(chat.target, isNull);
    expect(chat.last?.text, 'Scoped preview');
    expect(bodies, hasLength(1));

    var current = true;
    final applied = <String>[];
    chat.askMap(FakeMapTarget(
      'Branch · Valves',
      MapRequest('[[7,null,"Valves",false],[8,7,"Mitral",false]]', () => current),
      (changes) => 'Remove Mitral',
      (changes) {
        applied.add(changes);
        return true;
      },
    ));
    for (final cancel in [true, false]) {
      unawaited(chat.send(
        const DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
        'Delete topic "Mitral"',
        null,
        () {},
      ));
      await pumpUntil(tester, () => chat.preview != null, waitingFor: 'removal preview');
      expect(chat.preview?.text, 'Remove Mitral');
      expect(applied, isEmpty);
      if (cancel) {
        chat.discardMap();
        expect(chat.confirmMap(), isFalse);
      }
    }
    current = false;
    expect(chat.confirmMap(), isFalse);
    expect(chat.preview, isNull);
    expect(applied, isEmpty);

    final beforeStop = bodies.length;
    chat.askMap(FakeMapTarget(
      'Branch · Valves',
      MapRequest('[[7,null,"Valves",false]]', () => true),
      (_) {
        chat.stop();
        throw AiFault.malformed;
      },
      (_) => fail('A stopped turn cannot apply'),
    ));
    unawaited(chat.send(
      const DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
      'Add a topic',
      null,
      () => fail('Stop must keep the draft'),
    ));
    await pumpUntil(tester, () => bodies.length > beforeStop && !chat.busy, waitingFor: 'Stop during validation');
    await settle(tester);
    expect(bodies, hasLength(beforeStop + 1));
    expect(chat.target, isNull);
    expect(chat.error, isNull);
    expect(chat.preview, isNull);
  });

  testWidgets('a skill change keeps the map branch for the next request', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async => 'local-key',
    );
    final bodies = <Map>[];
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        bodies.add(body);
        final payload = jsonDecode(body['messages'].last['content'] as String) as Map;
        final alias = payload['branch'][0][0] as int;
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
                      'arguments': jsonEncode({
                        'changes': [
                          {'action': 'add', 'target': alias, 'heading': 'Leaflets'},
                        ],
                      }),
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
    final chat = AssistantChat();
    addTearDown(chat.dispose);
    final map = MapRequest('[[7,null,"Valves",false]]', () => true);
    chat.askMap(FakeMapTarget(
      'Branch · Valves',
      map,
      (changes) => 'Scoped preview',
      (changes) => true,
    ));
    chat.changeSkill();
    expect(chat.target, isNotNull);
    unawaited(chat.send(
      const DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
      'Add a topic',
      'New skill',
      () {},
    ));
    await pumpUntil(tester, () => chat.preview != null, waitingFor: 'the map preview');
    expect(bodies, hasLength(1));
    expect((jsonDecode(bodies.single['messages'].last['content'] as String) as Map).containsKey('branch'), isTrue);
    final branch = jsonDecode(bodies.single['messages'].last['content'] as String)['branch'] as List;
    expect(branch.single, [isNot(7), null, 'Valves', false]);
    expect(bodies.single['messages'].first, {'role': 'system', 'content': '${ChatRequest.identity}\n${map.instructions}\nNew skill'});
  });
}
