import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/app/pdf_marks.dart';
import '../canvas/app/values.dart';
import '../canvas/render/embed_images.dart' show EmbedKindName, FloatingPicture, ListedPicture, PinnedPicture;
import '../canvas/render/frame_owner.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/text_box.dart';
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
import '../embeds/pdf_import.dart';
import '../embeds/pdf_popup.dart';
import '../embeds/pdf_reading.dart';
import '../embeds/pdf_tools.dart';
import '../embeds/pdf_troubles.dart';
import '../embeds/pdf_windows.dart';
import '../embeds/pinned_embeds.dart';
import '../embeds/pinned_in_use.dart';
import '../embeds/text_background.dart';
import '../embeds/web_tab.dart';
import '../embeds/web_windows.dart';
import '../input.dart';
import '../keyboard_shortcuts.dart';
import '../screens/canvas_controls.dart' show LayerMenu, layerPlace;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, FloatingEmbedOut, FloatingState, FrameOut, LayerStep;
import 'canvas_host.dart';

Map<int, Size> picturesIn(Iterable<EmbedFrame> pinned, Iterable<FloatingEmbedOut> floating, double pixelRatio) {
  final sizes = <int, Size>{};
  void add(int picture, Size size) {
    final asked = size * pixelRatio;
    if (asked.longestSide >= (sizes[picture]?.longestSide ?? 0)) sizes[picture] = asked;
  }

  for (final embed in pinned) {
    if (!embed.text && !embed.damaged) add(embed.picture, embed.pictureRect.size);
  }
  for (final embed in floating) {
    if (embed.state == FloatingState.open && embed.kind == EmbedKind.image && !embed.damaged) {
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
    required this.clearPopovers,
    required this.openList,
    required this.closeInspector,
    required this.startPage,
    required this.canvasHeld,
    required this.onHandle,
    required this.holdOnCanvas,
    required this.canvasIdHex,
    required this.editText,
    required this.pasteText,
    required this.dropText,
    required this.joinText,
  }) {
    _windows;
  }

  final CanvasHost _host;
  final VoidCallback activateSelect;
  final VoidCallback preparePaste;
  final VoidCallback clearPopovers;
  final VoidCallback openList;
  final VoidCallback closeInspector;
  final WebPage Function(String address) startPage;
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
      !_pinned.any((embed) => (embed.kind == EmbedKind.web || embed.kind == EmbedKind.pdf) &&
          embed.card(_host.feed.viewport!).contains(event.localPosition));

  Future<void> paste(Offset? at) =>
      _intake.paste(at != null && actions.area.contains(at)
          ? at
          : (_host.feed.viewport ?? Size.zero).center(Offset.zero));

  Future<void> pasteAt(Offset at) => _intake.paste(at);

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

  void followHistory() {
    _windows.followHistory();
    _websites.followHistory();
  }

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
    final view = reading.viewKey.currentContext?.findRenderObject() as RenderBox?;
    if (view != null && reading.marking.pressesOpenNote(view.globalToLocal(press.position))) return true;
    final id = _windows.pinnedAs(reading);
    if (id == null) return false;
    final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
    final card = _pinned.where((embed) => embed.id == id).firstOrNull?.card(_host.feed.viewport!);
    return card == null || !card.contains(canvas.globalToLocal(press.position));
  }

  Iterable<Widget> pdfPopups() => [
    for (final reading in _windows.popups)
      if (_windows.pinnedAs(reading) case final id when id == null || _pinned.any((embed) => embed.id == id))
        Positioned.fill(key: ObjectKey(reading), child: TapRegion(groupId: pinnedEmbedGroup, child: PdfPopup(
          reading: reading,
          windowRect: () => _host.rectInStack(reading.viewKey.currentContext),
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

  late final _inUse = PinnedInUse(websites: _websites, pdfs: _windows, focusCanvas: _host.focus.requestFocus);

  EmbedFrame? _pageAt(Offset at) {
    if (canvasHeld() || onHandle(at)) return null;
    final top = _pinned.where((embed) => embed.card(_host.feed.viewport!).contains(at)).lastOrNull;
    return top != null && top.pictureRect.contains(at) ? top : null;
  }

  late final presses = PagePresses(pageAt: _pageAt, accepts: accepts, inUse: _inUse);

  Future<void> settleBeforeClose() async {
    _windows.keepNotes();
    _pdfTools.forgetDeleted();
    _inUse.release();
    await renewPictures();
  }

  Future<void> renewPictures() {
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
    final again = last != null && event.kind == last.event.kind && event.timeStamp - last.event.timeStamp < embedDoublePressTime &&
        (event.position - last.event.position).distance < embedDoublePressSlop;
    if (!again) {
      _lastPress = (event: event, at: at, draws: draws);
      return false;
    }
    final embed = _pinned.where((embed) => embed.pictureRect.contains(at)).lastOrNull;
    if (embed == null) return false;
    if (embed.text) {
      if (inks) {
        if (last.draws && !tool.takeBackDot(last.at.dx, last.at.dy) && tool.tool != CanvasTool.shape) return false;
        _host.feed.invalidatePresentation();
      }
      editText(embed.id, at: at);
      return true;
    }
    if (inks || !embed.pdf) return false;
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

  void _resizePinned(EmbedFrame embed, Rect rect, {required double width, required bool commit}) {
    if (embed.text) {
      _resizeText(embed, rect, width: width, commit: commit);
      return;
    }
    if (embed.kind != EmbedKind.image && width != embed.pageWidth && !_inUse.live(embed.id)) _inUse.use(embed);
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
      onCorner: _cornerPressed,
      titleOf: _title,
      textButton: (embed) => _background(embed.id, embed.pageWidth, _host.pictures?.texts.of(embed)?.background?.toARGB32()),
      barInk: _host.pictures?.barInk,
      onHold: _holdPinned,
      onSignal: onSignal,
      onTouchpad: onTouchpad,
    ),
  );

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

  bool windowFillsPhone(FrameOut frame, Size viewport) => viewport.width < 600 && (_inUse.id != null ||
      frame.floatingEmbeds.any((embed) => embed.kind.windowed && embed.state == FloatingState.open));

  static List<FloatingEmbedOut> minimizedIn(FrameOut frame) =>
      frame.floatingEmbeds.where((embed) => embed.state == FloatingState.minimized).toList();

  void follow(FrameOut frame, CanvasChromeLayout layout, {required EmbedFrame? selected, required bool listOpen}) {
    _windows.follow(frame.floatingEmbeds);
    _host.images.follow(
        picturesIn([...frame.pinned, ...?_host.feed.visibleFrame?.pinned], frame.floatingEmbeds, _host.feed.pixelRatio), listed: {
      for (final embed in frame.floatingEmbeds)
        if (embed.kind.windowed || embed.state == FloatingState.minimized && embed.kind == EmbedKind.image) embed.picture,
      if (listOpen)
        for (final item in _host.engine.listEmbeds()) if (item.kind != EmbedKind.text) item.picture,
    });
    final floating = {for (final embed in frame.floatingEmbeds) embed.id};
    _pinned = [
      for (final embed in (_host.feed.visibleFrame ?? frame).pinned)
        if (!floating.contains(embed.id) && switch (embed.kind) {
          EmbedKind.image || EmbedKind.text => true,
          EmbedKind.pdf => _host.engine.pdfEmbed(embed.id) != null,
          EmbedKind.web => _host.engine.webAddress(embed.id) != null,
        })
          embed,
    ];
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
      images: _intake.acceptsImageDrops,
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
    _windows.dispose();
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
