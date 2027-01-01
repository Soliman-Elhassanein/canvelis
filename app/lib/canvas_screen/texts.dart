import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter/services.dart' show Clipboard, ClipboardData;
import 'package:flutter/material.dart' show Brightness, Colors, Icons, Theme;
import 'package:flutter/gestures.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/widgets.dart';

import '../ai/writing.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/values.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/paper_painter.dart' show isDarkPaper;
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/text_marks.dart' show TextLine, TextLineKind, parseImageLine, referencedAssetIds, textLines;
import '../canvas/render/typed_page_layout.dart';
import '../embeds/embed_clipboard.dart' show EmbedClipboard, PageClipboard;
import '../embeds/embed_surface.dart';
import '../embeds/floating_layer.dart';
import '../embeds/pdf_search_bar.dart' show PdfHeaderButton;
import '../embeds/text_typing.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, PageFrameOut, Tool, TypedPageOut;
import '../theme/brand.dart' show BrandTokens, darkTextColor, lightTextColor;
import 'canvas_host.dart';

class CanvasTexts {
  CanvasTexts(
    this._host, {
    required this.activateSelect,
    required this.restoreAfterText,
    required this.onSignal,
    required this.onTouchpad,
    required this.textColors,
    required this.isPageMode,
    required this.pagePaperMm,
    required this.isWide,
    required this.pageClipboard,
    required this.imageInfo,
    required this.imageOf,
    required this.focusAssistant,
  });

  static const _pressLift = 16.0;
  static const _widthDrag = 30.0;
  static const _edgeGap = 8.0;
  static const _leastRoom = 60.0;
  static const _leastWidth = 40.0;

  final CanvasHost _host;
  final VoidCallback activateSelect;
  final VoidCallback restoreAfterText;
  final void Function(PointerSignalEvent event) onSignal;
  final void Function(PointerEvent event) onTouchpad;
  final (int?, int?) Function() textColors;
  final bool Function() isPageMode;
  final (double, double)? Function() pagePaperMm;
  final bool Function(int id) isWide;
  final PageImageInfo Function(int assetId) imageInfo;
  final ui.Image? Function(int assetId, double side) imageOf;
  final ValueChanged<WritingTarget> focusAssistant;

  final PageClipboard pageClipboard;
  TypedText? _typed;
  ({int page, bool Function() current, String text, Uint8List token, Map<int, int> images})? _copiedImage;
  Future<bool> _writing = Future.value(true);
  bool _placing = false;
  ({int pointer, Offset at, int? on, bool page, bool created})? _press;
  (TextEditingValue, Size)? _followed;
  Rect _area = Rect.zero;

  late final surface = EmbedSurface(
    kind: EmbedKind.text,
    sizing: ReflowSizing(least: const Size(_leastWidth, 0), resize: _resize),
    floats: true,
    editingHoldsPill: false,
    editing: () => typingPage ? null : activeTextId,
    shown: (_) => true,
    title: (embed) => embed.name,
    actions: (id) => [(Icons.article_outlined, 'Convert to page', () => convertToPage(id))],
    tools: markdownButton,
    editor: (room) => field(room.viewport, room.area),
    keep: () {
      keep();
      return true;
    },
    finish: () {
      finish();
      return true;
    },
    dispose: dispose,
  );

  int? get activeTextId => _typed?.id;

  bool _showsMarkdown(int id) => _host.pictures?.texts.showsMarkdown(id) ?? false;

  void toggleMarkdown(int id) {
    _host.pictures?.texts.toggleMarkdown(id);
    _host.feed.invalidatePresentation();
    final typed = _typed;
    if (typed != null && typed.id == id) {
      typed.typing.showMarkdown = _showsMarkdown(id);
      _followed = null;
      typed.focus.requestFocus();
    }
    _host.frames.changed(FrameReason.text);
  }

  Widget markdownButton(int id) => TextFieldTapRegion(child: PdfHeaderButton(
    Icons.code, 'Show Markdown', () => toggleMarkdown(id),
    key: ValueKey('show-markdown-$id'), width: 44, selected: _showsMarkdown(id),
  ));

  void _resize(EmbedFrame embed, Rect rect, {required double width, required bool commit}) {
    final content = _host.engine.textEmbed(embed.id);
    if (content == null) return;
    var height = rect.height;
    if (width != embed.pageWidth) {
      final layout = TextBoxLayout(content.text, color: Color(content.color), size: content.size, width: width);
      final box = layout.box;
      layout.dispose();
      height = box.height * rect.width / width;
      if (commit) {
        _host.controller.changeText(embed.id, (text: content.text, color: content.color, background: content.background, size: content.size, wrap: 0),
            width: width, height: box.height);
        _host.frames.changed(FrameReason.text);
        return;
      }
    }
    _host.controller.resizePinned(embed.id, [rect.left, rect.top, rect.width, height], width: width, commit: commit);
    _host.frames.changed(FrameReason.text);
  }

  int? get activePageId => _typed?.isPage == true ? _typed?.id : null;
  int? get floatingId => _floating && !typingPage ? _typed?.id : null;
  TypedText? get typingPageWindow => (_floating || (_typed?.id != null && isWide(_typed!.id!))) && typingPage ? _typed : null;
  bool _floating = false;
  bool get typing => _typed != null;
  bool get typingPage => _typed?.isPage ?? false;
  bool get chosen => !_host.controller.handSelected && _host.controller.tool.bridge == Tool.text;
  bool get _drawing => !_host.controller.handSelected &&
      _host.controller.tool != CanvasTool.select && _host.controller.tool != CanvasTool.text;
  bool get canUndo => _typed!.undo.value.canUndo;
  bool get canRedo => _typed!.undo.value.canRedo;

  void undo() => _typed!.undo.undo();
  void redo() => _typed!.undo.redo();

  (int id, bool page)? _itemAt(Offset at) {
    final hit = _host.feed.lastFrame?.pinned
        .where((embed) => (embed.text || embed.page) && embed.pictureRect.contains(at))
        .lastOrNull;
    return hit == null ? null : (hit.id, hit.page);
  }

  int? _textAt(Offset at) => _host.feed.lastFrame?.pinned
      .where((embed) => embed.text && embed.pictureRect.contains(at)).lastOrNull?.id;

  bool pressTaken(PointerDownEvent event) {
    if (!typing || event.buttons & kPrimaryButton == 0) return false;
    final stylus = event.kind == PointerDeviceKind.stylus || event.kind == PointerDeviceKind.invertedStylus;
    final wasChosen = chosen;
    final next = wasChosen ? _itemAt(event.localPosition) : null;
    finish();
    _host.frames.changed(FrameReason.text);
    if (wasChosen && _host.controller.handSelected) return true;
    if (stylus && _drawing) return typing;
    return typing || _drawing || chosen && next == null;
  }

  static Rect _pageRect(PageFrameOut page) => Rect.fromLTRB(page.rectScreen[0], page.rectScreen[1], page.rectScreen[2], page.rectScreen[3]);

  void down(PointerSample sample) {
    final at = Offset(sample.x, sample.y);
    final hit = _itemAt(at);
    if (hit != null) {
      _press = (pointer: sample.pointer, at: at, on: hit.$1, page: hit.$2, created: false);
      return;
    }
    if (isPageMode()) {
      if (_host.settings.textOnce) {
        _press = (pointer: sample.pointer, at: at, on: null, page: true, created: true);
        return;
      }
      final id = _addPage(at)?.$1;
      if (id == null) return;
      _press = (pointer: sample.pointer, at: at, on: id, page: true, created: true);
      return;
    }
    if (!_place(at)) return;
    _press = (pointer: sample.pointer, at: at, on: null, page: false, created: true);
    _open(_newBox(at, ''), placing: true);
  }

  (int, double)? _addPage(Offset at) {
    final paper = pagePaperMm();
    final width = paper != null
        ? paper.$1 * typedPagePxPerMm + 2 * typedPageTrayInset
        : math.min(typedPageDefaultWidth, math.max(240.0, _area.width - 28));
    final height = paper != null
        ? paper.$2 * typedPagePxPerMm + 2 * typedPageTrayInset
        : typedPageMinHeight;
    final id = _host.controller.addTypedPage(
      '',
      '',
      const [],
      paperWidthMm: paper?.$1,
      paperHeightMm: paper?.$2,
      x: at.dx,
      y: at.dy,
      width: width,
      height: height,
    );
    return id == null ? null : (id, width);
  }

  void _full() => _host.toasts.show(typingPage ? 'This page is full. Go on in a new one.' : 'This text box is full. Go on in a new one.');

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

  void paste(Offset at, String value, {Map<int, int> imageLines = const {}}) {
    final text = plainLines(value);
    if (text.length > mostTypedLetters) return _full();
    if (_typed case final typed?) {
      final field = typed.focus.context?.findAncestorStateOfType<EditableTextState>();
      final old = typed.typing.value;
      if (field == null || !old.selection.isValid) return;
      final next = old.replaced(old.selection, text).copyWith(
        selection: TextSelection.collapsed(offset: old.selection.start + text.length),
        composing: TextRange.empty,
      );
      field.userUpdateTextEditingValue(
        imageLines.isEmpty ? next : PageImagePaste(next, imageLines),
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

  static Iterable<Rect> _clearOf(Rect room, Rect cover) sync* {
    if (!room.overlaps(cover)) {
      yield room;
      return;
    }
    yield Rect.fromLTRB(room.left, room.top, cover.left, room.bottom);
    yield Rect.fromLTRB(cover.right, room.top, room.right, room.bottom);
    yield Rect.fromLTRB(room.left, room.top, room.right, cover.top);
    yield Rect.fromLTRB(room.left, cover.bottom, room.right, room.bottom);
  }

  static Rect _answerBox(TypedText typed, Offset at, Rect room, List<Rect> avoid) {
    final original = at & typed.box;
    if (!avoid.any(original.overlaps)) return original;
    var spaces = [Rect.fromLTRB(room.left, at.dy, room.right, room.bottom)];
    for (final cover in avoid) {
      if (cover.isEmpty) continue;
      spaces = [
        for (final space in spaces)
          for (final part in _clearOf(space, cover.inflate(_edgeGap - textBoxPadding.left)))
            if (part.width >= _leastRoom && part.height >= textBoxSize + textBoxPadding.vertical) part,
      ];
    }
    if (spaces.isEmpty) return original;
    final fitting = spaces.where((space) => space.width >= original.width && space.height >= original.height);
    final area = fitting.firstOrNull ?? spaces.reduce((a, b) => a.width * a.height >= b.width * b.height ? a : b);
    if (typed.wrap > area.width) typed.wrap = area.width;
    final box = typed.box;
    final x = at.dx.clamp(area.left, math.max(area.left, area.right - box.width)).toDouble();
    return Offset(x, area.top) & box;
  }

  void addAnswer(BigInt revision, String source, {required bool page, required List<Rect> avoid}) {
    if (typing) {
      _host.toasts.show('Finish editing before adding an answer.');
      return;
    }
    if (source.length > mostTypedLetters) {
      _host.toasts.show('This answer is too long to edit on the canvas.');
      return;
    }
    final frame = _host.feed.lastFrame!;
    var room = _area;
    if (frame.infinitePaper == null) {
      room = Rect.zero;
      for (final page in frame.pages) {
        final visible = _area.intersect(_pageRect(page));
        if (!visible.isEmpty && visible.width * visible.height > room.width * room.height) room = visible;
      }
    }
    if (room.isEmpty) {
      _host.toasts.show('Move a page into view first.');
      return;
    }
    final at = room.topLeft + Offset(math.min(16.0, room.width / 4), math.min(page ? 16.0 : 48.0, room.height / 4));
    final int? id;
    if (page) {
      if (source.split('\n').any((line) => parseImageLine(line)?.assetId != null)) {
        _host.toasts.show('Use editable source for answers with local image references.');
        return;
      }
      final box = _pageSize(source, room.width);
      final x = math.max(at.dx, room.center.dx - box.width / 2);
      id = _host.engine.addAnswerPage(revision, source, (x, at.dy, box.width, box.height));
    } else {
      final typed = _newBox(at, source);
      try {
        final box = _answerBox(typed, at, room, avoid);
        id = _host.engine.addAnswerText(revision, typed.content, (box.left, box.top, box.width, box.height));
      } finally {
        typed.dispose();
      }
    }
    if (id == null) {
      _host.toasts.show('Could not add the answer here.');
      return;
    }
    _host.controller.edited();
    _host.frames.changed(FrameReason.text);
  }

  TypedText _newBox(Offset at, String text) {
    final frame = _host.feed.lastFrame!;
    final page = frame.pages.where((page) => _pageRect(page).contains(at)).firstOrNull;
    final paper = page?.paper.paperColor ?? frame.infinitePaper?.paperColor ?? 0xFFFFFFFF;
    final edge = math.min(_area.right, page == null ? double.infinity : _pageRect(page).right);
    final (ink, fill) = textColors();
    return TypedText(
      text: text,
      background: fill == null ? null : Color(fill),
      color: ink ?? (isDarkPaper(paper) ? lightTextColor : darkTextColor).toARGB32(),
      size: textBoxSize,
      wrap: math.max(_leastRoom, edge - at.dx - _edgeGap),
      width: 0,
    );
  }

  bool _place(Offset at) => _host.controller.startText(at.dx, at.dy - _pressLift) || _host.controller.startText(at.dx, at.dy);

  void move(PointerSample sample) {
    final press = _press;
    if (press == null || press.pointer != sample.pointer || press.page || press.on != null) return;
    final wide = (sample.x - press.at.dx).abs();
    if (wide <= _widthDrag || !_place(Offset(math.min(sample.x, press.at.dx), press.at.dy))) return;
    _typed!
      ..wrap = 0
      ..width = wide;
  }

  void up({required bool cancelled}) {
    if (cancelled && _host.settings.textOnce) return cancel();
    final press = _press;
    _press = null;
    if (press == null) return;
    if (press.page && press.on == null) {
      if (_addPage(press.at) case (final id, final width)) {
        editPage(id, placing: true, initialWidth: width);
      }
    } else if (press.on case final on?) {
      if (press.page) {
        editPage(on, at: press.at, placing: press.created);
      } else {
        edit(on, at: press.at);
      }
    } else {
      _typed?.focus.requestFocus();
    }
  }

  void cancel() {
    if (_press == null) return;
    _press = null;
    finish(restore: false);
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

  void recolor(int id, int? color, {required bool background}) {
    if (_typed?.id == id) finish(restore: false);
    if (typing) return;
    final typed = _boxOf(id);
    if (typed == null) return;
    if (background) {
      _host.controller.setTextBackground(id, color);
    } else if (color != null && color != typed.color) {
      final Size(:width, :height) = typed.box;
      _host.controller.changeText(id, (
        text: typed.typing.text, color: color, background: typed.background?.toARGB32(), size: typed.size, wrap: typed.wrap,
      ), width: width, height: height);
    }
    typed.dispose();
    _host.frames.changed(FrameReason.text);
  }

  void edit(int id, {TextSelection? selection, Offset? at, Offset? local, Color? paper}) {
    finish();
    final typed = typing ? null : _boxOf(id, paper: paper);
    if (typed == null) return;
    final frame = _host.feed.lastFrame!;
    _floating = frame.floatingEmbeds.any((embed) => embed.id == id);
    final shown = frame.pinned.where((embed) => embed.id == id).firstOrNull;
    final point = at == null || shown == null ? local : (at - shown.pictureRect.topLeft) / shown.pageZoom;
    typed.typing.showMarkdown = _showsMarkdown(id);
    if (point != null) {
      final layout = TextBoxLayout.fromEmbed(_host.engine.textEmbed(id)!, typed.width, showMarkdown: _showsMarkdown(id));
      final place = layout.sourceAt(point);
      layout.dispose();
      if (place != null) typed.typing.selection = TextSelection.collapsed(offset: place);
    }
    if (selection != null) typed.typing.selection = selection;
    _host.controller.clearSelection();
    _open(typed);
    _host.pictures?.texts.typed = id;
    _typed!.focus.requestFocus();
  }

  void clearCopiedImage() => _copiedImage = null;

  bool _rememberImage(String text) {
    clearCopiedImage();
    final typed = _typed;
    if (typed == null || !typed.isPage || typed.id == null) return false;
    final editor = typed.typing;
    final selection = editor.selection;
    if (!selection.isValid) return false;
    final images = <int, int>{};
    void capture(TextLine line, int offset) {
      if (line.kind != TextLineKind.image || line.start < selection.start || line.end > selection.end) return;
      final asset = parseImageLine(editor.text.substring(line.start, line.end))?.assetId;
      if (asset != null && typed.images.contains(asset)) images[offset] = asset;
    }
    if (selection.textInside(editor.text) == text) {
      for (final line in editor.lines) {
        capture(line, line.start - selection.start);
      }
    } else if (editor.selectedWords(onImage: capture) != text) {
      return false;
    }
    if (images.isEmpty) return false;
    final random = math.Random.secure();
    final token = Uint8List.fromList(List.generate(16, (_) => random.nextInt(256)));
    _copiedImage = (page: typed.id!, current: _host.engine.captureImageScope(), text: text, token: token, images: images);
    final hadText = Clipboard.hasStrings().catchError((Object _) => true);
    var immediate = true;
    Timer.run(() => immediate = false);
    _writing = _writing.then((_) async {
      bool current() => identical(_copiedImage?.token, token);
      void failed() {
        if (_host.mounted() && current()) _host.toasts.show("Canvelis couldn't copy this text.");
      }
      if (!current()) return false;
      try {
        await pageClipboard.writePageText(text, token);
        return current();
      } catch (_) {
        if (!current()) return false;
        try {
          if (!immediate) {
            final clipboard = pageClipboard;
            final hasText = await Clipboard.hasStrings();
            if (hasText || clipboard is EmbedClipboard && !await clipboard.isEmpty()) {
              failed();
              return hasText && !await hadText && current();
            }
          }
          if (!current()) return false;
          await Clipboard.setData(ClipboardData(text: text));
          return current();
        } catch (_) {
          failed();
          return false;
        } finally {
          if (current()) clearCopiedImage();
        }
      }
    });
    return true;
  }

  Future<bool> pasteCopiedImages() async {
    final typed = _typed;
    final copy = _copiedImage;
    if (copy == null || typed == null || !typed.isPage) return false;
    final field = typed.focus.context?.findAncestorStateOfType<EditableTextState>();
    final before = typed.typing.value;
    if (field == null || !before.selection.isValid) return false;
    (String, Uint8List?)? data;
    try {
      if (!await _writing) return true;
      data = await pageClipboard.readPageText();
    } catch (_) {
      data = null;
    }
    if (!_host.mounted() || !field.mounted || !identical(_typed, typed) || typed.typing.value != before) return true;
    if (data == null) return false;
    final text = plainLines(data.$1);
    final imageLines = <int, int>{};
    if (identical(_copiedImage?.token, copy.token) && listEquals(copy.token, data.$2) && text == copy.text && copy.current()) {
      final owned = _host.engine.typedPageImages(copy.page);
      if (owned != null) {
        final next = before.text.replaceRange(before.selection.start, before.selection.end, text);
        for (final (index, line) in textLines(next).indexed) {
          if (line.kind != TextLineKind.image) continue;
          final asset = copy.images[line.start - before.selection.start];
          if (asset != null && owned.contains(asset) && parseImageLine(next.substring(line.start, line.end))?.assetId == asset) {
            imageLines[index] = asset;
          }
        }
      }
    }
    paste(Offset.zero, text, imageLines: imageLines);
    field.hideToolbar();
    return true;
  }

  void _open(TypedText typed, {bool placing = false}) {
    _placing = placing;
    if (typed.id case final id?) _host.editingSource(id);
    _typed = typed;
    _followed = null;
    var previous = typed.typing.text;
    var images = typed.images;
    void changed() => _host.frames.changed(FrameReason.text);
    changed();
    typed.undo.addListener(changed);
    typed.typing.addListener(() {
      changed();
      if (previous == typed.typing.text && listEquals(images, typed.images)) return;
      previous = typed.typing.text;
      images = typed.images;
      _host.controller.typed();
    });
    typed.focus.addListener(() {
      final state = SchedulerBinding.instance.lifecycleState;
      if (typed.pickingColor || typed.focus.hasFocus || state != null && state != AppLifecycleState.resumed || !identical(_typed, typed)) return;
      finish();
      changed();
    });
  }

  void editPage(int id, {Offset? at, Offset? local, bool wide = false, TextSelection? selection,
      bool placing = false, double? initialWidth}) {
    finish(restore: !placing);
    if (typing) return;
    final content = _host.engine.typedPage(id);
    final frame = _host.feed.lastFrame;
    if (content == null || frame == null) return;
    final isFloating = frame.floatingEmbeds.any((embed) => embed.id == id);
    final embedWidth = initialWidth ?? frame.floatingEmbeds.where((embed) => embed.id == id).firstOrNull?.pageWidth ??
        frame.pinned.where((embed) => embed.id == id).firstOrNull?.pageWidth;
    if (embedWidth == null) return;
    final wideWidth = math.min(math.max(160.0, _area.width - 56), math.max(200.0, (_area.width * 0.75).floorToDouble()));
    final width = wide ? wideWidth : embedWidth;
    final context = _host.context();
    final t = BrandTokens.of(context);
    final paper = Theme.of(context).brightness == Brightness.dark ? t.desk : Colors.white;
    final typed = TypedText(
      id: id,
      isPage: true,
      images: content.images,
      onCopy: _rememberImage,
      onImagePaste: pasteCopiedImages,
      paperWidthMm: content.paperWidthMm,
      paperHeightMm: content.paperHeightMm,
      minHeight: typedPageMinHeight,
      storedWidth: wide ? embedWidth : null,
      imageInfo: imageInfo,
      text: content.text,
      color: t.ink.toARGB32(),
      background: paper,
      size: typedPageSize,
      wrap: 0,
      width: width,
    );
    typed.typing.showMarkdown = _showsMarkdown(id);
    if (selection != null && selection.isValid && selection.end <= content.text.length) {
      typed.typing.selection = selection;
    } else {
      final shown = frame.pinned.where((embed) => embed.id == id).firstOrNull;
      final point = wide ? local : (at == null || shown == null ? local : (at - shown.pictureRect.topLeft) / shown.pageZoom);
      if (point != null) {
        final layout = TypedPageLayout.fromPage(
          content,
          width,
          showMarkdown: _showsMarkdown(id),
          ink: t.ink,
          paper: paper,
          sheetColor: Theme.of(context).brightness == Brightness.dark ? t.surface : (content.paperWidthMm != null ? t.sheetPlain : paper),
          lineColor: t.line,
          subtleInk: t.graphite,
          imageInfo: imageInfo,
        );
        final place = layout.sourceAt(point);
        layout.dispose();
        if (place != null) typed.typing.selection = TextSelection.collapsed(offset: place);
      }
    }
    _floating = isFloating;
    _host.controller.clearSelection();
    _open(typed, placing: placing);
    if (!isFloating && !wide) _host.pictures?.texts.typed = id;
    _typed!.focus.requestFocus();
  }

  void reopenIfTyping(int id, {required bool wide}) {
    final typed = _typed;
    if (typed == null || !typed.isPage || typed.id != id) return;
    final selection = typed.typing.selection;
    editPage(id, wide: wide, selection: selection, placing: _placing);
  }

  void _askAssistant() {
    final target = _captureWriting();
    if (target != null) focusAssistant(target);
  }

  WritingTarget? _captureWriting() {
    final typed = _typed;
    if (typed == null) return null;
    final value = typed.typing.value;
    final selection = value.selection;
    if (!selection.isValid || selection.isCollapsed) {
      _host.toasts.show('Select some text first, then ask.');
      return null;
    }
    final source = value.text;
    final start = selection.start;
    final end = selection.end;
    if (start < 0 || end > source.length || source.substring(start, end).trim().isEmpty) {
      _host.toasts.show('Select some text first, then ask.');
      return null;
    }
    final page = typed.isPage;
    final id = finish(restore: false);
    if (id == null) return null;
    _host.frames.changed(FrameReason.text);
    final revision = _host.engine.sourceRevision(id);
    final stored = page ? _host.engine.typedPage(id)?.text : _host.engine.textEmbed(id)?.text;
    if (revision == null || stored != source) return null;
    return WritingTarget(
      id: id,
      page: page,
      name: '${page ? 'Page' : 'Text box'} · selection',
      source: source,
      start: start,
      end: end,
      current: () => _typed?.id != id && _host.engine.sourceRevision(id) == revision,
    );
  }

  String? applyWriting(WritingTarget target, WritingApply apply, String answer) {
    final id = target.id;
    if (id == null) return 'This text is no longer on the canvas.';
    if (typing) {
      finish();
      if (typing) return "Canvelis couldn't store this text.";
    }
    if (!target.current()) return 'The text changed while you waited. Select it again.';
    return target.page ? _applyPageWriting(target, apply, answer, id) : _applyBoxWriting(target, apply, answer, id);
  }

  String? _applyBoxWriting(WritingTarget target, WritingApply apply, String answer, int id) {
    const failed = "Canvelis couldn't change this text box.";
    final typed = _boxOf(id);
    if (typed == null) return failed;
    final result = writingEdit(
      captured: target.source,
      current: typed.typing.text,
      start: target.start,
      end: target.end,
      answer: answer,
      apply: apply,
      most: mostTypedLetters,
    );
    switch (result) {
      case WritingRefused(:final refusal):
        typed.dispose();
        return writingRefusalMessage(refusal, 'text box');
      case WritingChanged():
        typed.typing.text = result.text;
        final Size(:width, :height) = typed.box;
        final content = typed.content;
        typed.dispose();
        if (_host.controller.changeText(id, content, width: width, height: height) != true) return failed;
        _host.frames.changed(FrameReason.text);
        return null;
    }
  }

  String? _applyPageWriting(WritingTarget target, WritingApply apply, String answer, int id) {
    const failed = "Canvelis couldn't change this page.";
    final content = _host.engine.typedPage(id);
    final frame = _host.feed.lastFrame;
    if (content == null || frame == null) return failed;
    final width = frame.floatingEmbeds.where((embed) => embed.id == id).firstOrNull?.pageWidth ??
        frame.pinned.where((embed) => embed.id == id).firstOrNull?.pageWidth;
    if (width == null) return failed;
    final result = writingEdit(
      captured: target.source,
      current: content.text,
      start: target.start,
      end: target.end,
      answer: answer,
      apply: apply,
      most: mostTypedLetters,
      protected: [
        for (final line in textLines(content.text))
          if (line.kind == TextLineKind.image) (line.start, line.end),
      ],
    );
    switch (result) {
      case WritingRefused(:final refusal):
        return writingRefusalMessage(refusal, 'page');
      case WritingChanged():
        final height = _pageHeight(content, result.text, width);
        if (_host.controller.changeTypedPage(
              id,
              result.text,
              referencedAssetIds(result.text, owned: content.images),
              width: width,
              height: height,
            ) != true) {
          return failed;
        }
        _host.frames.changed(FrameReason.text);
        return null;
    }
  }

  double _pageHeight(TypedPageOut content, String text, double width) {
    final context = _host.context();
    final t = BrandTokens.of(context);
    final dark = Theme.of(context).brightness == Brightness.dark;
    final paginated = content.paperWidthMm != null && content.paperHeightMm != null;
    final layout = TypedPageLayout()
      ..update(
        text,
        width: width,
        ink: t.ink,
        paper: paginated ? t.desk : (dark ? t.desk : Colors.white),
        sheetColor: dark ? t.surface : (paginated ? t.sheetPlain : Colors.white),
        lineColor: t.line,
        subtleInk: t.graphite,
        paperWidthMm: content.paperWidthMm,
        paperHeightMm: content.paperHeightMm,
        imageInfo: imageInfo,
      );
    final height = layout.box.height;
    layout.dispose();
    return height;
  }

  void convertToPage(int id) {
    finish();
    final content = _host.engine.textEmbed(id);
    final frame = _host.feed.lastFrame;
    if (content == null || frame == null) return;
    final currentWidth = frame.floatingEmbeds.where((embed) => embed.id == id).firstOrNull?.pageWidth ??
        frame.pinned.where((embed) => embed.id == id).firstOrNull?.pageWidth;
    if (currentWidth == null) return;
    final width = math.max(currentWidth, math.min(embedWindowMin.width, math.max(240.0, _area.width - 28)));
    final context = _host.context();
    final t = BrandTokens.of(context);
    final paper = Theme.of(context).brightness == Brightness.dark ? t.desk : Colors.white;
    final layout = TextBoxLayout(
      content.text,
      color: t.ink,
      size: typedPageSize,
      width: width,
      background: paper,
      padding: typedPagePadding,
      minHeight: typedPageMinHeight,
    );
    final height = layout.box.height;
    layout.dispose();
    if (_host.controller.convertTextToPage(id, width: width, height: height) != true) {
      _host.toasts.show("Canvelis couldn't convert this text box.");
      return;
    }
    _host.frames.changed(FrameReason.text);
  }

  void insertImageRefs(int id, List<(String name, int assetId)> inserted) {
    if (inserted.isEmpty) return;
    final snippet = [
      for (final (name, assetId) in inserted)
        '![${name.replaceAll(RegExp(r'[\[\]\r\n]'), '')}](asset:$assetId)',
    ].join('\n');
    final typed = _typed;
    if (typed != null && typed.isPage && typed.id == id) {
      final old = typed.typing.value;
      final at = old.selection.isValid ? old.selection.start : old.text.length;
      final end = old.selection.isValid ? old.selection.end : old.text.length;
      final before = old.text.substring(0, at);
      final after = old.text.substring(end);
      final lead = before.isEmpty || before.endsWith('\n') ? '' : '\n';
      final trail = after.isEmpty || after.startsWith('\n') ? '\n' : '\n';
      final replacement = '$lead$snippet$trail';
      if (before.length + replacement.length + after.length > mostTypedLetters) {
        _full();
        return;
      }
      final next = TextEditingValue(
        text: '$before$replacement$after',
        selection: TextSelection.collapsed(offset: before.length + replacement.length),
      );
      typed.typing.value = typed.typing.withImages(next, inserted.map((item) => item.$2));
      typed.typing.clearLineCache();
      _host.frames.changed(FrameReason.text);
      return;
    }
    final content = _host.engine.typedPage(id);
    final frame = _host.feed.lastFrame;
    if (content == null || frame == null) return;
    final width = frame.floatingEmbeds.where((embed) => embed.id == id).firstOrNull?.pageWidth ??
        frame.pinned.where((embed) => embed.id == id).firstOrNull?.pageWidth;
    if (width == null) return;
    final lead = content.text.isEmpty || content.text.endsWith('\n') ? '' : '\n';
    final nextText = '${content.text}$lead$snippet\n';
    if (nextText.length > mostTypedLetters) {
      _full();
      return;
    }
    final height = _pageHeight(content, nextText, width);
    final owned = [...content.images, ...inserted.map((item) => item.$2)];
    _host.controller.changeTypedPage(id, nextText, referencedAssetIds(nextText, owned: owned), width: width, height: height);
    _host.frames.changed(FrameReason.text);
  }

  Size _pageSize(String text, double room) {
    final width = math.min(typedPageDefaultWidth, math.max(240.0, room - 28));
    final context = _host.context();
    final t = BrandTokens.of(context);
    final paper = Theme.of(context).brightness == Brightness.dark ? t.desk : Colors.white;
    final layout = TypedPageLayout()
      ..update(
        text,
        width: width,
        ink: t.ink,
        paper: paper,
        sheetColor: paper,
        lineColor: t.line,
        subtleInk: t.graphite,
        minHeight: typedPageMinHeight,
        imageInfo: imageInfo,
      );
    final height = layout.box.height;
    layout.dispose();
    return Size(width, height);
  }

  int? addImportedPage({required String name, required String text, required List<int> images}) {
    finish();
    if (typing) return null;
    final room = _area.isEmpty ? 720.0 : _area.width;
    final Size(:width, :height) = _pageSize(text, room);
    final x = _area.isEmpty ? 24.0 : _area.left + math.max(12.0, (_area.width - width) / 2);
    final y = _area.isEmpty ? 80.0 : _area.top + 16.0;
    final id = _host.controller.addTypedPage(name, text, images, x: x, y: y, width: width, height: height);
    if (id == null) {
      final full = _host.engine.embedsLeft() == 0;
      _host.toasts.show(full ? 'This canvas already has 200 embeds.' : "Canvelis couldn't add this page.");
      return null;
    }
    _host.frames.changed(FrameReason.text);
    return id;
  }

  void keep() {
    final typed = _typed;
    if (typed == null) return;
    final Size(:width, :height) = typed.box;
    if (typed.isPage) {
      if (typed.id case final id?) {
        _host.controller.keepTypedPage(id, typed.typing.text, typed.referencedImages, width: width, height: height);
      }
      return;
    }
    _host.controller.keepTyped(typed.id, typed.content, width: width, height: height);
  }

  ({int? id})? _store(TypedText typed) {
    final controller = _host.controller;
    final id = typed.id;
    final Size(:width, :height) = typed.box;
    if (typed.isPage) {
      if (id == null) return null;
      return controller.changeTypedPage(id, typed.typing.text, typed.referencedImages, width: width, height: height) == null
          ? null
          : (id: id);
    }
    if (typed.empty) return id == null || controller.deleteImage(id) ? (id: null) : null;
    if (id != null) return controller.changeText(id, typed.content, width: width, height: height) == null ? null : (id: id);
    final added = controller.addText(typed.content, width: width, height: height);
    return added == null ? null : (id: added);
  }

  bool finishForWindow(int id) {
    if (_typed?.id != id) return true;
    finish();
    _host.frames.changed(FrameReason.text);
    return !typing;
  }

  int? finish({bool restore = true}) {
    final typed = _typed;
    if (typed == null) return null;
    _press = null;
    keep();
    final stored = _store(typed);
    if (stored == null) {
      final noun = typed.isPage ? 'page' : 'text box';
      _host.toasts.show("Canvelis couldn't ${typed.id == null ? 'add' : 'change'} this $noun.");
      return null;
    }
    final focused = typed.focus.hasFocus;
    final returnToTool = restore && _placing && chosen && _host.settings.textOnce && stored.id != null;
    _placing = false;
    _typed = null;
    _floating = false;
    _host.pictures?.texts.typed = null;
    if (focused) _host.focus.requestFocus();
    WidgetsBinding.instance.addPostFrameCallback((_) => typed.dispose());
    if (returnToTool) restoreAfterText();
    return stored.id;
  }

  void _done() {
    final isPage = typingPage;
    final stays = _floating || _drawing || isPage || chosen;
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

  void finishDone() => _done();

  void showFull() => _full();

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
    if (typed == null || _floating || (typed.isPage && typed.id != null && isWide(typed.id!))) return null;
    final place = typed.isPage ? _host.engine.typedPagePlace(typed.id!) : _host.engine.textPlace(typed.id);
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
    imageOf: typed.isPage ? imageOf : null,
    onAsk: _host.compact ? null : _askAssistant,
  );

  void dispose() => _typed?.dispose();
}
