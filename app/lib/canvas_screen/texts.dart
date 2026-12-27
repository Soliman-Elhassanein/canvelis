import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/values.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/paper_painter.dart' show isDarkPaper;
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../embeds/floating_layer.dart';
import '../embeds/text_typing.dart';
import '../src/rust/api.dart' show PageFrameOut, Tool;
import '../theme/brand.dart' show darkTextColor, lightTextColor;
import 'canvas_host.dart';

class CanvasTexts {
  CanvasTexts(this._host, {required this.activateSelect, required this.onSignal, required this.onTouchpad});

  static const _pressLift = 16.0;
  static const _widthDrag = 30.0;
  static const _edgeGap = 8.0;
  static const _leastRoom = 60.0;

  final CanvasHost _host;
  final VoidCallback activateSelect;
  final void Function(PointerSignalEvent event) onSignal;
  final void Function(PointerEvent event) onTouchpad;

  TypedText? _typed;
  ({int pointer, Offset at, int? on})? _press;
  (TextEditingValue, Size)? _followed;
  Rect _area = Rect.zero;

  int? get floatingId => _floating ? _typed?.id : null;
  bool _floating = false;
  bool get typing => _typed != null;
  bool get chosen => !_host.controller.handSelected && _host.controller.tool.bridge == Tool.text;
  bool get _drawing => !_host.controller.handSelected &&
      _host.controller.tool != CanvasTool.select && _host.controller.tool != CanvasTool.text;
  bool get canUndo => _typed!.undo.value.canUndo;
  bool get canRedo => _typed!.undo.value.canRedo;

  void undo() => _typed!.undo.undo();
  void redo() => _typed!.undo.redo();

  int? _textAt(Offset at) => _host.feed.lastFrame?.pinned
      .where((embed) => embed.text && embed.pictureRect.contains(at)).lastOrNull?.id;

  bool pressTaken(PointerDownEvent event) {
    if (!typing || event.buttons & kPrimaryButton == 0) return false;
    final next = chosen ? _textAt(event.localPosition) : null;
    finish();
    _host.frames.changed(FrameReason.text);
    return typing || _drawing || chosen && next == null;
  }

  static Rect _pageRect(PageFrameOut page) => Rect.fromLTRB(page.rectScreen[0], page.rectScreen[1], page.rectScreen[2], page.rectScreen[3]);

  void down(PointerSample sample) {
    final at = Offset(sample.x, sample.y);
    final on = _textAt(at);
    if (on == null && !_place(at)) return;
    _press = (pointer: sample.pointer, at: at, on: on);
    if (on != null) return;
    _open(_newBox(at, ''));
  }

  void _full() => _host.toasts.show('This text box is full. Go on in a new one.');

  void drop(Offset at, String value) {
    final id = _textAt(at);
    id == null ? paste(at, value) : join(id, value);
  }

  void join(int id, String value) {
    if (id == _typed?.id) return paste(Offset.zero, value);
    finish();
    final text = plainLines(value);
    if (typing || text.trim().isEmpty) return;
    final typed = _boxOf(id, more: text);
    if (typed == null) return;
    final full = typed.typing.text.length > mostTypedLetters;
    final stored = full ? null : _store(typed);
    typed.dispose();
    if (full) return _full();
    if (stored == null) {
      _host.toasts.show("Canvelis couldn't change this text box.");
      return;
    }
    if (_host.feed.lastFrame!.pinned.any((embed) => embed.id == id)) {
      activateSelect();
      _host.controller.selectImages([id]);
    }
    _host.frames.changed(FrameReason.text);
  }

  void paste(Offset at, String value) {
    final text = plainLines(value);
    if (text.length > mostTypedLetters) return _full();
    if (_typed case final typed?) {
      final field = typed.focus.context?.findAncestorStateOfType<EditableTextState>();
      final old = typed.typing.value;
      if (field == null || !old.selection.isValid) return;
      field.userUpdateTextEditingValue(
        old.replaced(old.selection, text).copyWith(
          selection: TextSelection.collapsed(offset: old.selection.start + text.length),
          composing: TextRange.empty,
        ),
        SelectionChangedCause.keyboard,
      );
      return;
    }
    if (text.trim().isEmpty || !_place(at)) return;
    final typed = _newBox(at, text);
    final added = _store(typed);
    typed.dispose();
    if (added == null) {
      _host.toasts.show("Canvelis couldn't add this text box.");
      return;
    }
    activateSelect();
    _host.controller.selectImages([added.id!]);
    _host.frames.changed(FrameReason.text);
  }

  TypedText _newBox(Offset at, String text) {
    final frame = _host.feed.lastFrame!;
    final page = frame.pages.where((page) => _pageRect(page).contains(at)).firstOrNull;
    final paper = page?.paper.paperColor ?? frame.infinitePaper?.paperColor ?? 0xFFFFFFFF;
    final edge = math.min(_area.right, page == null ? double.infinity : _pageRect(page).right);
    return TypedText(
      text: text,
      color: (isDarkPaper(paper) ? lightTextColor : darkTextColor).toARGB32(),
      size: textBoxSize,
      wrap: math.max(_leastRoom, edge - at.dx - _edgeGap),
      width: 0,
    );
  }

  bool _place(Offset at) => _host.controller.startText(at.dx, at.dy - _pressLift) || _host.controller.startText(at.dx, at.dy);

  void move(PointerSample sample) {
    final press = _press;
    if (press == null || press.pointer != sample.pointer || press.on != null) return;
    final wide = (sample.x - press.at.dx).abs();
    if (wide <= _widthDrag || !_place(Offset(math.min(sample.x, press.at.dx), press.at.dy))) return;
    _typed!
      ..wrap = 0
      ..width = wide;
  }

  void up() {
    final press = _press;
    _press = null;
    if (press == null) return;
    if (press.on case final on?) {
      edit(on, at: press.at);
    } else {
      _typed?.focus.requestFocus();
    }
  }

  void cancel() {
    if (_press == null) return;
    _press = null;
    finish();
  }

  TypedText? _boxOf(int id, {String? more, Color? paper}) {
    final content = _host.engine.textEmbed(id);
    final frame = _host.feed.lastFrame;
    final width = frame?.floatingEmbeds.where((embed) => embed.id == id).firstOrNull?.pageWidth ??
        frame?.pinned.where((embed) => embed.id == id).firstOrNull?.pageWidth;
    if (content == null || width == null) return null;
    return TypedText(id: id, text: more == null ? content.text : '${content.text}\n$more',
        color: content.color, size: content.size, wrap: content.wrap, width: width,
        background: content.background == null ? paper : Color(content.background!));
  }

  void edit(int id, {Offset? at, Offset? local, Color? paper}) {
    finish();
    final typed = typing ? null : _boxOf(id, paper: paper);
    if (typed == null) return;
    final frame = _host.feed.lastFrame!;
    _floating = frame.floatingEmbeds.any((embed) => embed.id == id);
    final shown = frame.pinned.where((embed) => embed.id == id).firstOrNull;
    final point = at == null || shown == null ? local : (at - shown.pictureRect.topLeft) / shown.pageZoom;
    if (point != null) {
      final layout = TextBoxLayout.fromEmbed(_host.engine.textEmbed(id)!, typed.width);
      final place = layout.sourceAt(point);
      layout.dispose();
      if (place != null) typed.typing.selection = TextSelection.collapsed(offset: place);
    }
    _host.controller.clearSelection();
    _open(typed);
    _host.pictures?.texts.typed = id;
    _typed!.focus.requestFocus();
  }

  void _open(TypedText typed) {
    _typed = typed;
    _followed = null;
    var words = typed.typing.text;
    void changed() => _host.frames.changed(FrameReason.text);
    changed();
    typed.undo.addListener(changed);
    typed.typing.addListener(() {
      changed();
      if (typed.typing.text == words) return;
      words = typed.typing.text;
      _host.controller.typed();
    });
    typed.focus.addListener(() {
      final state = SchedulerBinding.instance.lifecycleState;
      if (typed.focus.hasFocus || state != null && state != AppLifecycleState.resumed || !identical(_typed, typed)) return;
      finish();
      changed();
    });
  }

  void keep() {
    final typed = _typed;
    if (typed == null) return;
    final Size(:width, :height) = typed.box;
    _host.controller.keepTyped(typed.id, typed.content, width: width, height: height);
  }

  ({int? id})? _store(TypedText typed) {
    final controller = _host.controller;
    final id = typed.id;
    if (typed.empty) return id == null || controller.deleteImage(id) ? (id: null) : null;
    final Size(:width, :height) = typed.box;
    if (id != null) return controller.changeText(id, typed.content, width: width, height: height) == null ? null : (id: id);
    final added = controller.addText(typed.content, width: width, height: height);
    return added == null ? null : (id: added);
  }

  int? finish() {
    final typed = _typed;
    if (typed == null) return null;
    _press = null;
    keep();
    final stored = _store(typed);
    if (stored == null) {
      _host.toasts.show("Canvelis couldn't ${typed.id == null ? 'add' : 'change'} this text box.");
      return null;
    }
    final focused = typed.focus.hasFocus;
    _typed = null;
    _floating = false;
    _host.pictures?.texts.typed = null;
    if (focused) _host.focus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) => typed.dispose());
    return stored.id;
  }

  void _done() {
    final stays = _floating || _drawing;
    final id = finish();
    if (typing) return;
    if (stays) {
      _host.frames.changed(FrameReason.text);
      return;
    }
    activateSelect();
    if (id != null) _host.controller.selectImages([id]);
    _host.frames.changed(FrameReason.text);
  }

  void _follow(Size viewport) {
    final typed = _typed!;
    final now = (typed.typing.value, viewport);
    if (now == _followed) return;
    _followed = now;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final field = typed.focus.context?.findAncestorStateOfType<EditableTextState>()?.renderEditable;
      final stack = _host.stackKey.currentContext?.findRenderObject();
      if (!identical(_typed, typed) || !typed.focus.hasFocus || field == null || stack == null || !field.hasSize) return;
      final caret = MatrixUtils.transformRect(field.getTransformTo(stack),
          field.getLocalRectForCaret(typed.typing.selection.extent));
      double into(double start, double end, double least, double most) => end - start > most - least || start < least
          ? (least - start).ceilToDouble()
          : end > most ? (most - end).floorToDouble() : 0;
      final by = Offset(into(caret.left, caret.right, _area.left, _area.right), into(caret.top, caret.bottom, _area.top, _area.bottom));
      if (by == Offset.zero || !by.isFinite) return;
      _host.controller.pan(by.dx, by.dy);
      _host.frames.changed(FrameReason.view);
    });
  }

  Widget? field(Size viewport, Rect area) {
    _area = area;
    final typed = _typed;
    if (typed == null || _floating) return null;
    final place = _host.engine.textPlace(typed.id);
    if (place == null) return null;
    _follow(viewport);
    final (x, y, scale) = place;
    return Positioned.fill(child: Listener(
      behavior: HitTestBehavior.deferToChild,
      onPointerSignal: onSignal,
      onPointerPanZoomStart: onTouchpad,
      onPointerPanZoomUpdate: onTouchpad,
      onPointerPanZoomEnd: onTouchpad,
      child: Stack(children: [
        _field(typed, Offset(x, y), scale),
      ]),
    ));
  }

  Widget floatingField(FloatingFit fit) => _field(_typed!, fit.rect.topLeft, fit.zoom);

  Widget _field(TypedText typed, Offset at, double scale) => TextTypingField(
    key: ObjectKey(typed),
    typed: typed,
    at: at,
    scale: scale,
    onDone: _done,
    onFull: _full,
  );

  void dispose() => _typed?.dispose();
}
