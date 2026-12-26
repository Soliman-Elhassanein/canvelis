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
  if (status == 404 || status >= 300 && status < 400) return AiFault.address;
  if (status >= 500 || detail.contains('overloaded') || detail.contains('api_error')) return AiFault.server;
  return AiFault.malformed;
}

final _pageStart = RegExp(r'(?:<!doctype\s+html\s*>\s*)?<html(?:\s[^>]*)?>', caseSensitive: false);
final _pageEnd = RegExp(r'</html\s*>', caseSensitive: false);

class AnswerReader {
  AnswerReader(this.request);
  final VisualRequest request;
  final _code = StringBuffer();
  int _bytes = 0;
  int? _input;
  int _cached = 0;
  int? _output;
  double? _cost;
  bool _finished = false;
  bool _capped = false;
  bool providerError = false;

  String get reply => _code.toString();
  AiFault get endFault => _capped ? AiFault.capped : AiFault.malformed;
  bool get _validUsage => _cached >= 0 && (_input ?? 0) >= _cached && (_output ?? 0) >= 0 && (_cost ?? 0) >= 0;

  double? get dollars {
    if (!_validUsage) return null;
    return _cost ?? (_input == null || _output == null ? null : request.cost(_input!, _output!, cached: _cached));
  }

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
          _cached = usage['cache_read_input_tokens'] as int? ?? 0;
          _input = (usage['input_tokens'] as int) + _cached;
          return null;
        case 'content_block_delta':
          final delta = event['delta'];
          if (delta['type'] == 'text_delta') return _append(delta['text'] as String);
          return null;
        case 'message_delta':
          _finish(event['delta']['stop_reason']);
          _output = event['usage']['output_tokens'] as int;
          return VisualProgress(_output!, estimated: false);
        case 'message_stop':
          return _answer();
        default:
          return null;
      }
    }

    if (event['usage'] case final Map usage) {
      _input = usage['prompt_tokens'] as int;
      _cached = usage['prompt_tokens_details']?['cached_tokens'] as int? ?? 0;
      _output = usage['completion_tokens'] as int;
      if (request.service == AiService.openRouter) _cost = (usage['cost'] as num?)?.toDouble();
    }
    final choices = event['choices'] as List;
    if (choices.isEmpty) return _output == null ? null : VisualProgress(_output!, estimated: false);
    final choice = choices.single as Map;
    final delta = choice['delta'] as Map?;
    if (delta?['refusal'] != null) throw AiFault.refused;
    if (choice['finish_reason'] != null) _finish(choice['finish_reason']);
    if (delta?['content'] case final String text) return _append(text);
    if (delta?['content'] != null || delta == null && !_finished) throw AiFault.malformed;
    return null;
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

  VisualProgress? _append(String text) {
    if (text.isEmpty) return null;
    _bytes += utf8.encode(text).length;
    _code.write(text);
    return VisualProgress(_output ?? (_bytes / 4).ceil(), estimated: _output == null);
  }

  VisualAnswer _answer() {
    if (_capped) throw AiFault.capped;
    if (_bytes > 200000) throw AiFault.tooLarge;
    if (!_finished || request.service == AiService.claude && (_input == null || _output == null)) {
      throw AiFault.malformed;
    }
    if (!_validUsage) throw AiFault.malformed;
    final reply = _code.toString().trim();
    if (reply.isEmpty) throw AiFault.empty;
    final starts = _pageStart.allMatches(reply).take(2).toList();
    final ends = _pageEnd.allMatches(reply).take(2).toList();
    if (starts.isEmpty && ends.isEmpty) throw AiFault.noPage;
    if (starts.length > 1 || ends.length > 1) throw AiFault.multiplePages;
    if (starts.isEmpty || ends.isEmpty || starts.first.end > ends.first.start) throw AiFault.incomplete;
    final html = reply.substring(starts.first.start, ends.first.end);
    return VisualAnswer(html, _input, _output, dollars);
  }
}
