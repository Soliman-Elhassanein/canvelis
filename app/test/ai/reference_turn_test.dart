import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/ai/chat_media.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/assistant/map_request.dart';
import 'package:canvelis/ai/reference_read.dart';
import 'package:canvelis/ai/reference_turn.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/ai/visual_proposal.dart';
import 'package:canvelis/ai/writing.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, EmbedListItem, TextEmbed;
import 'package:test/test.dart';

const _html = '<!doctype html><html><body><input type="range" max="120"><p>untouched</p></body></html>';

class _OpeningClient implements HttpClient {
  final relay = HttpClient();
  final opened = Completer<void>();
  final release = Completer<void>();

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) async {
    final request = await relay.openUrl(method, url);
    opened.complete();
    await release.future;
    return request;
  }

  @override
  set userAgent(String? value) => relay.userAgent = value;

  @override
  void close({bool force = false}) => relay.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _Notes extends RustEngine {
  _Notes({this.isVisual = false});
  final bool isVisual;

  @override
  (String, int, int) visual(int id) => (_html, 1, 1);

  @override
  List<EmbedListItem> listEmbeds() => [
    EmbedListItem(
      id: 42,
      name: 'Notes',
      floating: false,
      assetId: 0,
      kind: isVisual ? EmbedKind.visual : EmbedKind.text,
      damaged: false,
      layerIndex: 0,
      layerCount: 1,
    ),
  ];

  @override
  TextEmbed textEmbed(int id) =>
      TextEmbed(text: 'alpha untouched${'界"' * 2400}', color: 0, size: 12, wrap: 100, stamp: 1);
}

String _reply({
  bool claude = false,
  String? arguments,
  String id = 'one',
  int output = 5,
  String name = 'read_reference',
}) {
  final tool = arguments != null;
  if (claude) {
    return jsonEncode({
      'role': 'assistant',
      'type': 'message',
      'stop_reason': tool ? 'tool_use' : 'end_turn',
      'content': [
        if (tool)
          {'type': 'tool_use', 'id': id, 'name': name, 'input': jsonDecode(arguments)}
        else
          {'type': 'text', 'text': 'Scoped answer'},
      ],
      'usage': {'input_tokens': 8, 'cache_read_input_tokens': 2, 'output_tokens': output},
    });
  }
  return jsonEncode({
    'choices': [
      {
        'index': 0,
        'finish_reason': tool ? 'tool_calls' : 'stop',
        'message': {
          'role': 'assistant',
          'content': tool ? null : 'Scoped answer',
          if (tool)
            'tool_calls': [
              {
                'type': 'function',
                'id': id,
                'function': {'name': name, 'arguments': arguments},
              },
            ],
        },
      },
    ],
    'usage': {
      'prompt_tokens': 10,
      'prompt_tokens_details': {'cached_tokens': 2},
      'completion_tokens': output,
      'total_tokens': 10 + output,
    },
  });
}

void main() {
  late HttpServer server;
  late ReferenceRequest refs;
  late NamedReference chip;
  late String token;
  late FutureOr<String> Function(int) reply;
  late List<Map> bodies;
  late bool active;

  setUp(() async {
    active = true;
    chip = NamedReference.capture(_Notes(), 42, 'Notes', current: () => true);
    refs = ReferenceRequest([chip], active: () => active);
    token = refs.manifest.single['id']!;
    bodies = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((http) async {
      bodies.add(jsonDecode(await utf8.decoder.bind(http).join()) as Map);
      final response = await reply(bodies.length);
      try {
        http.response.write(response);
        await http.response.close();
      } on SocketException {
        return;
      }
    });
  });
  tearDown(() async {
    await server.close(force: true);
  });

  ChatRequest ask({bool claude = false, String? model, String question = 'Which word?'}) => ChatRequest(
    question,
    service: claude ? AiService.claude : AiService.openAI,
    model: model ?? (claude ? defaultModel : 'gpt-4.1-mini'),
    instructions: 'Be concise.',
  );
  Stream<ChatEvent> send(ChatRequest request) =>
      const AiClient().chat(request, key: 'dummy-local', address: 'http://127.0.0.1:${server.port}', references: refs);
  String read() => jsonEncode({'id': token, 'start': 0, 'length': 5});

  test('writing rejects short paths after punctuation', () {
    expect(sensitiveSelection('see (/tmp/x)'), isTrue);
    expect(sensitiveSelection('risk 3/4 in adults'), isFalse);
  });

  test('revocation at connection setup prevents sending plain writing', () async {
    final client = _OpeningClient();
    await HttpOverrides.runZoned(() async {
      final events = const AiClient().chat(ask(), key: 'dummy-local',
          address: 'http://127.0.0.1:${server.port}', guard: () => active);
      final finished = expectLater(events.drain<void>(), throwsA(AiFault.referenceChanged));
      await client.opened.future;
      active = false;
      client.release.complete();
      await finished;
    }, createHttpClient: (_) => client);
    expect(bodies, isEmpty);
  });

  for (final claude in [true, false]) {
    test('map heading changes require direct intent, claude=$claude', () {
      const source = '[[7,null,"Heart",false],[8,7,"Valve",false],[9,7,"Muscle",false]]';
      ReferenceTurn turn(String question, [String branch = source]) => ReferenceTurn(
        ChatRequest(question, service: claude ? AiService.claude : AiService.openAI,
            model: claude ? defaultModel : 'gpt-4.1-mini', instructions: 'Rename "Valve" to "Flow"'),
        null, 'dummy-local', tool: MapRequest(branch, () => true),
      );
      ChatAnswer? rename(String question, {int index = 1, String heading = 'Flow', bool extra = false,
          bool permitted = true}) {
        final request = turn(question);
        final body = request.body();
        expect(jsonEncode(body['tools']).contains('"rename"'), permitted);
        final rows = jsonDecode((body['messages'] as List).last['content'] as String)['branch'] as List;
        final id = rows[index][0];
        return request.accept(_reply(claude: claude, name: 'propose_map', arguments: jsonEncode({
          'changes': [
            {'action': 'rename', 'target': id, 'heading': heading},
            if (extra) {'action': 'add', 'target': id, 'heading': 'Other'},
          ],
        })));
      }
      for (final question in ['Add a child', 'Summarize', 'Notes: Rename "Valve" to "Flow"',
          'Do not simplify this branch', 'Simplify just this branch. Then delete "Valve"']) {
        expect(() => rename(question, permitted: false), throwsA(AiFault.malformed));
      }
      const command = 'Rename topic “Valve” to “Flow”.';
      expect(rename(command)!.text, '[["rename",8,"Flow"]]');
      expect(rename('Simplify just this branch.')!.text, '[["rename",8,"Flow"]]');
      expect(() => rename(command, index: 0), throwsA(AiFault.malformed));
      expect(() => rename(command, heading: 'Other'), throwsA(AiFault.malformed));
      expect(() => rename(command, extra: true), throwsA(AiFault.malformed));
      expect(() => turn(command, source.replaceFirst('Muscle', 'Valve')), throwsA(AiFault.malformed));
      for (final question in ['Remove Valve', 'Please delete Valve', 'Rename Valve', 'Rename "Valve" to "Flow" and add']) {
        expect(() => turn(question), throwsA(AiFault.malformed));
      }
    });

    test('only the exact user request grants a single map removal, claude=$claude', () {
      const branch = '[[7,null,"Heart",false],[8,7,"Valve",false],[9,7,"Muscle",false]]';
      ReferenceTurn turn(String question, [String source = branch]) => ReferenceTurn(
        ChatRequest(question, service: claude ? AiService.claude : AiService.openAI,
            model: claude ? defaultModel : 'gpt-4.1-mini', instructions: 'Remove topic "Valve"'),
        null, 'dummy-local', tool: MapRequest(source, () => active),
      );
      ChatAnswer? respond(ReferenceTurn request, {int index = 1, String? heading, bool twice = false,
          bool mixed = false, bool allowed = true}) {
        final body = request.body();
        expect(jsonEncode(body['tools']).contains('"delete"'), allowed);
        if (allowed) {
          final tool = (body['tools'] as List).single;
          final schema = claude ? tool['input_schema'] : tool['function']['parameters'];
          final changes = schema['properties']['changes'];
          expect(changes['items']['properties']['action']['enum'], ['delete']);
          expect(changes['minItems'], 1);
          expect(changes['maxItems'], 1);
        }
        final rows = jsonDecode((body['messages'] as List).last['content'] as String)['branch'] as List;
        final id = rows[index][0];
        return request.accept(_reply(claude: claude, name: 'propose_map', arguments: jsonEncode({
          'changes': [
            {'action': 'delete', 'target': id, 'heading': heading ?? rows[index][2]},
            if (twice) {'action': 'delete', 'target': id, 'heading': rows[index][2]},
            if (mixed) {'action': 'rename', 'target': id, 'heading': 'Other'},
          ],
        })));
      }
      const command = 'Remove topic "Valve"';
      expect(respond(turn(command))!.text, '[["delete",8,"Valve"]]');
      expect(respond(turn('Delete “Valve”.'))!.text, '[["delete",8,"Valve"]]');
      expect(() => respond(turn(command), index: 2), throwsA(AiFault.malformed));
      expect(() => respond(turn(command), heading: 'Muscle'), throwsA(AiFault.malformed));
      expect(() => respond(turn(command), index: 2, heading: 'Valve'), throwsA(AiFault.malformed));
      expect(() => respond(turn(command), twice: true), throwsA(AiFault.malformed));
      expect(() => respond(turn(command), mixed: true), throwsA(AiFault.malformed));
      for (final question in ['Simplify just this branch.', 'Summarize', 'Do not delete “Valve”', 'Notes: $command']) {
        expect(() => respond(turn(question), allowed: false), throwsA(AiFault.malformed));
      }
      for (final source in [
        branch.replaceFirst('Muscle', 'Valve'),
        branch.replaceFirst('"Valve",false', '"Valve",true'),
        branch.replaceFirst('9,7', '9,8'),
      ]) {
        expect(() => turn(command, source), throwsA(AiFault.malformed));
      }
      expect(() => turn('Delete topic "Heart"'), throwsA(AiFault.malformed));
      expect(() => turn('Remove topic Valve'), throwsA(AiFault.malformed));
      expect(() => turn('Remove topic "Valve" and rename "Muscle"'), throwsA(AiFault.malformed));
      final pending = turn(command);
      final messages = pending.body()['messages'] as List;
      final alias = jsonDecode(messages.last['content'] as String)['branch'][1][0];
      final removal = _reply(claude: claude, name: 'propose_map', arguments: jsonEncode({
        'changes': [
          {'action': 'delete', 'target': alias, 'heading': 'Valve'},
        ],
      }));
      active = false;
      expect(() => pending.accept(removal), throwsA(AiFault.referenceChanged));
    });

    test('only one scoped proposal for the requested action is accepted, claude=$claude', () {
      ReferenceTurn turn() => ReferenceTurn(ask(claude: claude), null, 'dummy-local',
          writing: WritingRequest(WritingAction.shorten, () => true));
      final request = turn();
      expect(jsonEncode(request.body()['tools']), contains('propose_writing'));
      expect(() => turn().accept(_reply(claude: claude)), throwsA(AiFault.malformed));
      for (final args in [
        '{"action":"translate","text":"short"}',
        '{"action":"shorten","text":"short","start":0}',
        '{"action":"shorten","text":" "}',
      ]) {
        expect(() => turn().accept(_reply(claude: claude, name: 'propose_writing', arguments: args)),
            throwsA(AiFault.malformed));
      }
      expect(request.accept(_reply(claude: claude, name: 'propose_writing',
          arguments: '{"action":"shorten","text":"short"}'))!.text, 'short');
    });

    test('search and read with cumulative usage, no replay, claude=$claude', () async {
      final request = ask(claude: claude);
      reply = (i) => switch (i) {
        1 => _reply(claude: claude, name: 'search_reference', arguments: jsonEncode({'id': token, 'query': 'alp'})),
        2 => _reply(claude: claude, id: 'two', arguments: read()),
        _ => _reply(claude: claude),
      };
      final answer = await send(request).single as ChatAnswer;
      expect(answer.text, 'Scoped answer');
      expect(answer.inputTokens, 30);
      expect(answer.outputTokens, 15);
      expect(answer.dollars, request.service.cost(request.model, 30, 15, cached: 6));
      expect(bodies, hasLength(3));
      expect(bodies.first['tools'], hasLength(2));
      expect(jsonEncode(bodies.first), contains('Notes'));
      expect(jsonEncode(bodies.first), contains(token));
      expect(jsonEncode(bodies.first), isNot(contains('alpha')));
      expect(jsonEncode(bodies[1]), contains('offsets'));
      expect(jsonEncode(bodies.last), contains('alpha'));
      expect(jsonEncode(bodies), isNot(contains('untouched')));
      expect(bodies.last[claude ? 'max_tokens' : 'max_completion_tokens'], 4086);
      expect(refs.valid, isFalse);
      final next = ChatRequest('Next', service: request.service, model: request.model, history: [answer]);
      expect(next.body('http://127.0.0.1:${server.port}')['messages'], [
          if (!claude) {'role': 'system', 'content': ChatRequest.answerInstructions},
          {'role': 'user', 'content': 'Next'},
        ]);
    });
  }

  for (final mode in [
    'stream type',
    'root delta',
    'chunk',
    'other model',
    'cache creation',
    'cache read',
    'duplicate',
    'escaped',
    'mixed',
    'multiple',
    'stale id',
    'extra',
    'unknown',
    'inconsistent',
    'legacy',
    'missing usage',
    'overflow cache',
    'reuse',
  ]) {
    test('reject $mode before another request', () async {
      reply = (_) {
        final data = jsonDecode(_reply(arguments: read())) as Map;
        final message = data['choices'][0]['message'];
        final calls = message['tool_calls'] as List;
        final function = calls.single['function'];
        switch (mode) {
          case 'stream type':
            data['type'] = 'message_delta';
          case 'root delta':
            data['delta'] = {'stop_reason': 'max_tokens'};
          case 'chunk':
            data['object'] = 'chat.completion.chunk';
          case 'other model':
            data['model'] = 'gpt-4.1';
          case 'cache creation':
            data['usage']['cache_creation_input_tokens'] = 50000;
          case 'cache read':
            data['usage']['cache_read_input_tokens'] = 50000;
          case 'duplicate':
            return jsonEncode(data).replaceFirst('"choices":', '"choices":[],"choices":');
          case 'escaped':
            function['arguments'] = read().replaceFirst('{', r'{"\u0069d":"other",');
          case 'mixed':
            message['content'] = 'Unexpected';
          case 'multiple':
            calls.add(calls.single);
          case 'stale id':
            function['arguments'] = read().replaceAll(token, 'x' * 24);
          case 'extra':
            function['arguments'] = read().replaceFirst('{', '{"all":true,');
          case 'unknown':
            function['name'] = 'write_reference';
          case 'legacy':
            message['function_call'] = function;
          case 'missing usage':
            data.remove('usage');
          case 'overflow cache':
            data['usage']['prompt_tokens_details']['cached_tokens'] = 11;
          case 'inconsistent':
            data['usage']['total_tokens'] = 100;
        }
        return jsonEncode(data);
      };
      await expectLater(send(ask()).single, throwsA(AiFault.malformed));
      expect(bodies, hasLength(mode == 'reuse' ? 2 : 1));
      expect(refs.valid, isFalse);
    });
  }

  test('accept the priced OpenAI snapshot and nonstream object', () async {
    reply = (_) => jsonEncode({
      ...jsonDecode(_reply()) as Map,
      'model': 'gpt-4.1-mini-2025-04-14',
      'object': 'chat.completion',
    });
    expect(await send(ask()).single, isA<ChatAnswer>());
  });

  for (final field in ['delta', 'object', 'model', 'cache_creation']) {
    test('Claude rejects conflicting $field before a second request', () async {
      reply = (_) {
        final data = jsonDecode(_reply(claude: true, arguments: read())) as Map;
        switch (field) {
          case 'delta':
            data[field] = {'stop_reason': 'max_tokens'};
          case 'object':
            data[field] = 'chat.completion';
          case 'model':
            data[field] = 'other';
          case 'cache_creation':
            data['usage'][field] = {'ephemeral_5m_input_tokens': 50000};
        }
        return jsonEncode(data);
      };
      await expectLater(send(ask(claude: true)).single, throwsA(AiFault.malformed));
      expect(bodies, hasLength(1));
    });
  }

  test('no fallback for unpriced model', () async {
    reply = (_) => _reply();
    await expectLater(send(ask(model: 'unpriced')).single, throwsA(AiFault.referenceUnavailable));
    expect(bodies, isEmpty);
  });

  test('aggregate output limit', () async {
    reply = (i) => i == 1 ? _reply(arguments: read(), output: 4095) : _reply(output: 2);
    await expectLater(send(ask()).single, throwsA(AiFault.referenceLimit));
    expect(bodies.last['max_completion_tokens'], 1);
  });

  test('request bytes include repeated transcript', () async {
    reply = (_) => _reply(arguments: read());
    await expectLater(send(ask(question: 'x' * 17000)).single, throwsA(AiFault.referenceLimit));
    expect(bodies, hasLength(1));
  });

  test('count CJK and escaped quotes in every repeated tool result', () async {
    reply = (i) =>
        _reply(id: 'call$i', arguments: jsonEncode({'id': token, 'start': 15 + 512 * (i - 1), 'length': 512}));
    await expectLater(send(ask()).single, throwsA(AiFault.referenceLimit));
    expect(bodies.length, inInclusiveRange(2, 6));
    expect(jsonEncode(bodies[1]), contains('界'));
    expect(
      bodies.fold<int>(0, (n, body) => n + utf8.encode(jsonEncode(body)).length),
      lessThanOrEqualTo(ChatRequest.inputBytes),
    );
  });

  test('eight lookups only', () async {
    reply = (i) => _reply(id: 'call$i', name: 'search_reference', arguments: jsonEncode({'id': token, 'query': 'x'}));
    await expectLater(send(ask()).single, throwsA(AiFault.referenceLimit));
    expect(bodies, hasLength(9));
  });

  test('removal during request prevents tool dispatch', () async {
    reply = (_) {
      active = false;
      return _reply(arguments: read());
    };
    await expectLater(send(ask()).single, throwsA(AiFault.referenceChanged));
    expect(bodies, hasLength(1));
  });

  test('revoked chip rejects a late final answer', () async {
    reply = (_) {
      chip.revoke();
      return _reply();
    };
    await expectLater(send(ask()).single, throwsA(AiFault.referenceChanged));
    expect(bodies, hasLength(1));
  });

  test('Claude rejects duplicate input keys before invocation', () async {
    reply = (_) => _reply(claude: true, arguments: read()).replaceFirst('"start":0', r'"start":2,"st\u0061rt":0');
    await expectLater(send(ask(claude: true)).single, throwsA(AiFault.malformed));
    expect(bodies, hasLength(1));
  });

  test('input usage reserves space for the next request before dispatch', () async {
    reply = (_) => _reply(claude: true, arguments: read()).replaceFirst('"input_tokens":8', '"input_tokens":32765');
    await expectLater(send(ask(claude: true)).single, throwsA(AiFault.referenceLimit));
    expect(bodies, hasLength(1));
  });

  test('expired turn cannot dispatch', () async {
    reply = (_) => _reply();
    final stream = const AiClient(
      chatDeadline: Duration.zero,
    ).chat(ask(), key: 'dummy-local', address: 'http://127.0.0.1:${server.port}', references: refs);
    await expectLater(stream.single, throwsA(AiFault.timeout));
    expect(bodies, isEmpty);
    expect(refs.valid, isFalse);
  });

  test('immediate cancellation revokes authority', () async {
    final subscription = send(ask()).listen((_) => fail('late answer'));
    await subscription.cancel();
    expect(refs.valid, isFalse);
    expect(bodies, isEmpty);
  });

  test('Stop during lookup prevents further requests', () async {
    final started = Completer<void>();
    final pending = Completer<String>();
    reply = (_) {
      started.complete();
      return pending.future;
    };
    final subscription = send(ask()).listen((_) => fail('late answer'));
    await started.future;
    await subscription.cancel();
    expect(refs.valid, isFalse);
    pending.complete(_reply(arguments: read()));
    expect(bodies, hasLength(1));
  });

  group('explicit Visual edits', () {
    late VisualTransaction tx;
    late int checked;
    late int reads;
    late Future<bool> Function(String) validate;
    const before = 'max="120"';
    const after = 'max="180"';
    setUp(() {
      refs.cancel();
      chip = NamedReference.capture(_Notes(isVisual: true), 42, 'Notes', current: () => true);
      refs = ReferenceRequest([chip], active: () => active);
      token = refs.manifest.single['id']!;
      tx = VisualTransaction(
        id: token,
        name: refs.manifest.single['name']!,
        source: _html,
        current: () => refs.valid,
        read: (name, input) {
          reads++;
          return refs.invoke(name, input);
        },
      );
      reads = 0;
      checked = 0;
      validate = (_) async => true;
    });

    Stream<ChatAnswer> edit({bool claude = false, String question = 'Raise the maximum', ChatMedia? media}) =>
        const AiClient().editVisual(
          ChatRequest(
            question,
            service: claude ? AiService.claude : AiService.openAI,
            model: claude ? defaultModel : 'gpt-4.1-mini',
            history: [ChatAnswer.scoped('prior secret', 'other reply', 1, 1, 0)],
          ),
          tx,
          media: media,
          validate: (code) {
            checked++;
            return validate(code);
          },
          key: 'dummy-local',
          address: 'http://127.0.0.1:${server.port}',
        );
    String args({String? target, String original = before, String replacement = after}) => jsonEncode({
      'id': target ?? token,
      'changes': [
        {'before': original, 'after': replacement},
      ],
    });
    String propose(int i, {bool claude = false, String? raw, int output = 5}) =>
        _reply(claude: claude, id: 'call$i', name: 'propose_visual', arguments: raw ?? args(), output: output);

    String inspectSpan({bool claude = false}) => _reply(
      claude: claude,
      arguments: jsonEncode({'id': token, 'start': _html.indexOf(before), 'length': before.length}),
    );

    test('a linked excerpt cannot join a focused Visual edit', () async {
      final media = ChatMedia([(label: 'Reader.pdf · text', text: 'private', image: null)], (current, send) async {
        send();
        return true;
      });
      await expectLater(edit(media: media).single, throwsA(isA<AiFault>()));
      expect(bodies, isEmpty);
    });

    for (final claude in [false, true]) {
      for (final (name, width, height, payload, question) in [
        ('image tokens', 2048, 1536, 0, 'Edit'),
        ('encoded bytes', 640, 480, 2560 * 1024, 'Edit'),
        ('read envelope', 1600, 1024, 0, 'a' * 4400),
      ]) {
        test('photo edit reserves two rounds before dispatch for $name, claude=$claude', () async {
          final png = File('test/fixtures/embeds/intake/corners.png').readAsBytesSync();
          final picture = Uint8List(png.length + payload + 12);
          picture.setRange(0, 33, png);
          final header = ByteData.sublistView(picture);
          header.setUint32(16, width);
          header.setUint32(20, height);
          header.setUint32(33, payload);
          header.setUint32(37, 0x49444154);
          picture.setRange(45 + payload, picture.length, png, 33);
          final media = ChatMedia(
            [for (var i = 1; i <= 3; i++) (label: 'Image $i', image: picture, text: null)],
            (current, send) async {
              send();
              return true;
            },
          );
          reply = (_) => inspectSpan(claude: claude);
          await expectLater(edit(claude: claude, question: question, media: media).single, throwsA(AiFault.referenceLimit));
          expect(bodies, isEmpty);
          expect(reads, 0);
          expect(checked, 0);
          expect(tx.valid, isFalse);
        });
      }

      test('photo edit rechecks before the second POST, claude=$claude', () async {
        final png = File('test/fixtures/embeds/intake/corners.png').readAsBytesSync();
        var checks = 0;
        final media = ChatMedia([(label: 'Image 1', text: null, image: png)], (current, send) async {
          if (!current() || ++checks == 3) return false;
          send();
          return true;
        });
        reply = (_) => inspectSpan(claude: claude);
        await expectLater(edit(claude: claude, media: media).single, throwsA(AiFault.referenceChanged));
        expect(bodies, hasLength(1));
        expect(checks, 3);
        expect(reads, 1);
        expect(tx.valid, isFalse);
        expect(checked, 0);
      });
    }

    for (final claude in [false, true]) {
      for (final prior in [5, 6]) {
        test('reserve the final proposal after $prior searches, claude=$claude', () async {
          reply = (i) {
            if (i == prior + 2) return propose(i, claude: claude);
            if (i > prior && prior == 6) return inspectSpan(claude: claude);
            return _reply(
              claude: claude,
              id: 'call$i',
              name: i <= prior ? 'search_reference' : 'find_read_reference',
              arguments: jsonEncode({'id': token, 'query': i <= prior ? 'absent' : before}),
            );
          };
          await edit(claude: claude).single;
          expect(bodies, hasLength(prior + 2));
          final offered = jsonEncode(bodies[prior]['tools']);
          expect(offered.contains('"find_read_reference"'), prior == 5);
          expect(offered, contains('"read_reference"'));
          final last = (bodies.last['tools'] as List).single;
          expect(claude ? last['name'] : last['function']['name'], 'propose_visual');
          expect(reads, 7);
          expect(checked, 1);
          expect(tx.confirm(tx.proposal!), _html.replaceFirst(before, after));
        });
      }

      test('one explicit literal runs both validators before proposal, claude=$claude', () async {
        reply = (i) => i == 1
            ? _reply(claude: claude, name: 'find_read_reference', arguments: jsonEncode({'id': token, 'query': before}))
            : propose(i, claude: claude);
        await edit(claude: claude).single;
        expect(reads, 2);
        expect(checked, 1);
        expect(bodies, hasLength(2));
        expect(jsonEncode(bodies.first['tools']), contains('"find_read_reference"'));
        expect(jsonEncode(bodies.last['tools']), isNot(contains('"find_read_reference"')));
        final last = bodies.last['messages'].last['content'];
        expect(jsonDecode(claude ? last.single['content'] : last), {'text': before});
        expect(tx.confirm(tx.proposal!), _html.replaceFirst(before, after));
      });

      test('one validation repair leaves local candidate for review, claude=$claude', () async {
        reply = (i) => i == 1
            ? inspectSpan(claude: claude)
            : propose(
                i,
                claude: claude,
                raw: i == 2 ? args(replacement: 'max="170invalid"') : args(),
              );
        validate = (code) async => code == _html.replaceFirst(before, after);
        final answer = await edit(claude: claude).single;
        expect(checked, 2);
        expect(bodies, hasLength(3));
        expect(bodies.first['tools'], hasLength(4));
        expect(bodies.last['tools'], hasLength(1));
        final messages = bodies.first['messages'] as List;
        expect(jsonDecode(messages.last['content'])['references'], tx.manifest);
        expect(answer.text, 'The proposed changes are ready to review.');
        expect(bodies.last[claude ? 'max_tokens' : 'max_completion_tokens'], 4086);
        expect(answer.inputTokens, 30);
        expect(answer.outputTokens, 15);
        expect(
          answer.dollars,
          (claude ? AiService.claude : AiService.openAI).cost(
            claude ? defaultModel : 'gpt-4.1-mini',
            30,
            15,
            cached: 6,
          ),
        );
        expect(tx.valid, isTrue);
        expect(tx.proposal!.code, _html.replaceFirst(before, after));
        expect(jsonEncode(bodies.last), contains('validation'));
        for (final private in ['untouched', '<!doctype', 'prior secret', '170invalid']) {
          expect(jsonEncode(bodies), isNot(contains(private)));
          expect(answer.text, isNot(contains(private)));
        }
        final next = ChatRequest(
          'Next',
          service: claude ? AiService.claude : AiService.openAI,
          model: claude ? defaultModel : 'gpt-4.1-mini',
          history: [answer],
        );
        expect(next.body('http://127.0.0.1:${server.port}')['messages'], [
          if (!claude) {'role': 'system', 'content': ChatRequest.answerInstructions},
          {'role': 'user', 'content': 'Next'},
        ]);
        expect(tx.confirm(tx.proposal!), _html.replaceFirst(before, after));
        expect(tx.valid, isFalse);
      });
    }
    test('a validation exception never becomes repair feedback', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      validate = (_) async => throw StateError('private validator diagnostic');
      await expectLater(edit().single, throwsA(AiFault.malformed));
      expect(bodies, hasLength(2));
      expect(tx.valid, isFalse);
    });

    test('a stale candidate cannot be confirmed after summary delivery', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      await edit().single;
      final proposal = tx.proposal!;
      chip.revoke();
      expect(() => tx.confirm(proposal), throwsA(ReferenceFailure.stale));
      expect(tx.valid, isFalse);
    });

    test('ordinary named chat cannot propose even on a Visual', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      await expectLater(send(ask()).single, throwsA(AiFault.malformed));
      expect(bodies.first['tools'], hasLength(2));
      expect(bodies, hasLength(2));
      expect(checked, 0);
    });

    test('contradictory Visual envelope cannot read a span', () async {
      reply = (_) => inspectSpan().replaceFirst('{', '{"object":"chat.completion.chunk",');
      await expectLater(edit().single, throwsA(AiFault.malformed));
      expect(reads, 0);
      expect(bodies, hasLength(1));
      expect(tx.valid, isFalse);
    });

    test('Stop with repair in flight revokes the transaction', () async {
      final started = Completer<void>();
      final pending = Completer<String>();
      validate = (_) async => false;
      reply = (i) {
        if (i == 1) return inspectSpan();
        if (i == 2) return propose(i);
        started.complete();
        return pending.future;
      };
      final subscription = edit().listen((_) => fail('late candidate'));
      await started.future;
      await subscription.cancel();
      expect(tx.valid, isFalse);
      pending.complete(propose(3));
      expect(checked, 1);
      expect(bodies, hasLength(3));
    });

    for (final mode in ['duplicate', 'wrong id', 'plain', 'mixed', 'extra call', 'malformed', 'unknown']) {
      test('refuse $mode before validation', () async {
        reply = (i) {
          if (i == 1) return inspectSpan();
          switch (mode) {
            case 'duplicate':
              return propose(i, raw: args().replaceFirst('"before":', r'"b\u0065fore":"x","before":'));
            case 'wrong id':
              return propose(i, raw: args(target: 'z' * 24));
            case 'plain':
              return _reply();
            case 'mixed':
              return propose(i).replaceFirst('"content":null', '"content":"also text"');
            case 'extra call':
              final envelope = jsonDecode(propose(i));
              final list = envelope['choices'][0]['message']['tool_calls'] as List;
              list.add(list.first);
              return jsonEncode(envelope);
            case 'unknown':
              return _reply(name: 'save_visual', arguments: args());
            default:
              return propose(i, raw: '{');
          }
        };
        await expectLater(edit().single, throwsA(isA<AiFault>()));
        expect(tx.valid, isFalse);
        expect(checked, 0);
        expect(bodies, hasLength(2));
      });
    }
    for (final mode in ['another read', 'different spans', 'second rejection', 'output', 'bytes']) {
      test('repair stops on $mode', () async {
        validate = (_) async => false;
        reply = (i) {
          if (i == 1) return inspectSpan();
          if (mode == 'output') return propose(i, output: i == 2 ? 4090 : 2);
          if (i == 3 && mode == 'another read') return _reply(arguments: read());
          if (i == 3 && mode == 'different spans') {
            return propose(
              i,
              raw: args(original: 'type="range"', replacement: 'type="number"'),
            );
          }
          return propose(i);
        };
        await expectLater(
          edit(question: mode == 'bytes' ? 'x' * 11000 : 'Raise maximum').single,
          throwsA(isA<AiFault>()),
        );
        expect(checked, mode == 'second rejection' ? 2 : 1);
        expect(bodies, hasLength(mode == 'bytes' ? 2 : 3));
        expect(tx.valid, isFalse);
      });
    }
    test('eighth call cannot start a repair', () async {
      validate = (_) async => false;
      reply = (i) => i == 1
          ? inspectSpan()
          : i == 8
          ? propose(i)
          : _reply(id: 'call$i', name: 'search_reference', arguments: jsonEncode({'id': token, 'query': 'x'}));
      await expectLater(edit().single, throwsA(AiFault.referenceLimit));
      expect(bodies, hasLength(8));
      expect(tx.valid, isFalse);
    });
    test('revocation while validating discards late approval', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      validate = (_) async {
        chip.revoke();
        return true;
      };
      await expectLater(edit().single, throwsA(AiFault.referenceChanged));
      expect(tx.valid, isFalse);
    });
    test('an edit cannot use reads from a previous transaction phase', () async {
      tx.invoke('read_reference', jsonEncode({'id': token, 'start': _html.indexOf(before), 'length': before.length}));
      reply = (i) => propose(i);
      await expectLater(edit().single, throwsA(AiFault.referenceChanged));
      expect(bodies, isEmpty);
      expect(checked, 0);
    });

    test('a paused listener cannot confirm an undelivered candidate', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      final started = Completer<void>();
      final pending = Completer<bool>();
      validate = (_) {
        started.complete();
        return pending.future;
      };
      final sub = edit().listen((_) => fail('late summary'));
      await started.future;
      expect(tx.proposal, isNull);
      sub.pause();
      pending.complete(true);
      await Future<void>.delayed(Duration.zero);
      expect(tx.proposal, isNull);
      await sub.cancel();
      expect(tx.valid, isFalse);
    });

    test('one edit owns validation and confirmation', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      validate = (_) async {
        expect(tx.proposal, isNull);
        await expectLater(edit().single, throwsA(AiFault.referenceChanged));
        return true;
      };
      await edit().single;
      expect(checked, 1);
      expect(bodies, hasLength(2));
      expect(tx.confirm(tx.proposal!), _html.replaceFirst(before, after));
    });

    test('an immediate Stop releases the edit before network access', () async {
      final sub = edit().listen((_) => fail('late summary'));
      await sub.cancel();
      expect(tx.valid, isFalse);
      expect(bodies, isEmpty);
    });

    test('Stop during validation prevents repair and review', () async {
      reply = (i) => i == 1 ? inspectSpan() : propose(i);
      final started = Completer<void>();
      final pending = Completer<bool>();
      validate = (_) {
        started.complete();
        return pending.future;
      };
      final subscription = edit().listen((_) => fail('late candidate'));
      await started.future;
      await subscription.cancel();
      expect(tx.valid, isFalse);
      pending.complete(false);
      await Future<void>.delayed(Duration.zero);
      expect(bodies, hasLength(2));
    });
  });

  group('reviewed media', () {
    final png = File('test/fixtures/embeds/intake/corners.png').readAsBytesSync();
    late MediaValidation verify;
    late int checks;
    setUp(() {
      checks = 0;
      verify = (current, handoff) async {
        checks++;
        if (!current()) return false;
        handoff();
        return true;
      };
    });

    ChatMedia selection() => ChatMedia([
      (label: 'Image 1', image: png, text: null),
      (label: 'Handwriting · Crop 1', image: png, text: null),
      (label: 'Heart.pdf · p. 4 · text', image: null, text: 'Only these words'),
    ], verify);

    Stream<ChatEvent> submit({bool claude = false, bool named = false, String? model}) =>
        const AiClient().chat(
          ask(claude: claude, model: model),
          key: 'dummy-local',
          address: 'http://127.0.0.1:${server.port}',
          media: selection(),
          references: named ? refs : null,
        );

    for (final claude in [false, true]) {
      test('map proposals use one scoped tool and four reviewed pictures, claude=$claude', () async {
        reply = (_) {
          final messages = bodies.single['messages'] as List;
          final content = messages.last['content'] as List;
          final question = jsonDecode(content.first['text'] as String) as Map;
          final id = question['branch'][0][0] as int;
          return _reply(
            claude: claude,
            name: 'propose_map',
            arguments: '{"changes":[{"action":"add","target":$id,"heading":"Leaflets"}]}',
          );
        };
        final event = await const AiClient().chat(
          ask(claude: claude),
          key: 'dummy-local',
          address: 'http://127.0.0.1:${server.port}',
          media: ChatMedia([for (var i = 1; i <= 4; i++) (label: 'Image $i', image: png, text: null)], verify),
          tool: MapRequest('[[7,null,"Valve /home/student/private.png",false]]', () => active),
        ).single;
        expect((event as ChatAnswer).text, '[["add",7,"Leaflets"]]');
        final body = bodies.single;
        expect(body['tools'], hasLength(1));
        expect(jsonEncode(body['tool_choice']), contains('propose_map'));
        expect(jsonEncode(body), contains('Valve'));
        expect(jsonEncode(body), isNot(contains('[7,null')));
        expect(jsonEncode(body), isNot(contains('private.png')));
        expect(base64Encode(png).allMatches(jsonEncode(body)), hasLength(4));
      });

      test('a revoked map cannot accept a late tool result, claude=$claude', () async {
        reply = (_) {
          active = false;
          return _reply(claude: claude, name: 'propose_map',
              arguments: '{"changes":[{"action":"root","target":0,"heading":"Valves"}]}');
        };
        await expectLater(const AiClient().chat(
          ask(claude: claude),
          key: 'dummy-local',
          address: 'http://127.0.0.1:${server.port}',
          tool: MapRequest(null, () => active),
        ), emitsError(AiFault.referenceChanged));
      });

      test('only explicit pixels and literal reviewed text leave the device, claude=$claude', () async {
        reply = (_) => _reply(claude: claude);
        final answer = await submit(claude: claude).single as ChatAnswer;
        expect(checks, 2);
        expect(bodies, hasLength(1));
        final body = bodies.single;
        expect(body.containsKey('tools'), isFalse);
        final parts = body['messages'].last['content'] as List;
        expect(parts, hasLength(6));
        expect(parts.first, {'type': 'text', 'text': 'Which word?'});
        for (final (i, label) in [(1, 'Image 1'), (3, 'Handwriting · Crop 1')]) {
          expect(parts[i], {'type': 'text', 'text': label});
          expect(parts[i + 1], claude
              ? {'type': 'image', 'source': {'type': 'base64', 'media_type': 'image/png', 'data': base64Encode(png)}}
              : {'type': 'image_url', 'image_url': {'url': 'data:image/png;base64,${base64Encode(png)}'}});
        }
        expect(parts.last, {'type': 'text', 'text': 'Heart.pdf · p. 4 · text\nOnly these words'});
        for (final secret in ['corners.png', 'fixtures/', token, 'alpha', 'Notes', 'file://']) {
          expect(jsonEncode(body), isNot(contains(secret)));
        }
        final request = ask(claude: claude);
        final next = ChatRequest('Next', service: request.service, model: request.model, history: [answer]);
        expect(next.body('http://127.0.0.1:${server.port}')['messages'], [
          if (!claude) {'role': 'system', 'content': ChatRequest.answerInstructions},
          {'role': 'user', 'content': 'Next'},
        ]);
      });
    }

    test('selection freezes the exact bytes and drops ancillary PNG metadata', () {
      final extra = utf8.encode('private.png');
      final input = Uint8List.fromList([
        ...png.take(33), 0, 0, 0, extra.length, ...ascii.encode('tEXt'), ...extra, 0, 0, 0, 0, ...png.skip(33),
      ]);
      final frozen = ChatMedia([(label: 'Image 1', image: input, text: null)], verify);
      input.fillRange(0, input.length, 0);
      expect(frozen.content('Ask', true).last['source'],
          {'type': 'base64', 'media_type': 'image/png', 'data': base64Encode(png)});
    });

    test('removed image stays out of the outgoing request', () async {
      final selected = <ChatAttachment>[
        for (var i = 1; i <= 4; i++) (label: 'Image $i', image: png, text: null),
      ]..removeAt(1);
      reply = (_) => _reply();
      await const AiClient().chat(
        ask(),
        key: 'dummy-local',
        address: 'http://127.0.0.1:${server.port}',
        media: ChatMedia(selected, verify),
      ).single;
      final parts = bodies.single['messages'].last['content'] as List;
      expect(parts.where((part) => part['type'] == 'image_url'), hasLength(3));
      expect(parts.where((part) => part['type'] == 'text').map((part) => part['text']),
          ['Which word?', 'Image 1', 'Image 3', 'Image 4']);
    });

    test('a stale response is discarded even after a successful POST', () async {
      verify = (current, handoff) async {
        if (++checks == 2) return false;
        handoff();
        handoff();
        return true;
      };
      reply = (_) => _reply();
      await expectLater(submit().single, throwsA(AiFault.referenceChanged));
      expect(checks, 2);
      expect(bodies, hasLength(1));
    });

    test('media grants no tools on its own', () async {
      reply = (_) => _reply(arguments: read());
      await expectLater(submit().single, throwsA(AiFault.malformed));
      expect(bodies, hasLength(1));
    });

    test('a named tool can read only the selected name and each handoff rechecks', () async {
      reply = (i) => i == 1 ? _reply(arguments: read()) : _reply();
      await submit(named: true).single;
      expect(checks, 4);
      expect(bodies, hasLength(2));
      expect(bodies.first['tools'], hasLength(2));
      expect(jsonEncode(bodies.first), isNot(contains('alpha')));
      expect(jsonEncode(bodies.last), contains('alpha'));
      final parts = bodies.first['messages'].last['content'] as List;
      expect(jsonDecode(parts.first['text'])['references'], [
        {'id': token, 'name': 'Notes', 'type': 'text'},
      ]);
    });

    test('failed validation after a named read blocks the second POST', () async {
      verify = (current, handoff) async {
        if (++checks == 3) return false;
        handoff();
        return true;
      };
      reply = (i) => i == 1 ? _reply(arguments: read()) : _reply();
      await expectLater(submit(named: true).single, throwsA(AiFault.referenceChanged));
      expect(checks, 3);
      expect(bodies, hasLength(1));
    });

    test('Stop inside the final asynchronous check prevents handoff', () async {
      final started = Completer<void>();
      final pending = Completer<void>();
      final done = Completer<void>();
      verify = (current, handoff) async {
        started.complete();
        await pending.future;
        expect(current(), isFalse);
        handoff();
        done.complete();
        return true;
      };
      final sub = submit().listen((_) => fail('late media'));
      await started.future;
      await sub.cancel();
      pending.complete();
      await done.future;
      expect(bodies, isEmpty);
    });

    test('validation success without handoff cannot send', () async {
      verify = (_, _) async => true;
      await expectLater(submit().single, throwsA(AiFault.referenceChanged));
      expect(bodies, isEmpty);
    });

    test('unpriced media never falls back to plain text', () async {
      await expectLater(submit(model: 'unknown').single, throwsA(AiFault.referenceUnavailable));
      expect(bodies, isEmpty);
    });

    test('reject paths, malformed pixels and aggregate overload before dispatch', () {
      for (final item in <ChatAttachment>[
        (label: '/home/private.png', image: png, text: null),
        (label: 'Page', image: null, text: 'file:///home/private.pdf'),
        (label: 'Page', image: null, text: 'See docs/local.pdf'),
        (label: 'Page', image: null, text: 'Save /home/me/private.pdf first'),
        (label: 'Page', image: null, text: 'Restore ~/backups/plan.pdf'),
        (label: 'Page', image: null, text: 'Copy ./notes and ../secrets'),
        (label: 'Page', image: null, text: 'Open C:/Users/me/plan.pdf'),
        (label: 'Page', image: null, text: 'x' * 17000),
        (label: 'Page', image: Uint8List(32), text: null),
        (label: 'Page', image: Uint8List((4 << 20) + 1), text: null),
        (label: 'Page', image: png, text: 'another payload'),
      ]) {
        expect(() => ChatMedia([item], verify), throwsA(isA<AiFault>()));
      }
      expect(() => ChatMedia(List.filled(21, (label: 'Image', image: png, text: null)), verify),
          throwsA(AiFault.referenceLimit));
      expect(() => ChatMedia(List.filled(2, (label: 'Page', image: null, text: 'x' * 9000)), verify),
          throwsA(AiFault.referenceLimit));
    });

    test('a reviewed fraction keeps its exact text through dispatch', () {
      const words = 'risk 3/4 in adults';
      final media = ChatMedia([(label: 'Reader.pdf · p. 2 · text', image: null, text: words)], verify);
      expect(media.content('Ask', true).last['text'], 'Reader.pdf · p. 2 · text\nrisk 3/4 in adults');
    });

    test('relative, scheme-less and tilde-rooted path shapes stay declined', () {
      for (final text in [
        'see docs/local',
        'home/me/secret',
        '.git/config',
        'at/usr/bin',
        'example.com/path',
        'docs/local.workbookx',
        'a//b',
        'C:Users',
        'Restore ~/backups/plan.pdf',
        '~me/secret',
        'read 1/2.5 dilution',
      ]) {
        expect(ChatMedia.excerptSensitive(text), isTrue, reason: text);
        expect(() => ChatMedia([(label: 'Page', image: null, text: text)], verify), throwsA(isA<AiFault>()), reason: text);
      }
    });

    test('approximation and fraction prose stays shareable', () {
      for (final text in [
        '~400 bpm',
        '~50% of adults',
        '~3/4 of adults',
        'risk 3/4 in adults',
        'km/h and TCP/IP limits',
        'on 12/25/2024 we ship',
        'the ratio is 3/4.',
      ]) {
        expect(ChatMedia.excerptSensitive(text), isFalse, reason: text);
      }
      const words = '~400 bpm at rest, risk 3/4 in adults';
      final media = ChatMedia([(label: 'Reader.pdf · p. 2 · text', image: null, text: words)], verify);
      expect(media.content('Ask', true).last['text'], 'Reader.pdf · p. 2 · text\n~400 bpm at rest, risk 3/4 in adults');
    });
  });
}
