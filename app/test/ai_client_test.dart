import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/answer.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/service.dart';
import 'package:test/test.dart';

const secret = 'dummy-key-for-loopback';
const html = '<html>✨</html>';
const chat = VisualRequest('red', service: AiService.openAI, model: 'test');
const client = AiClient();

String frame(Object value) => 'data: ${jsonEncode(value)}\r\n\r\n';
String chunk(String text, {String? finish}) => frame({
  'choices': [
    {
      'delta': {'content': text},
      'finish_reason': finish,
    },
  ],
});
const done = 'data: [DONE]\n\n';

void main() {
  late HttpServer server;
  late String address;
  late FutureOr<void> Function(HttpRequest) handle;
  late int hits;

  setUp(() async {
    hits = 0;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    address = 'http://127.0.0.1:${server.port}/v1';
    server.listen((req) async {
      hits++;
      await handle(req);
      await req.response.close();
    });
  });
  tearDown(() => server.close(force: true));
  Stream<VisualEvent> send([VisualRequest request = chat]) => client.generate(request, key: secret, address: address);

  test('closing a prompt cancels a pending model list', () async {
    final cancel = Completer<void>();
    final release = Completer<void>();
    handle = (req) async {
      cancel.complete();
      await release.future;
    };
    try {
      final check = client.checkKey(AiService.other, secret, address: address, cancel: cancel.future);
      await expectLater(check.timeout(const Duration(seconds: 2)), throwsA(isA<AiFault>()));
    } finally {
      release.complete();
    }
  });

  for (final request in [chat, const VisualRequest('red')]) {
    final claude = request.service == AiService.claude;
    final thinking = claude
        ? frame({
            'type': 'content_block_delta',
            'delta': {'type': 'thinking_delta', 'thinking': 'thinking'},
          })
        : [
                {'reasoning': 'thinking', 'content': ''},
                {'reasoning_content': 'thinking'},
              ]
              .map(
                (delta) => frame({
                  'choices': [
                    {'delta': delta},
                  ],
                }),
              )
              .join();

    test('${request.service} accepts a long page after thinking', () async {
      final page = '<html>${' abc' * 25000}</html>';
      handle = (req) async {
        final response = req.response..bufferOutput = false;
        if (claude) {
          response.write(
            frame({
              'type': 'message_start',
              'message': {
                'usage': {'input_tokens': 10},
              },
            }),
          );
        }
        response.write(': working\n\n$thinking' * 100);
        await response.flush();
        await Future<void>.delayed(const Duration(milliseconds: 60));
        response.write(
          claude
              ? [
                  {
                    'type': 'content_block_delta',
                    'delta': {'type': 'text_delta', 'text': page},
                  },
                  {
                    'type': 'message_delta',
                    'delta': {'stop_reason': 'end_turn'},
                    'usage': {'output_tokens': 30000},
                  },
                  {'type': 'message_stop'},
                ].map(frame).join()
              : chunk(page, finish: 'stop') +
                    frame({
                      'choices': [],
                      'usage': {'prompt_tokens': 10, 'completion_tokens': 30000},
                    }) +
                    done,
        );
      };
      final events = await send(request).toList();
      final answer = events.last as VisualAnswer;
      expect((answer.code, answer.outputTokens), (page, 30000));
      expect((events.first as VisualProgress).tokens, greaterThan(0));
    });

    test('${request.service} cancels during thinking', () async {
      final started = Completer<void>();
      final closed = Completer<void>();
      handle = (req) async {
        final socket = await req.response.detachSocket(writeHeaders: false);
        socket.write('HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n$thinking');
        await socket.flush();
        started.complete();
        await socket.drain<void>();
        socket.destroy();
        closed.complete();
      };
      final subscription = send(request).listen((_) => fail('No page yet'));
      await started.future;
      await Future<void>.delayed(const Duration(milliseconds: 60));
      await subscription.cancel();
      await closed.future.timeout(const Duration(seconds: 2));
    });
  }

  test('Claude sends only rules, words and existing code, and accounts for cumulative usage', () async {
    const request = VisualRequest('red', code: html);
    expect(request.maximumDollars, 1.29);
    expect(VisualRequest('a' * 30000).maximumDollars, greaterThan(1.29));
    handle = (req) async {
      expect(req.uri.path, '/v1/messages');
      expect(req.headers.value('x-api-key'), secret);
      expect(req.headers.value('anthropic-version'), '2026-10-21');
      expect(jsonDecode(await utf8.decoder.bind(req).join()), {
        'model': 'claude-opus-5-6',
        'system': visualRules,
        'stream': true,
        'max_tokens': 64000,
        'messages': [
          {'role': 'user', 'content': 'red\n\nCurrent HTML:\n$html'},
        ],
      });
      req.response.add(
        utf8.encode(
          [
            {
              'type': 'message_start',
              'message': {
                'usage': {'input_tokens': 100},
              },
            },
            {
              'type': 'content_block_delta',
              'delta': {'type': 'text_delta', 'text': html},
            },
            {
              'type': 'message_delta',
              'delta': {'stop_reason': 'end_turn'},
              'usage': {'output_tokens': 20},
            },
            {'type': 'message_stop'},
          ].map(frame).join(),
        ),
      );
    };
    final events = await send(request).toList();
    expect((events.first as VisualProgress).estimated, true);
    final answer = events.last as VisualAnswer;
    expect((answer.code, answer.inputTokens, answer.outputTokens, answer.dollars), (html, 100, 20, 0.0008));
  });

  test('chat sends one prompt and receives usage separately', () async {
    handle = (req) async {
      expect(req.uri.path, '/v1/chat/completions');
      expect(req.headers.value('authorization'), 'Bearer $secret');
      expect(jsonDecode(await utf8.decoder.bind(req).join()), {
        'model': 'test',
        'stream': true,
        'stream_options': {'include_usage': true},
        'messages': [
          {'role': 'system', 'content': visualRules},
          {'role': 'user', 'content': 'red'},
        ],
      });
      req.response.add(
        utf8.encode(
          chunk('<html>') +
              chunk('✨</html>', finish: 'stop') +
              frame({
                'choices': [],
                'usage': {'prompt_tokens': 4, 'completion_tokens': 5},
              }) +
              done,
        ),
      );
    };
    final answer = await send().last as VisualAnswer;
    expect((answer.code, answer.inputTokens, answer.outputTokens, answer.dollars), (html, 4, 5, null));
    expect(chat.maximumDollars, isNull);
    expect(const VisualRequest('red', service: AiService.openAI, model: 'gpt-4.1-mini').maximumDollars, isNull);
  });

  test('OpenRouter supplies cost', () async {
    handle = (req) => req.response.add(
      utf8.encode(
        chunk(html, finish: 'stop') +
            frame({
              'choices': [],
              'usage': {'prompt_tokens': 1, 'completion_tokens': 2, 'cost': 0.012},
            }) +
            done,
      ),
    );
    final answer =
        await send(const VisualRequest('red', service: AiService.openRouter, model: 'a')).last as VisualAnswer;
    expect(answer.dollars, 0.012);
  });

  test('check fetches models only', () async {
    handle = (req) async {
      expect((req.method, req.uri.path, await req.isEmpty), ('GET', '/v1/models', true));
      req.response.write('{"data":[]}');
    };
    await client.checkKey(AiService.google, secret, address: address);
    expect(hits, 1);
  });

  for (final (status, code, fault) in [
    (401, '', AiFault.wrongKey),
    (402, '', AiFault.quota),
    (429, 'insufficient_quota', AiFault.quota),
    (429, '', AiFault.rateLimit),
    (500, '', AiFault.server),
    (404, '', AiFault.address),
    (307, '', AiFault.address),
  ]) {
    test('$status $code is redacted and never retried', () async {
      handle = (req) {
        req.response.statusCode = status;
        req.response.headers.set('location', 'http://localhost:${server.port}/elsewhere');
        req.response.write(
          jsonEncode({
            'error': {'code': code, 'message': secret},
          }),
        );
      };
      await expectLater(send().last, throwsA(same(fault)));
      expect(hits, 1);
    });
  }

  for (final (body, fault) in [
    (chunk(html, finish: 'length'), AiFault.capped),
    (chunk('', finish: 'content_filter'), AiFault.refused),
    (chunk('', finish: 'stop'), AiFault.empty),
    (chunk('Sorry', finish: 'stop'), AiFault.noPage),
    (chunk('<html>', finish: 'stop'), AiFault.incomplete),
    (chunk('<html>${'é' * 100000}</html>', finish: 'stop'), AiFault.tooLarge),
    ('data: $secret\n\n', AiFault.malformed),
    (chunk(html), AiFault.malformed),
  ]) {
    test('rejects $fault ${body.length}', () async {
      handle = (req) => req.response.add(utf8.encode(body + done));
      await expectLater(send().last, throwsA(same(fault)));
    });
  }

  test('cancel closes the socket before any late event', () async {
    final closed = Completer<void>();
    handle = (req) async {
      final socket = await req.response.detachSocket(writeHeaders: false);
      socket.write('HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n${chunk("<html>")}');
      await socket.drain<void>();
      socket.destroy();
      closed.complete();
    };
    expect(await send().first, isA<VisualProgress>());
    await closed.future.timeout(const Duration(seconds: 2));
  });

  test('keeps the doctype and root attributes inside prose', () async {
    const code = '<!DOCTYPE html>\n<HTML lang="en">green</HTML>';
    handle = (req) => req.response.write(chunk('Updated: $code Done.', finish: 'stop') + done);
    expect((await send().last as VisualAnswer).code, code);
  });

  for (final page in ['Here it is: $html Done.', 'Here:\n```html\n$html\n```\nDone.']) {
    test('extracts one page from $page', () async {
      handle = (req) => req.response.add(utf8.encode(chunk(page, finish: 'stop') + done));
      expect((await send().last as VisualAnswer).code, html);
      expect(hits, 1);
    });
  }

  test('a fenced answer and a trailing empty chunk still make a visual', () async {
    handle = (req) =>
        req.response.add(utf8.encode(chunk('```html\n$html\n```', finish: 'stop') + chunk('', finish: 'stop') + done));
    expect((await send().last as VisualAnswer).code, html);
  });

  test('unknown Claude events are passed over', () async {
    handle = (req) => req.response.add(
      utf8.encode(
        [
          {
            'type': 'message_start',
            'message': {
              'usage': {'input_tokens': 10},
            },
          },
          {'type': 'later_addition'},
          {
            'type': 'content_block_delta',
            'delta': {'type': 'text_delta', 'text': html},
          },
          {
            'type': 'message_delta',
            'delta': {'stop_reason': 'end_turn'},
            'usage': {'output_tokens': 5},
          },
          {'type': 'message_stop'},
        ].map(frame).join(),
      ),
    );
    expect((await send(const VisualRequest('red')).last as VisualAnswer).code, html);
  });

  test('silent peer times out', () async {
    handle = (req) => Future<void>.delayed(const Duration(milliseconds: 300));
    await expectLater(
      const AiClient(silence: Duration(milliseconds: 100)).generate(chat, address: address).last,
      throwsA(AiFault.timeout),
    );
  });

  test('unreachable loopback port is offline', () async {
    await server.close(force: true);
    await expectLater(send().last, throwsA(AiFault.offline));
  });

  test('plaintext checks parsed host', () async {
    for (final address in [
      'http://localhost.invalid',
      'http://localhost@remote.invalid',
      'http://[::2]',
      'ftp://localhost',
    ]) {
      await expectLater(client.checkKey(AiService.other, secret, address: address), throwsA(AiFault.address));
    }
  });

  test('current Claude version rejects refused answers', () async {
    handle = (req) {
      expect(req.headers.value('anthropic-version'), '2026-10-21');
      req.response.write(
        frame({
          'type': 'message_delta',
          'delta': {'stop_reason': 'refusal'},
        }),
      );
    };
    await expectLater(send(const VisualRequest('red')).last, throwsA(AiFault.refused));
  });

  test('echoed credentials cannot reach a visual', () async {
    handle = (req) => req.response.write(chunk('<html>$secret</html>', finish: 'stop') + done);
    await expectLater(send().last, throwsA(AiFault.malformed));
  });

  test('multiple documents cannot reach a visual', () async {
    handle = (req) => req.response.add(utf8.encode(chunk('$html$html', finish: 'stop') + done));
    await expectLater(send().last, throwsA(AiFault.multiplePages));
  });

  test('cached input is charged separately', () async {
    handle = (req) => req.response.add(
      utf8.encode(
        chunk(html, finish: 'stop') +
            frame({
              'choices': [],
              'usage': {
                'prompt_tokens': 2000,
                'completion_tokens': 500,
                'prompt_tokens_details': {'cached_tokens': 1000},
              },
            }) +
            done,
      ),
    );
    final answer =
        await send(const VisualRequest('red', service: AiService.openAI, model: 'gpt-4.1-mini')).last as VisualAnswer;
    expect(answer.dollars, closeTo(0.0013, 1e-10));
  });
}
