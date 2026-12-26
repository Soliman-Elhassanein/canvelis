import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' show Material;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../ai/client.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/values.dart';
import '../canvas/render/embed_images.dart' show EmbedKindName, FloatingPicture, ListedPicture, PinnedPicture;
import '../canvas/render/frame_owner.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/vello_texture.dart' show inkMoved;
import '../canvas_feed.dart' show inputDeviceOf;
import '../canvas_folder.dart';
import '../embeds/embed_bar.dart' show pinnedEmbedGroup;
import '../embeds/embed_clipboard.dart';
import '../embeds/embed_drop.dart';
import '../embeds/embed_title.dart';
import '../embeds/embeds_list.dart';
import '../embeds/floating_layer.dart';
import '../embeds/image_actions.dart';
import '../embeds/image_intake.dart';
import '../embeds/live_pages.dart';
import '../embeds/minimized_button.dart';
import '../embeds/page_presses.dart';
import '../embeds/open_pdf.dart';
import '../embeds/pdf_column_ink.dart';
import '../embeds/pdf_import.dart';
import '../embeds/pdf_popup.dart';
import '../embeds/pdf_reading.dart';
import '../embeds/pdf_search_bar.dart';
import '../embeds/pdf_speaker.dart';
import '../embeds/pdf_tools.dart';
import '../embeds/pdf_troubles.dart';
import '../embeds/pdf_windows.dart';
import '../embeds/pinned_embeds.dart';
import '../embeds/pinned_in_use.dart';
import '../embeds/text_background.dart';
import '../embeds/visual_windows.dart';
import '../embeds/visual_prompt.dart';
import '../embeds/web_tab.dart';
import '../embeds/web_windows.dart';
import '../input.dart';
import '../keyboard_shortcuts.dart';
import '../screens/canvas_controls.dart' show LayerMenu, OneTimeHint, layerPlace;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/depth_gauge.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, FloatingEmbedOut, FloatingState, FrameOut, InkMark, LayerStep;
import 'canvas_host.dart';

Map<int, Size> picturesIn(Iterable<EmbedFrame> pinned, Iterable<FloatingEmbedOut> floating, double pixelRatio) {
  final sizes = <int, Size>{};
  void add(int picture, Size size) {
    if (picture == 0) return;
    final asked = size * pixelRatio;
    if (asked.longestSide >= (sizes[picture]?.longestSide ?? 0)) sizes[picture] = asked;
  }

  for (final embed in pinned) {
    if (!embed.fullLength && !embed.text && !embed.damaged) add(embed.picture, embed.pictureRect.size);
  }
  for (final embed in floating) {
    if (embed.state == FloatingState.open && (embed.kind == EmbedKind.image || embed.kind == EmbedKind.visual) && !embed.damaged) {
      add(embed.picture, Size(embed.rect[2], embed.rect[3]));
    }
  }
  return sizes;
}

class CanvasEmbeds {
  CanvasEmbeds(
    this._host, {
    required this.activateSelect,
    required this.preparePaste,
    required this.undo,
    required this.clearPopovers,
    required this.openList,
    required this.closeInspector,
    required this.startPage,
    required this.startVisual,
    required this.openAiSettings,
    required this.canvasHeld,
    required this.onHandle,
    required this.holdOnCanvas,
    required this.canvasIdHex,
    required this.editText,
    required this.pasteText,
    required this.dropText,
    required this.joinText,
  }) {
    _windows.search = _openSearch;
    _windows.jumpColumn = _jumpColumn;
    _windows.eraseShields = _eraseShields;
  }

  final CanvasHost _host;
  final VoidCallback activateSelect;
  final VoidCallback preparePaste;
  final VoidCallback undo;
  final VoidCallback clearPopovers;
  final VoidCallback openList;
  final VoidCallback closeInspector;
  final WebPage Function(String address) startPage;
  final Future<void> Function(AiClient) openAiSettings;
  final SealedPage Function(String code) startVisual;
  final bool Function() canvasHeld;
  final bool Function(Offset at) onHandle;
  final void Function(PointerEvent event, {required VoidCallback select}) holdOnCanvas;
  final String? Function() canvasIdHex;
  final void Function(int id, {Offset? at, Offset? local, Color? paper}) editText;
  final void Function(Offset, String) pasteText;
  final void Function(Offset, String) dropText;
  final void Function(int id, String text) joinText;

  late final _intake = ImageIntake(
    controller: _host.controller,
    imageCount: () => _host.engine.listEmbeds().length,
    alive: _host.mounted,
    announce: _host.announce,
    toast: _host.toasts.show,
    hideProgress: _host.toasts.hideProgress,
    added: (ids) {
      activateSelect();
      _host.controller.selectImages(ids);
      _host.spaceChanged();
    },
    pasteText: pasteText,
    pastedHere: (
      prepare: preparePaste,
      done: () {
        actions.clearFocus();
        _host.focus.requestFocus();
        _host.closePopovers();
      },
    ),
    busyChanged: () => _host.frames.changed(FrameReason.tools),
  );

  late final actions = CanvasImageActions(
    controller: _host.controller,
    list: _host.engine.listEmbeds,
    layerRoom: _host.engine.layerRoom,
    announce: _host.announce,
    toast: _host.toasts.show,
    navigate: _host.navigate,
    selectTool: activateSelect,
    focusCanvas: _host.focus.requestFocus,
    closeInspector: closeInspector,
    closeStyle: _host.closePopovers,
    keyText: _host.keyText,
    viewport: () => _host.feed.viewport,
    openWebsite: (id) => _websites.open(id),
    websitePicture: _websites.picture,
  )..addListener(() => _host.frames.changed(FrameReason.tools));

  bool get external => _intake.external;

  bool acceptsDrops = false;

  Future<void> findSystemClipboard() async {
    final available = await EmbedClipboard.systemAvailable();
    if (!_host.mounted() || !available) return;
    _intake.external = true;
    _host.frames.changed(FrameReason.tools);
    try {
      const engine = MethodChannel('dev.irondash.engine_context');
      acceptsDrops = await engine.invokeMethod<int>('getEngineHandle') != null;
      if (_host.mounted() && acceptsDrops) _host.frames.changed(FrameReason.tools);
    } on MissingPluginException {
      return;
    }
  }

  Future<bool> canPaste() async {
    final internal = _host.controller.canPaste;
    return internal || (external && await EmbedClipboard.system.canPaste(internal: internal));
  }

  bool mayPaste(PointerDownEvent event) =>
      (external || _host.controller.canPaste) &&
      (event.kind != PointerDeviceKind.touch || accepts(event)) &&
      !_pinned.any((embed) => embed.kind.windowed &&
          embed.card(_host.feed.viewport!).contains(event.localPosition));

  Future<void> paste(Offset? at) =>
      pasteAt(at != null && actions.area.contains(at)
          ? at
          : (_host.feed.viewport ?? Size.zero).center(Offset.zero));

  Future<void> pasteAt(Offset at) async {
    final target = actions.layerTarget;
    final node = _visuals.editing != null ? _visuals.codeFocus : _visuals.promptFocus;
    final selected = target != null && target == (_visuals.editing ?? _visuals.prompt?.target);
    if (node.hasFocus || selected && node.parent != null) {
      node.requestFocus();
      FocusManager.instance.applyFocusChangesIfNeeded();
      final field = node.context?.findAncestorStateOfType<EditableTextState>();
      if (field != null) return field.pasteText(SelectionChangedCause.keyboard);
    }
    return _intake.paste(at);
  }

  Future<void> add() async {
    if (_intake.busy) return;
    clearPopovers();
    await _intake.pick();
  }

  String? _pdfFolder() => switch (_host.settings.canvasFolder) {
    final folder? => CanvasFolder.pdfFolder(folder),
    null => null,
  };

  late final PdfTroubles _troubles = PdfTroubles(
    engine: _host.engine,
    windows: () => _windows,
    context: _host.context,
    alive: _host.mounted,
    toast: _host.toasts.show,
    folder: _pdfFolder,
  );

  late final _pdfTools = PdfTools(
    engine: _host.engine,
    controller: _host.controller,
    prefs: _host.prefs,
    canvasIdHex: canvasIdHex,
    accepts: accepts,
    frames: _host.frames,
  );

  late final PdfWindows _windows = PdfWindows(
    engine: _host.engine,
    controller: _host.controller,
    images: _host.images,
    folder: _pdfFolder,
    frames: _host.frames,
    press: _pdfTools.press,
    cursor: _pdfTools.cursor,
    pen: _pdfTools.pen,
    tool: _pdfTools.chosen,
    chooseTool: _pdfTools.choose,
    saveFailed: _troubles.saveFailed,
    find: _troubles.find,
    cannotSpeak: () => _host.toasts.show("This device has no voice that can read this text aloud."),
  );

  final _searchFocus = FocusNode();
  int? _searchId;
  final _cards = <int, Rect>{};
  InkMark? _previous;

  void _trackWindows(FrameOut frame) {
    final moved = inkMoved(_previous, frame.mark);
    _previous = frame.mark;
    _cards.removeWhere((id, _) => id != _windows.lastTouched && id != _searchId && id != _windows.focused && !_windows.tracksColumn(id));
    if (moved != null) {
      _cards.updateAll((_, card) => (card.topLeft * moved.scale + Offset(moved.x, moved.y)) & (card.size * moved.scale));
    }
    for (final embed in _pinned.where((e) => e.pdf)) {
      _cards[embed.id] = embed.pictureRect;
    }
    for (final embed in frame.floatingEmbeds) {
      _cards.remove(embed.id);
    }
    for (final MapEntry(key: id, value: rect) in _cards.entries) {
      if (_windows.tracksColumn(id) && !_pinned.any((e) => e.id == id)) _windows.readingOf(id)!.hideColumn(rect);
    }
    if (_searchId case final id? when _windows.readingOf(id)?.finder == null) _searchId = null;
  }

  void searchPdf() {
    final visible = [
      for (final e in actions.floating) if (e.pdf && e.state == FloatingState.open) e.id,
      for (final e in _pinned) if (e.pdf && e.card(_host.feed.viewport!).outerRect.overlaps(Offset.zero & _host.feed.viewport!)) e.id,
    ];
    final last = _windows.focused ?? _windows.lastTouched;
    if (last != null && (visible.contains(last) || _cards.containsKey(last) && _host.engine.pdfEmbed(last) != null)) {
      _openSearch(last);
    } else if (visible.length == 1) {
      _openSearch(visible.single);
    } else {
      _host.toasts.show(visible.isEmpty ? 'No PDF in view to search.' : 'Click the PDF you want to search.');
    }
  }

  Future<void> _openSearch(int id) async {
    _windows.lastTouched = id;
    if (_cards.containsKey(id) && !_windows.inUse(id) && _windows.readingOf(id)?.column != true) {
      _windows.use(id);
      await _host.frames.drawn;
    }
    final reading = _windows.readingOf(id);
    if (reading == null) return;
    await reading.pdf.ready;
    if (!_host.mounted() || reading != _windows.readingOf(id) || reading.scroll == null) return;
    if (_searchId != id) closeSearch();
    _searchId = id;
    reading.openFinder((match) => _showWindow(id, match));
    _host.frames.changed(FrameReason.tools);
    _searchFocus.requestFocus();
  }

  void _jumpColumn(Rect page, Rect? line) {
    final size = _host.feed.viewport;
    if (size == null || size.width <= 16 || page.isEmpty) return;
    final phone = size.width < 600;
    final top = _layout.titleBottom + 8;
    final searching = line != null && _searchId != null;
    final covered = searching && _searchRect(page).overlaps(line);
    final scale = page.width / 516;
    final factor = scale < .62 ? (phone ? size.width / 540 : ((size.width - 160) / 540).clamp(0.0, 1.5)) / scale : 1.0;
    if (!covered && line != null && factor == 1 && line.left >= 8 && line.right <= size.width - 8 &&
        line.top >= top && line.bottom <= size.height - 100) {
      return;
    }
    final anchor = line?.topCenter ?? page.topCenter;
    var x = size.width / 2 + (anchor.dx - page.center.dx) * factor;
    if (factor == 1 && page.left >= 0 && page.right <= size.width) x = anchor.dx;
    if (line != null) {
      final half = (line.width * factor / 2).clamp(0.0, size.width / 2 - 8);
      x = x.clamp(8 + half, size.width - 8 - half);
    }
    var y = top + (line == null ? 8 : (size.height - top - 70) / 3);
    if (searching && (line.top - page.top) * factor < 64) y = top + 56;
    _host.navigate(() {
      _host.controller.beginMinimap(size.aspectRatio);
      if (factor != 1) _host.controller.zoomAt(anchor.dx, anchor.dy, factor);
      _host.controller
        ..pan(x - anchor.dx, y - anchor.dy)
        ..endMinimap();
      return true;
    });
  }

  void _showWindow(int id, Rect match) {
    final picture = _windowArea(id);
    final size = _host.feed.viewport;
    if (picture == null || size == null) return;
    final area = Rect.fromLTRB(8, _layout.titleBottom + 8, size.width - (size.width < 600 ? 8 : 64), size.height - 78);
    final card = picture.expandToInclude(picture.translate(0, -embedBarHeight));
    var hit = (picture.bottomLeft + match.topLeft * picture.width) & (match.size * picture.width);
    final reading = _windows.readingOf(id)!;
    final scroll = reading.scroll!;
    final bar = _searchRect(picture);
    if (bar.overlaps(hit)) {
      final scale = picture.width / scroll.width;
      final before = scroll.spot(0).top;
      reading.scrollBy(0, (hit.top - bar.bottom - 8) / scale);
      hit = hit.translate(0, (scroll.spot(0).top - before) * scale);
    }
    if (!_cards.containsKey(id)) return;
    if (hit.left >= 8 && hit.right <= size.width - 8 && hit.top >= area.top && hit.bottom <= area.bottom) return;
    double shift(double start, double end, double low, double high, double first, double last) {
      if (end - start > high - low) return first < low ? low - first + 30 : last > high ? high - last - 30 : 0;
      return start < low ? low - start : end > high ? high - end : 0;
    }
    final dx = shift(card.left, card.right, area.left, area.right, hit.left, hit.right);
    final dy = shift(card.top, card.bottom, area.top, area.bottom, hit.top, hit.bottom);
    if (dx == 0 && dy == 0) return;
    _host.navigate(() {
      _host.controller
        ..beginMinimap(size.aspectRatio)
        ..pan(dx, dy)
        ..endMinimap();
      return true;
    });
  }

  bool closeSearch() {
    final id = _searchId;
    if (id == null) return false;
    _searchId = null;
    _windows.readingOf(id)?.closeFinder();
    _host.focus.requestFocus();
    _host.frames.changed(FrameReason.tools);
    return true;
  }

  late CanvasChromeLayout _layout;

  Rect? _windowArea(int id) {
    final fit = actions.shownFit(id);
    if (fit == null) return _cards[id];
    return Rect.fromLTRB(fit.rect.left, fit.rect.top + embedBarHeight * fit.zoom, fit.rect.right, fit.rect.bottom);
  }

  Rect _searchRect(Rect page, {Rect? avoid}) {
    final layout = _layout;
    final size = layout.viewport;
    final top = layout.titleBottom + 8;
    final bottom = math.max(top, size.height - layout.bottomSafe - 48);
    Rect place(double y) {
      y = y.clamp(top, bottom);
      var right = size.width - layout.rightSafe;
      if (layout.gaugeVisible && !layout.gaugeOnLeft && y + 48 > layout.gaugeTop && y < layout.gaugeTop + layout.gaugeHeight) {
        if (right - layout.leftSafe >= 284 + DepthGauge.width + 8) {
          right -= DepthGauge.width + 8;
        } else {
          y = top;
        }
      }
      final width = math.min(right - layout.leftSafe, (page.width - 16).clamp(284.0, 330.0).toDouble());
      final x = (page.right - 8 - width).clamp(layout.leftSafe, math.max(layout.leftSafe, right - width));
      return Rect.fromLTWH(x.toDouble(), y, width, 48);
    }
    final rect = place(page.top + 8);
    if (avoid == null || !rect.overlaps(avoid)) return rect;
    return place(avoid.bottom + 8 <= bottom ? avoid.bottom + 8 : avoid.top - 56);
  }

  (int, Size, double)? _lastPrompt;

  Widget? pinnedPrompt() {
    final draft = _visuals.prompt;
    final embed = _pinned.where((e) => e.id == draft?.target).firstOrNull;
    if (draft == null || embed == null) {
      _lastPrompt = null;
      return null;
    }
    final box = pinnedOnPixels(embed.pictureRect, _host.feed.pixelRatio);
    final area = _layout.floatingArea;
    final room = math.min(area.height, VisualPrompt.room(draft));
    final placement = (draft.target, area.size, room);
    if (_lastPrompt != placement) {
      _lastPrompt = placement;
      final dy = math.min(0.0, area.bottom - room - box.bottom);
      if (dy < 0) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_host.mounted() && _visuals.prompt == draft && _lastPrompt == placement) {
            _host.controller.pan(0, dy);
            _host.frames.changed(FrameReason.tools);
          }
        });
      }
    }
    return VisualPrompt.below(_visuals, draft, box, room);
  }

  Widget? searchBar() {
    final id = _searchId;
    if (id == null) return null;
    final reading = _windows.readingOf(id);
    final finder = reading?.finder;
    final scroll = reading?.scroll;
    final area = _windowArea(id);
    if (reading == null || finder == null || scroll == null || area == null) return null;
    return ListenableBuilder(
      listenable: reading,
      builder: (_, child) {
        final scale = reading.column ? 1.0 : area.width / scroll.width;
        final origin = reading.columnView?.topLeft ?? area.topLeft;
        Rect sheet(int index) {
          final at = scroll.spot(index);
          return (origin + Offset(at.left, at.top) * scale) & Size(at.width * scale, at.height * scale);
        }
        final page = reading.column ? sheet(scroll.currentIndex) : area;
        Rect? hit;
        if (finder.current case final index?) {
          final match = finder.matches[index];
          final paper = sheet(scroll.layout.indexOf(match.page)!);
          for (final line in match.lines) {
            final rect = pdfPartRect(line, paper);
            hit = hit?.expandToInclude(rect) ?? rect;
          }
        }
        return Positioned.fromRect(rect: _searchRect(page, avoid: hit), child: child!);
      },
      child: TapRegion(groupId: pinnedEmbedGroup, child: PdfSearchBar(
        key: ObjectKey(finder), finder: finder, focus: _searchFocus, onClose: closeSearch,
      )),
    );
  }

  void followHistory() {
    _openedAt.clear();
    _windows.followHistory();
    _websites.followHistory();
    unawaited(_visuals.rest());
  }

  PdfWindows get pdfWindows => _windows;

  Future<void> savePdfs() => _windows.save();

  Future<bool> mayLeavePdfs(Future<UnsavedLeaveAction?> Function() ask) async {
    await savePdfs();
    if (_troubles.asking) return false;
    if (!_windows.unsaved) return true;
    final action = await ask();
    if (action != UnsavedLeaveAction.retry) return action == UnsavedLeaveAction.leave;
    _windows.askAgain();
    await savePdfs();
    return !_troubles.asking && !_windows.unsaved;
  }

  bool _copyText(PdfReading? reading) {
    final mark = reading?.marking.edit;
    final text = mark is PdfTextMark ? mark.words : reading?.picker.text;
    if (text == null || text.isEmpty) return false;
    unawaited(Clipboard.setData(ClipboardData(text: text)));
    _host.announce('Text copied.');
    return true;
  }

  bool _keepsNote(PdfReading reading, PointerDownEvent press) {
    if (reading.columnView case final rect?) {
      final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
      return reading.marking.pressesOpenNote(canvas.globalToLocal(press.position) - rect.topLeft);
    }
    final view = reading.viewKey.currentContext?.findRenderObject() as RenderBox?;
    if (view != null && reading.marking.pressesOpenNote(view.globalToLocal(press.position))) return true;
    final id = _windows.pinnedAs(reading);
    if (id == null) return false;
    final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
    final card = _pinned.where((embed) => embed.id == id).firstOrNull?.card(_host.feed.viewport!);
    return card == null || !card.contains(canvas.globalToLocal(press.position));
  }

  Iterable<Widget> pdfPopups(CanvasChromeLayout layout) => [
    if (_windows.speaker case final speaker?)
      Positioned(left: layout.leftSafe, right: layout.rightSafe, bottom: layout.clearBottom, child: ListenableBuilder(
        listenable: speaker,
        builder: (_, _) => speaker.inColumn ? Material(child: PdfPlayer(speaker: speaker)) : const SizedBox.shrink(),
      )),
    for (final reading in _windows.popups)
      if (_windows.pinnedAs(reading) case final id when id == null || _pinned.any((embed) => embed.id == id))
        Positioned.fill(key: ObjectKey(reading), child: TapRegion(groupId: pinnedEmbedGroup, child: PdfPopup(
          reading: reading,
          windowRect: () => reading.columnView ?? _host.rectInStack(reading.viewKey.currentContext),
          copyLabel: 'Copy (${_host.keyText(AppShortcuts.copy)})',
          onCopy: () => _copyText(reading),
          highlight: _host.settings.pdfHighlightColor ?? _host.settings.highlighterColor,
          highlights: _host.settings.highlighterPresets.colors,
          onHighlight: (color) => unawaited(_host.keep(_host.settings.copyWith(pdfHighlightColor: color))),
          speaker: _windows.speaker,
          keepsNote: (press) => _keepsNote(reading, press),
        ))),
  ];

  bool accepts(PointerDownEvent event) => _host.input.acceptsOffCanvas(InputSample(
    id: 0,
    kind: InputKind.down,
    pointer: event.pointer,
    device: inputDeviceOf(event.kind),
    timeUs: event.timeStamp.inMicroseconds,
  ));

  void settlePdfs() => _windows.settle();

  late final _pdfs = PdfImport(
    engine: _host.engine,
    controller: _host.controller,
    context: _host.context,
    alive: _host.mounted,
    toast: _host.toasts.show,
    area: () => actions.area,
    phone: () => actions.phone,
    remember: _windows.remember,
    added: () => _host.frames.changed(FrameReason.pdfPage),
  );

  VoidCallback? get addPdf => switch (_host.settings.canvasFolder) {
    final folder? => () {
      clearPopovers();
      unawaited(_pdfs.start(CanvasFolder.pdfFolder(folder)));
    },
    null => null,
  };

  late final _websites = WebWindows(
    memory: _host.images.memory,
    engine: _host.engine,
    controller: _host.controller,
    start: startPage,
    sites: _DeviceMicrophoneSites(_host),
    accepts: accepts,
    frames: _host.frames,
  );

  List<EmbedFrame> _pinned = const [];
  ({PointerDownEvent event, Offset at, bool draws})? _lastPress;

  late final _visuals = VisualWindows(
    start: startVisual,
    openAiSettings: openAiSettings,
    focusCanvas: _host.focus.requestFocus,
    engine: _host.engine,
    prefs: _host.prefs,
    edited: _host.controller.edited,
    frames: _host.frames,
    accepts: accepts,
  );

  late final _inUse = PinnedInUse(visuals: _visuals, websites: _websites, pdfs: _windows, focusCanvas: _host.focus.requestFocus);

  EmbedFrame? _pageAt(Offset at) {
    return canvasHeld() || onHandle(at) ? null : _pictureAt(at);
  }

  EmbedFrame? _pictureAt(Offset at) {
    final top = _pinned.where((embed) => embed.card(_host.feed.viewport!).contains(at)).lastOrNull;
    return top != null && top.pictureRect.contains(at) ? top : null;
  }

  PdfColumnInk? _ink;
  bool _startedOnPage = false;
  bool get startedOnPage => _startedOnPage;
  bool _explainInk = false;

  bool beginInk(PointerSample sample) {
    _startedOnPage = false;
    final tool = _host.controller.tool;
    final erase = tool == CanvasTool.erasePart || tool == CanvasTool.eraseStroke;
    if (!erase && tool != CanvasTool.draw && tool != CanvasTool.highlight) return false;
    final at = Offset(sample.x, sample.y);
    final embed = _pictureAt(at);
    if (embed == null || !embed.fullLength) return false;
    final reading = _windows.readingOf(embed.id);
    if (reading == null) return false;
    if (reading.pdf.trouble == PdfTrouble.locked) {
      _host.toasts.show('This PDF is locked with a password. Canvelis never saves it, so it asks each time.');
      return false;
    }
    final view = reading.columnView;
    if (view == null || reading.placeOn(at - view.topLeft) == null) return false;
    if (reading.pdf.contents!.readOnly) {
      _host.toasts.show("Canvelis can't write to “${embed.name}”. The file may be read-only, or the disk may be full.");
      return false;
    }
    _windows.lastTouched = embed.id;
    _ink = PdfColumnInk(embed.id, reading, erase ? null : _pdfTools.dockPen)..add(sample);
    _startedOnPage = true;
    return !erase;
  }

  bool moveInk(PointerSample sample) {
    final ink = _ink;
    if (ink == null) return false;
    if (ink.add(sample)) return !ink.erasing;
    _ink = null;
    if (ink.erasing) return false;
    _host.controller.pointerDown(ink.samples.first);
    for (final raw in ink.samples.skip(1)) {
      _host.controller.pointerMove(raw);
    }
    return false;
  }

  void cancelInk() => _ink = null;

  bool finishInk() {
    final ink = _ink;
    _ink = null;
    if (ink == null) return false;
    if (ink.erasing) {
      _windows.finishErase(ink);
    } else {
      ink.reading.marking.addInk(ink.marks);
      _explainInk = true;
    }
    return true;
  }

  void followNativeInk() {
    final canvas = _host.stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (canvas == null || !canvas.hasSize || !_host.ink.enabled) return;
    final origin = canvas.localToGlobal(Offset.zero);
    _host.ink.followPdfPages([
      for (final embed in _pinned.where((e) => e.fullLength))
        if (_windows.readingOf(embed.id) case final reading? when reading.pdf.contents?.readOnly == false)
          if (reading.columnView case final view?)
            for (final spot in reading.scroll!.visible)
              Rect.fromLTWH(spot.left, spot.top, spot.width, spot.height).shift(view.topLeft + origin),
    ]);
  }

  List<RRect> _above(int index, Size viewport) => [
    for (final e in _pinned.skip(index + 1)) e.card(viewport),
  ];

  List<RRect> _eraseShields(int id, PdfReading reading) {
    final index = _pinned.indexWhere((e) => e.id == id);
    if (index < 0 || index == _pinned.length - 1) return const [];
    final view = reading.columnView ?? _host.rectInStack(reading.viewKey.currentContext);
    if (view == null || view.isEmpty) return const [];
    final scale = reading.width / view.width;
    return [
      for (final card in _above(index, _host.feed.viewport!))
        if (card.outerRect.overlaps(view)) RRect.fromRectAndRadius(
          Rect.fromPoints((card.outerRect.topLeft - view.topLeft) * scale, (card.outerRect.bottomRight - view.topLeft) * scale),
          card.tlRadius * scale,
        ),
    ];
  }

  Widget? inkOverlay(Size viewport) {
    final ink = _ink;
    if (ink == null || ink.erasing || ink.reading.columnView == null) return null;
    final index = _pinned.indexWhere((e) => e.id == ink.id);
    if (index < 0) return null;
    return ink.overlay(_pinned[index].card(viewport), _above(index, viewport));
  }

  Widget? inkHint(CanvasChromeLayout layout) {
    if (!_explainInk || !_host.prefs.hintOpen('pdfInk')) return null;
    return HintSlot.bottom(layout: layout, child: _host.quiet(OneTimeHint(
      key: const ValueKey('pdf-ink-hint'),
      text: 'Ink on a page is saved in the PDF. Ink that crosses the edge stays on the canvas.',
      onDismiss: () => _host.dismissHint('pdfInk'),
    )));
  }

  late final presses = PagePresses(pageAt: _pageAt, accepts: accepts, inUse: _inUse);

  Future<void> settleBeforeClose() async {
    _visuals.closePrompt();
    _windows.keepNotes();
    _pdfTools.forgetDeleted();
    _inUse.release();
    await renewPictures();
  }

  Future<void> restVisual() => _visuals.rest().timeout(const Duration(seconds: 2), onTimeout: () {});

  Future<void> renewPictures() async {
    await restVisual();
    _windows.settle();
    return _websites.renewPictures();
  }

  bool _cornerPressed(EmbedFrame embed, PointerDownEvent event) => embed.text &&
      pressTaken(event, (_host.stackKey.currentContext!.findRenderObject()! as RenderBox).globalToLocal(event.position), alone: true);

  bool pressTaken(PointerDownEvent event, Offset at, {required bool alone, bool draws = true}) {
    final last = _lastPress;
    _lastPress = null;
    final tool = _host.controller;
    final inks = !tool.handSelected && event.kind == PointerDeviceKind.mouse &&
        const {CanvasTool.draw, CanvasTool.highlight, CanvasTool.shape}.contains(tool.tool);
    if (!alone || !(inks || tool.handSelected || tool.tool == CanvasTool.select) || event.buttons != kPrimaryButton) return false;
    final embed = _pinned.where((embed) => embed.pictureRect.contains(at)).lastOrNull;
    if (embed != null && embed.pdf) _windows.lastTouched = embed.id;
    final again = last != null && event.kind == last.event.kind && event.timeStamp - last.event.timeStamp < embedDoublePressTime &&
        (event.position - last.event.position).distance < embedDoublePressSlop;
    if (!again) {
      _lastPress = (event: event, at: at, draws: draws);
      return false;
    }
    if (embed == null) return false;
    if (embed.text) {
      if (inks) {
        if (last.draws && !tool.takeBackDot(last.at.dx, last.at.dy) && tool.tool != CanvasTool.shape) return false;
        _host.feed.invalidatePresentation();
      }
      editText(embed.id, at: at);
      return true;
    }
    if (inks || !embed.pdf || embed.fullLength) return false;
    _inUse.use(embed);
    return true;
  }

  EmbedTitle _title(int id, String name) =>
      EmbedTitle(key: ValueKey('embed-title-$id'), name: name, onRename: (next) => actions.rename(id, next));

  Future<void> askName(int id) async {
    final name = await askEmbedName(_host.context(), actions.item(id)!.name);
    if (name != null && _host.mounted()) actions.rename(id, name);
  }

  void _holdPinned(int id, PointerEvent event) => holdOnCanvas(event, select: () {
    actions.unfocus();
    _host.controller.selectImages([id]);
    _host.frames.changed(FrameReason.selection);
  });

  final _opening = <int>{};
  final _openedAt = <int, ({double top, double width, double shift, PdfPlace place})>{};

  Future<void> _toggleLength(EmbedFrame embed) async {
    final id = embed.id;
    if (!_opening.add(id)) return;
    final layout = await _windows.layoutFor(id).whenComplete(() => _opening.remove(id));
    if (!_host.mounted()) return;
    final current = _pinned.where((e) => e.id == id && e.fullLength == embed.fullLength).firstOrNull;
    final pdf = _host.engine.pdfEmbed(id);
    if (current == null || pdf == null) return;
    final rect = current.pictureRect;
    final reading = _windows.readingOf(id);
    reading?.marking.keepNote();
    reading?.settleNow();
    final controller = _host.controller;
    double shift;
    if (!embed.fullLength) {
      if (layout == null || layout.pages.isEmpty) return;
      final place = reading?.place ?? (page: pdf.page, down: pdf.down, across: pdf.across, zoom: pdf.zoom);
      final scroll = PdfScroll(layout, place, width: rect.width, height: rect.height);
      final anchor = rect.height * 0.4;
      final index = layout.indexOf(scroll.place.page)!;
      final start = layout.slotTop(index) + scroll.place.down * layout.slotHeight(index);
      shift = anchor - (start * rect.width + anchor / scroll.zoom);
      if (!_host.engine.setPdfLength(id, layout.height * current.pageWidth)) return;
      _openedAt[id] = (top: rect.top, width: rect.width, shift: shift, place: place);
      if (_host.engine.pdfGrewOverContent(id)) {
        _host.toasts.show('What is above the PDF shows on the pages. What is below is covered. Nothing was moved.',
            actionLabel: 'Undo', onAction: () {
          if (_host.engine.pdfGrewOverContent(id)) undo();
        });
      }
    } else {
      final warned = _host.engine.pdfGrewOverContent(id);
      if (!_host.engine.setPdfLength(id, null)) return;
      final window = _host.engine.pdfEmbed(id)!;
      final opened = _openedAt.remove(id);
      if (opened != null && rect.width == opened.width && (rect.top - opened.top - opened.shift).abs() < 0.001) {
        controller.setPdfView(id, opened.place);
        shift = -opened.shift;
      } else {
        final top = rect.top < 0 ? 74 + embedBarHeight : rect.top;
        shift = top - rect.top;
        if (layout != null && layout.pages.isNotEmpty) {
          final height = rect.width * window.height / window.width;
          final scroll = PdfScroll(layout, (page: layout.pages.first, down: 0, across: 0, zoom: 1),
              width: rect.width, height: height)..scrollBy(0, shift);
          final page = reading?.page;
          controller.setPdfView(id, page == null || page == scroll.place.page
              ? scroll.place
              : (page: page, down: 0, across: 0, zoom: 1));
        }
      }
      if (warned) _host.toasts.hide();
    }
    if (_searchId == id) closeSearch();
    _windows.lengthChanged(id);
    if (shift != 0) controller.pan(0, shift);
    controller.edited();
    _host.frames.changed(FrameReason.image);
  }

  void _resizePinned(EmbedFrame embed, Rect rect, {required double width, required bool commit}) {
    if (embed.text) {
      _resizeText(embed, rect, width: width, commit: commit);
      return;
    }
    if (embed.kind != EmbedKind.image && embed.kind != EmbedKind.visual && width != embed.pageWidth && !_inUse.live(embed.id)) _inUse.use(embed);
    _host.controller.resizePinned(embed.id, [rect.left, rect.top, rect.width, rect.height], width: width, commit: commit);
    if (embed.pdf && width != embed.pageWidth) _windows.redrawLater(embed.id);
    _host.frames.changed(FrameReason.image);
  }

  void _resizeText(EmbedFrame embed, Rect rect, {required double width, required bool commit}) {
    final content = _host.engine.textEmbed(embed.id);
    if (content == null) return;
    var height = rect.height;
    if (width != embed.pageWidth) {
      final layout = TextBoxLayout(content.text, color: Color(content.color), size: content.size, width: width);
      final box = layout.box;
      layout.dispose();
      height = box.height * rect.width / width;
      if (commit) {
        _host.controller.changeText(embed.id, (text: content.text, color: content.color, size: content.size, wrap: 0),
            width: width, height: box.height);
        _host.frames.changed(FrameReason.text);
        return;
      }
    }
    _host.controller.resizePinned(embed.id, [rect.left, rect.top, rect.width, height], width: width, commit: commit);
    _host.frames.changed(FrameReason.text);
  }

  LayeredPresenter? get _layers => switch (_host.presenter) {
    final LayeredPresenter layers => layers,
    _ => null,
  };

  void layer(FrameOut frame) =>
      _layers?.livePages = {for (final embed in frame.pinned) if (_inUse.shown(embed.id)) embed.id};

  Widget livePages(Size viewport) => Positioned.fill(child: LivePages(
    embeds: _pinned,
    inUse: _inUse,
    presses: presses,
    presenter: _layers,
    viewport: viewport,
    pixelRatio: _host.feed.pixelRatio,
  ));

  Widget pinnedEmbeds(
    Size viewport, {
    required int? cornersOn,
    required List<Widget> chrome,
    required List<Widget> marks,
    required void Function(PointerSignalEvent event) onSignal,
    required void Function(PointerEvent event) onTouchpad,
  }) => Positioned.fill(
    key: const ValueKey('pinned-layer'),
    child: PinnedEmbeds(
      embeds: _pinned,
      inUse: _inUse,
      presses: presses,
      cornersOn: cornersOn,
      chrome: chrome,
      marks: marks,
      viewport: viewport,
      pixelRatio: _host.feed.pixelRatio,
      accepts: accepts,
      controls: (child) => _host.quiet(child, opacity: 0.12),
      onResize: _resizePinned,
      onLength: _host.space.pages ? null : _toggleLength,
      onCorner: _cornerPressed,
      titleOf: _title,
      textButton: (embed) => _background(embed.id, embed.pictureRect.width, _host.pictures?.texts.of(embed)?.background?.toARGB32()),
      barInk: _host.pictures?.barInk,
      onHold: _holdPinned,
      onSignal: onSignal,
      onTouchpad: onTouchpad,
    ),
  );

  VoidCallback? get addVisual => !Platform.isLinux ? null : () {
    clearPopovers();
    if (_host.engine.embedsLeft() == 0) {
      _host.toasts.show('This canvas already has 200 embeds.');
      return;
    }
    final rect = webWindowRect(actions.area, phone: actions.phone);
    try {
      final id = _host.engine.addVisual([rect.left, rect.top, rect.width, rect.height]);
      _host.controller.edited();
      actions.focus(id);
      _visuals.ask(id);
    } catch (_) {
      _host.toasts.show("Canvelis couldn't add that visual.");
    }
  };

  void addWebsite() {
    clearPopovers();
    unawaited(_websites.add(_host.context(), toast: _host.toasts.show, area: () => actions.area, phone: () => actions.phone));
  }

  String? get selectedName => switch (actions.selected) {
    final id? => actions.item(id)?.name,
    null => null,
  };

  bool delete() => actions.onKeyboardTarget(actions.delete);

  bool clone() => actions.onKeyboardTarget(actions.clone);

  bool copy({required bool cut}) =>
      !cut && _copyText(_windows.picked) || actions.onKeyboardTarget((id) => actions.copy(id, cut: cut, toSystem: external));

  bool step({Offset move = Offset.zero, double resize = 0}) =>
      actions.onKeyboardTarget((id) => actions.layerKey.currentState?.step(id, move: move, resize: resize));

  void reorder(ImageLayerStep step) {
    final id = actions.keyboardTarget ?? actions.selected;
    if (id == null && (_inUse.id != null || actions.focused != null || _host.controller.selectionCount == 0)) return;
    final image = id == null ? null : actions.item(id);
    if (actions.layerSteps(image, actions.layerRoom(id)).contains(step)) actions.reorder(id, step);
  }

  bool dismissMenus() {
    if (_windows.unpick()) return true;
    if (_inUse.id != null) {
      _inUse.release();
    } else if (actions.layerMenu != null) {
      actions.dismissLayerMenu();
    } else if (actions.actionsFor case final id?) {
      actions.hideActions(id);
    } else if (actions.keyboardTarget != null) {
      actions.focus(null);
      _host.focus.requestFocus();
    } else {
      return false;
    }
    return true;
  }

  void unfocus() {
    _windows.unpick();
    if (actions.unfocus()) _host.focus.requestFocus();
  }

  FrameOut fitPhone(FrameOut first, Size viewport) {
    actions.phone = viewport.width < 600;
    final open = first.floatingEmbeds.where((embed) => embed.state == FloatingState.open).toList();
    final keep = actions.keptOnPhone(open);
    if (keep == null) return first;
    _host.feed.ingest(first);
    return _host.feed.core(() {
      _host.controller.keepOneFloatingOpen(keep, open.map((embed) => embed.id));
      return _host.engine.frame(viewport.width, viewport.height, 0);
    });
  }

  bool columnFillsPhone(FrameOut frame, Size viewport) => viewport.width < 600 &&
      frame.pinnedEmbeds.any((e) => e.fullLength && e.pictureRect.intersect(Offset.zero & viewport).width > viewport.width * 0.8);

  bool visualFillsPhone(Size viewport) => viewport.width < 600 && (_visuals.prompt != null || _visuals.id != null || _visuals.editing != null);

  bool windowFillsPhone(FrameOut frame, Size viewport) => viewport.width < 600 && (_visuals.prompt != null || columnFillsPhone(frame, viewport) || _inUse.id != null ||
      frame.pinnedEmbeds.any((e) => e.fullLength && _windows.readingOf(e.id)?.panelOpen == true) ||
      frame.floatingEmbeds.any((embed) => embed.kind.windowed && embed.state == FloatingState.open));

  static List<FloatingEmbedOut> minimizedIn(FrameOut frame) =>
      frame.floatingEmbeds.where((embed) => embed.state == FloatingState.minimized).toList();

  Iterable<WebTab> get visibleTabs => _websites.visibleTabs;

  bool readyToPick(FrameOut frame) {
    bool pdfReady(int id) {
      final reading = _windows.readingOf(id);
      final scroll = reading?.scroll;
      final rasters = reading?.pdf.rasters;
      if (reading == null || scroll == null || rasters == null) return false;
      return scroll.visible.every((spot) => rasters.whole(scroll.layout.pages[spot.index],
          math.max(1, (spot.width * reading.pixelRatio).round())) != null);
    }

    for (final embed in _pinned) {
      if (embed.damaged) continue;
      if (embed.pdf && (embed.fullLength || _windows.shown(embed.id))) {
        if (!pdfReady(embed.id)) return false;
      } else if (!embed.text && !(embed.kind == EmbedKind.web && _inUse.id == embed.id) && !_host.images.has(embed.picture)) {
        return false;
      }
    }
    for (final embed in frame.floatingEmbeds.where((e) => e.state == FloatingState.open)) {
      if (embed.damaged) continue;
      if (embed.pdf && !pdfReady(embed.id)) return false;
      if ((embed.kind == EmbedKind.image || embed.kind == EmbedKind.visual) && !_host.images.has(embed.picture)) return false;
    }
    return true;
  }

  void follow(FrameOut frame, CanvasChromeLayout layout, {required EmbedFrame? selected, required bool listOpen}) {
    _layout = layout;
    _windows.follow(frame.floatingEmbeds, columns: {for (final e in frame.pinnedEmbeds) if (e.fullLength) e.id});
    _host.images.follow(
        picturesIn([...frame.pinned, ...?_host.feed.visibleFrame?.pinned], frame.floatingEmbeds, _host.feed.pixelRatio), listed: {
      for (final embed in frame.floatingEmbeds)
        if (embed.kind.windowed || embed.state == FloatingState.minimized && (embed.kind == EmbedKind.image || embed.kind == EmbedKind.visual)) embed.picture,
      if (listOpen)
        for (final item in _host.engine.listEmbeds()) if (item.kind != EmbedKind.text) item.picture,
    });
    final floating = {for (final embed in frame.floatingEmbeds) embed.id};
    _openedAt.removeWhere((id, _) => floating.contains(id));
    _pinned = [
      for (final embed in (_host.feed.visibleFrame ?? frame).pinned)
        if (!floating.contains(embed.id) && switch (embed.kind) {
          EmbedKind.image || EmbedKind.visual || EmbedKind.text => true,
          EmbedKind.pdf => _host.engine.pdfEmbed(embed.id) != null,
          EmbedKind.web => _host.engine.webAddress(embed.id) != null,
        })
          embed,
    ];
    for (final embed in _pinned) {
      if (embed.text) {
        final line = _host.pictures?.texts.of(embed)?.blocks.firstOrNull;
        if (line != null) embed.barHeightLimit = 2 * line.painter.preferredLineHeight * embed.pageZoom;
      }
      if (!embed.fullLength) continue;
      final rect = embed.pictureRect;
      final visible = rect.intersect(Offset.zero & layout.viewport);
      final reading = _windows.readingOf(embed.id);
      if (!visible.isEmpty) reading?.showColumn(rect, visible, _host.feed.pixelRatio);
      final pages = reading?.scroll?.layout;
      if (pages != null && pages.pages.isNotEmpty) embed.barHeightLimit = pages.pageHeight(0) * rect.width / 8;
    }
    _trackWindows(_host.feed.visibleFrame ?? frame);
    _visuals.follow(frame.floatingEmbeds, _pinned, layout.viewport);
    _websites.follow(frame.floatingEmbeds, pinned: _pinned);
    _inUse.follow(_pinned);
    actions.showFrame(frame.floatingEmbeds, area: layout.floatingArea, withoutInspector: layout.areaWithoutInspector,
          selected: selected, hasEmbed: frame.selection?.hasEmbed ?? false);
  }

  Widget panel() => EmbedsList(
    items: _host.engine.listEmbeds(),
    images: _host.images,
    onGoTo: actions.goTo,
    onState: (id, state) => actions.setFloating(id, state.app),
    onSwitch: actions.switchPlace,
    onLayer: (id, anchor) => actions.toggleLayerMenu(id, _host.rectInStack(anchor)!),
    onDelete: actions.delete,
  );

  Widget textDrop(int id, Size size) => acceptsDrops
      ? CanvasDropRegion(images: false, onText: (_, text) => joinText(id, text), area: Offset.zero & size,
          paletteBounds: () => null, onDrop: _intake.drop)
      : const SizedBox.shrink();

  Widget dropRegion({required bool blocked, required Rect? Function() paletteBounds}) => Positioned.fill(
    child: CanvasDropRegion(
      images: _intake.acceptsImages,
      onText: dropText,
      area: blocked || _intake.busy ? Rect.zero : actions.area,
      paletteBounds: paletteBounds,
      onDrop: _intake.drop,
    ),
  );

  Widget _background(int id, double width, int? current) => TextBackground(
    width: width,
    current: current,
    highlights: _host.settings.highlighterPresets.colors,
    choose: (color) {
      if (_host.controller.setTextBackground(id, color)) _host.frames.changed(FrameReason.text);
    },
  );

  Widget floatingLayer({required Rect? Function() paletteBounds, required Color paper, required int? typing}) => Positioned.fill(
    key: const ValueKey('floating-layer'),
    child: FloatingLayer(
      key: actions.layerKey,
      compactScale: _layout.compact ? _layout.actionScale : null,
      embeds: actions.floating,
      area: actions.area,
      phone: actions.phone,
      images: _host.images,
      pixelRatio: _host.feed.pixelRatio,
      actionsFor: actions.actionsFor,
      focused: actions.focused,
      accepts: accepts,
      pdfWindow: _windows.window,
      webWindow: _websites.window,
      visuals: _visuals,
      textOf: _host.engine.textEmbed,
      textButton: _background,
      textDrop: textDrop,
      editText: (id, local) => editText(id, paper: paper, local: local),
      paper: paper,
      typing: typing,
      onMove: actions.move,
      onActions: actions.showActions,
      onFocus: (id) {
        _inUse.release();
        if (actions.floating.any((e) => e.id == id && e.pdf)) _windows.lastTouched = id;
        actions.focus(id);
      },
      onPin: actions.pin,
      onClone: actions.clone,
      onMinimize: (id) => actions.setFloating(id, FloatingImageState.minimized),
      onClose: (id) => actions.setFloating(id, FloatingImageState.closed),
      onRename: askName,
      titleOf: _title,
      controls: (child, opacity) => _host.quiet(child, opacity: opacity),
      paletteBounds: actions.actionsFor == null ? null : paletteBounds(),
      onLayer: actions.toggleLayerMenu,
      composer: _host.pictures?.composer,
    ),
  );

  Widget minimizedButton(CanvasChromeLayout layout, List<FloatingEmbedOut> minimized) => Positioned(
    right: layout.viewport.width - layout.floatingArea.right,
    bottom: layout.viewport.height - layout.minimizedBottom,
    child: _host.quiet(MinimizedButton(
      items: minimized,
      images: _host.images,
      onRestore: (id) => actions.setFloating(id, FloatingImageState.open),
      onAllEmbeds: openList,
    )),
  );

  Widget? layerMenu() {
    final item = actions.layerMenuItem;
    final menu = actions.layerMenu;
    if (menu == null) return null;
    final name = actions.layerName(item);
    final place = layerPlace(item, menu.room);
    return LayerMenuSlot(
      anchor: menu.anchor,
      focus: actions.layerMenuFocus,
      onDismiss: actions.dismissLayerMenu,
      child: LayerMenu(
        key: const ValueKey('layer-menu'),
        heading: place == null ? name : '$name · $place',
        enabled: {for (final step in actions.layerSteps(item, menu.room)) step.bridge},
        note: actions.layerNote(item, menu.room),
        keys: {
          LayerStep.top: _host.keyText(AppShortcuts.layerTop),
          LayerStep.up: _host.keyText(AppShortcuts.layerUp),
          LayerStep.down: _host.keyText(AppShortcuts.layerDown),
          LayerStep.bottom: _host.keyText(AppShortcuts.layerBottom),
        },
        onStep: (step) => actions.reorder(menu.id, step.app),
      ),
    );
  }

  void cancelIntake() => _intake.cancel();

  void dispose() {
    _searchFocus.dispose();
    _windows.dispose();
    _visuals.dispose();
    _websites.dispose();
    actions.dispose();
  }
}

class _DeviceMicrophoneSites implements MicrophoneSites {
  _DeviceMicrophoneSites(this._host);

  final CanvasHost _host;

  @override
  bool allows(String origin) => _host.settings.microphoneSites.contains(origin);

  @override
  void set(String origin, {required bool allowed}) {
    final sites = _host.settings.microphoneSites;
    unawaited(_host.keep(_host.settings.copyWith(
      microphoneSites: allowed ? {...sites, origin} : ({...sites}..remove(origin)),
    )));
  }
}
