import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/values.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/mind_map.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_marks.dart' show startsFromRight;
import '../embeds/add_images.dart';
import '../embeds/embed_clipboard.dart';
import '../embeds/map_topic.dart';
import '../input.dart';
import '../src/rust/api.dart'
    show EmbedKind, IntakeItem, MapEditIn, MapEditKind, MapItemOut, MapLayout, MindMapOut, MindMapTurn;
import '../theme/brand.dart';
import 'canvas_host.dart';

enum _Action { draw, erase, resize, branch, move, tap }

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
  final void Function(int, int) askMap;

  CanvasMindMaps(this.host, this.askMap) {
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

  String _lastText = '';
  int _version = 0;
  bool _disposed = false;
  bool _away = false;
  BigInt? _renameAfter;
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
  AddImages? _intake;

  BigInt? get _revision => host.feed.visibleFrame?.assistantRevision;
  bool get active => _focus.hasFocus;
  bool get busyForPick => _draft != null || _rename || _waiting != null || _press != null || _intake != null;
  void _redraw() => host.frames.changed(FrameReason.text);

  bool mayHoldForPaste(Offset at) {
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

  KeyEventResult canvasKey(KeyEvent event) {
    final keys = HardwareKeyboard.instance;
    final char = event.character;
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
    _renameAfter = null;
    _rename = rename;
    _reveal = rename;
    _pasteAt = null;
    _redraw();
    if (!rename) _focus.requestFocus();
  }

  void add() {
    if (!_owner || !host.settle()) return;
    host.closePopovers();
    final revision = _revision;
    final id = revision == null ? null : host.controller.addMindMap(revision, 'Mind map');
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
    final int? result;
    try {
      result = apply(turn);
    } catch (_) {
      host.engine.cancelMindMapEdit(turn);
      return null;
    }
    if (result != null) {
      host.controller.edited();
      _redraw();
    }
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

  Future<bool> _afterSave(bool Function() complete, {bool samePosition = true}) async {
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
    if (next == null || (samePosition && next.screen != target.screen) || !_valid(next)) return false;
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

  bool finish() {
    _intent++;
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
    interrupt();
    _blocked = false;
    _retrySave = false;
    _key = null;
    _cache = null;
    _embed = null;
    _topic = null;
    _rename = false;
    _renameAfter = null;
    _reveal = false;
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
    if (_press != null || _intake != null) _cancelTurn();
    _press = null;
    _waiting = null;
    _blocked = false;
  }

  bool down(InputSample sample) {
    cancel();
    if (_rename && _pendingText.isNotEmpty) return _blocked = true;
    final frame = host.feed.visibleFrame;
    final at = Offset(sample.x, sample.y);
    final tool = host.controller.tool;
    if (frame == null ||
        !frame.pinned.any((e) => e.kind == EmbedKind.mindMap && e.pictureRect.contains(at)) ||
        tool == CanvasTool.select ||
        tool == CanvasTool.shape) {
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
    final local = target.local(at);
    final pen = sample.device == InputDevice.pen;
    final item = pen && tool != CanvasTool.text ? null : target.itemAt(local);
    final dx = target.screen.right - at.dx;
    final dy = target.screen.bottom - at.dy;
    final edge = math.min(math.min(dx, dy), math.min(at.dx - target.screen.left, at.dy - target.screen.top));
    final action = switch (tool) {
      CanvasTool.eraseStroke || CanvasTool.erasePart => _Action.erase,
      _ when pen && tool != CanvasTool.text => _Action.draw,
      _ when dx <= 16 && dy <= 16 => _Action.resize,
      _ when edge < 9 && !target.root => _Action.branch,
      _ when item != null || target.heading.contains(local) => _Action.move,
      CanvasTool.text => _Action.tap,
      _ => _Action.draw,
    };
    _press = _Press(target, action, item, at)..track(sample);
    _redraw();
    return true;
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
    }
    _redraw();
    return true;
  }

  bool up(InputSample sample) {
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
    _press = null;
    _redraw();
    if (sample.kind == InputKind.cancel || _revision != _started || !_valid(press.target)) {
      _cancelTurn();
      return true;
    }
    final target = press.target;
    final tap = !press.moved &&
        (sample.device != InputDevice.pen || host.controller.tool == CanvasTool.text) &&
        press.action != _Action.erase;
    if (tap || press.action == _Action.tap) {
      _cancelTurn();
      _select(target.frame.id, target.id);
      final local = target.local(press.start);
      _pasteAt = local;
      if (press.item?.content.text != null) {
        _edit(target, item: press.item);
      } else if (press.item == null) {
        _edit(target, at: target.topic.heading.isEmpty || target.heading.contains(local) ? null : local);
      }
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
      if (_draft == null) {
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
    } else if (_draft != null) {
      return KeyEventResult.ignored;
    } else if (key == LogicalKeyboardKey.f2) {
      _edit(target);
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

  Widget _toolbar(MapTopic target, Rect area, Rect? palette) {
    final topic = target.topic;
    final box = target.screen;
    final top = box.top - area.top >= 52 ? box.top - 52 : box.bottom + 4;
    var y = top.clamp(area.top, math.max(area.top, area.bottom - 48)).toDouble();
    var left = area.left;
    var right = area.right;
    final avoid = palette?.inflate(4);
    if (avoid != null && avoid.overlaps(Rect.fromLTRB(left, y, right, y + 48))) {
      final before = avoid.left - left;
      final after = right - avoid.right;
      if (before >= after && before >= 44) {
        right = avoid.left;
      } else if (after >= 44) {
        left = avoid.right;
      } else if (avoid.bottom + 48 <= area.bottom) {
        y = avoid.bottom;
      } else if (avoid.top - 48 >= area.top) {
        y = avoid.top - 48;
      }
    }
    final width = math.min(336.0, right - left);
    final x = (box.center.dx - width / 2).clamp(left, math.max(left, right - width)).toDouble();
    Widget button(String label, IconData icon, VoidCallback press) => IconButton(
      tooltip: label,
      icon: Icon(icon, size: 20),
      onPressed: () {
        if (_embed == target.frame.id && _topic == target.id && _valid(target)) press();
      },
      constraints: const BoxConstraints.tightFor(width: 44, height: 44),
    );
    return Positioned(
      left: x,
      top: y,
      width: width,
      height: 48,
      child: Center(
        child: Material(
          elevation: 3,
          borderRadius: BorderRadius.circular(12),
          color: BrandTokens.of(host.context()).surface,
          child: SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                button('Add child', Icons.add, () => _insert(target)),
                if (!target.root) button('Add sibling', Icons.playlist_add, () => _insert(target, sibling: true)),
                button('Ask AI', Icons.auto_awesome_outlined, () {
                  final draft = _draft;
                  if (draft != null && (_saved?.text ?? draft.initial) != _text.text) {
                    host.toasts.show('Finish editing this topic first.');
                    return;
                  }
                  bool ask() {
                    if (!finish()) return false;
                    askMap(target.frame.id, target.id);
                    return true;
                  }

                  if (_awaitingFrame) {
                    unawaited(_afterSave(ask, samePosition: false));
                  } else {
                    ask();
                  }
                }),
                button('Paste into topic', Icons.content_paste, () => unawaited(paste())),
                button('Rename topic', Icons.edit_outlined, () {
                  final draft = _draft;
                  if (draft == null) {
                    _edit(target);
                  } else if (draft.heading) {
                    _field.requestFocus();
                  } else if ((_saved?.text ?? draft.initial) == _text.text) {
                    if (_apply([])) _edit(target);
                  } else if (_apply([], rename: true)) {
                    _renameAfter = target.frame.mapRevision;
                  }
                }),
                if (topic.childCount > 0)
                  button(
                    topic.collapsed ? 'Expand branch' : 'Collapse branch',
                    topic.collapsed ? Icons.unfold_more : Icons.unfold_less,
                    () => _apply([MapEditIn(kind: MapEditKind.collapse, topic: topic.id, collapsed: !topic.collapsed)]),
                  ),
                if (!target.root)
                  button(
                    'Duplicate branch',
                    Icons.library_add_outlined,
                    () => _apply([MapEditIn(kind: MapEditKind.duplicate, topic: topic.id)]),
                  ),
                PopupMenuButton<MapLayout>(
                  popUpAnimationStyle: AnimationStyle.noAnimation,
                  tooltip: 'Map layout',
                  icon: const Icon(Icons.account_tree_outlined, size: 20),
                  initialValue: target.map.layout,
                  onSelected: (layout) {
                    if (_valid(target) && _topic == target.id &&
                        _embed == target.frame.id &&
                        layout != target.map.layout) {
                      _apply([MapEditIn(kind: MapEditKind.layout, layout: layout)]);
                    }
                  },
                  itemBuilder: (_) => const [
                    PopupMenuItem(value: MapLayout.twoSided, child: Text('Both sides')),
                    PopupMenuItem(value: MapLayout.horizontal, child: Text('Horizontal')),
                    PopupMenuItem(value: MapLayout.vertical, child: Text('Vertical')),
                  ],
                ),
                if (!target.root)
                  button(
                    'Delete branch',
                    Icons.delete_outline,
                    () => _apply([MapEditIn(kind: MapEditKind.delete, topic: topic.id)]),
                  ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _editor(MapTopic target, _Draft draft) {
    final box = draft.box;
    final scale = target.scale;
    final height = math.max(box.height, mapTextHeight(_text.text, box.width, heading: draft.heading));
    final area = (target.origin + box.topLeft * scale) & (Size(box.width, height + 4) * scale);
    return Positioned.fromRect(
      rect: area,
      child: FittedBox(
        alignment: Alignment.topLeft,
        child: SizedBox(
          width: box.width,
          height: height + 4,
          child: ColoredBox(
            color: BrandTokens.light.sheetPlain,
            child: TextField(
              key: const ValueKey('map-editor'),
              focusNode: _field,
              controller: _text,
              style: draft.heading ? mapHeadingStyle : mapTextStyle,
              textDirection: startsFromRight(_text.text) ? TextDirection.rtl : TextDirection.ltr,
              textAlign: TextAlign.left,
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

  Widget? layer(Rect area, Rect? palette) {
    final owner = _owner;
    if (owner) _resumePress();
    final target = _current;
    final press = _press;
    if (target == null && press == null) return null;
    if (target != null) _refreshDraft(target);
    if (_retrySave && owner && !_awaitingFrame && _press == null && _intake == null) {
      _retrySave = false;
      host.controller.typed();
    }
    final ready = owner && _renameAfter != target?.frame.mapRevision;
    if (target != null && ready && _reveal && !area.isEmpty) {
      _reveal = false;
      final box = target.screen;
      final safe = area.deflate(10);
      final x = box.width > safe.width
          ? safe.left - box.left
          : box.left.clamp(safe.left, safe.right - box.width).toDouble() - box.left;
      final y = box.height + 52 > safe.height
          ? safe.top + 52 - box.top
          : box.top.clamp(safe.top + 52, safe.bottom - box.height).toDouble() - box.top;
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
    if (target != null && ready && _rename && _visible(target)) {
      _edit(target);
      _rename = _draft == null;
    }
    final color = BrandTokens.of(host.context()).accent;
    return Positioned.fill(
      child: Focus(
        focusNode: _focus,
        onKeyEvent: _keyEvent,
        child: Stack(
          children: [
            if (target != null && _visible(target)) ...[
              Positioned.fromRect(
                rect: target.screen,
                child: IgnorePointer(
                  child: DecoratedBox(
                    key: const ValueKey('map-topic'),
                    decoration: BoxDecoration(border: Border.all(color: color, width: 2)),
                    child: Align(
                      alignment: Alignment.bottomRight,
                      child: ColoredBox(color: color, child: const SizedBox.square(dimension: 9)),
                    ),
                  ),
                ),
              ),
              if (_draft case final draft?) _editor(target, draft),
              if (!area.isEmpty) _toolbar(target, area, palette),
            ],
            if (press != null && press.moved)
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
    var box = target.screen;
    if (press.action == _Action.resize) {
      box = Rect.fromPoints(box.topLeft, box.bottomRight + offset);
    } else {
      if (press.action == _Action.move) {
        final local = press.item == null ? target.heading : itemBounds(press.item!);
        box = (target.origin + local.topLeft * target.scale) & (local.size * target.scale);
      }
      box = box.shift(offset);
      if (target.topic.connectorEndpoints case (final from, final to) when press.action == _Action.branch) {
        final origin = target.origin - target.rect.topLeft * target.scale;
        canvas.drawLine(
          origin + Offset(from.$1, from.$2) * target.scale,
          origin + Offset(to.$1, to.$2) * target.scale + offset,
          paint,
        );
      }
    }
    canvas.drawRect(box, paint);
  }

  @override
  bool shouldRepaint(_Preview oldDelegate) => true;
}
