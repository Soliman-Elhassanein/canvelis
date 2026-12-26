import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'answer.dart';
import 'service.dart';

class AiClient {
  const AiClient({this.timeout = const Duration(seconds: 60), this.silence = const Duration(minutes: 5)});
  final Duration timeout;
  final Duration silence;

  Stream<VisualEvent> generate(VisualRequest request, {String key = '', String? address}) {
    final client = HttpClient()..userAgent = null;
    final controller = StreamController<VisualEvent>(sync: true);
    controller.onCancel = () => client.close(force: true);
    controller.onListen = () async {
      try {
        final response = await _open(client, request.service, key, address, request);
        final reader = AnswerReader(request);
        final data = <String>[];
        await for (final line in response.timeout(silence).transform(utf8.decoder).transform(const LineSplitter())) {
          if (!controller.hasListener) return;
          if (line.startsWith('data:')) {
            data.add(line.substring(5).trimLeft());
          } else if (line.isEmpty && data.isNotEmpty) {
            final event = reader.accept(data.join('\n'));
            data.clear();
            if (event is VisualAnswer && key.isNotEmpty && event.code.contains(key)) throw AiFault.malformed;
            if (event != null) controller.add(event);
            if (event is VisualAnswer || !controller.hasListener) return;
          }
        }
        throw AiFault.malformed;
      } catch (error) {
        if (controller.hasListener) controller.addError(_fault(error));
      } finally {
        client.close(force: true);
        await controller.close();
      }
    };
    return controller.stream;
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
    VisualRequest? request,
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
      http.add(utf8.encode(jsonEncode(request.body)));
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
