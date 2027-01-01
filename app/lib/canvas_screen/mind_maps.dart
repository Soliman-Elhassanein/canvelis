import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/map_requests.dart' show MapBounds, MapResult, MapSelection, MapStatus, MapTopicRef;
import '../canvas/app/values.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/mind_map.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_marks.dart' show startsFromRight;
import '../embeds/add_images.dart';
import '../embeds/embed_bar.dart' show EmbedControl, EmbedControls;
import '../embeds/embed_clipboard.dart';
import '../embeds/embed_surface.dart';
import '../embeds/floating_layer.dart' show embedDoublePressSlop, embedDoublePressTime;
import '../embeds/map_control.dart';
import '../embeds/map_topic.dart';
import '../input.dart';
import '../kit/menus.dart';
import '../screens/canvas_pointers.dart';
import '../screens/hold_to_paste.dart';
import '../src/rust/api.dart'
    show EmbedFrame, EmbedKind, IntakeItem, MapEditIn, MapEditKind, MapItemOut, MapLayout, MindMapOut, MindMapTurn;
import '../theme/brand.dart';
import 'canvas_host.dart';

enum _Action { draw, erase, resize, branch, carry, move, grow }

class _Press {
  _Press(this.target, this.action, this.item, this.start);
  final MapTopic target;
  final _Action action;
  final MapItemOut? item;
  final Offset start;
  Offset end = Offset.zero;
  final samples = <(double, double, double?, BigInt)>[];
  bool moved = false;

  void track(InputSample sample) {
    end = Offset(sample.x, sample.y);
    if ((start - end).distance > 4) moved = true;
    if (action == _Action.draw || action == _Action.erase) {
      final at = target.local(end);
      samples.add((at.dx, at.dy, sample.pressure, BigInt.from(sample.timeUs)));
    }
  }

  Offset get delta => (end - start) / target.scale;
  List<MapEditIn> edits() => switch (action) {
    _Action.move => target.move(item, delta),
    _Action.resize => [target.resize(delta)],
    _Action.branch => [?target.drop(delta, end)],
    _Action.grow => [?target.sprout(end)],
    _ => [],
  };
}

class _Draft {
  _Draft(this.target, {this.item, this.at});
  final MapTopic target;
  final MapItemOut? item;
  final Offset? at;
  bool get heading => item == null && at == null;
  String get initial => heading ? target.topic.heading : item?.content.text?.text ?? '';
  Rect get box {
    if (heading) return target.heading;
    if (item != null) return itemBounds(item!);
    return at! & Size(math.max(80.0, target.rect.width - at!.dx - 8), 32);
  }
}

class CanvasMindMaps {
  final void Function(int, [int?]) askMap;
  final bool Function(int) selected;
  final void Function(int) releaseEmbed;
  final bool Function(Offset) selectionHolds;
  final EmbedControls Function() controls;

  CanvasMindMaps(this.host, {required this.askMap, required this.selected, required this.releaseEmbed, required this.selectionHolds, required this.controls}) {
    _text.addListener(() {
      if (_lastText == _text.text) return;
      _lastText = _text.text;
      _version++;
      if (_intake != null) _cancelTurn();
    });
    _focus.addListener(() {
      if (!active && _intake != null) _cancelTurn();
    });
  }

  late final surface = EmbedSurface(
    kind: EmbedKind.mindMap,
    sizing: const ScaledSizing(),
    floats: false,
    editingHoldsPill: true,
    editing: () => openMap,
    shown: (embed) => embed.selected || embed.id == openMap,
    title: (embed) => _heading(embed) ?? embed.name,
    actions: (id) => [
      (Icons.auto_awesome_outlined, 'Ask AI', () {
        if (selected(id) || openMap == id && finish()) askMap(id);
      }),
    ],
    editor: (room) => room.covered ? null : layer(room.clearArea, room.panels, labels: room.labels),
    keep: keep,
    finish: finish,
    dispose: dispose,
  );

  String? _heading(EmbedFrame embed) {
    if (embed.name != 'Mind map') return null;
    final map = host.images.mapOf(embed);
    final heading = map?.topics.where((topic) => topic.id == map.root).firstOrNull?.heading.trim();
    return heading == null || heading.isEmpty ? null : heading.split('\n').first;
  }

  String _lastText = '';
  int _version = 0;
  bool _disposed = false;
  bool _away = false;
  MapTopic? _bound;
  bool get _owner =>
      !_disposed &&
      !_away &&
      host.mounted() &&
      TickerMode.valuesOf(host.context()).enabled &&
      host.route?.isCurrent != false;

  bool _visible(MapTopic target) {
    final viewport = host.feed.viewport;
    return viewport != null && target.screen.isFinite && target.screen.overlaps(Offset.zero & viewport);
  }

  bool _valid(MapTopic target) {
    if (!_owner || !_visible(target)) return false;
    final now = _read(target.frame.id, target.id);
    return now != null && now.frame.mapRevision == target.frame.mapRevision && now.screen == target.screen;
  }

  final CanvasHost host;
  final _focus = FocusNode(debugLabel: 'Mind map');
  final _field = FocusNode(debugLabel: 'Topic text');
  final _text = TextEditingController();
  int? _embed;
  int? _topic;
  BigInt? _key;
  MindMapOut? _cache;
  MindMapTurn? _turn;
  BigInt? _started;
  _Draft? _draft;
  _Press? _press;
  bool _blocked = false;
  bool _rename = false;
  bool _reveal = false;
  ({String text, BigInt? source})? _saved;
  bool _retrySave = false;
  int _intent = 0;
  int _document = 0;
  int get document => _document;
  String _pendingText = '';
  ({(int, int) hit, BigInt revision, List<InputSample> events})? _waiting;
  Offset? _pasteAt;
  ({MapTopic target, BigInt revision})? _toggle;
  bool _headingFree = false;
  bool _placing = false;
  Offset? _placeAt;
  Timer? _hold;
  ({int embed, int topic, Offset at, Timer expiry})? _lastTap;
  AddImages? _intake;

  BigInt? get _revision => host.feed.visibleFrame?.assistantRevision;
  bool get active => _focus.hasFocus;
  bool get holdsKeys => _focus.hasPrimaryFocus;
  bool get placing => _placing;
  int? get openMap => _topic == null ? null : _embed;
  bool get busyForPick => _draft != null || _rename || _waiting != null || _press != null || _intake != null || _toggle != null;
  void _redraw() => host.frames.changed(FrameReason.text);

  bool _inks(CanvasTool tool) => tool == CanvasTool.draw || tool == CanvasTool.highlight;

  bool claims(Offset at) {
    if (_placing) return true;
    final tool = host.controller.tool;
    final revision = _revision;
    if (revision == null || host.pointing) return false;
    final hit = host.engine.mindMapHit(revision, at.dx, at.dy);
    if (_movesHeading(hit)) return true;
    if (!_inks(tool) && tool != CanvasTool.select && tool != CanvasTool.text) return false;
    final target = hit == null ? null : _read(hit.$1, hit.$2);
    return target != null && !(_inks(tool) && target.blank(target.local(at)));
  }

  bool _movesHeading((int, int)? hit) => _headingFree && hit != null && hit == (_embed, _topic);

  bool mayHoldForPaste(Offset at) {
    if (_placing) return false;
    final frame = host.feed.visibleFrame;
    final revision = frame?.assistantRevision;
    if (frame == null ||
        revision == null ||
        !frame.pinned.any((e) => e.kind == EmbedKind.mindMap && e.pictureRect.contains(at))) {
      return true;
    }
    return host.engine.mindMapHit(revision, at.dx, at.dy) == (0, 0);
  }

  MapTopic? _read(int? embed, int? topic) {
    if (embed == null || topic == null) return null;
    final frame = host.feed.visibleFrame;
    final revision = frame?.assistantRevision;
    if (frame == null || revision == null) return null;
    final picture = frame.pinned.where((e) => e.id == embed && e.kind == EmbedKind.mindMap).firstOrNull;
    if (picture == null || picture.mapRevision == null || !picture.pageZoom.isFinite || picture.pageZoom <= 0) {
      return null;
    }
    if (_key != picture.mapRevision || _cache == null) {
      if (!_owner) return null;
      _cache = host.engine.mindMap(embed, revision);
      _key = picture.mapRevision;
    }
    final map = _cache;
    final node = map?.topics.where((t) => t.id == topic).firstOrNull;
    return map == null || node == null ? null : MapTopic(picture, map, node);
  }

  MapTopic? get _current => _read(_embed, _topic);

  MapSelection? get selection {
    if ((_embed, _topic) case (final map?, final topic?)) return (map: map, topic: topic);
    final revision = _revision;
    if (revision == null || host.controller.selectionCount != 1) return null;
    final chosen = host.feed.visibleFrame!.pinned.where((embed) => embed.selected && embed.kind == EmbedKind.mindMap).firstOrNull;
    final map = chosen == null ? null : host.engine.mindMap(chosen.id, revision);
    return map == null ? null : (map: chosen!.id, topic: map.root);
  }

  MapResult<MapBounds> boundsOf(int map, Set<int> topics) {
    final revision = _revision;
    final shown = revision == null ? null : host.engine.mindMap(map, revision);
    if (shown == null) return const MapResult(MapStatus.busy);
    final picture = host.feed.visibleFrame!.pinned.where((embed) => embed.id == map).firstOrNull;
    if (picture == null) return const MapResult(MapStatus.failed);
    final drawn = [for (final topic in shown.topics) if (topics.contains(topic.id)) MapTopic(picture, shown, topic)];
    final box = drawn.map((topic) => topic.screen).reduce((all, next) => all.expandToInclude(next));
    final scale = drawn.first.scale;
    return box.isFinite && scale.isFinite && scale > 0
        ? MapResult(MapStatus.ready, value: (screen: (box.left, box.top, box.width, box.height), screenPerMapUnit: scale))
        : const MapResult(MapStatus.failed);
  }

  KeyEventResult canvasKey(KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    final char = event.character;
    if (_placing && _owner && event is KeyDownEvent) {
      if (event.logicalKey == LogicalKeyboardKey.escape) {
        _disarm();
        return KeyEventResult.handled;
      }
      if (event.logicalKey == LogicalKeyboardKey.enter) {
        _place(null);
        return KeyEventResult.handled;
      }
    }
    if (!_rename ||
        !_owner ||
        char == null ||
        char.isEmpty ||
        char.codeUnitAt(0) < 32 ||
        keys.isControlPressed ||
        keys.isMetaPressed) {
      return KeyEventResult.ignored;
    }
    if (event is! KeyUpEvent && _pendingText.length + char.length <= 200000) _pendingText += char;
    return KeyEventResult.handled;
  }

  void _select(int embed, int topic, {bool rename = false}) {
    _pendingText = '';
    if (_intake != null) _cancelTurn();
    _embed = embed;
    _topic = topic;
    _headingFree = false;
    releaseEmbed(embed);
    if (host.controller.selectionCount > 0) host.controller.clearSelection();
    _rename = rename;
    _reveal = rename;
    _pasteAt = null;
    _redraw();
    if (!rename) _focus.requestFocus();
  }

  void show(MapTopicRef topic) {
    if (_owner) _select(topic.map, topic.topic);
  }

  void arm() {
    if (!_owner || !host.settle() || !finish()) return;
    host.closePopovers();
    _placing = true;
    host.toasts.show('Choose a place for the central topic.');
    host.frames.changed(FrameReason.tools);
  }

  void _disarm() {
    if (!_placing) return;
    _placing = false;
    _placeAt = null;
    host.toasts.hide();
    host.frames.changed(FrameReason.tools);
  }

  void _place(Offset? at) {
    _disarm();
    final revision = _revision;
    final id = revision == null ? null : host.document.start(revision, at: at == null ? null : (at.dx, at.dy));
    if (id == null) {
      host.toasts.show('Could not add a mind map here.');
      return;
    }
    _select(id, 1, rename: true);
  }

  void _cancelTurn() {
    _intake?.cancel();
    _intake = null;
    final turn = _turn;
    _bound = null;
    _turn = null;
    if (turn != null) host.engine.cancelMindMapEdit(turn);
  }

  bool _begin(MapTopic target) {
    _cancelTurn();
    final revision = _started = _revision;
    if (revision == null || !_valid(target)) return false;
    _bound = target;
    _turn = host.engine.beginMindMapEdit(target.frame.id, revision);
    return _turn != null;
  }

  int? _consume(int? Function(MindMapTurn) apply) {
    final turn = _turn;
    final bound = _bound;
    if (turn == null || bound == null || _started != _revision || !_valid(bound)) {
      _cancelTurn();
      return null;
    }
    _turn = null;
    _bound = null;
    final result = host.document.write(() {
      try {
        return apply(turn);
      } catch (_) {
        host.engine.cancelMindMapEdit(turn);
        return null;
      }
    });
    if (result != null) _redraw();
    return result;
  }

  void _edit(MapTopic target, {MapItemOut? item, Offset? at}) {
    if (!_begin(target)) return;
    _cancelTurn();
    final draft = _draft = _Draft(target, item: item, at: at);
    final value = draft.initial + _pendingText;
    if (_pendingText.isNotEmpty) host.controller.typed();
    _pendingText = '';
    _text.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    _field.requestFocus();
    _redraw();
  }

  void _reedit() {
    _edit(_current!);
    _reveal = true;
  }

  bool get _awaitingFrame {
    final draft = _draft;
    return draft != null && _saved != null && draft.target.frame.mapRevision == _current?.frame.mapRevision;
  }

  bool keep() {
    final draft = _draft;
    if (draft == null || (_saved?.text ?? draft.initial) == _text.text) return true;
    if (!_owner || _awaitingFrame || _intake != null || _press != null) {
      _retrySave = true;
      if (_owner) _redraw();
      return false;
    }
    if (!_apply([], saving: true)) throw StateError('Could not save map text.');
    return true;
  }

  Future<bool> _afterSave(bool Function() complete) async {
    final intent = ++_intent;
    final version = _version;
    final target = _draft!.target;
    _redraw();
    try {
      await host.frames.drawn.timeout(const Duration(seconds: 2));
    } on TimeoutException {
      return false;
    }
    if (!_owner || intent != _intent || version != _version || _embed != target.frame.id || _topic != target.id) {
      return false;
    }
    final next = _current;
    if (next == null || next.screen != target.screen || !_valid(next)) return false;
    _refreshDraft(next);
    return _saved == null && _draft?.target.frame.mapRevision == next.frame.mapRevision && complete();
  }

  Future<bool> finishForNavigation() {
    if (_owner && _awaitingFrame && _saved!.text != _text.text) return _afterSave(finish);
    return Future.value(finish());
  }

  void _refreshDraft(MapTopic target) {
    final draft = _draft;
    if (draft == null || _saved == null || draft.target.frame.mapRevision == target.frame.mapRevision) return;
    final item = draft.heading
        ? null
        : draft.item == null
        ? target.topic.items.lastOrNull
        : target.topic.items.where((i) => i.id == draft.item!.id).firstOrNull;
    if (!draft.heading && item?.content.text == null) return;
    final next = _Draft(target, item: item);
    final saved = _saved!;
    if (next.initial != saved.text || saved.source == null || host.engine.sourceRevision(target.frame.id) != saved.source) {
      return;
    }
    _saved = null;
    _draft = next;
  }

  bool _rejected() {
    final draft = _draft;
    final text = _text.text;
    if (draft == null || text == (_saved?.text ?? draft.initial)) {
      host.toasts.show('Could not apply this map change.');
      return false;
    }
    final version = _version;
    bool unchanged() => _owner && identical(_draft, draft) && _version == version;
    host.toasts.show(
      'Could not save this topic. Copy the draft to close it.',
      actionLabel: 'Copy draft',
      onAction: () async {
        if (!unchanged()) return;
        try {
          await Clipboard.setData(ClipboardData(text: text));
        } catch (_) {
          if (unchanged()) _rejected();
          return;
        }
        if (!unchanged()) return;
        _draft = null;
        _saved = null;
        finish();
      },
    );
    return false;
  }

  bool _apply(
    List<MapEditIn> edits, {
    bool rename = false,
    bool saving = false,
    List<IntakeItem> images = const [],
  }) {
    final target = _current;
    if (target != null) _refreshDraft(target);
    final draft = _draft;
    if (draft != null && (_saved?.text ?? draft.initial) == _text.text && edits.isEmpty) {
      _cancelTurn();
      _saved = null;
      _draft = null;
      _focus.requestFocus();
      _redraw();
      return true;
    }
    if (_waiting != null || _press != null) return false;
    if (_intake != null && images.isEmpty) _cancelTurn();
    if (target == null ||
        !_visible(target) ||
        draft != null && draft.target.frame.mapRevision != target.frame.mapRevision) {
      _cancelTurn();
      return _rejected();
    }
    if (draft != null && _saved != null) {
      if (_awaitingFrame) {
        if (images.isEmpty && edits.isNotEmpty && _owner) {
          unawaited(_afterSave(() => _apply(edits, rename: rename)));
        }
        return false;
      }
      _cancelTurn();
      return _rejected();
    }
    if (draft != null && draft.initial != _text.text) {
      edits = [...target.write(_text.text, item: draft.item, noteAt: draft.at), ...edits];
    }
    if (edits.isEmpty) {
      _cancelTurn();
      _draft = null;
      _focus.requestFocus();
      _redraw();
      return true;
    }
    if ((_turn == null || _started != _revision || _bound?.id != target.id || _bound?.screen != target.screen) &&
        !_begin(target)) {
      return _rejected();
    }
    final next = _consume((turn) => host.engine.editMindMap(turn, edits, images));
    if (next == null) return _rejected();
    if (saving && draft != null) {
      if (!draft.heading && _text.text.isEmpty) {
        _draft = null;
      } else {
        _saved = (text: _text.text, source: host.engine.sourceRevision(target.frame.id));
      }
      return true;
    }
    _draft = null;
    _select(target.frame.id, next, rename: rename);
    return true;
  }

  bool settleView() => !busyForPick || finish();

  bool finish() {
    _intent++;
    _disarm();
    cancel();
    if (_draft case final draft? when !_owner) {
      if ((_saved?.text ?? draft.initial) != _text.text) return false;
      _draft = null;
    }
    if (_rename && _pendingText.isNotEmpty) return false;
    if (_draft != null && !_apply([])) return false;
    _cancelTurn();
    if (_embed != null) {
      _embed = null;
      _topic = null;
      _headingFree = false;
      _rename = false;
      _saved = null;
      _key = null;
      _cache = null;
      if (active && _owner) host.focus.requestFocus();
      _redraw();
    }
    return true;
  }

  void pause(bool away) {
    _away = away;
    if (away) interrupt();
  }

  void replaceDocument() {
    final document = ++_document;
    final draft = _draft;
    final text = draft != null && (_saved?.text ?? draft.initial) != _text.text ? _text.text : _pendingText;
    _press = null;
    interrupt();
    _blocked = false;
    _retrySave = false;
    _key = null;
    _cache = null;
    _embed = null;
    _topic = null;
    _rename = false;
    _placing = false;
    _reveal = false;
    _headingFree = false;
    _pasteAt = null;
    _pendingText = '';
    _draft = null;
    _saved = null;
    if (_field.hasFocus) _field.unfocus();
    _text.value = TextEditingValue.empty;
    if (text.isEmpty) return;
    void offerCopy() {
      if (_disposed || document != _document || !host.mounted()) return;
      host.toasts.show(
        'The previous canvas has an unsaved topic draft.',
        persistent: true,
        actionLabel: 'Copy draft',
        onAction: () async {
          if (document != _document || !_owner) return;
          try {
            await Clipboard.setData(ClipboardData(text: text));
          } catch (_) {
            offerCopy();
          }
        },
      );
    }
    WidgetsBinding.instance.addPostFrameCallback((_) => offerCopy());
  }

  void interrupt() {
    _intent++;
    final held = _press != null || _waiting != null || _blocked;
    _cancelTurn();
    cancel();
    _blocked = held;
    if (held) _redraw();
  }

  void cancel() {
    _hold?.cancel();
    _placeAt = null;
    final press = _press;
    if (press != null || _intake != null) _cancelTurn();
    _press = null;
    if (press != null && press.action == _Action.carry && press.moved) _carry(press, Offset.zero, commit: true);
    _waiting = null;
    _toggle = null;
    _blocked = false;
  }

  bool down(InputSample sample) {
    cancel();
    if (_rename && _pendingText.isNotEmpty) return _blocked = true;
    final frame = host.feed.visibleFrame;
    final at = Offset(sample.x, sample.y);
    final tool = host.controller.tool;
    if (_placing) {
      _placeAt = at;
      return true;
    }
    if (frame == null ||
        tool == CanvasTool.shape && !_headingFree ||
        tool == CanvasTool.select && selectionHolds(at) ||
        !frame.pinned.any((e) => e.kind == EmbedKind.mindMap && e.pictureRect.contains(at))) {
      return _blocked = !finish();
    }
    if (!_owner) return _blocked = true;
    final revision = frame.assistantRevision;
    if (revision == null) return _blocked = true;
    final hit = host.engine.mindMapHit(revision, at.dx, at.dy);
    if (hit == null) return _blocked = true;
    if (hit.$1 == 0) return _blocked = !finish();
    if (_draft case final draft?) {
      final changed = (_saved?.text ?? draft.initial) != _text.text;
      if (!_apply([])) return _blocked = true;
      if (changed) {
        _waiting = (hit: hit, revision: revision, events: [sample]);
        return true;
      }
    }
    final target = _read(hit.$1, hit.$2);
    if (target == null || !_begin(target)) return _blocked = true;
    final freed = _movesHeading(hit);
    final local = target.local(at);
    final pen = sample.device == InputDevice.pen && tool != CanvasTool.text && tool != CanvasTool.select;
    final item = pen || freed ? null : target.itemAt(local);
    final corner = target.screen.bottomRight - at;
    final action = switch (tool) {
      _ when freed => _Action.move,
      CanvasTool.eraseStroke || CanvasTool.erasePart => _Action.erase,
      _ when pen => _Action.draw,
      _ when _resizable(target) && corner.dx <= 16 && corner.dy <= 16 => _Action.resize,
      _ when item != null => _Action.move,
      _ when _inks(tool) && target.blank(local) => _Action.draw,
      _ => target.root ? _Action.carry : _Action.branch,
    };
    final press = _press = _Press(target, action, item, at)..track(sample);
    if (sample.device == InputDevice.touch && action != _Action.erase) {
      _hold = Timer(HoldToPaste.holdTime, () {
        if (!identical(_press, press) || press.moved || !_owner) return;
        cancel();
        _blocked = true;
        _select(target.frame.id, target.id);
        unawaited(_openMenu(target, at));
      });
    }
    _redraw();
    return true;
  }

  bool _resizable(MapTopic target) =>
      _embed == target.frame.id &&
      _topic == target.id &&
      (target.topic.items.isNotEmpty || !target.topic.centered);

  void _carry(_Press press, Offset delta, {required bool commit}) {
    final frame = press.target.frame;
    final rect = frame.pictureRect.shift(delta);
    host.controller.resizePinned(
      frame.id,
      [rect.left, rect.top, rect.width, rect.height],
      width: frame.pageWidth,
      commit: commit,
    );
    host.frames.changed(FrameReason.view);
  }

  bool secondaryDown(PointerDownEvent event) {
    if (!CanvasPointers.isSecondary(event) || !_owner || _placing || _press != null || _waiting != null) return false;
    final revision = _revision;
    final at = event.localPosition;
    final hit = revision == null ? null : host.engine.mindMapHit(revision, at.dx, at.dy);
    if (hit == null || hit.$1 == 0) return false;
    if (_draft != null && !_apply([])) return true;
    final target = _read(hit.$1, hit.$2);
    if (target == null) return true;
    _select(hit.$1, hit.$2);
    unawaited(_openMenu(target, at));
    return true;
  }

  Future<void> _openMenu(MapTopic target, Offset at) async {
    final context = host.context();
    final canvas = host.stackKey.currentContext!.findRenderObject()! as RenderBox;
    final topic = target.topic;
    PopupMenuItem<VoidCallback> item(String label, IconData? icon, VoidCallback press, {bool? checked}) =>
        KitMenuItem(
          height: 40,
          value: press,
          child: Semantics(
            checked: checked,
            child: Row(
              children: [
                SizedBox(width: 20, child: icon == null ? null : Icon(icon, size: 20)),
                const SizedBox(width: 12),
                Flexible(child: Text(label)),
              ],
            ),
          ),
        );
    PopupMenuItem<VoidCallback> edit(String label, IconData icon, MapEditIn Function() change) =>
        item(label, icon, () => _apply([change()]));
    final document = _document;
    final choice = await showKitMenu<VoidCallback>(
      context: context,
      from: canvas,
      at: at & Size.zero,
      items: [
        item('Ask AI', Icons.auto_awesome_outlined, () {
          if (finish()) askMap(target.frame.id, target.id);
        }),
        item('Rename topic', Icons.edit_outlined, _reedit),
        if (topic.items.isNotEmpty || !topic.centered)
          item('Move heading', Icons.open_with, () {
            _headingFree = true;
            host.toasts.show('Drag the topic to move its heading.');
          }),
        item('Add child', Icons.add, () => _insert(_current!)),
        if (!target.root) item('Add sibling', Icons.playlist_add, () => _insert(_current!, sibling: true)),
        item('Paste into topic', Icons.content_paste, () => unawaited(paste())),
        if (topic.childCount > 0)
          edit(
            topic.collapsed ? 'Expand branch' : 'Collapse branch',
            topic.collapsed ? Icons.unfold_more : Icons.unfold_less,
            () => MapEditIn(kind: MapEditKind.collapse, topic: topic.id, collapsed: !topic.collapsed),
          ),
        if (!target.root)
          edit(
            'Duplicate branch',
            Icons.library_add_outlined,
            () => MapEditIn(kind: MapEditKind.duplicate, topic: topic.id),
          ),
        const PopupMenuDivider(),
        for (final (layout, label) in const [
          (MapLayout.twoSided, 'Both sides'),
          (MapLayout.horizontal, 'Horizontal'),
          (MapLayout.vertical, 'Vertical'),
        ])
          item(label, target.map.layout == layout ? Icons.check : null, () {
            if (target.map.layout != layout) _apply([MapEditIn(kind: MapEditKind.layout, layout: layout)]);
          }, checked: target.map.layout == layout),
        if (!target.root) ...[
          const PopupMenuDivider(),
          edit('Delete branch', Icons.delete_outline, () => MapEditIn(kind: MapEditKind.delete, topic: topic.id)),
        ],
      ],
    );
    if (choice == null || document != _document || !_owner || _embed != target.frame.id || _topic != target.id) return;
    if (_current != null) choice();
  }

  void _resumePress() {
    final waiting = _waiting;
    final revision = _revision;
    if (waiting == null || revision == null || revision == waiting.revision) return;
    _waiting = null;
    final start = waiting.events.first;
    if (host.engine.mindMapHit(revision, start.x, start.y) != waiting.hit || !down(start)) {
      _blocked = waiting.events.last.kind != InputKind.up;
      return;
    }
    for (final event in waiting.events.skip(1)) {
      move(event);
      if (event.kind == InputKind.up) up(event);
    }
  }

  bool move(InputSample sample) {
    if (_placeAt case final start?) {
      if ((Offset(sample.x, sample.y) - start).distance > HoldToPaste.slopPx) {
        _placeAt = null;
        _blocked = true;
      }
      return true;
    }
    if (_waiting case final waiting?) {
      if (waiting.events.length >= 200000) {
        cancel();
        _blocked = true;
        host.toasts.show('This stroke is too long.');
      } else {
        waiting.events.add(sample);
      }
      return true;
    }
    final press = _press;
    if (press == null) return _blocked;
    if (press.samples.length >= 200000) {
      cancel();
      _blocked = true;
      host.toasts.show('This stroke is too long.');
    } else {
      press.track(sample);
      if (press.moved) _hold?.cancel();
      if (press.moved && press.action == _Action.carry) {
        _cancelTurn();
        _carry(press, press.end - press.start, commit: false);
      }
    }
    _redraw();
    return true;
  }

  bool up(InputSample sample) {
    _hold?.cancel();
    if (_placeAt case final at?) {
      _placeAt = null;
      if (sample.kind == InputKind.up) _place(at);
      return true;
    }
    if (_waiting != null) {
      if (sample.kind == InputKind.cancel) cancel();
      return true;
    }
    if (_blocked) {
      _blocked = false;
      return true;
    }
    final press = _press;
    if (press == null) return false;
    if (press.action == _Action.carry && press.moved) {
      if (sample.kind == InputKind.cancel) {
        cancel();
      } else {
        _press = null;
        _carry(press, press.end - press.start, commit: true);
        _select(press.target.frame.id, press.target.id);
      }
      return true;
    }
    _press = null;
    _redraw();
    if (sample.kind == InputKind.cancel || _revision != _started || !_valid(press.target)) {
      _cancelTurn();
      return true;
    }
    final target = press.target;
    final tap = !press.moved &&
        (sample.device != InputDevice.pen ||
            host.controller.tool == CanvasTool.text ||
            press.action == _Action.move) &&
        press.action != _Action.erase;
    if (tap) {
      _cancelTurn();
      final again = _tapAgain(target, press.start) || host.controller.tool == CanvasTool.text;
      _select(target.frame.id, target.id);
      final local = target.local(press.start);
      _pasteAt = local;
      if (!again) return true;
      if (press.item?.content.text != null) {
        _edit(target, item: press.item);
      } else {
        _edit(target, at: press.item == null && target.topic.heading.isNotEmpty && target.blank(local) ? local : null);
      }
      _reveal = true;
    } else if (press.action == _Action.draw) {
      final result = _consume((turn) => host.engine.inkMindMap(turn, target.id, target.scale, press.samples));
      if (result == null) host.toasts.show('Could not add this stroke to the topic.');
    } else if (press.action == _Action.erase) {
      _consume(
        (turn) =>
            host.engine.eraseMindMap(turn, target.id, target.scale, [for (final p in press.samples) (p.$1, p.$2)]),
      );
    } else {
      _select(target.frame.id, target.id);
      _apply(press.edits());
    }
    return true;
  }

  bool _tapAgain(MapTopic target, Offset at) {
    final last = _lastTap;
    last?.expiry.cancel();
    _lastTap = null;
    if (last != null &&
        last.embed == target.frame.id &&
        last.topic == target.id &&
        (last.at - at).distance < embedDoublePressSlop) {
      return true;
    }
    _lastTap = (
      embed: target.frame.id,
      topic: target.id,
      at: at,
      expiry: Timer(embedDoublePressTime, () => _lastTap = null),
    );
    return false;
  }

  Future<void> paste() async {
    final target = _current;
    if (target == null || _press != null || _waiting != null || !_begin(target)) return;
    if (!active) _focus.requestFocus();
    final turn = _turn;
    final before = _text.value;
    final intake = _intake = AddImages();
    bool valid() =>
        _valid(target) &&
        active &&
        _turn == turn &&
        _embed == target.frame.id &&
        _topic == target.id &&
        _started == _revision &&
        _text.value == before;
    try {
      String? text;
      final inputs = await EmbedClipboard.system.readPaste(internal: false, onText: (value) => text = value);
      if (!valid()) return;
      if (inputs != null && inputs.isNotEmpty) {
        final image = await intake.takeForMap(inputs.first);
        if (!valid()) return;
        if (image == null) {
          host.toasts.show('Could not paste this image.');
          return;
        }
        final at = _pasteAt ?? Offset(12, target.heading.bottom + 8);
        _apply(target.addPhoto(at, image.$2), images: [image.$1]);
        return;
      }
      text ??= (await Clipboard.getData(Clipboard.kTextPlain))?.text;
      if (!valid() || text == null) return;
      if (_draft == null) _edit(target);
      if (_draft == null) return;
      final selection = _text.selection;
      if (selection.isValid) _text.value = _text.value.replaced(selection, text!);
      host.controller.typed();
      _redraw();
    } catch (_) {
      if (valid()) host.toasts.show('Could not paste into this topic.');
    } finally {
      if (identical(_intake, intake)) {
        _intake = null;
        if (_turn == turn) _cancelTurn();
      }
    }
  }

  void _insert(MapTopic target, {bool sibling = false}) {
    if (_press != null || _waiting != null) return;
    _apply([target.insert(sibling: sibling)], rename: true);
  }

  KeyEventResult _keyEvent(FocusNode node, KeyEvent event) {
    if (event is KeyUpEvent) return KeyEventResult.ignored;
    final target = _current;
    if (!_owner || target == null || !_visible(target)) return KeyEventResult.ignored;
    if (_press != null || _waiting != null) return KeyEventResult.handled;
    final key = event.logicalKey;
    final keyboard = HardwareKeyboard.instance;
    if (keyboard.isControlPressed || keyboard.isMetaPressed) {
      if (key != LogicalKeyboardKey.keyV) return KeyEventResult.ignored;
      unawaited(paste());
    } else if (key == LogicalKeyboardKey.escape) {
      if (_headingFree) {
        _headingFree = false;
        host.toasts.hide();
      } else if (_draft == null) {
        finish();
      } else {
        _apply([]);
      }
    } else if (key == LogicalKeyboardKey.tab) {
      _insert(target);
    } else if (key == LogicalKeyboardKey.enter || key == LogicalKeyboardKey.numpadEnter) {
      if (keyboard.isShiftPressed) {
        if (_draft == null) _edit(target);
        if (_draft == null) return KeyEventResult.handled;
        final selection = _text.selection;
        if (selection.isValid) _text.value = _text.value.replaced(selection, '\n');
        host.controller.typed();
        _redraw();
        return KeyEventResult.handled;
      }
      _insert(target, sibling: true);
    } else if (key == LogicalKeyboardKey.contextMenu || key == LogicalKeyboardKey.f10 && keyboard.isShiftPressed) {
      if (_draft == null || _apply([])) unawaited(_openMenu(target, target.screen.center));
    } else if (_draft != null) {
      return KeyEventResult.ignored;
    } else if (key == LogicalKeyboardKey.f2) {
      _reedit();
    } else if (key == LogicalKeyboardKey.delete) {
      if (!target.root) _apply([MapEditIn(kind: MapEditKind.delete, topic: target.id)]);
    } else {
      final direction = {
        LogicalKeyboardKey.arrowLeft: Offset(-1, 0),
        LogicalKeyboardKey.arrowRight: Offset(1, 0),
        LogicalKeyboardKey.arrowUp: Offset(0, -1),
        LogicalKeyboardKey.arrowDown: Offset(0, 1),
      }[key];
      if (direction == null) return KeyEventResult.ignored;
      _select(target.frame.id, target.adjacent(direction));
      _reveal = true;
    }
    return KeyEventResult.handled;
  }

  void _toggleBranch(MapTopic target) {
    if (_press != null || _waiting != null) return;
    if (_embed != target.frame.id || _topic == null) {
      final held = _awaitingFrame;
      final draft = _draft;
      final saving = draft != null && (_saved != null || draft.initial != _text.text);
      final revision = _revision;
      if (!finish() && !held) return;
      if (saving && revision != null) {
        _toggle = (target: target, revision: revision);
        _redraw();
        return;
      }
      _select(target.frame.id, target.id);
    }
    _apply([MapEditIn(kind: MapEditKind.collapse, topic: target.id, collapsed: !target.topic.collapsed)]);
  }

  void _resumeToggle() {
    final toggle = _toggle;
    if (toggle == null || _revision == null || _revision == toggle.revision) return;
    _toggle = null;
    final target = _read(toggle.target.frame.id, toggle.target.id);
    if (target != null && target.frame.mapRevision == toggle.target.frame.mapRevision && _visible(target)) {
      _toggleBranch(target);
    }
  }

  Offset _onCanvas(Offset global) =>
      (host.stackKey.currentContext!.findRenderObject()! as RenderBox).globalToLocal(global);

  void _startBranch(MapTopic target, Offset global) {
    if (_press != null || _waiting != null || !_valid(target)) return;
    final at = _onCanvas(global);
    _press = _Press(target, _Action.grow, null, at)..end = at;
    _redraw();
  }

  void _pullBranch(Offset global) {
    final press = _press;
    if (press?.action != _Action.grow) return;
    press!
      ..end = _onCanvas(global)
      ..moved = true;
    _redraw();
  }

  void _endBranch({required bool keep}) {
    final press = _press;
    if (press?.action != _Action.grow) return;
    _press = null;
    _redraw();
    final edits = press!.edits();
    if (keep && press.moved && edits.isNotEmpty) _apply(edits, rename: true);
  }

  Widget _add(MapTopic target, Offset at, Color color) => _control(
    target,
    at,
    GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _insert(target),
      onPanStart: (details) => _startBranch(target, details.globalPosition),
      onPanUpdate: (details) => _pullBranch(details.globalPosition),
      onPanEnd: (_) => _endBranch(keep: true),
      onPanCancel: () => _endBranch(keep: false),
      child: MapControl('Add child', color, icon: Icons.add, cursor: SystemMouseCursors.grab),
    ),
  );

  Widget _control(MapTopic target, Offset at, Widget child) =>
      MapControl.at(at, topic: target.screen.center, child: EmbedControl(controls: controls(), child: child));

  Widget _fold(MapTopic target, Offset at, Color color) => _control(
    target,
    at,
    GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () => _toggleBranch(target),
      child: target.topic.collapsed
          ? MapControl('Expand branch', color, count: target.topic.childCount)
          : MapControl('Collapse branch', color, icon: Icons.remove),
    ),
  );

  List<Widget> _folded(int? selected, Rect area, List<Rect> panels) {
    final frame = host.feed.visibleFrame;
    final viewport = host.feed.viewport;
    if (frame == null || viewport == null) return const [];
    final shown = Offset.zero & viewport;
    return [
      for (final (index, card) in frame.pinned.indexed)
        if (card.mindMap && card.pictureRect.overlaps(shown))
          if (host.images.mapOf(card) case final map?)
            for (final topic in map.topics)
              if (topic.collapsed && topic.childCount > 0 && !(card.id == _embed && topic.id == selected))
                if (MapTopic(card, map, topic) case final folded
                    when folded.screen.overlaps(shown) &&
                        !frame.pinned.skip(index + 1).any((above) => above.pictureRect.contains(folded.foldAt)))
                  _fold(
                    folded,
                    MapControl.clear(folded.foldAt, folded.screen, area, [
                      ...panels,
                      for (final above in frame.pinned.skip(index + 1)) above.pictureRect,
                    ]),
                    folded.look.line,
                  ),
    ];
  }

  Widget _editor(MapTopic target, _Draft draft) {
    final topic = target.topic;
    final look = target.look;
    final centered = draft.heading && topic.centered;
    final shown = draft.heading ? mapHeadingBox(topic, _text.text) : draft.box;
    final box = draft.heading
        ? shown
        : shown.topLeft & Size(shown.width, math.max(shown.height, mapTextHeight(_text.text, shown.width)));
    final cover = centered
        ? (Offset.zero & target.rect.size).expandToInclude(box.inflate(12))
        : box.topLeft & Size(box.width, box.height + 4);
    return Positioned.fromRect(
      rect: (target.origin + cover.topLeft * target.scale) & (cover.size * target.scale),
      child: FittedBox(
        alignment: Alignment.topLeft,
        child: Container(
          width: cover.width,
          height: cover.height,
          padding: centered
              ? EdgeInsets.fromLTRB(
                  box.left - cover.left,
                  box.top - cover.top,
                  cover.right - box.right,
                  cover.bottom - box.bottom,
                )
              : EdgeInsets.zero,
          decoration: BoxDecoration(
            color: look.fill,
            borderRadius: centered ? BorderRadius.circular(look.radius) : null,
          ),
          foregroundDecoration: centered && !target.root
              ? BoxDecoration(
                  border: Border.all(color: look.line, width: look.stroke),
                  borderRadius: BorderRadius.circular(look.radius),
                )
              : null,
          child: OverflowBox(
            maxWidth: box.width + (centered ? 12 : 0),
            maxHeight: box.height + 4,
            child: TextField(
              key: const ValueKey('map-editor'),
              focusNode: _field,
              controller: _text,
              cursorColor: look.ink,
              style: draft.heading ? mapHeadingStyleOf(topic, look.ink) : mapTextStyle,
              textDirection: startsFromRight(_text.text) ? TextDirection.rtl : TextDirection.ltr,
              textAlign: centered ? TextAlign.center : TextAlign.left,
              maxLines: null,
              maxLength: 200000,
              decoration: const InputDecoration.collapsed(hintText: '').copyWith(counterText: ''),
              onChanged: (_) {
                host.controller.typed();
                _redraw();
              },
            ),
          ),
        ),
      ),
    );
  }

  Widget? layer(Rect area, List<Rect> panels, {required Rect? labels}) {
    final owner = _owner;
    if (owner) {
      _resumePress();
      _resumeToggle();
    }
    final target = _current;
    final press = _press;
    final folded = _folded(target?.id, area, panels);
    if (target == null && press == null && folded.isEmpty) return null;
    if (target != null) _refreshDraft(target);
    if (_retrySave && owner && !_awaitingFrame && _press == null && _intake == null) {
      _retrySave = false;
      host.controller.typed();
    }
    if (target != null && owner && _reveal && !area.isEmpty) {
      _reveal = false;
      final box = target.screen
          .expandToInclude(Rect.fromCenter(center: target.growAt, width: MapControl.face, height: MapControl.face))
          .expandToInclude(Rect.fromCenter(center: target.foldAt, width: MapControl.face, height: MapControl.face));
      final Offset(dx: x, dy: y) = clearShift(box, area, [...panels, ?labels]);
      if ((x != 0 || y != 0) && !host.input.lockPan) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!_owner || _embed != target.frame.id || _topic != target.id ||
              _current?.frame.mapRevision != target.frame.mapRevision || _current?.screen != target.screen) {
            return;
          }
          host.controller.pan(x, y);
          host.frames.changed(FrameReason.view);
        });
      }
    }
    if (target != null && owner && _rename && _visible(target)) {
      _edit(target);
      _rename = _draft == null;
    }
    final color = BrandTokens.of(host.context()).accent;
    final moving = press != null && press.moved;
    return Positioned.fill(
      child: Focus(
        focusNode: _focus,
        onKeyEvent: _keyEvent,
        child: Stack(
          children: [
            if (!moving) ...folded,
            if (target != null && _visible(target) && (!moving || identical(target.topic, press.target.topic)))
              if (MapControl.clear(target.growAt, target.screen, area, panels) case final growAt)
                if (MapControl.clear(target.foldAt, target.screen, area, [...panels, MapControl.faceAt(growAt)])
                    case final foldAt) ...[
              Positioned.fromRect(
                rect: target.screen,
                child: IgnorePointer(
                  child: Stack(
                    key: const ValueKey('map-topic'),
                    clipBehavior: Clip.none,
                    children: [
                      Positioned.fill(
                        left: -MapTopic.ringGap,
                        top: -MapTopic.ringGap,
                        right: -MapTopic.ringGap,
                        bottom: -MapTopic.ringGap,
                        child: DecoratedBox(
                          decoration: BoxDecoration(
                            border: Border.all(color: color, width: 2),
                            borderRadius: BorderRadius.circular(target.look.radius * target.scale + MapTopic.ringGap),
                          ),
                        ),
                      ),
                      if (_resizable(target))
                        Positioned(right: 0, bottom: 0, width: 9, height: 9, child: ColoredBox(color: color)),
                    ],
                  ),
                ),
              ),
              if (_draft case final draft?) _editor(target, draft),
              if (!moving) ...[
                if (target.topic.childCount > 0) _fold(target, foldAt, target.root ? color : target.look.line),
              ],
              if (!moving || press.action == _Action.grow) _add(target, growAt, color),
            ],
            if (moving)
              Positioned.fill(
                child: IgnorePointer(child: CustomPaint(painter: _Preview(press, color))),
              ),
          ],
        ),
      ),
    );
  }

  void dispose() {
    _disposed = true;
    _hold?.cancel();
    _lastTap?.expiry.cancel();
    _cancelTurn();
    _text.dispose();
    _field.dispose();
    _focus.dispose();
  }
}

class _Preview extends CustomPainter {
  _Preview(this.press, this.color);
  final _Press press;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final target = press.target;
    final paint = Paint()
      ..color = color
      ..style = PaintingStyle.stroke
      ..strokeWidth = 2;
    if (press.samples.isNotEmpty) {
      final path = Path();
      canvas.clipRect(target.screen);
      for (final (i, p) in press.samples.indexed) {
        final at = target.origin + Offset(p.$1, p.$2) * target.scale;
        if (i == 0) {
          path.moveTo(at.dx, at.dy);
        } else {
          path.lineTo(at.dx, at.dy);
        }
      }
      if (press.action == _Action.erase) paint.color = BrandTokens.light.sheetPlain;
      canvas.drawPath(path, paint);
      return;
    }
    final offset = press.end - press.start;
    final map = target.map;
    final origin = target.origin - target.rect.topLeft * target.scale;
    void card(Rect box, double radius) {
      final shape = RRect.fromRectAndRadius(box, Radius.circular(radius));
      canvas
        ..drawRRect(shape, Paint()..color = color.withValues(alpha: .12))
        ..drawRRect(shape, paint);
    }

    void curve(Offset from, Offset to) => canvas.drawPath(
      Path()..addPolygon(mapCurve(from, to, vertical: map.layout == MapLayout.vertical), false),
      paint,
    );

    final radius = target.look.radius * target.scale;
    switch (press.action) {
      case _Action.resize:
        final box = target.screen;
        card(Rect.fromPoints(box.topLeft, box.bottomRight + offset), radius);
      case _Action.move:
        final local = press.item == null ? target.heading : itemBounds(press.item!);
        canvas.drawRect((target.origin + local.topLeft * target.scale + offset) & (local.size * target.scale), paint);
      case _Action.grow:
        curve(target.screen.center, press.end);
        card(
          Rect.fromCenter(
            center: press.end,
            width: target.childSize.width * target.scale,
            height: target.childSize.height * target.scale,
          ),
          radius,
        );
      case _Action.branch:
        final edit = target.drop(press.delta, press.end);
        final parent = edit?.parent ?? target.parentOf(target.id)!.id;
        final onto = MapTopic(target.frame, map, map.topics.firstWhere((topic) => topic.id == parent));
        curve(onto.screen.center, target.screen.center + offset);
        for (final topic in target.branch) {
          final box = mapRect(topic.rect);
          card((origin + box.topLeft * target.scale + offset) & (box.size * target.scale), radius);
        }
        if (edit?.kind == MapEditKind.reparent) {
          canvas.drawRRect(
            RRect.fromRectAndRadius(
              onto.screen.inflate(MapTopic.ringGap),
              Radius.circular(onto.look.radius * target.scale + MapTopic.ringGap),
            ),
            paint..strokeWidth = 4,
          );
        }
      case _Action.draw || _Action.erase || _Action.carry:
        break;
    }
  }

  @override
  bool shouldRepaint(_Preview oldDelegate) => true;
}
