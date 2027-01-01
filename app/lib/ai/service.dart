import 'dart:convert';
import 'dart:math';

enum AiService {
  claude('https://api.anthropic.com/v1'),
  openAI('https://api.openai.com/v1'),
  google('https://generativelanguage.googleapis.com/v1beta/openai'),
  openRouter('https://openrouter.ai/api/v1'),
  ollama('http://localhost:11434/v1'),
  lmStudio('http://localhost:1234/v1'),
  other('');

  const AiService(this.address);
  final String address;

  double? cost(String model, int input, int output, {int cached = 0}) {
    final price = _prices20261226[(this, model)];
    if (price == null) return null;
    return (price.input * (input - cached) + price.cached * cached + price.output * output) / 1000000;
  }

  bool get customAddress => this == other || this == ollama || this == lmStudio;
}

enum AiFault implements Exception {
  wrongKey,
  quota,
  rateLimit,
  offline,
  server,
  address,
  malformed,
  timeout,
  capped,
  refused,
  empty,
  incomplete,
  noPage,
  multiplePages,
  changed,
  saveFailed,
  tooLarge,
  storage,
  referenceUnavailable,
  referenceChanged,
  referenceLimit,
}

const visualRules =
    'Return only one complete HTML document, from <!doctype html> through </html>. '
    'Use no external files. Keep the document within 200000 UTF-8 bytes. '
    'Make it work from 320 px wide with both mouse and touch.';
const _claudeOutputLimit = 64000;
const defaultModel = 'claude-opus-5-6';

const _prices20261226 = {
  (AiService.claude, defaultModel): (input: 4.0, cached: 0.2, output: 20.0),
  (AiService.openAI, 'gpt-4.1-mini'): (input: 0.4, cached: 0.1, output: 1.6),
};

class VisualRequest {
  const VisualRequest(this.prompt, {this.code, this.model = defaultModel, this.service = AiService.claude});

  final String prompt;
  final String? code;
  final String model;
  final AiService service;

  String get _content => code == null ? prompt : '$prompt\n\nCurrent HTML:\n$code';

  double? cost(int input, int output, {int cached = 0}) => service.cost(model, input, output, cached: cached);

  double? get maximumDollars {
    if (service != AiService.claude) return null;
    final input = max(1500, utf8.encode(visualRules + _content).length + 100);
    final dollars = cost(input, _claudeOutputLimit);
    return dollars == null ? null : (dollars * 100).ceil() / 100;
  }

  Map<String, Object> body({({String answer, String message})? repair}) {
    final claude = service == AiService.claude;
    return {
      'model': model,
      'stream': true,
      if (claude) 'max_tokens': _claudeOutputLimit,
      if (claude) 'system': visualRules,
      if (!claude && service != AiService.openRouter) 'stream_options': {'include_usage': true},
      'messages': [
        if (!claude) {'role': 'system', 'content': visualRules},
        {'role': 'user', 'content': _content},
        if (repair != null) ...[
          if (repair.answer.isNotEmpty) {'role': 'assistant', 'content': repair.answer},
          {'role': 'user', 'content': repair.message},
        ],
      ],
    };
  }
}
