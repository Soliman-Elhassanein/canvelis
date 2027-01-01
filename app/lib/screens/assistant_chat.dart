import 'dart:async';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:flutter/material.dart';

import 'answer_body.dart';
import '../ai/chat.dart';
import '../ai/chat_media.dart';
import '../ai/client.dart';
import '../ai/keys.dart';
import '../ai/labels.dart';
import '../ai/reference_read.dart';
import '../ai/reference_turn.dart';
import '../ai/service.dart';
import '../ai/visual_proposal.dart';
import '../ai/writing.dart';
import '../settings.dart';
import 'map_target.dart';

class VisualEditRequest {
  VisualEditRequest({
    required this.id,
    required this.name,
    required this.transaction,
    required this.ready,
    required this.validate,
    required this.apply,
    required this._release,
  });

  final int id;
  final String name;
  final VisualTransaction transaction;
  final bool Function() ready;
  final Future<bool> Function(String code) validate;
  final Future<bool> Function(VisualProposal proposal) apply;
  final VoidCallback _release;
  bool _released = false;

  void cancel() {
    if (_released) return;
    _released = true;
    transaction.cancel();
    _release();
  }
}

class AssistantChat extends ChangeNotifier {
  AssistantChat({this.onAccountChange});

  static const stalePdfText = 'Remove or reselect the linked PDF text. You can keep any snapshots.';

  final VoidCallback? onAccountChange;
  final _answers = <ChatAnswer>[];
  int _boundary = 0;
  int _turn = 0;
  ValueListenable<int>? _writes;
  Digest? _account;

  String? _address(DeviceSettings settings) {
    final service = settings.aiService;
    if (!service.customAddress) return null;
    return settings.aiAddress.isEmpty ? service.address : settings.aiAddress;
  }

  ValueListenable<int> watchAccount(DeviceSettings settings) {
    final writes = AiKeys().pendingWrites(settings.aiService, address: _address(settings));
    if (_writes != writes) {
      _forgetAccount();
      _writes = writes..addListener(_accountChanged);
    }
    return writes;
  }

  void _forgetAccount() {
    _writes?.removeListener(_accountChanged);
    _writes = null;
    _account = null;
  }

  StreamSubscription<ChatEvent>? _stream;
  ReferenceRequest? _references;
  String? _question;
  bool _hasMedia = false;
  MapTarget? _target;
  MapTarget? get target => _target;
  ({String changes, ChatAnswer summary})? _proposal;
  ChatAnswer? get preview => _proposal?.summary;

  ChatAnswer? _candidate;
  ChatAnswer? get candidate => _candidate;
  ChatAnswer? _mapAnswer;
  ChatAnswer? get mapAnswer => _mapAnswer;
  ChatAnswer? get offeredAnswer => _target != null && !busy && _proposal == null && _mapAnswer == null &&
      identical(_candidate, last) ? _candidate : null;

  void chooseAnswer(ChatAnswer? answer) {
    if (answer != null && (!identical(answer, offeredAnswer) || !_target!.request.current())) return;
    if (answer == null) cancelMedia();
    _mapAnswer = answer;
    notifyListeners();
  }

  void askMap(MapTarget target) {
    if (busy || _proposal != null) return;
    _mapAnswer = null;
    _target = target;
    error = null;
    notifyListeners();
  }

  bool confirmMap() {
    final proposal = _proposal;
    final map = _target;
    if (proposal == null || map == null) return false;
    final applied = map.request.current() && map.apply(proposal.changes);
    if (!applied) {
      notifyListeners();
      return false;
    }
    _proposal = null;
    _target = null;
    _candidate = null;
    _answers.add(proposal.summary);
    notifyListeners();
    return true;
  }

  void discardMap() {
    if (_proposal == null) return;
    _proposal = null;
    notifyListeners();
  }

  void draftChanged() {
    if (_hasMedia || _target != null && busy) _cancelTurn();
    discardMap();
  }

  void cancelMedia() {
    if (_hasMedia) _cancelTurn();
  }

  void _release() {
    _hasMedia = false;
    _references?.cancel();
    _references = null;
  }

  void cancelReferences() {
    if (_references != null) stop();
  }

  final _partial = StringBuffer();
  String? error;
  ({int id, String name})? retryVisual;
  VisualEditRequest? _edit;
  VisualProposal? _review;
  bool _applying = false;
  VisualEditRequest? get editing => _edit;
  VisualProposal? get proposal => _review;
  bool get applying => _applying;

  void _dropEdit() {
    retryVisual = null;
    final pending = _edit;
    _edit = null;
    _review = null;
    pending?.cancel();
  }

  bool get busy => _question != null;
  bool get empty => _answers.isEmpty && !busy && error == null;
  ChatAnswer? get last => busy || error != null || _answers.isEmpty ? null : _answers.last;

  void cancelLookup() {
    if (busy && _stream == null) _cancelTurn();
  }

  void stop({bool keepVisual = true}) {
    _proposal = null;
    _target = null;
    _mapAnswer = null;
    _cancelTurn(keepVisual: keepVisual);
  }

  void _cancelTurn({bool keepVisual = true}) {
    final edit = keepVisual ? _edit : null;
    _release();
    _turn++;
    unawaited(_stream?.cancel());
    _stream = null;
    _question = null;
    _partial.clear();
    error = null;
    _dropEdit();
    if (edit != null) retryVisual = (id: edit.id, name: edit.name);
    notifyListeners();
  }

  void _accountChanged() {
    onAccountChange?.call();
    changeDestination();
  }

  int? estimate(DeviceSettings settings, String draft, String? instructions) {
    final service = settings.aiService;
    final endpoint = _address(settings) ?? service.address;
    return ChatRequest(
      draft,
      service: service,
      model: settings.aiModel,
      instructions: instructions,
      history: _answers.sublist(_boundary),
    ).estimatedInputTokens(endpoint);
  }

  void changeSkill() {
    _candidate = null;
    _mapAnswer = null;
    _boundary = _answers.length;
    if (_review == null) {
      _release();
      _turn++;
      unawaited(_stream?.cancel());
      _stream = null;
      _question = null;
      _partial.clear();
      final pending = _edit;
      final retry = pending == null ? retryVisual : (id: pending.id, name: pending.name);
      _dropEdit();
      retryVisual = retry;
    }
    notifyListeners();
  }

  void changeDestination({bool clearHistory = false}) {
    _candidate = null;
    if (clearHistory) _answers.clear();
    _account = null;
    _boundary = _answers.length;
    stop(keepVisual: false);
  }

  @override
  void dispose() {
    _release();
    _forgetAccount();
    _turn++;
    _dropEdit();
    unawaited(_stream?.cancel());
    super.dispose();
  }

  Future<void> send(
    DeviceSettings settings,
    String question,
    String? instructions,
    VoidCallback accepted, {
    List<NamedReference> selected = const [],
    List<ChatAttachment> attachments = const [],
    MediaValidation? validate,
    VisualEditRequest? edit,
    bool scoped = false,
    bool Function()? guard,
    WritingAction? writingAction,
  }) async {
    if (busy || _proposal != null || _edit != null || _applying || question.trim().isEmpty) {
      edit?.cancel();
      return;
    }
    retryVisual = null;
    _edit = edit;
    final map = _target;
    if (map == null) _candidate = null;
    final turn = ++_turn;
    final service = settings.aiService;
    final address = _address(settings);
    final keys = AiKeys();
    final writes = watchAccount(settings);
    Digest identity(StoredKey value) => sha256.convert(utf8.encode(value.key ?? ''));
    _hasMedia = attachments.isNotEmpty;
    _question = question;
    error = null;
    notifyListeners();
    void failed(Object fault) {
      if (_turn != turn) return;
      _turn++;
      _release();
      _stream = null;
      _partial.clear();
      _question = null;
      _dropEdit();
      if (edit != null) retryVisual = (id: edit.id, name: edit.name);
      error = switch (fault) {
        ReferenceFailure.limit => aiFaultMessage(AiFault.referenceLimit, aiNames[service]!),
        ReferenceFailure() => aiFaultMessage(AiFault.referenceChanged, aiNames[service]!),
        AiFault.malformed when writingAction != null && writingAction != WritingAction.explain =>
          'No valid writing proposal was returned. Try another model.',
        AiFault.malformed when map != null && map.request.asksToRemove(question) =>
          'To remove one topic, type Remove topic “Exact heading”. Choose a unique topic below the selected root '
          'with no children, notes, pictures or ink.',
        AiFault.malformed when map != null && map.request.asksToRename(question) =>
          'To rename one topic, type Rename “Exact heading” to “New heading”. Choose a unique heading.',
        AiFault.malformed when map != null => 'No valid map proposal was returned. Try a smaller change or another model.',
        AiFault.referenceUnavailable when map != null && ReferenceTurn.supportsMap(service, settings.aiModel, images: false) &&
            attachments.any((item) => item.image != null) =>
          'Map requests to ${aiNames[service]} are text only. Remove the images and try again.',
        AiFault.referenceUnavailable when map != null => 'Choose a model that supports map proposals.',
        AiFault.address when map != null && service == AiService.openRouter =>
          'OpenRouter could not find this model for map requests. Check its name or choose one that supports tools.',
        AiFault.referenceChanged when map != null => 'Check the selected branch and attachments, then ask again.',
        AiFault.referenceChanged when selected.isEmpty && attachments.any((item) => item.text != null) => stalePdfText,
        AiFault.referenceChanged when guard != null => 'The text changed while you waited. Select it again.',
        AiFault.tooLarge => 'Shorten the question or skill and try again.',
        AiFault.wrongKey => 'Check your key in AI settings.',
        AiFault.empty => 'The answer was empty. Try again.',
        AiFault value => aiFaultMessage(value, aiNames[service]!),
        _ => 'Could not complete the answer. Try again.',
      };
      notifyListeners();
    }

    try {
      if (_turn != turn) return;
      if (guard != null && (edit != null || map != null || selected.isNotEmpty || _hasMedia)) {
        throw AiFault.referenceChanged;
      }
      if (edit != null && (map != null || selected.isNotEmpty || !edit.transaction.valid)) {
        throw AiFault.referenceChanged;
      }
      if (map != null && (!map.request.current() || selected.isNotEmpty)) throw AiFault.referenceChanged;
      final supported = map == null
          ? ReferenceTurn.supports(service, settings.aiModel)
          : ReferenceTurn.supportsMap(service, settings.aiModel, images: attachments.any((item) => item.image != null));
      if ((selected.isNotEmpty || _hasMedia || map != null || edit != null) && !supported) {
        throw AiFault.referenceUnavailable;
      }
      if (selected.isNotEmpty) {
        _references = ReferenceRequest(selected, active: () => _turn == turn);
      }
      if (writes.value != 0) throw AiFault.storage;
      Digest? owner;
      Future<bool> sameAccount() async {
        final current = await keys.read(service, address: address);
        if (_turn != turn) return false;
        if (identity(current) == owner) return true;
        _accountChanged();
        return false;
      }

      final ChatMedia? media;
      if (_hasMedia) {
        if (validate == null) throw AiFault.referenceChanged;
        media = ChatMedia(attachments, (active, handoff) async {
          bool current() => _turn == turn && writes.value == 0 && active();
          if (!current()) return false;
          if (owner != null && (!await sameAccount() || !current())) return false;
          return validate(current, handoff);
        });
        if (edit != null && !media.imagesOnly) throw AiFault.referenceChanged;
        await media.handoff(
          () => _turn == turn && edit?.transaction.valid != false && map?.request.current() != false && _references?.valid != false,
          () {},
        );
        if (_turn != turn) return;
      } else {
        media = null;
      }
      final stored = await keys.read(service, address: address);
      if (_turn != turn) return;
      if (_references?.valid == false || edit?.transaction.valid == false || guard != null && !guard()) {
        throw AiFault.referenceChanged;
      }
      owner = identity(stored);
      if (_account != null && _account != owner) {
        _accountChanged();
        error = 'The account changed. Review your draft before sending again.';
        notifyListeners();
        return;
      }
      if (_account != owner) _boundary = _answers.length;
      _account = owner;
      final request = ChatRequest(
        question,
        service: service,
        model: settings.aiModel,
        instructions: instructions,
        history: guard == null && map == null && edit == null ? _answers.sublist(_boundary) : const [],
      );
      var verifying = false;
      Future<void> finish(ChatAnswer answer) async {
        verifying = true;
        try {
          bool current() => _turn == turn && edit?.transaction.valid != false && map?.request.current() != false && selected.every((ref) => ref.current);
          bool fresh() => current() && (guard == null || guard());
          void accept() {
            if (!fresh()) throw AiFault.referenceChanged;
            if (edit != null) _review = edit.transaction.proposal ?? (throw AiFault.malformed);
            if (map == null) {
              if (!scoped && guard == null && edit == null &&
                  writingAction == null && utf8.encode(answer.text).length <= 16372 &&
                  !ChatMedia.excerptSensitive(answer.text) && !sensitiveSelection(answer.text)) {
                _candidate = answer;
              }
              _answers.add(scoped
                  ? ChatAnswer.scoped(answer.question, answer.text, answer.inputTokens, answer.outputTokens, answer.dollars)
                  : answer);
            } else {
              final text = map.preview(answer.text);
              if (text == null) throw AiFault.malformed;
              final summary = ChatAnswer.scoped(question, text, answer.inputTokens, answer.outputTokens, answer.dollars);
              _mapAnswer = null;
              _proposal = (changes: answer.text, summary: summary);
            }
            _turn++;
            _release();
            _stream = null;
            _partial.clear();
            _question = null;
            accepted();
            notifyListeners();
          }

          if (media != null) {
            await media.handoff(current, accept);
          } else if (await sameAccount()) {
            accept();
          }
        } catch (fault) {
          failed(fault);
        }
      }

      const client = AiClient();
      final writing = writingAction == null || writingAction == WritingAction.explain
          ? null
          : WritingRequest(writingAction, guard ?? (throw AiFault.referenceChanged));
      final events = edit == null
          ? client.chat(request, key: stored.key ?? '', address: address, references: _references,
              media: media, map: map?.request, guard: writing == null ? guard : null, writing: writing)
          : client.editVisual(request, edit.transaction, validate: edit.validate, media: media, key: stored.key ?? '', address: address);
      _stream = events.listen(
            (event) {
              if (_turn != turn) return;
              if (guard?.call() == false) {
                unawaited(_stream?.cancel());
                failed(AiFault.referenceChanged);
                return;
              }
              switch (event) {
                case ChatDelta():
                  _partial.write(event.text);
                case ChatAnswer():
                  unawaited(finish(event));
                  return;
              }
              notifyListeners();
            },
            onError: failed,
            onDone: () {
              if (!verifying) failed(AiFault.malformed);
            },
            cancelOnError: true,
          );
    } catch (fault) {
      failed(fault);
    }
  }

  Future<bool> applyEdit() async {
    final target = _edit;
    final proposal = _review;
    if (target == null || proposal == null || _applying || busy || !target.ready()) return false;
    _applying = true;
    notifyListeners();
    try {
      return await target.apply(proposal);
    } finally {
      _applying = false;
      if (_edit == target) {
        _dropEdit();
        notifyListeners();
      }
    }
  }

  void discardEdit() {
    if (busy || retryVisual != null) {
      stop(keepVisual: false);
      return;
    }
    _dropEdit();
    notifyListeners();
  }

  Widget transcript(Widget Function(String source) actions) {
    final last = busy || error != null;
    return ListView.builder(
      reverse: true,
      padding: const EdgeInsets.symmetric(horizontal: 14),
      itemCount: _answers.length + (last ? 1 : 0),
      itemBuilder: (context, index) {
        if (index == 0 && error != null) {
          return Text(error!, style: TextStyle(color: Theme.of(context).colorScheme.error));
        }
        final entry = _answers.length - 1 - index + (last ? 1 : 0);
        final answer = entry == _answers.length ? null : _answers[entry];
        return Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(answer?.question ?? _question!, style: Theme.of(context).textTheme.titleSmall),
            const SizedBox(height: 4),
            if (answer != null) ...[
              AnswerBody(answer.text, key: ObjectKey(answer.text)),
              KeyedSubtree(key: ObjectKey(answer), child: actions(answer.text)),
            ] else if (_partial.isEmpty)
              const LinearProgressIndicator()
            else
              Text(_partial.toString()),
            const SizedBox(height: 12),
          ],
        );
      },
    );
  }
}
