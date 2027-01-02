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
import '../assistant/map_goal.dart';
import '../assistant/map_target.dart';
import '../canvas/app/canvas_session.dart' show MapPreview;
import '../canvas/app/map_requests.dart' show MapStatus;
import '../embeds/native_map_preview.dart' show mapRefusal;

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

  static final _identity = RegExp(
    r'^(?:who are you|what (?:model|ai|assistant) are you(?: using)?|what is your (?:name|model)|are you claude)[?!.]*$',
    caseSensitive: false,
  );

  static const stalePdfText = 'Remove or reselect the linked PDF text. You can keep any snapshots.';

  final VoidCallback? onAccountChange;
  final _answers = <ChatAnswer>[];
  final _mapReplies = <ChatAnswer>{};
  List<ChatAnswer> get _history => _answers.skip(_boundary).where((answer) => !_mapReplies.contains(answer)).toList();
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
  bool _newMapDraft = false;
  MapTarget? get target => _target;
  MapTurn? _mapTurn;
  ChatAnswer? _proposal;
  ChatAnswer? get preview => _proposal;
  MapPreview? get nativePreview => _mapTurn?.native;
  String get mapFailure => switch (_mapTurn?.refusal) {
    null => 'The map or canvas changed. Ask for a fresh preview.',
    final status => mapRefusal(status),
  };

  void _closeMap() {
    _proposal = null;
    _mapTurn?.close();
    _mapTurn = null;
  }

  ChatAnswer? _candidate;
  ChatAnswer? get candidate => _candidate;
  ChatAnswer? _mapAnswer;
  ChatAnswer? get mapAnswer => _mapAnswer;
  ChatAnswer? get offeredAnswer => _target != null && !busy && _proposal == null && _mapAnswer == null &&
      identical(_candidate, last) ? _candidate : null;

  void chooseAnswer(ChatAnswer? answer) {
    if (answer != null && (!identical(answer, offeredAnswer) || !_target!.current())) return;
    if (answer == null) {
      cancelMedia();
      _boundary = _answers.length;
    }
    _mapAnswer = answer;
    notifyListeners();
  }

  void askMap(MapTarget target) {
    if (busy || _proposal != null) return;
    _mapAnswer = null;
    _target = target;
    _newMapDraft = !target.hasBranch;
    _boundary = _answers.length;
    error = null;
    notifyListeners();
  }

  bool confirmMap() {
    final proposal = _proposal;
    final map = _mapTurn;
    if (proposal == null || map == null) return false;
    if (!map.request.current() || !map.apply()) {
      if (!map.request.current() || map.refusal != null && map.refusal != MapStatus.busy) _closeMap();
      notifyListeners();
      return false;
    }
    _target = map.followUp;
    _newMapDraft = false;
    _candidate = null;
    final target = _target;
    final receipt = target == null ? proposal : ChatAnswer.scoped(
      proposal.question, 'Applied changes to ${target.label}.',
      proposal.inputTokens, proposal.outputTokens, proposal.dollars,
    );
    _mapReplies.add(receipt);
    _answers.add(receipt);
    _closeMap();
    notifyListeners();
    return true;
  }

  void discardMap() {
    if (_proposal == null) return;
    if (!_newMapDraft && _target?.hasBranch == false) _target = null;
    _closeMap();
    notifyListeners();
  }

  void draftChanged() {
    if (_hasMedia || _mapTurn != null && busy) _cancelTurn();
    discardMap();
  }

  void cancelMedia() {
    if (_hasMedia) _cancelTurn();
  }

  void _release() {
    if (_proposal == null) _closeMap();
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
    _newMapDraft = false;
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
      history: _history,
    ).estimatedInputTokens(endpoint);
  }

  void changeSkill() {
    _closeMap();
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
    if (clearHistory) {
      _answers.clear();
      _mapReplies.clear();
    }
    _account = null;
    _boundary = _answers.length;
    stop(keepVisual: false);
  }

  @override
  void dispose() {
    _closeMap();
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
    MapTarget? canvas,
  }) async {
    if (busy || _proposal != null || _edit != null || _applying || question.trim().isEmpty) {
      edit?.cancel();
      return;
    }
    retryVisual = null;
    _edit = edit;
    final focus = _target;
    final goal = (focus == null && canvas == null) || edit != null || guard != null || scoped
        ? MapGoal.answer
        : mapGoal(question, branch: focus?.hasBranch == true, newMap: _newMapDraft);
    final service = settings.aiService;
    final source = answerSource(question);
    if (source == AnswerSource.unclear && (goal == MapGoal.create || _mapAnswer != null) ||
        source == AnswerSource.exclude && _mapAnswer != null) {
      error = _mapAnswer == null
          ? 'Clarify whether to use the last answer.'
          : 'Remove the selected answer or clarify which sources to use.';
      notifyListeners();
      return;
    }
    if (goal == MapGoal.create && _mapAnswer == null && source == AnswerSource.include) {
      _target = canvas ?? focus;
      error = _candidate == null ? 'Choose an answer to share before asking for a map.' : null;
      notifyListeners();
      return;
    }
    if (goal == MapGoal.clarify || goal != MapGoal.answer && selected.isNotEmpty ||
        (goal == MapGoal.answer || goal == MapGoal.read) && _mapAnswer != null) {
      error = selected.isNotEmpty
          ? 'Remove named references to work on just this map.'
          : _mapAnswer != null
          ? 'Remove the last answer or specify the map change.'
          : 'Which topic should change? Select its branch and describe the change.';
      notifyListeners();
      return;
    }
    if (goal == MapGoal.answer && guard == null && edit == null && !scoped &&
        selected.isEmpty && attachments.isEmpty && _identity.hasMatch(question.trim())) {
      error = null;
      _candidate = null;
      _answers.add(ChatAnswer.scoped(
        question,
        'I’m the Canvelis assistant. Your settings specify ${settings.aiModel} through ${aiNames[service]}. '
        'I can’t verify which model serves a request.',
        null, null, null,
      ));
      accepted();
      notifyListeners();
      return;
    }
    final destination = goal == MapGoal.create && focus?.hasBranch == true && !asksForMapSource(question)
        ? canvas ?? focus
        : focus ?? canvas;
    final MapTurn? map;
    if (goal != MapGoal.answer) {
      try {
        if (destination == null) throw AiFault.referenceChanged;
        map = _mapTurn = destination.begin(goal, question);
        _target = destination;
      } on AiFault catch (fault) {
        error = switch (fault) {
          AiFault.referenceUnavailable => 'Map operations are unavailable for this canvas.',
          AiFault.malformed when goal == MapGoal.remove =>
            'To remove one topic, type Remove topic “Exact heading”. Choose a unique leaf below the selected root.',
          AiFault.malformed => 'Choose a unique topic. To rename it, type Rename “Exact heading” to “New heading”.',
          _ => 'Which branch do you mean? Select it on the map and ask again.',
        };
        notifyListeners();
        return;
      }
    } else {
      map = null;
      _candidate = null;
    }
    final turn = ++_turn;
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
        AiFault.referenceChanged when map != null && map.refusal != null => mapRefusal(map.refusal!),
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
        AiFault.referenceUnavailable when map != null && ReferenceTurn.supportsTool(service, settings.aiModel, images: false) &&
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
          : ReferenceTurn.supportsTool(service, settings.aiModel, images: attachments.any((item) => item.image != null));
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
        history: guard == null && map == null && edit == null ? _history : const [],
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
            if (map == null || goal == MapGoal.read) {
              if (goal == MapGoal.read) {
                _candidate = null;
                _mapReplies.add(answer);
              }
              if (map == null && !scoped && guard == null && edit == null &&
                  writingAction == null && utf8.encode(answer.text).length <= 16372 &&
                  !ChatMedia.excerptSensitive(answer.text) && !sensitiveSelection(answer.text)) {
                _candidate = answer;
              }
              _answers.add(scoped
                  ? ChatAnswer.scoped(answer.question, answer.text, answer.inputTokens, answer.outputTokens, answer.dollars)
                  : answer);
            } else {
              if (map.native != null && map.native!.topics.isEmpty) throw AiFault.referenceChanged;
              _mapAnswer = null;
              _proposal = answer;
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
              sameAccount: sameAccount,
              media: media, tool: map?.request, guard: writing == null ? guard : null, writing: writing)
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
