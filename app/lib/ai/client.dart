import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'answer.dart';
import 'chat.dart';
import 'chat_media.dart';
import 'chat_tools.dart';
import 'reference_read.dart';
import 'reference_turn.dart';
import 'service.dart';
import 'visual_proposal.dart';

class AiClient {
  const AiClient({
    this.timeout = const Duration(seconds: 60),
    this.silence = const Duration(minutes: 5),
    this.chatDeadline = const Duration(minutes: 5),
  });
  final Duration timeout;
  final Duration silence;
  final Duration chatDeadline;

  Stream<ChatEvent> chat(
    ChatRequest request, {
    String key = '',
    String? address,
    ReferenceRequest? references,
    ChatTool? tool,
    Future<bool> Function()? sameAccount,
    WritingRequest? writing,
    ChatMedia? media,
    bool Function()? guard,
  }) {
    if (guard != null && (references != null || media != null || tool != null || writing != null)) {
      return Stream.error(AiFault.referenceChanged);
    }
    if (references != null || media != null || tool != null ||
        writing != null && ReferenceTurn.supports(request.service, request.model)) {
      return _scoped(request, key, address,
          references: references, media: media, tool: tool, writing: writing, sameAccount: sameAccount);
    }
    if (writing != null) {
      request = ChatRequest(request.question, service: request.service, model: request.model,
          instructions: '${writing.instructions(false)}\n${request.instructions ?? ''}');
    }
    bool current() => writing?.current() ?? guard?.call() ?? true;
    final controller = StreamController<ChatEvent>(sync: true);
    controller.onListen = () async {
      await Future<void>.value();
      if (!controller.hasListener) return;
      final client = HttpClient()..userAgent = null;
      final deadline = Timer(chatDeadline, () {
        client.close(force: true);
        if (controller.hasListener) controller.addError(AiFault.timeout);
        unawaited(controller.close());
      });
      controller.onCancel = () {
        deadline.cancel();
        client.close(force: true);
      };
      try {
        final endpoint = address ?? request.service.address;
        if (key.trim().isEmpty && !request.service.customAddress) throw AiFault.wrongKey;
        final body = request.body(endpoint);
        final response = await _open(
          client,
          request.service,
          key,
          endpoint,
          body,
          guard: current,
          cancelled: () => !controller.hasListener || controller.isClosed,
        );
        final reader = ChatReader(request, endpoint, key);
        await for (final (error, data) in _events(_bounded(response, 2 * 1024 * 1024))) {
          if (!controller.hasListener || controller.isClosed) return;
          if (!current()) throw AiFault.referenceChanged;
          final event = reader.accept(data, error);
          if (event is ChatAnswer) deadline.cancel();
          if (writing != null) {
            if (event is! ChatAnswer) continue;
            final proposal = writing.structured(event);
            if (key.isNotEmpty && proposal.text.contains(key)) throw AiFault.malformed;
            controller.add(proposal);
            return;
          }
          if (event is ChatAnswer) {
            if (reader.tail.isNotEmpty) controller.add(ChatDelta(reader.tail));
            if (!controller.hasListener) return;
          }
          if (event != null) controller.add(event);
          if (event is ChatAnswer || !controller.hasListener) return;
        }
        throw AiFault.malformed;
      } catch (error) {
        if (controller.hasListener && !controller.isClosed) {
          controller.addError(_fault(error));
        }
      } finally {
        deadline.cancel();
        client.close(force: true);
        await controller.close();
      }
    };
    return controller.stream;
  }

  Stream<ChatAnswer> editVisual(
    ChatRequest request,
    VisualTransaction transaction, {
    required Future<bool> Function(String code) validate,
    ChatMedia? media,
    String key = '',
    String? address,
  }) => _scoped(request, key, address, transaction: transaction, validate: validate, media: media);

  Stream<ChatAnswer> _scoped(
    ChatRequest request,
    String key,
    String? address, {
    ReferenceRequest? references,
    ChatTool? tool,
    Future<bool> Function()? sameAccount,
    WritingRequest? writing,
    ChatMedia? media,
    VisualTransaction? transaction,
    Future<bool> Function(String code)? validate,
  }) {
    final controller = StreamController<ChatAnswer>(sync: true);
    final cancelled = Completer<void>();
    VisualEdit? owner;
    Completer<void>? resumed;
    controller.onResume = () {
      resumed?.complete();
      resumed = null;
    };
    void revoke() {
      references?.cancel();
      owner?.cancel();
      if (!cancelled.isCompleted) cancelled.complete();
    }

    controller.onCancel = revoke;
    controller.onListen = () async {
      try {
        if (transaction != null) owner = VisualEdit(transaction);
      } catch (error) {
        await Future<void>.value();
        if (controller.hasListener) controller.addError(_fault(error));
        await controller.close();
        return;
      }
      final edit = owner;
      await Future<void>.value();
      if (!controller.hasListener) return;
      final client = HttpClient()..userAgent = null;
      final elapsed = Stopwatch()..start();
      final deadline = Timer(chatDeadline, () {
        revoke();
        client.close(force: true);
        if (controller.hasListener) controller.addError(AiFault.timeout);
        unawaited(controller.close());
      });
      controller.onCancel = () {
        revoke();
        deadline.cancel();
        client.close(force: true);
      };
      try {
        final endpoint = address ?? request.service.address;
        final turn = ReferenceTurn(request, references, key, edit: edit, media: media, tool: tool, writing: writing);
        if (key.trim().isEmpty) throw AiFault.wrongKey;
        bool stopped() => cancelled.isCompleted || elapsed.elapsed >= chatDeadline;
        final catalog = request.service == AiService.openRouter && tool != null;
        if (catalog) {
          await _requireTools(client, key, endpoint, request.model, () => stopped() || !turn.valid);
        }
        var recheckAccount = catalog;
        var remaining = 128 * 1024;
        while (!stopped()) {
          if (!turn.valid) throw AiFault.referenceChanged;
          if (recheckAccount && sameAccount != null && !await sameAccount()) {
            throw AiFault.referenceChanged;
          }
          recheckAccount = tool != null;
          if (stopped()) break;
          final body = turn.body();
          final response = await _open(
            client,
            request.service,
            key,
            endpoint,
            body,
            cancelled: () => !turn.valid || stopped(),
            media: media,
          );
          final bytes = <int>[];
          await for (final chunk in response.timeout(silence)) {
            remaining -= chunk.length;
            if (remaining < 0) throw AiFault.referenceLimit;
            bytes.addAll(chunk);
          }
          if (stopped()) break;
          ChatAnswer? acceptedAnswer;
          void accept() => acceptedAnswer = turn.accept(utf8.decode(bytes));
          if (media == null) {
            accept();
          } else {
            await media.handoff(() => !stopped() && turn.valid, accept);
          }
          var answer = acceptedAnswer;
          final candidate = edit?.proposal;
          if (edit != null) {
            if (candidate == null) continue;
            if (!edit.valid) throw AiFault.referenceChanged;
            if (stopped()) break;
            final accepted = await Future.any([validate!(candidate.code), cancelled.future.then((_) => false)]);
            if (stopped()) break;
            if (!edit.valid || !identical(candidate, edit.proposal)) throw AiFault.referenceChanged;
            if (!accepted) {
              turn.repair(candidate);
              continue;
            }
            answer = turn.reviewed();
          }
          if (answer == null) continue;
          while (controller.isPaused && !stopped()) {
            final ready = resumed = Completer<void>();
            await Future.any([ready.future, cancelled.future]);
          }
          if (stopped()) break;
          if (!turn.valid) throw AiFault.referenceChanged;
          if (stopped()) break;
          if (candidate != null) edit!.publish(candidate);
          deadline.cancel();
          controller.add(answer);
          return;
        }
        throw AiFault.timeout;
      } catch (error) {
        if (controller.hasListener && !controller.isClosed) {
          final stale = (error == AiFault.timeout || error is TimeoutException || error is SocketException) &&
              !(edit?.valid ?? references?.valid ?? tool?.current() ?? writing?.current() ?? true);
          revoke();
          controller.addError(stale ? AiFault.referenceChanged : _fault(error));
        }
      } finally {
        revoke();
        deadline.cancel();
        client.close(force: true);
        await controller.close();
      }
    };
    return controller.stream;
  }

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
    await for (final (_, data) in _events(response)) {
      if (!controller.hasListener) throw AiFault.malformed;
      final event = reader.accept(data);
      if (event is VisualAnswer) return event;
      if (event != null) controller.add(event);
    }
    throw reader.endFault;
  }

  Stream<List<int>> _bounded(HttpClientResponse response, int remaining) {
    return response.map((bytes) {
      remaining -= bytes.length;
      if (remaining < 0) throw AiFault.tooLarge;
      return bytes;
    });
  }

  Stream<(bool, String)> _events(Stream<List<int>> response) async* {
    bool error = false;
    final data = <String>[];
    await for (final line in response.timeout(silence).transform(utf8.decoder).transform(const LineSplitter())) {
      if (line.startsWith('data:')) {
        data.add(line.substring(5).trimLeft());
      } else if (line.startsWith('event:')) {
        error = line.substring(6).trim() == 'error';
      } else if (line.isEmpty) {
        if (data.isNotEmpty || error) yield (error, data.join('\n'));
        error = false;
        data.clear();
      }
    }
  }

  Future<void> _requireTools(
    HttpClient client, String key, String endpoint, String model, bool Function() cancelled,
  ) async {
    try {
      final response = await _open(client, AiService.openRouter, key, endpoint, null, cancelled: cancelled);
      final chunks = _bounded(response, 4 << 20).timeout(timeout).map((bytes) {
        if (cancelled()) throw AiFault.timeout;
        return bytes;
      });
      final data = decodeScopedObject(await utf8.decoder.bind(chunks).join());
      if (data['data'] is! List) throw AiFault.referenceUnavailable;
      final models = (data['data'] as List).whereType<Map>().where((entry) => entry['id'] == model);
      if (models.length != 1) throw AiFault.referenceUnavailable;
      final parameters = models.single['supported_parameters'];
      if (parameters is! List || !parameters.contains('tools')) throw AiFault.referenceUnavailable;
    } on FormatException {
      throw AiFault.referenceUnavailable;
    } on AiFault catch (fault) {
      if (fault == AiFault.tooLarge || fault == AiFault.malformed) throw AiFault.referenceUnavailable;
      rethrow;
    }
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
    Map<String, Object>? request, {
    bool Function()? cancelled,
    bool Function()? guard,
    ChatMedia? media,
  }) async {
    final base = Uri.tryParse(address ?? service.address);
    if (base == null || base.host.isEmpty || base.userInfo.isNotEmpty || base.hasQuery || base.hasFragment) {
      throw AiFault.address;
    }
    final local = const {'localhost', '127.0.0.1', '::1'}.contains(base.host);
    if (base.scheme != 'https' && !(local && base.scheme == 'http')) throw AiFault.address;
    if (media != null && !local && address != service.address) throw AiFault.address;
    final claude = service == AiService.claude;
    final route = request == null
        ? 'models'
        : claude
        ? 'messages'
        : 'chat/completions';
    final uri = base.replace(path: '${base.path.replaceFirst(RegExp(r'/+$'), '')}/$route');
    final http = await client.openUrl(request == null ? 'GET' : 'POST', uri).timeout(timeout);
    if (media != null) http.done.ignore();
    final bytes = request == null ? null : utf8.encode(jsonEncode(request));
    late Future<HttpClientResponse> sent;
    void dispatch() {
      if (cancelled?.call() == true) throw AiFault.timeout;
      http.followRedirects = false;
      if (claude) http.headers.set('anthropic-version', '2026-10-21');
      if (key.isNotEmpty) {
        if (claude) {
          http.headers.set('x-api-key', key);
        } else {
          http.headers.set('Authorization', 'Bearer $key');
        }
      }
      if (bytes != null) {
        http.headers.contentType = ContentType.json;
        if (guard?.call() == false) throw AiFault.referenceChanged;
        http.add(bytes);
      }
      sent = http.close().timeout(request == null ? timeout : silence);
      if (media != null) sent.ignore();
    }

    try {
      if (media == null) {
        dispatch();
      } else {
        await media.handoff(() => cancelled?.call() != true, dispatch);
      }
    } catch (_) {
      http.done.ignore();
      http.abort();
      rethrow;
    }
    final response = await sent;
    if (response.statusCode != 200) {
      if (response.statusCode >= 300 && response.statusCode < 400) throw AiFault.address;
      Object? error;
      try {
        final body = jsonDecode(await utf8.decoder.bind(_bounded(response, 64 * 1024).timeout(timeout)).join());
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
    ReferenceFailure.stale => AiFault.referenceChanged,
    ReferenceFailure.limit => AiFault.referenceLimit,
    ReferenceFailure.denied => AiFault.malformed,
    TimeoutException() => AiFault.timeout,
    SocketException() => AiFault.offline,
    HandshakeException() => AiFault.address,
    _ => AiFault.malformed,
  };
}
