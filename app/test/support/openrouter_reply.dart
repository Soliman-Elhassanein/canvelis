import 'dart:convert';

const openRouterModel = 'deepseek/deepseek-v4.1-flash-1214';

const _usage = {
  'prompt_tokens': 300,
  'completion_tokens': 120,
  'total_tokens': 420,
  'cost': 0.00031,
  'is_byok': false,
  'prompt_tokens_details': {'cached_tokens': 0, 'cache_write_tokens': 0, 'audio_tokens': 0, 'video_tokens': 0},
  'cost_details': {'upstream_inference_cost': null},
  'completion_tokens_details': {'reasoning_tokens': 80, 'image_tokens': 0},
};

int mapAlias(Map body, [int row = 0]) {
  final content = (body['messages'] as List).last['content'];
  final text = content is String ? content : content.first['text'] as String;
  return jsonDecode(text)['branch'][row][0] as int;
}

String openRouterMap(List<Map<String, Object>> changes, {String id = 'call_00_a1B2'}) => jsonEncode({
  'id': 'gen-1',
  'provider': 'Upstream',
  'model': 'deepseek/deepseek-v4.1-flash',
  'object': 'chat.completion',
  'created': 1,
  'system_fingerprint': null,
  'choices': [
    {
      'index': 0,
      'logprobs': null,
      'finish_reason': 'tool_calls',
      'native_finish_reason': 'tool_calls',
      'message': {
        'role': 'assistant',
        'content': 'I will add it.',
        'refusal': null,
        'reasoning': 'private reasoning',
        'reasoning_details': [
          {'type': 'reasoning.text', 'text': 'private reasoning', 'format': 'unknown', 'index': 0},
        ],
        'tool_calls': [
          {
            'type': 'function',
            'index': 0,
            'id': id,
            'function': {'name': 'propose_map', 'arguments': jsonEncode({'changes': changes})},
          },
        ],
      },
    },
  ],
  'usage': _usage,
});

String openRouterStream(String text, {String trailing = '', Object? trailingReason}) {
  String chunk(Map<String, Object?> delta, {Object? reason, Map? usage}) => 'data: ${jsonEncode({
    'id': 'gen-2',
    'provider': 'Upstream',
    'model': 'deepseek/deepseek-v4.1-flash',
    'object': 'chat.completion.chunk',
    'created': 1,
    'choices': [
      {'index': 0, 'delta': delta, 'finish_reason': reason, 'native_finish_reason': reason, 'logprobs': null},
    ],
    'usage': ?usage,
  })}\n\n';
  return ': OPENROUTER PROCESSING\n\n'
      '${chunk({'role': 'assistant', 'content': '', 'reasoning': 'private reasoning'})}'
      '${chunk({'role': 'assistant', 'content': text})}'
      '${chunk({'role': 'assistant', 'content': ''}, reason: 'stop')}'
      '${chunk({'role': 'assistant', 'content': trailing}, reason: trailingReason, usage: _usage)}'
      'data: [DONE]\n\n';
}
