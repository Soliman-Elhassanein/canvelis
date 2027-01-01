import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/ai/chat_media.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/map_request.dart';
import 'package:canvelis/ai/service.dart';
import 'package:test/test.dart';

import '../support/openrouter_reply.dart';

void main() {
  late HttpServer server;
  late List<Map> bodies;
  late String Function(Map body) reply;
  late int status;
  late bool current;

  setUp(() async {
    bodies = [];
    status = 200;
    current = true;
    reply = (body) => openRouterMap([
      {'action': 'add', 'target': mapAlias(body), 'heading': 'Leaflets'},
    ]);
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((http) async {
      final body = jsonDecode(await utf8.decoder.bind(http).join()) as Map;
      bodies.add(body);
      http.response
        ..statusCode = status
        ..write(reply(body));
      await http.response.close();
    });
  });
  tearDown(() => server.close(force: true));

  Stream<ChatEvent> send({
    String question = 'Add a topic',
    AiService service = AiService.openRouter,
    ChatMedia? media,
  }) => const AiClient().chat(
    ChatRequest(question, service: service, model: openRouterModel, instructions: 'Be concise.'),
    key: 'dummy-local',
    address: 'http://127.0.0.1:${server.port}/v1',
    map: MapRequest('[[7,null,"Valves",false],[8,7,"Mitral",false]]', () => current),
    media: media,
  );
  ChatMedia attach(ChatAttachment item) => ChatMedia([item], (active, handoff) async {
    if (!active()) return false;
    handoff();
    return true;
  });
  String altered(void Function(Map reply, Map choice, Map call) change) {
    final body = jsonDecode(openRouterMap([
      {'action': 'add', 'target': 0, 'heading': 'Leaflets'},
    ])) as Map;
    final choice = body['choices'][0] as Map;
    change(body, choice, choice['message']['tool_calls'][0] as Map);
    return jsonEncode(body);
  }

  test('one capped text-only tool turn returns a reviewed proposal', () async {
    final answer = await send().single as ChatAnswer;
    expect(jsonDecode(answer.text), [
      ['add', 7, 'Leaflets'],
    ]);
    expect(answer.dollars, 0.00031);
    final body = bodies.single;
    expect(body.keys, unorderedEquals(['model', 'max_tokens', 'messages', 'tools', 'provider']));
    expect(body['model'], openRouterModel);
    expect(body['max_tokens'], ChatRequest.outputTokens);
    expect(body['provider']['require_parameters'], isTrue);
    final price = body['provider']['max_price'] as Map;
    final most = (price['prompt'] * ChatRequest.inputBytes + price['completion'] * ChatRequest.outputTokens) / 1000000;
    expect(most + price['request'], lessThanOrEqualTo(0.25));
    expect(body['messages'].first['content'], allOf(contains('Be concise.'), endsWith('Reply only with one propose_map call, never with text.')));
    expect((body['tools'] as List).single['function']['name'], 'propose_map');
    expect(jsonEncode(body), isNot(contains('dummy-local')));
  });

  const japanTrip = [
    ['root', 0, 'Japan trip'],
    ['add', -1, 'Places'],
    ['add', -2, 'Tokyo'],
    ['add', -2, 'Kyoto'],
    ['add', -1, 'Food'],
    ['add', -5, 'Ramen tour'],
    ['add', -5, 'Sushi class'],
    ['add', -1, 'Travel'],
    ['add', -8, 'Flights'],
    ['add', -8, 'Rail pass'],
    ['add', -1, 'Activities'],
    ['add', -11, 'Mt. Fuji hike'],
    ['add', -11, 'Hot springs'],
  ];

  test('a full japan trip outline arrives as one balanced proposal', () async {
    reply = (_) => openRouterMap([
      for (final row in japanTrip) {'action': row[0], 'target': row[1], 'heading': row[2]},
    ]);
    final answer = await const AiClient().chat(
      ChatRequest('Plan a Japan trip', service: AiService.openRouter, model: openRouterModel, instructions: 'Be concise.'),
      key: 'dummy-local',
      address: 'http://127.0.0.1:${server.port}/v1',
      map: MapRequest(null, () => current),
    ).single as ChatAnswer;
    expect(jsonDecode(answer.text), japanTrip);
    final body = bodies.single;
    expect((body['messages'] as List).last['content'], jsonEncode({'question': 'Plan a Japan trip', 'branch': null}));
    expect(body['messages'].first['content'] as String, allOf(
      contains('one connected tree'),
      contains('two to six primary topics'),
      contains('unless the request asks for different counts'),
      contains('concise noun phrase'),
      contains('no two siblings'),
    ));
    final tool = (body['tools'] as List).single['function'] as Map;
    expect(tool['parameters']['properties']['changes']['items']['properties']['action']['enum'], ['root', 'add']);
    expect(tool['parameters']['properties']['changes']['maxItems'], 32);
  });

  test('a branch request to add one step stays scoped to one topic', () async {
    final answer = await send(question: 'Add one step').single as ChatAnswer;
    expect(jsonDecode(answer.text), [
      ['add', 7, 'Leaflets'],
    ]);
    final prompt = bodies.single['messages'].first['content'] as String;
    expect(prompt, allOf(
      contains('Add only what the request asks for'),
      contains('exactly one topic'),
      contains('concise noun phrase'),
      contains('no two siblings'),
    ));
    expect(prompt, allOf(
      isNot(contains('one connected tree')),
      isNot(contains('two to six primary topics')),
      isNot(contains('one to four')),
    ));
    final tool = (bodies.single['tools'] as List).single['function'] as Map;
    expect(tool['parameters']['properties']['changes']['items']['properties']['action']['enum'], ['add']);
  });

  test('exact removal stays exact', () async {
    reply = (body) => openRouterMap([
      {'action': 'delete', 'target': mapAlias(body), 'heading': 'Valves'},
    ]);
    await expectLater(send(question: 'Remove topic "Mitral"').single, throwsA(AiFault.malformed));
    reply = (body) => openRouterMap([
      {'action': 'delete', 'target': mapAlias(body, 1), 'heading': 'Mitral'},
    ]);
    final answer = await send(question: 'Remove topic "Mitral"').single as ChatAnswer;
    expect(jsonDecode(answer.text), [
      ['delete', 8, 'Mitral'],
    ]);
  });

  test('a provider call ID with punctuation is accepted', () async {
    reply = (body) => openRouterMap([
      {'action': 'add', 'target': mapAlias(body), 'heading': 'Leaflets'},
    ], id: 'functions.propose_map:0');
    expect(await send().single, isA<ChatAnswer>());
  });

  for (final (name, fault, change) in <(String, AiFault, void Function(Map, Map, Map))>[
    ('unknown branch topic', AiFault.malformed, (_, _, call) {
      call['function']['arguments'] = '{"changes":[{"action":"add","target":7,"heading":"Leaflets"}]}';
    }),
    ('text instead of a tool call', AiFault.malformed, (_, choice, _) {
      choice['finish_reason'] = 'stop';
      choice['message'] = {'role': 'assistant', 'content': 'Here is a map', 'refusal': null};
    }),
    ('another tool', AiFault.malformed, (_, _, call) => call['function']['name'] = 'read_reference'),
    ('two tool calls', AiFault.malformed, (_, choice, call) => choice['message']['tool_calls'] = [call, call]),
    ('key in a heading', AiFault.malformed, (_, _, call) {
      call['function']['arguments'] = '{"changes":[{"action":"add","target":0,"heading":"dummy-local"}]}';
    }),
    ('output over the limit', AiFault.referenceLimit, (body, _, _) {
      body['usage']['completion_tokens'] = 4097;
      body['usage']['total_tokens'] = 4397;
    }),
    ('negative price', AiFault.malformed, (body, _, _) => body['usage']['cost'] = -1),
    ('length stop', AiFault.capped, (_, choice, _) => choice['finish_reason'] = 'length'),
    ('filtered answer', AiFault.refused, (_, choice, _) => choice['finish_reason'] = 'content_filter'),
    ('choice error without usage', AiFault.server, (body, choice, _) {
      choice['error'] = {'code': 502, 'message': 'Provider returned error'};
      choice['finish_reason'] = 'error';
      body.remove('usage');
    }),
    ('choice error without a code', AiFault.server, (_, choice, _) {
      choice['error'] = {'message': 'Provider returned error'};
      choice['finish_reason'] = 'error';
    }),
    ('choice rate limit', AiFault.rateLimit, (_, choice, _) => choice['error'] = {'code': 429, 'message': 'Slow down'}),
    ('choice refusal of the request', AiFault.malformed, (_, choice, _) => choice['error'] = {'code': 400, 'message': 'Bad tool'}),
    ('bare error finish', AiFault.server, (_, choice, _) => choice['finish_reason'] = 'error'),
    ('provider error in a 200 reply', AiFault.rateLimit, (body, _, _) {
      body['error'] = {'code': 429, 'message': 'Provider returned error'};
    }),
  ]) {
    test('reject $name without another request', () async {
      reply = (_) => altered(change);
      await expectLater(send().single, throwsA(fault));
      expect(bodies, hasLength(1));
    });
  }

  for (final (message, fault) in [
    ('No endpoints found that support tool use.', AiFault.referenceUnavailable),
    ('No endpoints found that can handle the requested parameters.', AiFault.referenceUnavailable),
    ('No endpoints found for $openRouterModel.', AiFault.address),
  ]) {
    test('404 "$message" is $fault', () async {
      status = 404;
      reply = (_) => jsonEncode({'error': {'code': 404, 'message': message}});
      await expectLater(send().single, throwsA(fault));
      expect(bodies, hasLength(1));
    });
  }

  test('a changed branch discards the reply', () async {
    final valid = reply;
    reply = (body) {
      current = false;
      return valid(body);
    };
    await expectLater(send().single, throwsA(AiFault.referenceChanged));
  });

  test('reviewed text goes along whole and images are refused before sending', () async {
    await send(media: attach((label: 'Last answer', image: null, text: 'First point'))).single;
    expect((bodies.single['messages'] as List).last['content'].last, {'type': 'text', 'text': 'Last answer\nFirst point'});
    final png = Uint8List.fromList(File('test/fixtures/embeds/intake/corners.png').readAsBytesSync());
    await expectLater(
      send(media: attach((label: 'Crop', image: png, text: null))).single,
      throwsA(AiFault.referenceUnavailable),
    );
    expect(bodies, hasLength(1));
  });

  test('other compatible services gain no map access', () async {
    for (final service in [AiService.google, AiService.ollama, AiService.lmStudio, AiService.other]) {
      await expectLater(send(service: service).single, throwsA(AiFault.referenceUnavailable));
    }
    expect(bodies, isEmpty);
  });
}
