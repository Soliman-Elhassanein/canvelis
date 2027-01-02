import 'dart:convert';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/ai/service.dart';
import 'package:test/test.dart';

void main() {
  const service = AiService.openAI;
  const model = 'gpt-4.1-mini';
  final endpoint = service.address;
  ChatRequest request(String draft, {String? skill, List<ChatAnswer> history = const []}) =>
      ChatRequest(draft, service: service, model: model, instructions: skill, history: history);

  test('estimating a blank draft does not make it sendable', () {
    expect(request('').estimatedInputTokens(endpoint), 0);
    expect(() => request('').body(endpoint), throwsA(AiFault.empty));
    expect(request('abcd').estimatedInputTokens(endpoint), 9 + (utf8.encode(ChatRequest.answerInstructions).length + 3) ~/ 4);
    expect(request('abcd', skill: 'Explain simply').estimatedInputTokens(endpoint), 9 + (utf8.encode(ChatRequest.answerPrompt('Explain simply')).length + 3) ~/ 4);
    expect(request('界' * ChatRequest.inputBytes).estimatedInputTokens(endpoint), isNull);
  });

  test('a plain request estimates the default answer instructions it will send', () {
    final body = request('abcd').body(endpoint);
    expect((body['messages'] as List).first, {'role': 'system', 'content': ChatRequest.answerInstructions});
    expect(jsonEncode(body), contains('mermaid'));
    expect(request('abcd').estimatedInputTokens(endpoint), greaterThan(0));
    expect(request('').estimatedInputTokens(endpoint), 0);
  });

  test('claude estimates count the system prompt the request body sends', () {
    const claudeService = AiService.claude;
    const claudeModel = 'claude-test-model';
    final claudeEndpoint = claudeService.address;
    ChatRequest claude(String draft, {String? skill}) =>
        ChatRequest(draft, service: claudeService, model: claudeModel, instructions: skill);
    final body = claude('abcd', skill: 'Explain simply').body(claudeEndpoint);
    expect(body['system'], ChatRequest.answerPrompt('Explain simply'));
    expect((body['messages'] as List<Map<String, String>>).map((message) => message['role']), ['user']);
    expect(claude('abcd').body(claudeEndpoint)['system'], ChatRequest.answerInstructions);
    final plain = claude('abcd').estimatedInputTokens(claudeEndpoint)!;
    final skilled = claude('abcd', skill: 'Explain simply').estimatedInputTokens(claudeEndpoint)!;
    expect(plain, 9 + (utf8.encode(ChatRequest.answerInstructions).length + 3) ~/ 4);
    expect(skilled, 9 + (utf8.encode(ChatRequest.answerPrompt('Explain simply')).length + 3) ~/ 4);
  });

  test('estimate follows actual trimmed history and destination boundaries', () {
    final reader = ChatReader(request('first' * 100), endpoint, '');
    reader.accept(jsonEncode({
      'choices': [
        {
          'delta': {'content': 'answer'},
          'finish_reason': 'stop',
        },
      ],
    }), false);
    final answer = reader.accept('[DONE]', false) as ChatAnswer;
    int? estimate(int turns) => request('next', history: List.filled(turns, answer)).estimatedInputTokens(endpoint);
    expect(estimate(1), greaterThan(estimate(0)!));
    expect(estimate(9), estimate(8));
    expect(request('next', history: [answer]).estimatedInputTokens('another'), estimate(0));
    expect(request('next', history: [answer, ChatAnswer.scoped('secret', 'private', null, null, null)])
        .estimatedInputTokens(endpoint), estimate(0));
    final overhead = utf8.encode(jsonEncode(request('a').body(endpoint))).length - 1;
    final full = 'a' * (ChatRequest.inputBytes - overhead);
    expect(request('${full}a').estimatedInputTokens(endpoint), isNull);
    expect(request(full, history: [answer]).estimatedInputTokens(endpoint), request(full).estimatedInputTokens(endpoint));
    expect(request(full).estimatedInputTokens(endpoint), isNotNull);
  });
}
