import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'answer.dart';
import 'service.dart';

class AiClient {
  const AiClient({this.timeout = const Duration(seconds: 60), this.silence = const Duration(minutes: 5)});
  final Duration timeout;
  final Duration silence;

  Stream<VisualEvent> generate(
    VisualRequest request, {
    String key = '',
    String? address,
    Future<String?> Function(String)? checkPage,
  }) {
    final client = HttpClient()..userAgent = null;
    final controller = StreamController<VisualEvent>(sync: true);
    controller.onCancel = () => client.close(force: true);
    controller.onListen = () async {
      try {
        ({String answer, String message})? repair;
        double? spent = 0;
        VisualProgress? previous;
        while (controller.hasListener) {
          final response = await _open(client, request.service, key, address, request.body(repair: repair));
          final reader = AnswerReader(request, previous: previous);
          VisualAnswer? answer;
          late final String problem;
          try {
            answer = await _read(response, reader, controller);
          } catch (error) {
            final fault = _fault(error);
            if (repair != null || !controller.hasListener || reader.providerError) throw fault;
            if (fault == AiFault.malformed && reader.reply.isEmpty) throw fault;
            problem = _repairMessage(fault);
          }
          if (!controller.hasListener) return;
          if (key.isNotEmpty && reader.reply.contains(key)) throw AiFault.malformed;
          if (answer != null) {
            final error = await checkPage?.call(answer.code);
            if (!controller.hasListener) return;
            if (error == null) {
              final cost = answer.dollars;
              controller.add(
                VisualAnswer(
                  answer.code,
                  answer.inputTokens,
                  answer.outputTokens,
                  spent == null || cost == null ? null : spent + cost,
                ),
              );
              return;
            }
            if (repair != null || key.isNotEmpty && error.contains(key)) throw AiFault.malformed;
            problem = 'The script failed while loading: $error\nFix it and return one complete HTML page.';
          }
          previous = reader.progress;
          spent = reader.dollars;
          repair = (answer: reader.reply, message: problem);
          controller.add(VisualFixing());
        }
      } catch (error) {
        if (controller.hasListener) controller.addError(_fault(error));
      } finally {
        client.close(force: true);
        await controller.close();
      }
    };
    return controller.stream;
  }

  String _repairMessage(AiFault fault) {
    final reason = switch (fault) {
      AiFault.noPage => 'There was no HTML page.',
      AiFault.multiplePages => 'There was more than one HTML page.',
      AiFault.incomplete => 'The HTML page was incomplete.',
      AiFault.capped => 'The answer was cut short.',
      AiFault.tooLarge => 'The page exceeded 200,000 bytes.',
      AiFault.malformed => 'The answer could not be read.',
      _ => throw fault,
    };
    final shorter = fault == AiFault.capped || fault == AiFault.tooLarge;
    return '$reason Return one complete${shorter ? ', shorter' : ''} HTML page.';
  }

  Future<VisualAnswer> _read(
    HttpClientResponse response,
    AnswerReader reader,
    StreamController<VisualEvent> controller,
  ) async {
    final data = <String>[];
    await for (final line in response.timeout(silence).transform(utf8.decoder).transform(const LineSplitter())) {
      if (!controller.hasListener) throw AiFault.malformed;
      if (line.startsWith('data:')) {
        data.add(line.substring(5).trimLeft());
      } else if (line.isEmpty && data.isNotEmpty) {
        final event = reader.accept(data.join('\n'));
        data.clear();
        if (event is VisualAnswer) return event;
        if (event != null) controller.add(event);
      }
    }
    throw reader.endFault;
  }

  Future<void> checkKey(AiService service, String key, {String? address, Future<void>? cancel}) async {
    final client = HttpClient()..userAgent = null;
    unawaited(cancel?.then((_) => client.close(force: true)));
    try {
      final response = await _open(client, service, key, address, null);
      final models = jsonDecode(await utf8.decoder.bind(response.timeout(timeout)).join());
      if (models is! Map || models['data'] is! List) throw AiFault.malformed;
    } catch (error) {
      throw _fault(error);
    } finally {
      client.close(force: true);
    }
  }

  Future<HttpClientResponse> _open(
    HttpClient client,
    AiService service,
    String key,
    String? address,
    Map<String, Object>? request,
  ) async {
    final base = Uri.tryParse(address ?? service.address);
    if (base == null || base.host.isEmpty || base.userInfo.isNotEmpty || base.hasQuery || base.hasFragment) {
      throw AiFault.address;
    }
    final local = const {'localhost', '127.0.0.1', '::1'}.contains(base.host);
    if (base.scheme != 'https' && !(local && base.scheme == 'http')) throw AiFault.address;
    final claude = service == AiService.claude;
    final route = request == null
        ? 'models'
        : claude
        ? 'messages'
        : 'chat/completions';
    final uri = base.replace(path: '${base.path.replaceFirst(RegExp(r'/+$'), '')}/$route');
    final http = await client.openUrl(request == null ? 'GET' : 'POST', uri).timeout(timeout);
    http.followRedirects = false;
    if (claude) http.headers.set('anthropic-version', '2026-10-21');
    if (key.isNotEmpty) {
      if (claude) {
        http.headers.set('x-api-key', key);
      } else {
        http.headers.set('Authorization', 'Bearer $key');
      }
    }
    if (request != null) {
      http.headers.contentType = ContentType.json;
      http.add(utf8.encode(jsonEncode(request)));
    }
    final response = await http.close().timeout(request == null ? timeout : silence);
    if (response.statusCode != 200) {
      if (response.statusCode >= 300 && response.statusCode < 400) throw AiFault.address;
      Object? error;
      try {
        final body = jsonDecode(await utf8.decoder.bind(response.timeout(timeout)).join());
        if (body is Map) error = body['error'];
      } on FormatException {
        error = null;
      }
      throw responseFault(response.statusCode, error);
    }
    return response;
  }

  AiFault _fault(Object error) => switch (error) {
    AiFault fault => fault,
    TimeoutException() => AiFault.timeout,
    SocketException() => AiFault.offline,
    HandshakeException() => AiFault.address,
    _ => AiFault.malformed,
  };
}
