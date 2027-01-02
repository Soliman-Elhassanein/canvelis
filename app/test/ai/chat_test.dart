import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/service.dart';
import 'package:test/test.dart';

import '../support/openrouter_reply.dart';

const key = 'dummy-loopback-only';
const done = 'data: [DONE]\n\n';
String event(Object data) => 'data: ${jsonEncode(data)}\r\n\r\n';
String choice(Map delta, [String? finish]) => event({
  'choices': [
    {'index': 0, 'delta': delta, 'finish_reason': finish},
  ],
});
String text(String content, [String? finish]) => choice({'content': content}, finish);
String claude(String type, [Map fields = const {}]) => event({'type': type, ...fields});
final start = claude('message_start', {
  'message': {
    'role': 'assistant',
    'usage': {'input_tokens': 5, 'cache_read_input_tokens': 2},
  },
});
final block = claude('content_block_start', {
  'index': 0,
  'content_block': {'type': 'text', 'text': ''},
});
final delta = claude('content_block_delta', {
  'index': 0,
  'delta': {'type': 'text_delta', 'text': 'Yes ✨'},
});
final closeBlock = claude('content_block_stop', {'index': 0});
final endTurn = claude('message_delta', {
  'delta': {'stop_reason': 'end_turn'},
  'usage': {'output_tokens': 3},
});
final stop = claude('message_stop');
final complete = '$start$block$delta$closeBlock$endTurn$stop';

void main() {
  late HttpServer server;
  late String url;
  late FutureOr<void> Function(HttpRequest) respond;
  late List<Map> bodies;
  const client = AiClient();

  setUp(() async {
    bodies = [];
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    url = 'http://127.0.0.1:${server.port}/v1';
    respond = (req) => req.response.write('${text("yes", "stop")}$done');
    server.listen((req) async {
      try {
        bodies.add(jsonDecode(await utf8.decoder.bind(req).join()));
        await respond(req);
        await req.response.close();
      } on SocketException {
        return;
      }
    });
  });
  tearDown(() => server.close(force: true));

  ChatRequest ask({
    String question = 'why',
    String? instructions,
    List<ChatAnswer> history = const [],
    AiService service = AiService.openAI,
    String model = 'gpt-4.1-mini',
  }) => ChatRequest(question, service: service, model: model, instructions: instructions, history: history);
  Stream<ChatEvent> send(ChatRequest request, {String? address, String secret = key, AiClient via = client}) =>
      via.chat(request, address: address ?? url, key: secret);

  for (final service in AiService.values) {
    test('$service sends two plain turns, keeps the skill local to the first and streams text only', () async {
      final anthropic = service == AiService.claude;
      final model = anthropic ? defaultModel : 'gpt-4.1-mini';
      respond = (req) async {
        expect(req.uri.path, anthropic ? '/v1/messages' : '/v1/chat/completions');
        expect(req.headers.value(anthropic ? 'x-api-key' : 'authorization'), anthropic ? key : 'Bearer $key');
        final answer = anthropic
            ? complete
            : '${choice({"reasoning": "private"})}${text("Yes ")}${text("✨", "stop")}$done';
        final bytes = utf8.encode(answer);
        final split = bytes.indexOf(0xe2) + 1;
        req.response
          ..bufferOutput = false
          ..add(bytes.take(split).toList());
        await req.response.flush();
        req.response.add(bytes.sublist(split));
      };
      final events = await send(ask(service: service, model: model, instructions: 'Use examples')).toList();
      final answer = events.last as ChatAnswer;
      expect(events.whereType<ChatDelta>().map((e) => e.text).join(), 'Yes ✨');
      expect(answer.text, 'Yes ✨');
      expect(answer.question, 'why');
      expect(answer.inputTokens, anthropic ? 7 : null);
      expect(answer.outputTokens, anthropic ? 3 : null);
      expect(answer.dollars, anthropic ? closeTo(80.4 / 1000000, 1e-12) : isNull);
      final history = [answer];
      final next = ask(question: 'how', service: service, model: model, history: history);
      history.clear();
      await send(next).last;
      expect(bodies, hasLength(2));
      expect(bodies.first['model'], model);
      expect(bodies.first['stream'], true);
      expect(bodies.first[service == AiService.openAI ? 'max_completion_tokens' : 'max_tokens'], 4096);
      expect(bodies.first['system'] ?? bodies.first['messages'].first['content'], ChatRequest.answerPrompt('Use examples'));
      if (anthropic) expect(bodies.last['system'], ChatRequest.answerInstructions);
      expect(bodies.last['messages'], [
        if (!anthropic) {'role': 'system', 'content': ChatRequest.answerInstructions},
        {'role': 'user', 'content': 'why'},
        {'role': 'assistant', 'content': 'Yes ✨'},
        {'role': 'user', 'content': 'how'},
      ]);
      expect(jsonEncode(bodies.last), isNot(contains('Use examples')));
      for (final value in [key, 'HTML', 'private', 'tools']) {
        expect(jsonEncode(bodies), isNot(contains(value)));
      }
    });
  }

  test('a plain turn carries the default answer instructions with the syntax the app renders', () async {
    for (final (service, model) in [(AiService.openAI, 'gpt-4.1-mini'), (AiService.claude, defaultModel)]) {
      bodies.clear();
      if (service == AiService.claude) respond = (req) => req.response.write(complete);
      await send(ask(question: 'derive it', service: service, model: model)).last;
      expect(bodies, hasLength(1));
      final body = bodies.single;
      final system = service == AiService.claude ? body['system'] : (body['messages'] as List).first['content'];
      expect(system, ChatRequest.answerInstructions);
      expect((body['messages'] as List).last, {'role': 'user', 'content': 'derive it'});
      expect(jsonEncode(body), contains('mermaid'));
    }
  });

  test('a user skill keeps priority over the default answer instructions', () async {
    await send(ask(instructions: 'Use examples')).last;
    expect(bodies.single['messages'].first, {'role': 'system', 'content': ChatRequest.answerPrompt('Use examples')});
    expect(jsonEncode(bodies.single), isNot(contains('mermaid')));
    expect(jsonEncode(bodies.single), contains('Canvelis assistant'));
  });

  test('bounded complete pairs cannot cross model, service or endpoint boundaries', () async {
    final answer = await send(ask()).last as ChatAnswer;
    await send(ask(history: List.filled(20, answer))).last;
    expect(bodies.last['messages'], hasLength(18));
    final large = await send(ask(question: 'q' * 18000)).last as ChatAnswer;
    await send(ask(question: 'f' * 18000, history: [answer, large])).last;
    expect(bodies.last['messages'], hasLength(2));
    await send(ask(history: [answer], model: 'changed')).last;
    await send(
      ask(history: [answer], service: AiService.other),
      secret: '',
    ).last;
    await send(ask(history: [answer]), address: '$url/other').last;
    for (final body in bodies.skip(4)) {
      expect(body['messages'], hasLength(2));
    }
  });

  test('a scoped writing turn never enters a later serialized body', () async {
    final answer = await send(ask()).last as ChatAnswer;
    final scoped = ChatAnswer.scoped('Shorten this text.\n\nheart', 'shorter heart', null, null, null);
    await send(ask(question: 'next', history: [answer, scoped])).last;
    expect(bodies.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'next'},
    ]);
    expect(jsonEncode(bodies.last), isNot(contains('heart')));
    expect(jsonEncode(bodies.last), isNot(contains('shorter')));
    expect(jsonEncode(bodies.last), isNot(contains('yes')));
  });

  test('invalid or oversized current input never leaves the device', () async {
    for (final item in [ask(question: '✨' * 12000), ask(instructions: '\n' * 17000)]) {
      await expectLater(send(item).last, throwsA(AiFault.tooLarge));
    }
    await expectLater(send(ask(), secret: '').last, throwsA(AiFault.wrongKey));
    await expectLater(send(ask(question: '  ')).last, throwsA(AiFault.empty));
    await expectLater(send(ask(model: '')).last, throwsA(AiFault.address));
    expect(bodies, isEmpty);
  });

  test('compatible usage is optional and billing can be unknown', () async {
    respond = (req) => req.response.write(
      '${text("ok", "stop")}${event({
        "choices": [],
        "usage": {
          "prompt_tokens": 10,
          "completion_tokens": 5,
          "prompt_tokens_details": {"cached_tokens": 2},
        },
      })}$done',
    );
    final known = await send(ask()).last as ChatAnswer;
    expect(known.dollars, closeTo(11.4 / 1000000, 1e-12));
    final unknown = await send(ask(model: 'unknown')).last as ChatAnswer;
    expect(unknown.inputTokens, 10);
    expect(unknown.dollars, isNull);
  });

  final clean = text('ok', 'stop');
  String chunk(String id, String content, {bool end = false}) => event({
    'id': id,
    'choices': [
      {
        'delta': {'content': content},
        if (end) 'finish_reason': 'stop',
      },
    ],
  });
  String usage(int input, int output, {int? cached, int? total, double? cost}) => event({
    'choices': [],
    'usage': {
      'prompt_tokens': input,
      'completion_tokens': output,
      if (cached != null) 'prompt_tokens_details': {'cached_tokens': cached},
      'total_tokens': ?total,
      'cost': ?cost,
    },
  });

  for (final failure in {
    'mixed completions': chunk('A', 'stale') + chunk('B', 'fresh', end: true),
    'usage regression': clean + usage(4000, 4000) + usage(1, 1),
    'output regression': clean + usage(4, 3) + usage(4, 2),
    'input regression': clean + usage(4, 3) + usage(3, 4),
    'uncached regression': clean + usage(4000, 1, cached: 0) + usage(4000, 1, cached: 4000),
    'uncached regression after omission': clean + usage(4, 1, cached: 0) + usage(4, 2) + usage(4, 3, cached: 4),
    'cache regression': clean + usage(4, 3, cached: 2) + usage(4, 4, cached: 1),
    'contradictory total': clean + usage(4, 3, total: 6),
    'contradictory price': clean + usage(4, 3, cost: 0.2) + usage(4, 3, cost: 0.1),
  }.entries) {
    test('rejects ${failure.key} before returning a turn', () async {
      respond = (req) => req.response.write('${failure.value}$done');
      await expectLater(send(ask(service: AiService.openRouter)).last, throwsA(AiFault.malformed));
    });
  }

  test('cache detail may first appear in a later usage update', () async {
    respond = (req) => req.response.write(clean + usage(4, 1) + usage(4, 1, cached: 4) + done);
    final answer = await send(ask()).last as ChatAnswer;
    expect(answer.inputTokens, 4);
  });

  test('Claude rejects a floating cache count equal to the initial integer', () async {
    final end = claude('message_delta', {
      'delta': {'stop_reason': 'end_turn'},
      'usage': {'output_tokens': 3, 'cache_read_input_tokens': 2.0},
    });
    respond = (req) => req.response.write('$start$block$delta$closeBlock$end$stop');
    await expectLater(send(ask(service: AiService.claude)).last, throwsA(AiFault.malformed));
  });

  test('one completion can repeat counts and advance cumulative usage', () async {
    respond = (req) => req.response.write(
      chunk('A', 'first') + chunk('A', ' last', end: true) + usage(4, 2) + usage(4, 2) + usage(4, 3) + done,
    );
    final answer = await send(ask()).last as ChatAnswer;
    expect(answer.text, 'first last');
    expect(answer.outputTokens, 3);
  });

  for (final (count, fault) in [(-1, AiFault.malformed), (4097, AiFault.capped), (4, AiFault.malformed)]) {
    test('Claude rejects invalid or later reduced initial output $count', () async {
      final first = claude('message_start', {
        'message': {
          'role': 'assistant',
          'usage': {'input_tokens': 2, 'output_tokens': count},
        },
      });
      respond = (req) => req.response.write('$first$block$delta$closeBlock$endTurn$stop');
      await expectLater(send(ask(service: AiService.claude)).last, throwsA(fault));
    });
  }

  final cases = <(String, AiFault)>[
    (clean, AiFault.malformed),
    ('${text("ok")}$done', AiFault.malformed),
    ('${text("", "stop")}$done', AiFault.empty),
    ('${text("partial", "length")}$done', AiFault.capped),
    ('${choice({"refusal": "no", "content": "partial"}, "stop")}$done', AiFault.refused),
    (
      '${choice({
        "tool_calls": [{}],
        "content": "partial",
      }, "stop")}$done',
      AiFault.malformed,
    ),
    (
      '${event({
        "error": {"code": 429},
        "choices": [],
      })}$clean$done',
      AiFault.rateLimit,
    ),
    ('${event({"error": "no"})}$clean$done', AiFault.malformed),
    ('$clean${text("after")}$done', AiFault.malformed),
    (
      '$clean${event({
        "choices": [],
        "usage": {"prompt_tokens": 1, "completion_tokens": -1},
      })}$done',
      AiFault.malformed,
    ),
    ('${text("✨" * 22000, "stop")}$done', AiFault.tooLarge),
    ('data: ${"x" * 2100000}', AiFault.tooLarge),
    ('$start$block$delta$stop', AiFault.malformed),
    ('$start$block$delta$closeBlock$endTurn', AiFault.malformed),
    (
      '$start$block$delta$closeBlock${claude("message_delta", {
        "delta": {"stop_reason": "refusal"},
      })}$stop',
      AiFault.refused,
    ),
    (
      '$start$block$delta$closeBlock${claude("error", {
        "error": {"type": "overloaded_error"},
      })}$stop',
      AiFault.server,
    ),
  ];
  for (final (i, (wire, fault)) in cases.indexed) {
    test('invalid stream $i fails once without retry or answer', () async {
      respond = (req) => req.response.write(wire);
      final events = <ChatEvent>[];
      final request = ask(service: wire.startsWith(start) ? AiService.claude : AiService.openAI);
      await expectLater(send(request).forEach(events.add), throwsA(fault));
      expect(events.whereType<ChatAnswer>(), isEmpty);
      expect(bodies, hasLength(1));
    });
  }

  test('split key echo cannot escape in streamed text', () async {
    respond = (req) => req.response.write('${text("hi dummy-loop")}${text("back-only", "stop")}$done');
    final events = <ChatEvent>[];
    await expectLater(send(ask()).forEach(events.add), throwsA(AiFault.malformed));
    expect(events.whereType<ChatDelta>().map((e) => e.text).join(), 'hi ');
  });

  test('refuses redirects and bounds error bodies', () async {
    respond = (req) => req.response
      ..statusCode = 307
      ..headers.set('location', '$url/other');
    await expectLater(send(ask()).last, throwsA(AiFault.address));
    respond = (req) => req.response
      ..statusCode = 500
      ..write('x' * 70000);
    await expectLater(send(ask()).last, throwsA(AiFault.tooLarge));
    expect(bodies, hasLength(2));
  });

  test('Stop during streaming ignores late completion and opens no retry', () async {
    final release = Completer<void>();
    respond = (req) async {
      req.response
        ..bufferOutput = false
        ..write(text('partial'));
      await req.response.flush();
      await release.future;
      req.response.write('$clean$done');
    };
    final first = Completer<void>();
    final events = <ChatEvent>[];
    final sub = send(ask()).listen((e) {
      events.add(e);
      first.complete();
    });
    await first.future.timeout(const Duration(seconds: 3));
    await sub.cancel();
    release.complete();
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(events.single, isA<ChatDelta>());
    expect(bodies, hasLength(1));
  });

  test('silence and total deadline stop stalled and trickling responses', () async {
    const short = Duration(milliseconds: 150);
    final release = Completer<void>();
    respond = (req) => release.future;
    await expectLater(send(ask(), via: const AiClient(silence: short)).last, throwsA(AiFault.timeout));
    release.complete();
    respond = (req) async {
      req.response.bufferOutput = false;
      for (var i = 0; i < 15; i++) {
        req.response.write(': still working\n\n');
        await req.response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 25));
      }
    };
    await expectLater(send(ask(), via: const AiClient(chatDeadline: short)).last, throwsA(AiFault.timeout));
    expect(bodies, hasLength(2));
  });
  test('a final partial key prefix is ordinary answer text', () async {
    respond = (req) => req.response.write('${text("added", "stop")}$done');
    final events = await send(ask()).toList();
    expect(events.whereType<ChatDelta>().map((e) => e.text).join(), 'added');
    expect((events.last as ChatAnswer).text, 'added');
  });

  test('the provider cannot exceed the declared token limit', () async {
    respond = (req) => req.response.write(
      '$clean${event({
        'choices': [],
        'usage': {'prompt_tokens': 1, 'completion_tokens': 4097},
      })}$done',
    );
    await expectLater(send(ask()).last, throwsA(AiFault.capped));
  });

  test('OpenRouter reports a price even on an otherwise unpriced model', () async {
    respond = (req) => req.response.write(
      '$clean${event({
        'choices': [],
        'usage': {'prompt_tokens': 1, 'completion_tokens': 1, 'cost': 0.0003},
      })}$done',
    );
    final answer = await send(ask(service: AiService.openRouter)).last as ChatAnswer;
    expect(answer.dollars, 0.0003);
  });

  for (final reason in [null, 'stop']) {
    test('OpenRouter usage may trail the answer with an empty choice, reason=$reason', () async {
      respond = (req) => req.response.write(openRouterStream('Hello', trailingReason: reason));
      final events = await send(ask(service: AiService.openRouter, model: openRouterModel)).toList();
      final answer = events.last as ChatAnswer;
      expect(events.whereType<ChatDelta>().map((e) => e.text).join(), 'Hello');
      expect((answer.text, answer.outputTokens, answer.dollars), ('Hello', 120, 0.00031));
    });
  }

  for (final (name, fault, frame) in [
    ('rate limit', AiFault.rateLimit, {'error': {'code': 429, 'message': 'Slow down'}, 'finish_reason': 'error'}),
    ('unnamed provider failure', AiFault.server, {'error': {'message': 'Provider returned error'}, 'finish_reason': 'error'}),
    ('bare error finish', AiFault.server, {'finish_reason': 'error'}),
  ]) {
    test('OpenRouter stream choice reports a $name', () async {
      respond = (req) => req.response.write(text('Partial') + event({
        'choices': [
          {'index': 0, 'delta': {'content': ''}, ...frame},
        ],
      }));
      await expectLater(send(ask(service: AiService.openRouter)).last, throwsA(fault));
    });
  }

  test('text after the finish is still rejected', () async {
    respond = (req) => req.response.write(openRouterStream('Hello', trailing: ' again'));
    await expectLater(send(ask(service: AiService.openRouter)).last, throwsA(AiFault.malformed));
    respond = (req) => req.response.write(openRouterStream('Hello'));
    await expectLater(send(ask()).last, throwsA(AiFault.malformed));
  });

  test('no request is dispatched if Stop immediately follows listen', () async {
    final sub = send(ask()).listen((_) => fail('Unexpected answer'));
    await sub.cancel();
    await Future<void>.delayed(const Duration(milliseconds: 40));
    expect(bodies, isEmpty);
  });

  test('Stop closes the socket even before response headers arrive', () async {
    final ready = Completer<void>();
    final closed = Completer<void>();
    respond = (req) async {
      final socket = await req.response.detachSocket(writeHeaders: false);
      ready.complete();
      await socket.drain<void>();
      socket.destroy();
      closed.complete();
    };
    final sub = send(ask()).listen((_) => fail('Unexpected answer'));
    await ready.future.timeout(const Duration(seconds: 2));
    await sub.cancel();
    await closed.future.timeout(const Duration(seconds: 2));
    expect(bodies, hasLength(1));
  });

  test('a named error event cannot validate a successful looking body', () async {
    respond = (req) => req.response.write('event: error\n$clean$done');
    await expectLater(send(ask()).last, throwsA(AiFault.malformed));
  });

  test('Claude can omit usage but cannot send malformed usage', () async {
    final first = claude('message_start', {
      'message': {'role': 'assistant'},
    });
    final end = claude('message_delta', {
      'delta': {'stop_reason': 'end_turn'},
    });
    respond = (req) => req.response.write('$first$block$delta$closeBlock$end$stop');
    final answer = await send(ask(service: AiService.claude)).last as ChatAnswer;
    expect(answer.dollars, isNull);
    final broken = claude('message_start', {
      'message': {'role': 'assistant', 'usage': 'broken'},
    });
    respond = (req) => req.response.write('$broken$block$delta$closeBlock$end$stop');
    await expectLater(send(ask(service: AiService.claude)).last, throwsA(AiFault.malformed));
  });

  test('cache writes count as input without guessing a price', () async {
    final header = claude('message_start', {
      'message': {
        'role': 'assistant',
        'usage': {'input_tokens': 2, 'cache_creation_input_tokens': 6, 'cache_read_input_tokens': 3},
      },
    });
    respond = (req) => req.response.write('$header$block$delta$closeBlock$endTurn$stop');
    final answer = await send(ask(service: AiService.claude, model: defaultModel)).last as ChatAnswer;
    expect(answer.inputTokens, 11);
    expect(answer.dollars, isNull);
  });

  test('a custom endpoint without a key receives no authorization header', () async {
    respond = (req) {
      expect(req.headers.value('authorization'), isNull);
      expect(req.headers.value('x-api-key'), isNull);
      req.response.write('$clean$done');
    };
    final custom = ask(service: AiService.other);
    final prior = await send(custom, secret: '').last as ChatAnswer;
    final changed = await send(custom, address: '$url/second', secret: '').last as ChatAnswer;
    await send(
      ask(service: AiService.other, history: [prior, changed]),
      secret: '',
    ).last;
    expect(bodies.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'why'},
    ]);
  });
}
