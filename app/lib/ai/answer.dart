import 'dart:convert';

import 'service.dart';

sealed class VisualEvent {}

class VisualFixing extends VisualEvent {}

class VisualProgress extends VisualEvent {
  VisualProgress(this.tokens, {required this.estimated});
  final int tokens;
  final bool estimated;
}

class VisualAnswer extends VisualEvent {
  VisualAnswer(this.code, this.inputTokens, this.outputTokens, this.dollars);
  final String code;
  final int? inputTokens;
  final int? outputTokens;
  final double? dollars;
}

AiFault responseFault(int status, Object? error) {
  final detail = error is Map ? [error['type'], error['code'], error['message']].join(' ').toLowerCase() : '';
  if (status == 402 ||
      RegExp(
        'insufficient_quota|billing|credit balance|insufficient funds|exceeded your current quota',
      ).hasMatch(detail)) {
    return AiFault.quota;
  }
  if (status == 401 ||
      status == 403 ||
      detail.contains('authentication_error') ||
      detail.contains('api key not valid')) {
    return AiFault.wrongKey;
  }
  if (status == 429 || detail.contains('rate_limit')) return AiFault.rateLimit;
  if (status == 404 && detail.contains('no endpoints found that')) return AiFault.referenceUnavailable;
  if (status == 404 || status >= 300 && status < 400) return AiFault.address;
  if (status >= 500 || detail.contains('overloaded') || detail.contains('api_error')) return AiFault.server;
  return AiFault.malformed;
}

AiFault? choiceFault(Map choice) {
  final error = choice['error'];
  if (error == null && choice['finish_reason'] != 'error') return null;
  final code = error is Map ? error['code'] : null;
  return responseFault(code is int ? code : 500, error);
}

class TokenUsage {
  int? input;
  int? output;
  int cached = 0;
  int cacheWrites = 0;
  double? _price;
  int? _uncached;

  void readCompatible(Map usage, AiService service) {
    input = usage['prompt_tokens'] as int;
    final reported = usage['prompt_tokens_details']?['cached_tokens'] as int?;
    cached = reported ?? 0;
    _uncached = reported == null ? null : input! - reported;
    output = usage['completion_tokens'] as int;
    if (service == AiService.openRouter) _price = (usage['cost'] as num?)?.toDouble();
  }

  bool continues(TokenUsage previous) {
    if (input! < (previous.input ?? 0) || output! < (previous.output ?? 0) || cached < previous.cached) return false;
    _uncached ??= previous._uncached;
    if ((_uncached ?? 0) < (previous._uncached ?? 0)) return false;
    final price = previous._price;
    if (price == null) return true;
    if (_price == null || _price! < price) return false;
    return input != previous.input || output != previous.output || _price == price;
  }

  bool get valid =>
      cached >= 0 && (input ?? 0) >= cached && (output ?? 0) >= 0 && (_price ?? 0).isFinite && (_price ?? 0) >= 0;

  double? dollars(AiService service, String model) {
    if (!valid || cacheWrites > 0) return null;
    return _price ?? (input == null || output == null ? null : service.cost(model, input!, output!, cached: cached));
  }
}

final _pageStart = RegExp(r'(?:<!doctype\s+html\s*>\s*)?<html(?:\s[^>]*)?>', caseSensitive: false);
final _pageEnd = RegExp(r'</html\s*>', caseSensitive: false);

class AnswerReader {
  AnswerReader(this.request, {this.previous});
  final VisualProgress? previous;
  final VisualRequest request;
  final _code = StringBuffer();
  int _bytes = 0;
  int _thinkingBytes = 0;
  final _usage = TokenUsage();
  bool _finished = false;
  bool _capped = false;
  bool providerError = false;

  String get reply => _code.toString();
  AiFault get endFault => _capped ? AiFault.capped : AiFault.malformed;
  double? get dollars => _usage.dollars(request.service, request.model);

  VisualEvent? accept(String data) {
    final claude = request.service == AiService.claude;
    if (!claude && data == '[DONE]') return _answer();
    final event = jsonDecode(data) as Map;
    if (event['error'] case final Map error) {
      providerError = true;
      throw responseFault(error['code'] is int ? error['code'] : 0, error);
    }
    if (claude) {
      switch (event['type']) {
        case 'message_start':
          final usage = event['message']['usage'];
          _usage.cached = usage['cache_read_input_tokens'] as int? ?? 0;
          _usage.input = (usage['input_tokens'] as int) + _usage.cached;
          return null;
        case 'content_block_delta':
          final delta = event['delta'];
          if (delta['type'] == 'thinking_delta') return _append('', thinking: delta['thinking'] as String);
          if (delta['type'] == 'text_delta') return _append(delta['text'] as String);
          return null;
        case 'message_delta':
          _finish(event['delta']['stop_reason']);
          _usage.output = event['usage']['output_tokens'] as int;
          return progress;
        case 'message_stop':
          return _answer();
        default:
          return null;
      }
    }

    if (event['usage'] case final Map usage) {
      _usage.readCompatible(usage, request.service);
    }
    final choices = event['choices'] as List;
    if (choices.isEmpty) return progress;
    final choice = choices.single as Map;
    final delta = choice['delta'] as Map?;
    if (delta?['refusal'] != null) throw AiFault.refused;
    if (choice['finish_reason'] != null) _finish(choice['finish_reason']);
    final content = delta?['content'];
    if (content != null && content is! String || delta == null && !_finished) throw AiFault.malformed;
    for (final field in const ['reasoning', 'reasoning_content', 'thinking']) {
      if (delta?[field] case final String text when text.isNotEmpty) return _append(content ?? '', thinking: text);
    }
    if (delta?['reasoning_details'] case final List details) {
      for (final part in details.whereType<Map>()) {
        if ((part['text'] ?? part['summary']) case final String text) _thinkingBytes += utf8.encode(text).length;
      }
    }
    return _append(content ?? '');
  }

  void _finish(String? reason) {
    switch (reason) {
      case 'length':
      case 'max_tokens':
        _capped = true;
        _finished = true;
      case 'refusal':
      case 'content_filter':
        throw AiFault.refused;
      case 'stop':
      case 'end_turn':
        _finished = true;
      default:
        throw AiFault.malformed;
    }
  }

  VisualProgress? get progress {
    final reported = (_usage.output ?? 0) > 0;
    final tokens = reported ? _usage.output! : ((_bytes + _thinkingBytes) / 4).ceil();
    if (tokens == 0) return null;
    return VisualProgress(tokens + (previous?.tokens ?? 0), estimated: !reported || previous?.estimated == true);
  }

  VisualProgress? _append(String text, {String thinking = ''}) {
    _thinkingBytes += utf8.encode(thinking).length;
    _bytes += utf8.encode(text).length;
    _code.write(text);
    return progress;
  }

  VisualAnswer _answer() {
    if (_capped) throw AiFault.capped;
    if (_bytes > 200000) throw AiFault.tooLarge;
    if (!_finished || request.service == AiService.claude && (_usage.input == null || _usage.output == null)) {
      throw AiFault.malformed;
    }
    if (!_usage.valid) throw AiFault.malformed;
    final reply = _code.toString().trim();
    if (reply.isEmpty) throw AiFault.empty;
    final starts = _pageStart.allMatches(reply).take(2).toList();
    final ends = _pageEnd.allMatches(reply).take(2).toList();
    if (starts.isEmpty && ends.isEmpty) throw AiFault.noPage;
    if (starts.length > 1 || ends.length > 1) throw AiFault.multiplePages;
    if (starts.isEmpty || ends.isEmpty || starts.first.end > ends.first.start) throw AiFault.incomplete;
    final html = reply.substring(starts.first.start, ends.first.end);
    return VisualAnswer(html, _usage.input, _usage.output, dollars);
  }
}
