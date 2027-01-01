import 'dart:async';
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:file_selector/file_selector.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' show Brightness, Colors, Icons, Material, Theme;
import 'package:flutter/rendering.dart' show RenderMetaData;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../ai/client.dart';
import '../canvas/adapters/browser_excerpt.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/pdf_layout.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/values.dart';
import '../canvas/render/embed_images.dart' show EmbedKindName, FloatingPicture, ListedPicture, PinnedPicture;
import '../theme/brand.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
import '../canvas/render/retained_ink.dart' show pageRect;
import '../screens/assistant_pick.dart';
import '../canvas/render/typed_page_layout.dart';
import '../canvas/render/vello_texture.dart' show inkMoved;
import '../canvas_feed.dart' show inputDeviceOf;
import '../canvas_folder.dart';
import '../embeds/add_images.dart';
import '../embeds/embed_bar.dart' show EmbedControls, EmbedMenuScope, EmbedMenus, pinnedEmbedGroup;
import '../embeds/embed_clipboard.dart';
import '../embeds/embed_drop.dart';
import '../embeds/embed_pill.dart';
import '../embeds/embed_title.dart';
import '../embeds/embeds_list.dart';
import '../embeds/floating_layer.dart';
import '../embeds/image_actions.dart';
import '../embeds/image_intake.dart';
import '../embeds/live_pages.dart';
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
import '../embeds/text_typing.dart' show TypedText;
import '../embeds/typed_page.dart';
import '../embeds/visual_windows.dart';
import '../embeds/visual_prompt.dart';
import '../embeds/web_tab.dart';
import '../embeds/web_windows.dart';
import '../input.dart';
import '../pdf_links.dart';
import '../keyboard_shortcuts.dart';
import '../screens/canvas_controls.dart' show LayerMenu, OneTimeHint, layerPlace;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/depth_gauge.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, FloatingEmbedOut, FloatingState, FrameOut, InkMark, LayerStep, TypedPageOut;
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
    this.onExcerpt,
    required this.startVisual,
    required this.canvasInput,
    required this.openAiSettings,
    required this.canvasHeld,
    required this.onHandle,
    required this.holdOnCanvas,
    required this.canvasIdHex,
    required this.pdfLinks,
    required this.editText,
    required this.editPage,
    required this.reopenPage,
    required this.convertTextToPage,
    required this.askMap,
    required this.openMap,
    required this.leaveTopic,
    required this.pasteText,
    required this.dropText,
    required this.joinText,
    required this.pickImageFile,
    required this.activeTextId,
    required this.toggleMarkdown,
    required this.activePageId,
    required this.insertPageImages,
    required this.onSavePageMarkdown,
    required this.finishTyping,
    required this.onCanvasZoom,
  }) {
    _windows.search = _openSearch;
    _windows.jumpColumn = _jumpColumn;
    _windows.eraseShields = _eraseShields;
    _windows.sheetClip = (id, reading) {
      final sheet = presses.sheetOf(id);
      if (sheet == null) return null;
      final stack = _host.stackKey.currentContext?.findRenderObject();
      final view = reading.viewKey.currentContext?.findRenderObject() as RenderBox?;
      if (stack == null || view == null || !view.attached) return Rect.zero;
      return Rect.fromPoints(view.globalToLocal(sheet.topLeft, ancestor: stack),
          view.globalToLocal(sheet.bottomRight, ancestor: stack));
    };
  }

  final CanvasHost _host;
  final VoidCallback activateSelect;
  final VoidCallback preparePaste;
  final VoidCallback undo;
  final VoidCallback clearPopovers;
  final VoidCallback openList;
  final VoidCallback closeInspector;
  final WebPage Function(String address) startPage;
  final ValueChanged<BrowserExcerpt?>? onExcerpt;
  final Future<void> Function(AiClient) openAiSettings;
  final SealedPage Function(String code) startVisual;
  final void Function(PointerEvent, {bool draw}) canvasInput;
  final bool Function() canvasHeld;
  final bool Function(Offset at) onHandle;
  final void Function(PointerEvent event, {required VoidCallback select}) holdOnCanvas;
  final String? Function() canvasIdHex;
  final PdfLinks pdfLinks;
  final void Function(int id, {Offset? at, Offset? local, Color? paper}) editText;
  final void Function(int id, {Offset? at, Offset? local, bool wide}) editPage;
  final void Function(int id, {required bool wide}) reopenPage;
  final ValueChanged<int> convertTextToPage;
  final ValueChanged<int> askMap;
  final int? Function() openMap;
  final bool Function() leaveTopic;
  final void Function(Offset, String) pasteText;
  final void Function(Offset, String) dropText;
  final void Function(int id, String text) joinText;
  final Future<String?> Function()? Function() pickImageFile;
  final int? Function() activeTextId;
  final ValueChanged<int> toggleMarkdown;
  final int? Function() activePageId;
  final void Function(int id, List<(String name, int assetId)> images) insertPageImages;
  final ValueChanged<int> onSavePageMarkdown;
  final bool Function(int id) finishTyping;
  final void Function({required bool clearSelection}) onCanvasZoom;

  int? _wideId;
  int? get wideId => _wideId;

  void toggleWide(int id) {
    _wideId = _wideId == id ? null : id;
    reopenPage(id, wide: _wideId == id);
    _host.frames.changed(FrameReason.tools);
  }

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
    finishTyping: finishTyping,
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
          embed.card.contains(event.localPosition) && presses.onSheet(embed.id, event.localPosition));

  Future<void> paste(Offset? at) =>
      pasteAt(at != null && actions.area.contains(at)
          ? at
          : (_host.feed.viewport ?? Size.zero).center(Offset.zero));

  Future<void> insertPagePicture(int id) async {
    clearPopovers();
    final inputs = <ImageInput>[];
    final picker = pickImageFile();
    if (picker != null) {
      final path = await picker();
      if (path != null && path.isNotEmpty) inputs.add(ImagePath(path));
    } else {
      const group = XTypeGroup(
        label: 'Images',
        extensions: ['png', 'jpg', 'jpeg'],
        uniformTypeIdentifiers: ['public.png', 'public.jpeg'],
      );
      try {
        final files = await openFiles(acceptedTypeGroups: [group]);
        inputs.addAll([for (final file in files) ImagePath(file.path)]);
      } on PlatformException {
        _host.toasts.show("Canvelis couldn't open the image picker.");
        return;
      }
    }
    if (inputs.isEmpty || !_host.mounted()) return;
    final added = await AddImages().takeForPage(inputs);
    if (!_host.mounted()) return;
    if (added.isEmpty) {
      _host.toasts.show("Canvelis couldn't add that picture.");
      return;
    }
    insertPageImages(id, added);
  }

  Future<void> pasteAt(Offset at) async {
    final draft = _visuals.prompt;
    final target = draft?.boxFocus.hasFocus == true ? draft!.target : actions.layerTarget;
    final node = _visuals.editing != null ? _visuals.codeFocus : draft?.wordsFocus;
    final selected = target != null && target == (_visuals.editing ?? _visuals.prompt?.target);
    if (node != null && (node.hasFocus || selected && node.parent != null)) {
      if (!node.hasFocus && external) {
        final focus = FocusManager.instance.primaryFocus;
        final picture = await EmbedClipboard.system.canPaste(internal: false, text: false) && !await Clipboard.hasStrings();
        if (!_host.mounted() || node.parent == null || FocusManager.instance.primaryFocus != focus) return;
        if (picture) return _intake.paste(at);
      }
      node.requestFocus();
      FocusManager.instance.applyFocusChangesIfNeeded();
      final field = node.context?.findAncestorStateOfType<EditableTextState>();
      if (field != null) return field.pasteText(SelectionChangedCause.keyboard);
    }
    final pageId = activePageId();
    if (pageId != null && external) {
      String? text;
      final images = await EmbedClipboard.system.readPaste(
        internal: _host.controller.canPaste,
        images: _intake.acceptsImages,
        onText: (value) => text = value,
      );
      if (!_host.mounted()) return;
      if (images != null && images.isNotEmpty) {
        final added = await AddImages().takeForPage(images);
        if (!_host.mounted()) return;
        if (added.isNotEmpty) insertPageImages(pageId, added);
        return;
      }
      if (text != null) {
        pasteText(at, text!);
        return;
      }
    }
    return _intake.paste(at);
  }

  Future<void> add() async {
    if (_intake.busy) return;
    clearPopovers();
    await _intake.pick();
  }

  String? _pdfFolder() => switch (pdfLinks.root) {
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
    links: pdfLinks,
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
  double? _zoomLog10;
  bool _lettingGo = false;
  final _closingReadings = <PdfReading>{};
  final _menus = EmbedMenus();
  bool editingSource(int id) => _visuals.editing == id || _visuals.prompt?.target == id;

  void runApprovedVisual(int id, String code) {
    _websites.release();
    _windows.release();
    _visuals.runApproved(id, code);
  }

  bool get busyForPick => FocusManager.instance.primaryFocus?.context?.findAncestorWidgetOfExactType<EmbedNameField>() != null ||
      _wideId != null || _inUse.id != null || _visuals.id != null || _visuals.prompt != null || _visuals.editing != null ||
      _windows.hasPopups || _searchId != null || actions.layerMenu != null || actions.actionsFor != null ||
      actions.selected != null;

  List<PickCard>? pickCards() {
    final shown = _host.feed.visibleFrame;
    if (shown == null || busyForPick) return null;
    final cards = <PickCard>[];
    void pinned(EmbedFrame e, [Rect? clip]) {
      final rect = _inUse.shownRect(e);
      final visible = clip == null ? rect : rect.intersect(clip);
      if (!visible.isEmpty) {
        cards.add((id: e.id, name: e.name, kind: e.kind, damaged: e.damaged, rect: visible));
      }
    }
    for (final e in shown.pinnedEmbeds) {
      pinned(e);
    }
    for (final page in shown.pages) {
      for (final e in page.pinnedEmbeds) {
        pinned(e, pageRect(page));
      }
    }
    for (final e in actions.floating) {
      if (e.state != FloatingState.open) continue;
      final fit = actions.shownFit(e.id);
      if (fit == null) return null;
      final rect = e.kind.windowed ? fit.windowContent : fit.rect;
      if (e.kind == EmbedKind.visual && _visuals.draftRect(e.id, rect, fit.zoom) != rect) return null;
      cards.add((id: e.id, name: e.name, kind: e.kind, damaged: e.damaged, rect: rect));
    }
    return cards;
  }

  EmbedControls get openControls => _menus.controls;

  void _letGoOnZoom({required bool newSelection}) {
    _menus.close();
    _windows.closePopups();
    _windows.closePanels();
    _windows.leaveAll();
    closeSearch();
    final visual = _visuals.id;
    if (visual != null && _visuals.inUse(visual)) {
      _websites.release();
      _windows.release();
    } else {
      _inUse.release();
      if (_visuals.id != null) unawaited(_visuals.rest());
    }
    _visuals.leaveDraft();
    if (actions.focused != null || actions.actionsFor != null || actions.layerMenu != null) actions.clearFocus();
    onCanvasZoom(clearSelection: !newSelection);
    if (!_host.focus.hasFocus && _host.route?.isCurrent != false) _host.focus.requestFocus();
  }

  Rect? _popupWindowRect(PdfReading reading) {
    if (reading.columnView case final rect?) return rect;
    if (_windows.pinnedAs(reading) case final id?) {
      final embed = _pinned.where((e) => e.id == id).firstOrNull;
      if (embed != null) return pinnedOnPixels(embed.pictureRect, _host.feed.pixelRatio);
    }
    return _host.rectInStack(reading.viewKey.currentContext);
  }

  bool _popupLeftWindow(PdfReading reading, Size viewport) {
    if (reading.scroll == null) return false;
    final note = reading.marking.note;
    final edit = reading.marking.edit;
    if (note == null && edit == null) return false;
    final beside = note != null ? reading.noteRect : reading.editRect;
    if (beside == null) return true;
    if (reading.column) return false;
    final id = _windows.pinnedAs(reading);
    if (id == null) return false;
    final embed = _pinned.where((e) => e.id == id).firstOrNull;
    if (embed == null) return true;
    if (reading.width <= 0) return false;
    final window = pinnedOnPixels(embed.pictureRect, _host.feed.pixelRatio);
    return !pdfPopupOnScreen(beside, window, reading.width).overlaps(Offset.zero & viewport);
  }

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
    if (_searchId case final id?) {
      if (_windows.readingOf(id)?.finder == null) {
        _searchId = null;
      } else if (!_visiblePdf(id)) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_host.mounted() && _searchId == id && !_visiblePdf(id)) closeSearch();
        });
      }
    }
  }

  Offset? _mouse;
  int? _pressedPdf;
  PointerDownEvent? _outside;
  final _fingers = <int>{};

  bool _visiblePdf(int id) {
    return actions.floating.any((e) => e.id == id && e.pdf && e.state == FloatingState.open) ||
        _pinned.any((e) => e.id == id && e.pdf && e.card.outerRect.overlaps(Offset.zero & _layout.viewport));
  }

  int? _pdfAt(Offset global) {
    final screen = _host.stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (screen == null || !screen.hasSize) return null;
    final point = screen.globalToLocal(global);
    final hits = HitTestResult();
    WidgetsBinding.instance.hitTestInView(hits, global, View.of(_host.stackKey.currentContext!).viewId);
    for (final entry in hits.path) {
      if (entry.target case RenderMetaData(metaData: (#embedPill, int id))) return id;
      if (entry.target case RenderMetaData(metaData: PdfReading reading)) {
        return _windows.idOf(reading);
      }
    }
    if (!screen.size.contains(point)) return null;
    final at = point;
    for (final e in actions.floating.reversed) {
      if (e.state != FloatingState.open) continue;
      if (actions.shownFit(e.id)!.rect.contains(at)) return e.pdf ? e.id : null;
    }
    for (final e in _pinned.reversed) {
      if (e.card.contains(at) && presses.onSheet(e.id, at)) return e.pdf ? e.id : null;
    }
    return null;
  }

  void pointSearch(PointerEvent event) {
    if (event.kind == PointerDeviceKind.mouse) {
      _mouse = event is PointerRemovedEvent ? null : event.position;
    }
    if (event is PointerDownEvent) {
      if (event.kind != PointerDeviceKind.mouse) _mouse = null;
      if (event.kind == PointerDeviceKind.touch) _fingers.add(event.pointer);
      _outside = null;
      if (_searchId != null && AssistantPickTrigger.hit(event)) return;
      _pressedPdf = _pdfAt(event.position);
      if (_searchId == null || _pressedPdf == _searchId || event.buttons == kMiddleMouseButton || _fingers.length > 1) return;
      if (_host.controller.handSelected || event.kind == PointerDeviceKind.touch) {
        _outside = event;
      } else {
        closeSearch();
      }
    }
    if (event is PointerUpEvent || event is PointerCancelEvent) _fingers.remove(event.pointer);
    final down = _outside;
    if (down == null || event.pointer != down.pointer) return;
    if (event is PointerMoveEvent) {
      final pans = _host.controller.handSelected || _host.input.fingerToPan;
      if (pans && event.position != down.position) _outside = null;
      if (!pans && (event.position - down.position).distance > kTouchSlop) closeSearch();
    } else if (event is PointerUpEvent || event is PointerCancelEvent) {
      _outside = null;
      if (event is PointerUpEvent) closeSearch();
    }
  }

  bool searchPdf() {
    final id = switch (_mouse) {
      final point? => _pdfAt(point),
      null => _pressedPdf,
    };
    if (id == null || !_visiblePdf(id) || _host.engine.pdfEmbed(id) == null) return false;
    _openSearch(id);
    return true;
  }

  Rect get canvasSearchArea {
    final layout = _layout;
    final phone = layout.viewport.width < 600;
    final gauge = layout.gaugeVisible && !phone ? DepthGauge.width + 8 : 0.0;
    return Rect.fromLTRB(
      layout.leftSafe + (layout.gaugeOnLeft ? gauge : 0),
      math.max(layout.topSafe + 48, layout.titleBottom) + 8,
      layout.viewport.width - layout.rightSafe - (layout.gaugeOnLeft ? 0 : gauge),
      layout.viewport.height - layout.bottomSafe,
    );
  }

  Future<void> showPassage(int id, String path, int page, String query) async {
    await _openSearch(id);
    final reading = _windows.readingOf(id);
    if (reading == null || reading.pdf.path != path) return;
    await reading.finder?.locate(query, page);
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
    final field = reading.finder?.field;
    if (field != null) field.selection = TextSelection(baseOffset: 0, extentOffset: field.text.length);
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
    if (_searchId != null && factor != 1) _zoomLog10 = _host.engine.zoomGauge().currentLog10;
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
    _outside = null;
    _searchId = null;
    _windows.readingOf(id)?.closeFinder();
    _host.focus.requestFocus();
    _host.frames.changed(FrameReason.tools);
    return true;
  }

  late CanvasChromeLayout _layout;

  Rect? _windowArea(int id) => actions.shownFit(id)?.windowContent ?? _cards[id];

  double _searchScale(EmbedFrame embed) => math.min(1.0, embed.pictureRect.width / 346);

  Rect _searchRect(Rect page, {Rect? avoid}) {
    final embed = _pinned.where((e) => e.id == _searchId).firstOrNull;
    if (embed != null) {
      final scale = _searchScale(embed);
      final area = embed.pictureRect;
      final gap = 8 * scale;
      final height = 48 * scale;
      final viewport = _layout.viewport;
      final visible = area.intersect(Offset.zero & viewport);
      final available = embed.fullLength ? math.max(284 * scale, visible.width) : viewport.width;
      final width = math.min(330 * scale, math.min(area.width, available) - gap * 2);
      final left = area.left + gap;
      final right = area.right - gap - width;
      final desired = math.min(page.right, viewport.width) - gap - width;
      final x = embed.fullLength ? math.max(gap, desired).clamp(left, math.max(left, right)) : right;
      final top = area.top + gap;
      final bottom = math.max(top, area.bottom - gap - height);
      final start = actions.actionsFor == embed.id
          ? math.max(_layout.titleBottom + 8, _layout.floatingArea.top + 52)
          : _layout.titleBottom + 8;
      final end = math.max(start, viewport.height - _layout.bottomSafe - height);
      final minimum = !embed.fullLength && actions.actionsFor == embed.id ? start.clamp(top, bottom) : top;
      final y = embed.fullLength ? (page.top + gap).clamp(start, end) : minimum;
      Rect place(double at) => Rect.fromLTWH(x.toDouble(), at.clamp(minimum, bottom), width, height);
      final rect = place(y);
      if (avoid == null || !rect.overlaps(avoid)) return rect;
      return place(avoid.bottom + gap <= bottom ? avoid.bottom + gap : avoid.top - gap - height);
    }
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

  bool _keyboardShown = false;

  Widget? pinnedPrompt({required bool keyboardShown}) {
    final keyboardOpened = keyboardShown && !_keyboardShown;
    _keyboardShown = keyboardShown;
    final draft = _visuals.prompt;
    final embed = _pinned.where((e) => e.id == draft?.target).firstOrNull;
    if (draft == null) return null;
    if (draft.revealAt != embed?.pictureRect) draft.revealAt = null;
    if (embed == null) return null;
    final empty = _host.engine.visual(draft.target)?.$1 == '';
    if (empty && (!keyboardOpened || draft.revealAt == null)) return null;
    final box = pinnedOnPixels(embed.pictureRect, _host.feed.pixelRatio);
    if (keyboardOpened && draft.wordsFocus.hasFocus) draft.revealAt = embed.pictureRect;
    if (draft.revealAt != null && (empty || draft.height != null)) {
      draft.revealAt = null;
      final area = _layout.floatingArea;
      final room = empty ? 0.0 : VisualPrompt.heightFor(draft, box.width);
      final bottom = math.max(area.top, area.bottom - room);
      if (box.bottom > bottom) {
        final ratio = _host.feed.pixelRatio;
        final dy = ((bottom - box.height) * ratio).floorToDouble() / ratio - embed.pictureRect.top;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (_host.mounted() && _visuals.prompt == draft) {
            _host.controller.pan(0, dy);
            _host.frames.changed(FrameReason.tools);
          }
        });
      }
    }
    return empty ? null : VisualPrompt.below(_visuals, draft, box);
  }

  Widget? searchBar() {
    final id = _searchId;
    if (_lettingGo || id == null || !_visiblePdf(id)) return null;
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
        final rect = _searchRect(page, avoid: hit);
        final embed = _pinned.where((e) => e.id == id).firstOrNull;
        if (embed == null) return Positioned.fromRect(rect: rect, child: child!);
        return Positioned.fromRect(rect: rect, child: FittedBox(
          child: SizedBox.fromSize(size: rect.size / _searchScale(embed), child: child),
        ));
      },
      child: MetaData(metaData: reading, child: TapRegion(groupId: pinnedEmbedGroup, child: PdfSearchBar(
        key: ObjectKey(finder), finder: finder, focus: _searchFocus, onClose: closeSearch,
      ))),
    );
  }

  final _pageImages = <int, ({int stamp, List<int> images})>{};
  final _keptPages = <int, ({int stamp, TypedPageOut page})>{};
  final _pinnedPageStamps = <int, int>{};

  void followHistory() {
    _wideId = null;
    _openedAt.clear();
    _pageImages.clear();
    _keptPages.clear();
    _pinnedPageStamps.clear();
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
    if (AssistantPickTrigger.hit(press)) return true;
    if (reading.columnView case final rect?) {
      final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
      return reading.marking.pressesOpenNote(canvas.globalToLocal(press.position) - rect.topLeft);
    }
    final view = reading.viewKey.currentContext?.findRenderObject() as RenderBox?;
    if (view != null && reading.marking.pressesOpenNote(view.globalToLocal(press.position))) return true;
    final id = _windows.pinnedAs(reading);
    if (id == null) return false;
    final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
    final card = _pinned.where((embed) => embed.id == id).firstOrNull?.card;
    final at = canvas.globalToLocal(press.position);
    return card == null || !card.contains(at) || !presses.onSheet(id, at);
  }

  Iterable<Widget> pdfPopups(CanvasChromeLayout layout) => [
    if (_windows.speaker case final speaker?)
      Positioned(left: layout.leftSafe, right: layout.rightSafe, bottom: layout.clearBottom, child: ListenableBuilder(
        listenable: speaker,
        builder: (_, _) => speaker.inColumn ? Material(child: PdfPlayer(speaker: speaker)) : const SizedBox.shrink(),
      )),
    for (final reading in _windows.popups)
      if (!_lettingGo && !_closingReadings.contains(reading))
      if (_windows.pinnedAs(reading) case final id when id == null || _pinned.any((embed) => embed.id == id))
        Positioned.fill(key: ObjectKey(reading), child: TapRegion(groupId: pinnedEmbedGroup, child: PdfPopup(
          reading: reading,
          windowRect: () => _popupWindowRect(reading),
          bounds: Offset.zero & layout.viewport,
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
    links: pdfLinks,
    added: () => _host.frames.changed(FrameReason.pdfPage),
  );

  VoidCallback? get addPdf => _host.settings.canvasFolder == null ? null : () {
    final folder = _pdfFolder();
    if (folder == null) return;
    clearPopovers();
    unawaited(_pdfs.start(folder));
  };

  late final _websites = WebWindows(
    memory: _host.images.memory,
    engine: _host.engine,
    controller: _host.controller,
    start: startPage,
    onExcerpt: onExcerpt,
    sites: _DeviceMicrophoneSites(_host),
    accepts: accepts,
    frames: _host.frames,
  );

  List<EmbedFrame> _pinned = const [];
  ({PointerDownEvent event, Offset at, bool draws})? _lastPress;

  late final VisualWindows _visuals = VisualWindows(
    editingSource: _host.editingSource,
    change: (id, name) {
      if (!_host.changeVisual(id, name)) return false;
      if (_visuals.id == id) unawaited(_visuals.rest());
      if (actions.selected == id) {
        actions.hideActions(id);
        _host.controller.clearSelection();
      }
      return true;
    },
    pinnedRect: (id) => _pinned.where((e) => e.id == id).firstOrNull?.pictureRect,
    start: startVisual,
    hand: () => _host.controller.handSelected,
    canvasInput: canvasInput,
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
    return _pinned.where((embed) =>
        RRect.fromRectAndRadius(_inUse.shownRect(embed), pillRadius).contains(at) && presses.onSheet(embed.id, at)).lastOrNull;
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

  List<RRect> _above(int index) => [
    for (final e in _pinned.skip(index + 1)) e.card,
  ];

  List<RRect> _eraseShields(int id, PdfReading reading) {
    final index = _pinned.indexWhere((e) => e.id == id);
    final sheet = presses.sheetOf(id);
    if (index < 0 || index == _pinned.length - 1 && sheet == null) return const [];
    final view = reading.columnView ?? _host.rectInStack(reading.viewKey.currentContext);
    if (view == null || view.isEmpty) return const [];
    final scale = reading.width / view.width;
    RRect local(Rect rect, Radius radius) => RRect.fromRectAndRadius(
      Rect.fromPoints((rect.topLeft - view.topLeft) * scale, (rect.bottomRight - view.topLeft) * scale),
      radius * scale,
    );
    return [
      if (sheet != null) ...[
        if (view.top < sheet.top) local(Rect.fromLTRB(view.left, view.top, view.right, sheet.top), Radius.zero),
        if (view.bottom > sheet.bottom) local(Rect.fromLTRB(view.left, sheet.bottom, view.right, view.bottom), Radius.zero),
        if (view.left < sheet.left) local(Rect.fromLTRB(view.left, view.top, sheet.left, view.bottom), Radius.zero),
        if (view.right > sheet.right) local(Rect.fromLTRB(sheet.right, view.top, view.right, view.bottom), Radius.zero),
      ],
      for (final embed in _pinned.skip(index + 1))
        if (presses.sheetOf(embed.id) case final clip when clip == null || clip == sheet)
          if (embed.pictureRect.overlaps(view)) local(embed.pictureRect, embed.card.tlRadius),
    ];
  }

  Widget? inkOverlay() {
    final ink = _ink;
    if (ink == null || ink.erasing || ink.reading.columnView == null) return null;
    final index = _pinned.indexWhere((e) => e.id == ink.id);
    if (index < 0) return null;
    return ink.overlay(_pinned[index].card, _above(index));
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
    _windows.settle();
    await Future.wait([
      _visuals.rest(),
      if (!_host.engine.gestureActive()) _websites.renewPictures(),
    ]).timeout(const Duration(milliseconds: 1500), onTimeout: () => []);
  }

  Future<void> restVisual() => _visuals.rest().timeout(const Duration(seconds: 2), onTimeout: () {});

  Future<Map<int, Uint8List>> areaPictures(FrameOut frame, Rect area) => _websites.areaPictures(frame.pinned, area);

  Future<void> renewPictures() async {
    await restVisual();
    _windows.settle();
    return _websites.renewPictures();
  }

  bool _cornerPressed(EmbedFrame embed, PointerDownEvent event) => (embed.text || embed.page) &&
      pressTaken(event, (_host.stackKey.currentContext!.findRenderObject()! as RenderBox).globalToLocal(event.position), alone: true);

  bool pressTaken(PointerDownEvent event, Offset at, {required bool alone, bool draws = true}) {
    final last = _lastPress;
    _lastPress = null;
    final tool = _host.controller;
    final inks = !tool.handSelected && event.kind == PointerDeviceKind.mouse &&
        const {CanvasTool.draw, CanvasTool.highlight, CanvasTool.shape}.contains(tool.tool);
    if (!alone || !(inks || tool.handSelected || tool.tool == CanvasTool.select) || event.buttons != kPrimaryButton) return false;
    final embed = _pinned.where((embed) => embed.pictureRect.contains(at) && presses.onSheet(embed.id, at)).lastOrNull;
    if (embed != null && embed.pdf) _windows.lastTouched = embed.id;
    final again = last != null && event.kind == last.event.kind && event.timeStamp - last.event.timeStamp < embedDoublePressTime &&
        (event.position - last.event.position).distance < embedDoublePressSlop;
    if (!again) {
      _lastPress = (event: event, at: at, draws: draws);
      return false;
    }
    if (embed == null) return false;
    if (embed.text || embed.page) {
      if (inks) {
        if (last.draws && !tool.takeBackDot(last.at.dx, last.at.dy) && tool.tool != CanvasTool.shape) return false;
        _host.feed.invalidatePresentation(inkRemoved: true);
      }
      if (embed.page) {
        editPage(embed.id, at: at);
      } else {
        editText(embed.id, at: at);
      }
      return true;
    }
    return false;
  }

  String? _mapName(EmbedFrame embed) {
    if (!embed.mindMap || embed.name != 'Mind map') return null;
    final map = _host.images.mapOf(embed);
    final heading = map?.topics.where((topic) => topic.id == map.root).firstOrNull?.heading.trim();
    return heading == null || heading.isEmpty ? null : heading.split('\n').first;
  }

  EmbedTitle _title(int id, String name) => EmbedTitle(
    key: ValueKey('embed-title-$id'),
    name: name.isEmpty ? (actions.item(id)?.name ?? 'Page') : name,
    onStart: () => _host.editingSource(id),
    onRename: (next) => actions.rename(id, next),
  );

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
    if (embed.page) {
      _resizePage(embed, rect, width: width, commit: commit);
      return;
    }
    final changed = (width - embed.pageWidth).abs() > 1e-6 ||
        (rect.height / rect.width - embed.pictureRect.height / embed.pictureRect.width).abs() > 1e-6;
    if (commit && changed && embed.kind == EmbedKind.web && !_inUse.live(embed.id)) _inUse.use(embed);
    _host.controller.resizePinned(embed.id, [rect.left, rect.top, rect.width, rect.height], width: width, commit: commit);
    if (commit && changed) {
      if (embed.pdf) _windows.redrawLater(embed.id);
      if (embed.kind == EmbedKind.visual) _visuals.resized(embed.id, rect.size / embed.pageZoom);
    }
    _host.frames.changed(FrameReason.image);
  }

  PageImageInfo _pageImageInfo(int assetId) {
    final info = _host.engine.imageAssetInfo(assetId);
    return info == null ? null : (info.$1, info.$2);
  }

  void _resizePage(EmbedFrame embed, Rect rect, {required double width, required bool commit}) {
    final content = _host.engine.typedPage(embed.id);
    if (content == null) return;
    var height = rect.height;
    if (width != embed.pageWidth) {
      final t = BrandTokens.of(_host.context());
      final dark = Theme.of(_host.context()).brightness == Brightness.dark;
      final paginated = content.paperWidthMm != null && content.paperHeightMm != null;
      final layout = TypedPageLayout.fromPage(
        content,
        width,
        ink: t.ink,
        paper: paginated ? t.desk : (dark ? t.desk : Colors.white),
        sheetColor: dark ? t.surface : (paginated ? t.sheetPlain : Colors.white),
        lineColor: t.line,
        subtleInk: t.graphite,
        imageInfo: _pageImageInfo,
      );
      final box = layout.box;
      layout.dispose();
      height = box.height * rect.width / width;
      if (commit) {
        _host.controller.changeTypedPage(embed.id, content.text, content.images, width: width, height: box.height);
        _host.frames.changed(FrameReason.text);
        return;
      }
    }
    _host.controller.resizePinned(embed.id, [rect.left, rect.top, rect.width, height], width: width, commit: commit);
    _host.frames.changed(FrameReason.text);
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
        _host.controller.changeText(embed.id, (text: content.text, color: content.color, background: content.background, size: content.size, wrap: 0),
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

  void layer(FrameOut frame) {
    final pinned = frame.pinned;
    _layers?.livePages = {for (final embed in pinned) if (_inUse.shown(embed)) embed.id};
  }

  Widget livePages(Size viewport) => Positioned.fill(child: LivePages(
    embeds: _pinned,
    inUse: _inUse,
    presses: presses,
    presenter: _layers,
    viewport: viewport,
    pixelRatio: _host.feed.pixelRatio,
  ));

  void _togglePill(EmbedFrame embed) {
    if (openMap() == embed.id && !leaveTopic()) return;
    if (actions.actionsFor == embed.id) {
      actions.hideActions(embed.id);
      if (actions.selected == embed.id) _host.controller.clearSelection();
    } else {
      actions.clearFocus();
      if (activeTextId() != embed.id) {
        _host.focus.requestFocus();
        _host.controller.selectImages([embed.id]);
      }
      actions.showActions(embed.id);
    }
  }

  Widget pinnedEmbeds(
    Size viewport, {
    required List<PillAction> selectionActions,
    required ValueChanged<PointerDownEvent> onPillDown,
    required Rect? palette,
    required Widget Function(EmbedFrame) recorder,
    required List<Widget> chrome,
    required List<Widget> marks,
    required void Function(PointerSignalEvent event) onSignal,
    required void Function(PointerEvent event) onTouchpad,
  }) => Positioned.fill(
    key: const ValueKey('pinned-layer'),
    child: EmbedMenuScope(menus: _menus, child: PinnedEmbeds(
      embeds: _pinned,
      inUse: _inUse,
      presses: presses,
      openPill: actions.actionsFor,
      pillTop: _layout.floatingArea.top,
      togglePill: _togglePill,
      onPillDown: (embed, event) {
        if (activePageId() != embed.id && !embed.text) onPillDown(event);
      },
      pill: (embed, drag, tools, top) => EmbedPill(
        id: embed.id,
        title: _title(embed.id, _mapName(embed) ?? embed.name),
        rect: _inUse.shownRect(embed),
        area: Rect.fromLTRB(
          math.max(_layout.clearLeft, _layout.floatingArea.left - 48),
          top,
          math.min(viewport.width - _layout.clearRight, _layout.floatingArea.right + 48),
          _layout.floatingArea.bottom,
        ),
        palette: palette,
        open: actions.actionsFor == embed.id || openMap() == embed.id,
        toggle: () => _togglePill(embed),
        dismiss: openMap() == embed.id ? () {} : null,
        drag: drag,
        tools: tools,
        kind: embed.kind,
        fullLength: embed.fullLength,
        minimize: embed.kind == EmbedKind.mindMap ? null : () => actions.setFloating(embed.id, FloatingImageState.minimized),
        deleteLabel: 'Delete 1 ${embed.kind.noun}',
        pin: embed.kind == EmbedKind.sound || embed.kind == EmbedKind.mindMap ? null : (pinned: true, press: () => actions.float(embed.id)),
        actions: (anchor) => [
          if (embed.kind == EmbedKind.mindMap)
            (Icons.auto_awesome_outlined, 'Ask AI', () {
              if (actions.selected == embed.id || openMap() == embed.id && leaveTopic()) askMap(embed.id);
            }),
          if (embed.page) (Icons.download_outlined, 'Save as .md', () => onSavePageMarkdown(embed.id)),
          if (embed.text) (Icons.article_outlined, 'Convert to page', () => convertTextToPage(embed.id)),
          for (final (icon, label, press) in selectionActions)
            (icon, label, openMap() != embed.id ? press : () {
              if (!leaveTopic()) return;
              _host.controller.selectImages([embed.id]);
              press();
            }),
          (Icons.layers, 'Layer', () => actions.toggleLayerMenu(embed.id, _host.rectInStack(anchor)!)),
        ],
      ),
      chrome: chrome,
      marks: marks,
      viewport: viewport,
      accepts: accepts,
      controls: (child) => _host.quiet(child, opacity: 0.12),
      onResize: _resizePinned,
      onLength: _host.space.pages ? null : _toggleLength,
      onCorner: _cornerPressed,
      titleOf: _title,
      recorder: recorder,
      draw: (event) => canvasInput(event, draw: true),
      textButton: (embed) => _markdownButton(embed.id),
      pageBar: (embed, title) => PageTools(
        markdown: _markdownButton(embed.id),
        id: embed.id,
        wide: false,
        onToggleWide: () => toggleWide(embed.id),
        onInsertPicture: () => unawaited(insertPagePicture(embed.id)),
      ),
      wideId: _wideId,
      onSignal: onSignal,
      onTouchpad: onTouchpad,
    )),
  );

  String get visualWords => _visuals.prompt?.words.text ?? '';

  VoidCallback? get addVisual => !Platform.isLinux ? null : () {
    clearPopovers();
    if (_host.engine.embedsLeft() == 0) {
      _host.toasts.show('This canvas already has 200 embeds.');
      return;
    }
    final area = actions.area;
    final center = actions.phone ? Offset(_layout.viewport.width / 2, area.center.dy) : area.center;
    final rect = Rect.fromCenter(center: center, width: actions.phone ? 340 : 360, height: embedWindowMin.height - embedBarHeight);
    try {
      final id = _host.engine.addVisual([rect.left, rect.top, rect.width, rect.height]);
      _host.controller.edited();
      _visuals.ask(id);
      _visuals.prompt!.revealAt = rect;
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

  bool delete() {
    final draft = _visuals.prompt;
    if (draft == null || !draft.boxFocus.hasFocus) return actions.onKeyboardTarget(actions.delete);
    _host.focus.requestFocus();
    actions.delete(draft.target);
    return true;
  }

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
    if (actions.layerMenu != null) {
      actions.dismissLayerMenu();
    } else if (actions.actionsFor case final id?) {
      actions.hideActions(id);
      if (actions.selected == id) _host.controller.clearSelection();
      if (_inUse.id == id) _inUse.release();
    } else if (_inUse.id != null) {
      _inUse.release();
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

  FrameOut fitPhone(FrameOut first, Size viewport, {required bool hidePen}) {
    actions.phone = viewport.width < 600;
    final open = first.floatingEmbeds.where((embed) => embed.state == FloatingState.open).toList();
    final keep = actions.keptOnPhone(open);
    if (keep == null) return first;
    _host.feed.ingest(first);
    return _host.feed.core(() {
      _host.controller.keepOneFloatingOpen(keep, open.map((embed) => embed.id));
      return _host.engine.frame(viewport.width, viewport.height, 0, hidePen: hidePen);
    });
  }

  bool columnFillsPhone(FrameOut frame, Size viewport) => viewport.width < 600 &&
      frame.pinnedEmbeds.any((e) => e.fullLength && e.pictureRect.intersect(Offset.zero & viewport).width > viewport.width * 0.8);

  bool visualFillsPhone(FrameOut frame, Size viewport) => viewport.width < 600 && frame.floatingEmbeds.any(
      (embed) => embed.id == _visuals.prompt?.target || embed.id == _visuals.id || embed.id == _visuals.editing);

  bool windowFillsPhone(FrameOut frame, Size viewport) => viewport.width < 600 && (columnFillsPhone(frame, viewport) || _inUse.id != null || _wideId != null ||
      frame.pinnedEmbeds.any((e) => e.fullLength && _windows.readingOf(e.id)?.panelOpen == true) ||
      frame.floatingEmbeds.any((embed) => embed.kind.windowed && embed.state == FloatingState.open));

  Iterable<WebTab> get visibleTabs => _websites.visibleTabs;

  List<int> _imagesForPage(int id, int stamp) {
    final keptImages = _pageImages[id];
    if (keptImages != null && keptImages.stamp == stamp) return keptImages.images;
    final keptPage = _keptPages[id];
    if (keptPage != null && keptPage.stamp == stamp) {
      final images = List<int>.of(keptPage.page.images);
      _pageImages[id] = (stamp: stamp, images: images);
      return images;
    }
    final loaded = _host.engine.typedPageImages(id) ?? const [];
    _pageImages[id] = (stamp: stamp, images: loaded);
    return loaded;
  }

  TypedPageOut? _pageOf(int id, int? stamp) {
    final currentStamp = stamp ?? _pinnedPageStamps[id] ?? _host.engine.typedPageStamp(id);
    if (currentStamp == null) {
      _keptPages.remove(id);
      _pageImages.remove(id);
      return null;
    }
    final kept = _keptPages[id];
    if (kept != null && kept.stamp == currentStamp) return kept.page;
    final loaded = _host.engine.typedPage(id);
    if (loaded == null) {
      _keptPages.remove(id);
      _pageImages.remove(id);
      return null;
    }
    _keptPages[id] = (stamp: loaded.stamp, page: loaded);
    _pageImages[id] = (stamp: loaded.stamp, images: List<int>.of(loaded.images));
    return loaded;
  }

  void follow(FrameOut frame, CanvasChromeLayout layout, {required double zoomLog10, required EmbedFrame? selected, required bool listOpen}) {
    _layout = layout;
    _pdfTools.forgetCollapsed();
    final sizes = picturesIn([...frame.pinned, ...?_host.feed.visibleFrame?.pinned], frame.floatingEmbeds, _host.feed.pixelRatio);
    final pinnedPages = <int, ({int stamp, Size asked})>{};
    for (final embed in [...frame.pinned, ...?_host.feed.visibleFrame?.pinned]) {
      if (!embed.page) continue;
      final asked = embed.pictureRect.size * _host.feed.pixelRatio;
      final prior = pinnedPages[embed.id];
      if (prior == null || asked.longestSide >= prior.asked.longestSide) {
        pinnedPages[embed.id] = (stamp: embed.textStamp, asked: asked);
      }
    }
    _pinnedPageStamps
      ..clear()
      ..addEntries(pinnedPages.entries.map((entry) => MapEntry(entry.key, entry.value.stamp)));
    final activePageIds = <int>{...pinnedPages.keys};
    for (final MapEntry(key: id, value: (:stamp, :asked)) in pinnedPages.entries) {
      for (final assetId in _imagesForPage(id, stamp)) {
        if (assetId == 0) continue;
        if (asked.longestSide >= (sizes[assetId]?.longestSide ?? 0)) sizes[assetId] = asked;
      }
    }
    for (final embed in frame.floatingEmbeds) {
      if (embed.state != FloatingState.open || embed.kind != EmbedKind.page) continue;
      activePageIds.add(embed.id);
      final asked = Size(embed.rect[2], embed.rect[3]) * _host.feed.pixelRatio;
      for (final assetId in _imagesForPage(embed.id, embed.textStamp)) {
        if (assetId == 0) continue;
        if (asked.longestSide >= (sizes[assetId]?.longestSide ?? 0)) sizes[assetId] = asked;
      }
    }
    final keepIds = <int>{...activePageIds, ?_wideId};
    _pageImages.removeWhere((id, _) => !keepIds.contains(id));
    _keptPages.removeWhere((id, _) => !keepIds.contains(id));
    _host.images.follow(
        sizes, listed: {
      for (final embed in frame.floatingEmbeds)
        if (embed.kind.windowed) embed.picture,
      if (listOpen)
        for (final item in _host.engine.listEmbeds()) if (item.kind != EmbedKind.text && item.kind != EmbedKind.page && item.kind != EmbedKind.sound && item.kind != EmbedKind.mindMap) item.picture,
    });
    final floating = {for (final embed in frame.floatingEmbeds) embed.id};
    if (_wideId case final id?) {
      final exists = (frame.floatingEmbeds.any((e) => e.id == id && e.state == FloatingState.open && e.kind == EmbedKind.page) ||
              !floating.contains(id) && (_pinnedPageStamps.containsKey(id) || _host.engine.typedPageStamp(id) != null));
      if (!exists) _wideId = null;
    }
    _openedAt.removeWhere((id, _) => floating.contains(id));
    final visibleFrame = _host.feed.visibleFrame ?? frame;
    presses.followSheets(visibleFrame);
    _pinned = [
      for (final embed in visibleFrame.pinned)
        if (!floating.contains(embed.id) && switch (embed.kind) {
          EmbedKind.image || EmbedKind.visual || EmbedKind.text || EmbedKind.page || EmbedKind.sound => true,
          EmbedKind.mindMap => embed.selected || embed.id == openMap(),
          EmbedKind.pdf => _host.engine.pdfEmbed(embed.id) != null,
          EmbedKind.web => _host.engine.webAddress(embed.id) != null,
        })
          embed,
    ];
    _windows.follow(frame.floatingEmbeds,
        columns: {for (final e in frame.pinnedEmbeds) if (e.fullLength) e.id},
        pinned: {for (final e in _pinned) if (e.pdf && !e.fullLength) e.id});
    for (final embed in _pinned) {
      if (!embed.fullLength) continue;
      final rect = embed.pictureRect;
      final visible = rect.intersect(Offset.zero & layout.viewport);
      final reading = _windows.readingOf(embed.id);
      if (!visible.isEmpty) reading?.showColumn(rect, visible, _host.feed.pixelRatio);
    }
    _trackWindows(visibleFrame);
    final zoomed = _zoomLog10 != null && (zoomLog10 - _zoomLog10!).abs() > 1e-9;
    _zoomLog10 = zoomLog10;
    if (zoomed) {
      if (!_lettingGo) {
        final newSelection = selected != null && selected.id != actions.selected;
        _lettingGo = true;
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _lettingGo = false;
          if (_host.mounted()) _letGoOnZoom(newSelection: newSelection);
        });
      }
    } else if (_windows.hasPopups) {
      final left = [
        for (final reading in _windows.popups)
          if (!_closingReadings.contains(reading) && _popupLeftWindow(reading, layout.viewport)) reading,
      ];
      if (left.isNotEmpty) {
        _closingReadings.addAll(left);
        WidgetsBinding.instance.addPostFrameCallback((_) {
          _closingReadings.removeAll(left);
          if (!_host.mounted()) return;
          for (final reading in left) {
            if (_windows.idOf(reading) != null && _popupLeftWindow(reading, _layout.viewport)) {
              reading.marking.closePopups();
            }
          }
        });
      }
    }
    _visuals.area = layout.floatingArea;
    _visuals.phone = actions.phone;
    _visuals.follow(frame.floatingEmbeds, _pinned, layout.viewport);
    _websites.follow(frame.floatingEmbeds, pinned: _pinned);
    _inUse.follow(_pinned);
    actions.showFrame(frame.floatingEmbeds, area: layout.floatingArea, withoutInspector: layout.areaWithoutInspector,
          selected: selected, pinned: _pinned, hasEmbed: frame.selection?.hasEmbed ?? false);
  }

  Widget panel(VoidCallback onOpenMarkdown) => EmbedsList(
    onOpenMarkdown: () {
      closeInspector();
      onOpenMarkdown();
    },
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
      images: _intake.acceptsImageDrops,
      onText: dropText,
      area: blocked || _intake.busy ? Rect.zero : actions.area,
      paletteBounds: paletteBounds,
      onDrop: _intake.drop,
    ),
  );

  Widget _markdownButton(int id) => TextFieldTapRegion(child: PdfHeaderButton(
    Icons.code, 'Show Markdown', () => toggleMarkdown(id),
    key: ValueKey('show-markdown-$id'), width: 44, selected: _host.pictures?.texts.showsMarkdown(id) ?? false,
  ));

  Widget floatingLayer({
    required bool picking,
    required void Function(int id, {required bool cut}) onCopyPage,
    required Rect? Function() paletteBounds,
    required Color paper,
    required int? typing,
    required TypedText? typingPage,
    required VoidCallback onPageDone,
    required VoidCallback onPageFull,
  }) => Positioned.fill(
    key: const ValueKey('floating-layer'),
    child: EmbedMenuScope(menus: _menus, child: FloatingLayer(
      key: actions.layerKey,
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
      markdownButton: _markdownButton,
      showsMarkdown: _host.pictures?.texts.showsMarkdown,
      onConvert: convertTextToPage,
      textDrop: textDrop,
      editText: (id, local) => editText(id, paper: paper, local: local),
      pageOf: _pageOf,
      typingPage: typingPage,
      onPageDone: onPageDone,
      onPageFull: onPageFull,
      editPage: (id, local) => editPage(id, local: local, wide: _wideId == id),
      onInsertPagePicture: (id) => unawaited(insertPagePicture(id)),
      onSavePageMarkdown: onSavePageMarkdown,
      pageImageInfo: _pageImageInfo,
      wideId: _wideId,
      onToggleWide: toggleWide,
      paper: paper,
      typing: typing,
      onMove: actions.move,
      onActions: actions.showActions,
      onFocus: (id) {
        _inUse.release();
        if (actions.floating.any((e) => e.id == id && e.pdf)) _windows.lastTouched = id;
        actions.focus(id);
      },
      onPin: (id, fit) {
        if (_wideId == id) _wideId = null;
        actions.pin(id, fit);
      },
      onFloat: (id) {
        if (_wideId == id) _wideId = null;
        actions.float(id);
      },
      onClone: actions.clone,
      onMinimize: (id) => actions.setFloating(id, FloatingImageState.minimized),
      onCopy: (id, {required cut}) {
        if (!finishTyping(id)) return;
        if (actions.item(id)?.floating == true) {
          actions.copy(id, cut: cut, toSystem: external);
        } else {
          onCopyPage(id, cut: cut);
        }
      },
      onDelete: actions.delete,
      titleOf: _title,
      controls: (child, opacity) => picking ? const SizedBox.shrink() : _host.quiet(child, opacity: opacity),
      paletteBounds: paletteBounds(),
      onLayer: actions.toggleLayerMenu,
      composer: _host.pictures?.composer,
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
      scale: menu.scale,
      focus: actions.layerMenuFocus,
      onDismiss: actions.dismissLayerMenu,
      child: TapRegion(groupId: pinnedEmbedGroup, child: LayerMenu(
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
      )),
    );
  }

  void cancelIntake() => _intake.cancel();

  void dispose() {
    _menus.dispose();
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
