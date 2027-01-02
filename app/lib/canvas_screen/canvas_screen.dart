import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io' show Platform;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart' show getDirectoryPath;
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart' show HardwareKeyboard, LogicalKeyboardKey;

import '../ai/chat_skills.dart';
import '../ai/client.dart';
import '../ai/reference_read.dart';
import '../ai/visual_proposal.dart';
import '../ai/writing.dart';
import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/helper_page.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/adapters/web_pages.dart';
import '../canvas/app/autosave.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/map_registry.dart' show MapRegistry;
import '../canvas/app/map_requests.dart' show MapRect, MapRoom, MapTopicRef, NewMapLayout;
import '../canvas/app/ports.dart';
import '../canvas/app/values.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/flutter_presenter.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/render/renderer_policy.dart';
import '../canvas/render/same_frame.dart';
import '../canvas/render/vello_scheduler.dart';
import '../canvas/render/vello_texture.dart';
import '../canvas_feed.dart';
import '../canvas_folder.dart';
import '../canvas_prefs.dart';
import '../embeds/add_images.dart';
import '../embeds/embed_clipboard.dart';
import '../embeds/embed_surface.dart';
import '../embeds/embed_pill.dart' show PdfMenuActions;
import '../embeds/web_window.dart';
import '../extensions/contract.dart';
import '../extensions/host.dart';
import '../extensions/surface.dart';
import '../export/export_runner.dart';
import '../export/markdown_page.dart';
import '../export/open_export.dart';
import '../export/save_target.dart' show ExportFailReason, showExportInFolder;
import '../ink_layer.dart';
import '../keyboard_shortcuts.dart';
import '../pdf_links.dart';
import '../input.dart';
import '../records.dart';
import '../live_performance.dart';
import '../screens/answer_actions.dart';
import '../screens/answer_render.dart';
import '../screens/assistant_chat.dart';
import '../screens/assistant_panel.dart';
import '../assistant/map_target.dart';
import '../screens/canvas_commands.dart';
import '../screens/performance_overlay.dart';
import '../screens/canvas_controls.dart' show canvasViewSection;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/assistant_pick.dart';
import '../screens/canvas_picker.dart';
import '../screens/canvas_shortcuts.dart';
import '../screens/canvas_toast.dart';
import '../screens/command_bar.dart';
import '../screens/copy_area.dart';
import '../screens/inspector.dart';
import '../screens/desktop_window.dart';
import '../screens/live_announcer.dart';
import '../screens/settings_sheet.dart';
import '../screens/unsaved_leave_dialog.dart';
import '../screens/tool_controls.dart' show CompactPanel, TextInsertKind;
import '../settings.dart';
import '../src/rust/api.dart' show FloatingState, FrameOut, Tool;
import '../storage_access.dart';
import '../theme/app_scale.dart';
import '../theme/brand.dart';
import '../updates/app_updates.dart';
import 'bookmarks.dart';
import 'canvas_host.dart';
import 'canvas_status_bar.dart';
import 'drawing.dart';
import 'embeds.dart';
import 'laser.dart';
import 'mind_maps.dart';
import 'minimap.dart';
import 'navigation.dart';
import 'pages.dart';
import 'pointer_input.dart';
import 'recorder.dart';
import 'selection.dart';
import 'texts.dart';
import 'view_options.dart';

class MapDraftPending implements Exception {}

class CanvasRoutes extends NavigatorObserver with ChangeNotifier {
  @override
  void didChangeTop(Route<dynamic> topRoute, Route<dynamic>? previousTopRoute) => notifyListeners();
}

class CanvasScreen extends StatefulWidget {
  static bool pick(BuildContext context, AssistantPick request) =>
      context.findAncestorStateOfType<_CanvasScreenState>()?._beginPick(request) ?? false;

  static void cancelPick(BuildContext context) => context.findAncestorStateOfType<_CanvasScreenState>()?._endPick();

  const CanvasScreen({
    super.key,
    this.records,
    this.inkLayer = true,
    this.presenter,
    this.engine,
    this.autosave,
    this.toasts,
    this.title = 'Canvas',
    this.canvasIdHex,
    this.canvasPath,
    this.pdfRoot,
    this.settings,
    this.skills,
    this.extensions,
    this.routes,
    this.onBack,
    this.onRename,
    this.onUpdateSettings,
    this.onSaveAi,
    this.onEnqueueSettings,
    this.onPickFolder,
    this.updates,
    this.onOpenPath,
    this.initialHit,
    this.onHit,
    this.pickImageFile,
    this.pageClipboard,
    this.pickMarkdownFileFn = pickMarkdownFile,
    this.pickMarkdownSaveTarget,
    this.pickExportLocation = pickSaveLocation,
    this.startPage = openWebPage,
    this.startVisual = SealedPage.new,
    this.onRegisterQuitFlush,
  });

  final Future<String?> Function()? onPickFolder;
  final AppUpdates? updates;
  final RunRecords? records;
  final bool inkLayer;
  final FramePresenter Function(EmbedImages images)? presenter;

  final CanvasEngine Function(CanvasEngine engine)? engine;
  final Autosave? autosave;
  final CanvasToasts? toasts;
  final String title;
  final String? canvasIdHex;

  final String? canvasPath;
  final String? pdfRoot;
  final DeviceSettings? settings;
  final ChatSkillLibrary? skills;
  final ExtensionHost? extensions;
  final CanvasRoutes? routes;
  final VoidCallback? onBack;
  final VoidCallback? onRename;
  final Future<DeviceSettings> Function(DeviceSettings updated)? onUpdateSettings;
  final Future<DeviceSettings> Function(DeviceSettings updated)? onSaveAi;

  final Future<DeviceSettings> Function(DeviceSettings updated)? onEnqueueSettings;

  final LibraryHit? initialHit;
  final ValueChanged<LibraryHit>? onHit;
  final Future<void> Function(String path)? onOpenPath;
  final Future<String?> Function()? pickImageFile;
  final PageClipboard? pageClipboard;
  final PickMarkdownFile pickMarkdownFileFn;
  final PickMarkdownSaveTarget? pickMarkdownSaveTarget;
  final PickSaveLocation pickExportLocation;
  final WebPage Function(String address) startPage;
  final SealedPage Function(String code) startVisual;
  final ValueChanged<Future<void> Function()?>? onRegisterQuitFlush;

  @visibleForTesting
  static MapRegistry mapsOf(State<CanvasScreen> state) => (state as _CanvasScreenState)._host.maps;

  @override
  State<CanvasScreen> createState() => _CanvasScreenState();
}

class _CanvasScreenState extends State<CanvasScreen> with WidgetsBindingObserver {
  static const _quitSaveTimeout = Duration(seconds: 5);
  final _rust = RustEngine();
  static final _rendererPolicy = RendererPolicy.fromEnvironment();

  late final CanvasHost _host;
  ExtensionSurface? _extensions;

  void _attachExtensions() {
    _extensions?.close();
    final extensions = widget.extensions;
    _extensions = extensions == null || !extensions.supported ? null : ExtensionSurface(
      host: extensions,
      id: widget.canvasIdHex,
      context: () => context,
      refresh: _refreshTools,
      maps: () => _host.maps,
      selection: () => _maps.selection,
      ready: () {
        if (!mounted || _leaving || _covered || _copyArea != null || _host.route?.isCurrent != true ||
            _pointers.held || _host.input.drawing || _rust.gestureActive() || _texts.typing || _maps.busyForPick) {
          return false;
        }
        _drawing.closePopovers();
        return true;
      },
      beforeReview: () {
        if (_embeds.actions.actionsFor != null) _embeds.dismissMenus();
      },
      notice: _host.toasts.show,
    );
  }

  late final CanvasController _controller;
  late final CanvasRecorder _recorder;
  late final _maps = CanvasMindMaps(
    _host,
    askMap: _askMap,
    selected: (id) => _embeds.actions.selected == id,
    releaseEmbed: _releaseMap,
    controls: () => _embeds.openControls,
    selectionHolds: (at) =>
        _selection.onePicture == null && (_selection.onHandle(at) || _selection.box?.contains(at) == true),
  );
  late final _surfaces = EmbedSurfaces([_maps.surface, _texts.surface]);
  late final CanvasFeed _feed;
  late final CanvasPrefs _prefs;
  late final FrameOwner _frames = FrameOwner(
    redraw: () {
      if (mounted) setState(() {});
    },
    everyFrame: () {
      _feed.align(_host.stackKey);
      if (_extensions case final extensions? when extensions.host.watchesMaps && _host.route?.isCurrent == true) {
        if (_feed.visibleFrame case final shown?) {
          extensions.follow({
            for (final embed in shown.pinned)
              embed.id: ?embed.mapRevision,
          });
        }
      }
      _view.remeasure();
      _drawing.remeasure();
      if (_host.ink.enabled) _embeds.followNativeInk();
    },
    penDown: () => _host.input.drawing,
  );
  late final _saves = VelloScheduler<Autosave>(_frames.work, (autosave) => autosave.saveNow(), maxActive: 1);

  late final CanvasBookmarks _bookmarks = CanvasBookmarks(
    _host,
    show: () => _openInspector(InspectorSection.bookmarks),
    close: _closeInspector,
  );
  late final _laser = LaserTrail(onSample: _recorder.recordLaser);
  late final CanvasDrawing _drawing = CanvasDrawing(
    _host,
    inkSelected: () => _selection.hasInk,
    selectedText: () => _texts.activeTextId ?? _selection.onePicture?.id ?? _embeds.actions.focused,
    onBoxColor: (id, color, {required background}) => _texts.recolor(id, color, background: background),
    brushChanging: () => _maps.interrupt(),
    toolChanging: () {
      if (!_maps.finish()) return false;
      _texts.finish(restore: false);
      _pointers.toolChanging();
      _navigation.resetPinchExit();
      return true;
    },
  );
  Future<void> _openAiSettings(AiClient client) {
    if (!_maps.finish()) return Future.value();
    return showSettingsSheet(
      context: context,
      initialSection: SettingsSection.ai,
      extensions: widget.extensions,
      aiClient: client,
      visualWords: _embeds.visualWords,
      initialSettings: _prefs.settings,
      viewportWidth: MediaQuery.sizeOf(context).width,
      updates: widget.updates,
      onPickFolder: widget.onPickFolder ?? () async => null,
      pickImagePath: widget.pickImageFile,
      onSettingsChanged: (next) async {
        if (next.canvasFolder != _settings.canvasFolder) {
          _embeds.settlePdfs();
          await _embeds.savePdfs();
          if (!mounted) return _settings;
          if (_embeds.pdfWindows.unsaved) throw const SettingsSaveException("Your PDF marks aren't saved yet.");
        }
        final write = widget.onSaveAi ?? widget.onEnqueueSettings ?? widget.onUpdateSettings;
        final saved = write == null ? next : await write(next);
        if (mounted) {
          _adoptSettings(saved);
          _frames.changed(FrameReason.tools);
        }
        return saved;
      },
    );
  }

  void _adoptSettings(DeviceSettings settings) {
    _maps.interrupt();
    _prefs.adopt(settings);
    _updatePdfLinks();
  }

  void _updatePdfLinks({bool sameCanvas = true}) {
    if (_pdfLinks.update(_settings.canvasFolder ?? widget.pdfRoot, widget.canvasPath, sameCanvas: sameCanvas)) {
      _embeds.closeSearch();
      _embeds.pdfWindows.libraryChanged(sameCanvas: sameCanvas);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || _host.route?.isCurrent != true) return;
        if (FocusScope.of(context).hasPrimaryFocus) _host.focus.requestFocus();
      });
    }
  }

  late final _pdfLinks = PdfLinks(_settings.canvasFolder ?? widget.pdfRoot, widget.canvasPath);

  late final CanvasEmbeds _embeds = CanvasEmbeds(
    _host,
    surfaces: _surfaces,
    undo: _undo,
    activateSelect: () => _drawing.activate(Tool.select),
    preparePaste: _drawing.prepareSelect,
    clearPopovers: _drawing.clearPopovers,
    openList: () => _openInspector(InspectorSection.embeds),
    closeInspector: _closeInspector,
    startPage: widget.startPage,
    onExcerpt: (excerpt) {
      final panel = _assistant.currentState;
      if (!mounted || panel == null || _covered || _copyArea != null) {
        excerpt?.dispose();
        return;
      }
      unawaited(panel.reviewBrowser(excerpt));
    },
    startVisual: widget.startVisual,
    canvasInput: (event, {draw = false}) {
      final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
      final local = event.transformed(Matrix4.inverted(canvas.getTransformTo(null)));
      if (draw) {
        _pointers.drawFromVisual(local);
      } else if (local is PointerSignalEvent) {
        _pointers.signal(local);
      } else if (local is PointerMoveEvent) {
        if (!_host.input.lockPan && _maps.finish()) {
          _controller.pan(local.localDelta.dx, local.localDelta.dy);
          _frames.changed(FrameReason.view);
        }
      } else {
        _pointers.touchpad(local);
      }
    },
    openAiSettings: _openAiSettings,
    canvasHeld: () => _pointers.held,
    onHandle: (at) => _selection.onHandle(at),
    holdOnCanvas: (event, {required select}) {
      if (event is PointerDownEvent) _texts.finish();
      _pointers.hold(event, select: select);
    },
    canvasIdHex: () => widget.canvasIdHex,
    markdownButton: _texts.markdownButton,
    pdfLinks: _pdfLinks,
    editText: _texts.edit,
    editPage: _texts.editPage,
    reopenPage: _texts.reopenIfTyping,
    pasteText: (at, text) => _texts.paste(at, text),
    dropText: (at, text) => _texts.drop(at, text),
    joinText: (id, text) => _texts.join(id, text),
    pickImageFile: () => widget.pickImageFile,
    activePageId: () => _texts.activePageId,
    insertPageImages: _texts.insertImageRefs,
    onSavePageMarkdown: (id) => unawaited(_savePageMarkdown(id)),
    finishTyping: _texts.finishForWindow,
    onCanvasZoom: ({required clearSelection}) {
      if (_texts.typing) {
        _texts.finish();
        _frames.changed(FrameReason.text);
      }
      if (clearSelection && _selection.hasEmbed) _selection.clear();
    },
  );
  late final CanvasTexts _texts = CanvasTexts(
    _host,
    restoreAfterText: () => _drawing.restoreAfterText(),
    activateSelect: () => _drawing.activate(Tool.select),
    onSignal: (event) => _pointers.signal(event),
    onTouchpad: (event) => _pointers.touchpad(event),
    textColors: () => _drawing.textColors,
    pageClipboard: widget.pageClipboard ?? EmbedClipboard.system,
    isPageMode: () => _drawing.textKind != TextInsertKind.box,
    pagePaperMm: () => switch (_drawing.textKind) {
      TextInsertKind.a4Page => (PageSizePreset.a4.shortMm, PageSizePreset.a4.longMm),
      TextInsertKind.letterPage => (PageSizePreset.letter.shortMm, PageSizePreset.letter.longMm),
      _ => null,
    },
    isWide: (id) => _embeds.wideId == id,
    imageInfo: (id) {
      final info = _rust.imageAssetInfo(id);
      return info == null ? null : (info.$1, info.$2);
    },
    imageOf: (id, side) => _host.images.lookup(id, side, _feed.pixelRatio),
    focusAssistant: _focusAssistant,
  );
  late final CanvasMinimap _minimap = CanvasMinimap(_host);
  late final CanvasNavigation _navigation = CanvasNavigation(
    _host,
    canLeave: () => widget.onBack != null,
    leave: _handleBack,
    panLocked: _pages.resetPull,
  );
  late final CanvasPages _pages = CanvasPages(
    _host,
    title: () => widget.title,
    pickImagePath: () => widget.pickImageFile,
    openPaper: () => _openInspector(InspectorSection.paper),
  );
  late final CanvasPointerInput _pointers = CanvasPointerInput(
    _host,
    activate: _drawing.switchTool,
    selectionBox: () => _selection.box,
    mayPaste: (event) => _embeds.mayPaste(event) && _maps.mayHoldForPaste(event.localPosition),
    canPaste: _embeds.canPaste,
    paste: _embeds.pasteAt,
    spacePans: () => _canvasHasKeys && HardwareKeyboard.instance.isLogicalKeyPressed(LogicalKeyboardKey.space),
    dismissCompact: () {
      final open = _drawing.popoverOpen || _inspector != null;
      _drawing.closePopovers();
      _closeInspector();
      return open;
    },
    pressTaken: _pressTaken,
    pages: _embeds.presses,
    finishPinchExit: _navigation.finishPinchExit,
  );
  late final CanvasSelection _selection = CanvasSelection(
    _host,
    systemClipboard: () => _embeds.external,
    pictureName: () => _embeds.selectedName,
    accepts: (event) => !_pointers.held && !_host.input.drawing && _embeds.accepts(event),
  );
  var _assistant = GlobalKey<AssistantPanelState>();
  final _statusBar = CanvasStatusBar();
  late final CanvasViewOptions _view = CanvasViewOptions(_host, canvasIdHex: () => widget.canvasIdHex);

  InspectorSection? _inspector;
  bool _leaving = false;
  final _content = GlobalKey();
  Completer<int?>? _pickResult;
  Map<WebPage, ui.Image?>? _snapshots;
  bool _prepared = false;

  bool get _picking => _snapshots != null;

  Future<int?> _pick() {
    if (_picking || !_maps.finish()) return Future.value();
    final result = _pickResult = Completer<int?>();
    unawaited(_preparePick());
    return result.future;
  }

  Future<void> _preparePick() async {
    final snapshots = _snapshots = <WebPage, ui.Image?>{
      for (final tab in _embeds.visibleTabs)
        if (tab.page is! HelperPage) tab.page!: null,
    };
    _frames.changed(FrameReason.tools);
    if (snapshots.isNotEmpty) {
      await Future.wait(snapshots.keys.map((page) async {
        try {
          final png = await page.systemPicture();
          if (png == null || _snapshots != snapshots || _prepared) return;
          final image = await decodeImageFromList(png);
          if (_snapshots != snapshots || _prepared) {
            image.dispose();
          } else {
            snapshots[page] = image;
          }
        } catch (_) {
          return;
        }
      })).timeout(const Duration(milliseconds: 1500), onTimeout: () => []);
      if (_snapshots != snapshots) return;
    }
    _prepared = true;
    _frames.changed(FrameReason.tools);
  }

  void _pickFailed() {
    if (!_picking) return;
    _finishPick(null);
    _host.toasts.show("Canvelis couldn't pick a colour here. Try again.");
  }

  void _finishPick(int? color) {
    if (!_picking) return;
    for (final image in _snapshots!.values) {
      image?.dispose();
    }
    _snapshots = null;
    _prepared = false;
    _pickResult!.complete(color);
    _pickResult = null;
    _frames.changed(FrameReason.tools);
  }

  DeviceSettings get _settings => _prefs.settings;

  void _monitor() {
    final options = _settings.performance;
    final current = _feed.performance;
    final show = options.overlay;
    if (current != null && ((!options.collect && !show) || current.collect != options.collect)) {
      current.dispose();
      _feed.performance = null;
    }
    if (options.collect || show) {
      (_feed.performance ??= LivePerformance(options.collect)).show(show);
    }
  }

  DirectVelloTiles? get _direct => switch (_host.pictures?.vello) {
    final DirectVelloTiles direct => direct,
    _ => null,
  };

  void _pointed(PointerEvent event) {
    if (_assistantPick != null) {
      if (event is PointerUpEvent || event is PointerCancelEvent) _embeds.pointSearch(event);
      return;
    }
    _embeds.pointSearch(event);
    if (event is PointerDownEvent) _pointers.otherPointerDown(event);
    _frames.pointed();
  }

  @override
  void initState() {
    super.initState();
    if (widget.initialHit case final hit?) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_reveal(hit));
      });
    }
    _rust.invalidateTiles();
    _controller = CanvasController(widget.engine?.call(_rust) ?? _rust, autosave: widget.autosave);
    _prefs = CanvasPrefs(
      widget.settings ?? const DeviceSettings(),
      highlighting: () => _controller.tool == CanvasTool.highlight,
      writers: () => (enqueue: widget.onEnqueueSettings, update: widget.onUpdateSettings),
    );
    final images = EmbedImages((id) => _rust.imageAssetBytes(id), frames: _frames)..readMindMap = _rust.mindMap;
    final records = widget.records ?? RunRecords.unlessRelease();
    _host = CanvasHost(
      editingSource: (id) => _assistant.currentState?.revoke(id),
      changeVisual: (id, name) {
        final panel = _assistant.currentState;
        if (panel == null || _leaving || _covered || _host.route?.isCurrent != true) return false;
        try {
          return panel.changeVisual(id, name, _reference(id, name));
        } on ReferenceFailure {
          _host.toasts.show('This Visual is no longer available.');
          return false;
        }
      },
      toasts: widget.toasts ?? CanvasToasts(),
      frames: _frames,
      controller: _controller,
      engine: _rust,
      prefs: _prefs,
      images: images,
      presenter: widget.presenter?.call(images) ?? _rendererPolicy.createPresenter(
        frames: _frames,
        embeds: images,
        onRetainedAcks: _rust.acknowledgeRetainedTiles,
      ),
      records: records,
      ink: InkLayer((samples) => records?.nativeSamples(samples)),
      context: () => context,
      mounted: () => mounted,
      settle: _settle,
      spaceChanged: _spaceChanged,
      mapRoom: _mapRoom,
      mapSelection: () => _maps.selection,
      mapBounds: (map, topics) => _maps.boundsOf(map, topics),
      mapChanged: _mapChanged,
      newMapLayout: () => widget.extensions?.newMapLayout ?? NewMapLayout.twoSided,
      writableRevision: () => !mounted || _leaving || _covered || !_placementReady
          ? null
          : _feed.visibleFrame?.assistantRevision,
      closePopovers: () => _drawing.closePopovers(),
    );
    unawaited(_embeds.findSystemClipboard());
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _host.focus.requestFocus();
    });
    for (final shown in [_host.announcer, _host.toasts]) {
      shown.addListener(_refreshTools);
    }
    _host.readSpace();
    _host.input = CanvasInput(
      _CanvasInputSink(
        _controller,
        _host.ink,
        _texts,
        _embeds,
        _selection,
        _maps,
        frames: _frames,
        drawing: _drawing,
        monitor: () => _feed.performance,
        laser: () => _host.pointing ? _laser : null,
        redTrail: () => _host.redTrail && !_host.laserSelected,
        pixelRatio: () => _feed.pixelRatio,
        onZoom: _pages.resetPull,
        onPan: _pages.pan,
      ),
      palmRejection: _settings.palmRejection,
      fingerToPan: _settings.fingerToPan,
      claimsTouch: (sample) => _maps.claims(Offset(sample.x, sample.y)),
      notifyFirstPen: widget.settings != null && !_settings.penPopupShown,
      onFirstPenLift: _drawing.firstPenLifted,
      onPanEnd: _pages.panEnded,
      onPinch: _navigation.trackPinchExit,
      onPanCancel: _pages.resetPull,
    );
    _feed = _host.feed = CanvasFeed(
      frames: _frames,
      controller: _controller,
      input: _host.input,
      records: records,
      memory: images.memory,
      ink: _host.ink,
      presenter: _host.presenter,
      frameOf: _rust.frame,
      onStrokeStart: _view.strokeStarted,
    );
    _recorder = CanvasRecorder(_host, () => widget.canvasPath);
    widget.autosave
      ?..beforeSave = _beforeSave
      ..saveLater = _saveLater;
    _drawing.start();
    if (widget.inkLayer && InkLayer.enabledByDefault) _drawing.wantInkAfterFirstFrame();
    if (records != null) SchedulerBinding.instance.addTimingsCallback(records.timings);
    SchedulerBinding.instance.addTimingsCallback(_feed.inkTimings);
    WidgetsBinding.instance.addObserver(this);
    widget.onRegisterQuitFlush?.call(_flushForQuit);
    _frames.open();
    GestureBinding.instance.pointerRouter.addGlobalRoute(_pointed);
    _openDirect();
    _attachExtensions();
  }

  bool _beforeSave() {
    if (!_surfaces.keep()) return false;
    unawaited(_embeds.savePdfs());
    return true;
  }

  void _saveLater() => _saves.want(const [], save: [widget.autosave!]);

  void _openDirect() {
    final texture = _direct?.texture;
    if (texture == null) return;
    unawaited(texture.open().catchError((Object error, StackTrace stack) {
      FlutterError.reportError(FlutterErrorDetails(exception: error, stack: stack, library: 'vello texture'));
    }));
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _drawing.scaled(AppScale.of(context));
    if (!TickerMode.valuesOf(context).enabled) _maps.interrupt();
    _frames
      ..shown = TickerMode.valuesOf(context).enabled
      ..changed(FrameReason.window);
  }

  @override
  void didUpdateWidget(CanvasScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.routes != oldWidget.routes) {
      oldWidget.routes?.removeListener(_endPick);
      _endPick();
    }
    if (oldWidget.autosave != widget.autosave || oldWidget.canvasIdHex != widget.canvasIdHex ||
        widget.canvasIdHex == null && oldWidget.canvasPath != widget.canvasPath) {
      _endPick();
      _assistant.currentState?.cancelImport();
      _assistant.currentState?.cancelPlacement();
      _assistant = GlobalKey<AssistantPanelState>();
      _maps.replaceDocument();
      _host.closeDocument();
      _attachExtensions();
    } else if (oldWidget.extensions != widget.extensions) {
      _attachExtensions();
    }
    if (oldWidget.autosave != widget.autosave) {
      final old = oldWidget.autosave;
      if (old != null && old.beforeSave == _beforeSave) {
        old.beforeSave = null;
        old.saveLater = null;
      }
      _saves.want(const []);
      _controller.replaceAutosave(widget.autosave);
      widget.autosave
        ?..beforeSave = _beforeSave
        ..saveLater = _saveLater;
    }
    if (oldWidget.canvasPath != widget.canvasPath || oldWidget.autosave != widget.autosave ||
        oldWidget.canvasIdHex != widget.canvasIdHex) {
      _texts.clearCopiedImage();
      _feed.invalidatePresentation(inkRemoved: true);
      _rust.invalidateTiles();
    }
    if (oldWidget.onRegisterQuitFlush != widget.onRegisterQuitFlush) {
      oldWidget.onRegisterQuitFlush?.call(null);
      widget.onRegisterQuitFlush?.call(_flushForQuit);
    }
    if (widget.settings != null && widget.settings != oldWidget.settings) {
      _maps.interrupt();
      _prefs.adopt(widget.settings!);
      _host.input.palmRejection = _settings.palmRejection;
      _host.input.fingerToPan = _settings.fingerToPan;
    }
    _updatePdfLinks(sameCanvas: oldWidget.canvasIdHex == widget.canvasIdHex &&
        (widget.canvasIdHex != null || oldWidget.canvasPath == widget.canvasPath));
    _frames.changed(FrameReason.tools);
  }

  bool _settle() {
    if (!_maps.finish()) return false;
    _pointers.cancelHold();
    _pointers.drain();
    _host.ink.clear();
    _pages.resetPull();
    _frames.changed(FrameReason.ink);
    return _maps.finish();
  }

  void _spaceChanged() {
    _pages.resetPull();
    _bookmarks.reread();
    if (!mounted) return;
    _host.space.revision++;
    _host.readSpace();
    _frames.changed(FrameReason.paper);
  }

  Future<void> _handleBack({VoidCallback? afterSave}) async {
    if (_assistantPick != null) return _endPick();
    if (_assistant.currentState?.cancelDrag() == true) return;
    if (_copyArea != null) return _cancelArea();
    if (_picking) return _finishPick(null);
    final onBack = afterSave ?? widget.onBack;
    if (onBack == null || _leaving) return;
    final document = _maps.document;
    bool current() => mounted && _maps.document == document && !_maps.busyForPick;
    _leaving = true;
    try {
      _pointers.drain();
      if (!await _maps.finishForNavigation() || !current()) return;
      _texts.finish();
      _embeds.settlePdfs();
      _host.ink.clear();
      await _recorder.stop();
      if (!current()) return;
      await _embeds.settleBeforeClose();
      if (!current()) return;
      Future<UnsavedLeaveAction?> ask() async => mounted && current() ? askLeaveUnsaved(context) : null;
      final leave = await _controller.saveBeforeLeaving(
        ask,
        failed: (error, stack, {required retry}) => logFailure(
            retry ? 'Retrying save before leaving canvas failed' : 'Saving before leaving canvas failed',
            error,
            stack),
      );
      if (!current() || !leave || !await _embeds.mayLeavePdfs(ask) || !current()) return;
      _prefs.saveWaitingBrushes();
      onBack();
    } finally {
      _leaving = false;
    }
  }

  void _openInspector(InspectorSection section) {
    if (!_maps.finish()) return;
    _drawing.closePopovers();
    _showSection(section);
  }

  void _showSection(InspectorSection section) {
    _inspector = section;
    _frames.changed(FrameReason.tools);
  }

  void _closeInspector() {
    if (_inspector == null) return;
    _embeds.actions.layerMenu = null;
    _inspector = null;
    _frames.changed(FrameReason.tools);
  }

  Widget _inspectorBody(InspectorSection section, ToolPosition toolPosition) => switch (section) {
    InspectorSection.paper => _pages.paperPanel(cover: false),
    InspectorSection.cover => _pages.paperPanel(cover: true),
    InspectorSection.pages => _pages.pagesPanel(),
    InspectorSection.embeds => _embeds.panel(() => unawaited(_openMarkdown())),
    InspectorSection.bookmarks => _bookmarks.panel(_navigation.home),
    InspectorSection.help => CanvasHelp(settings: _settings),
    InspectorSection.view => canvasViewSection(
      onEmbeds: _embeds.openList,
      toolPosition: toolPosition,
      toolPositionOverride: _view.toolPositionOverride,
      minimapPosition: _settings.minimapVisible ? _settings.minimapCorner : MinimapPosition.off,
      zoomGaugePosition: _view.gaugePosition(toolPosition),
      layout: _settings.layout,
      statusBar: _statusBar.supported ? (
        hidden: _statusBar.enabled,
        toggle: (bool value) {
          _statusBar.setEnabled(value);
          _frames.changed(FrameReason.tools);
        },
      ) : null,
      lockZoom: _navigation.lockZoom,
      lockPan: _navigation.lockPan,
      embedsOverTools: _settings.embedsOverTools,
      onEmbedsOverToolsChanged: _drawing.setEmbedsOverTools,
      onMinimapPositionChanged: _minimap.setPosition,
      onZoomGaugePositionChanged: _view.setGaugePosition,
      onLayoutChanged: (value) {
        _view.setLayout(value);
        _closeInspector();
      },
      onLockZoomChanged: _navigation.setLockZoom,
      onLockPanChanged: _navigation.setLockPan,
      onSelectToolPosition: _view.setToolPosition,
      onExport: _openExport,
      onExportRecords: _host.records == null ? null : () async {
        try {
          await _host.records!.export();
        } catch (error, stack) {
          developer.log('Record export failed', error: error, stackTrace: stack);
        }
      },
    ),
  };

  Future<void> _openMarkdown() async {
    _texts.finish();
    if (_texts.typing) return;
    final PickedMarkdownFile? picked;
    try {
      picked = await widget.pickMarkdownFileFn();
    } catch (_) {
      if (mounted) _host.toasts.show("Canvelis couldn't open that Markdown file.");
      return;
    }
    if (picked == null || !mounted) return;
    final imported = await importMarkdownPage(
      filePath: picked.path,
      fileName: picked.name,
      bytes: picked.bytes,
    );
    if (!mounted) return;
    if (imported.error case final message?) {
      _host.toasts.show(message);
      return;
    }
    final id = _texts.addImportedPage(name: imported.name, text: imported.text, images: imported.images);
    if (id == null) return;
    final warning = unreadablePicturesMessage(imported.unreadablePictures);
    if (warning != null) _host.toasts.show(warning);
  }

  Future<void> _savePageMarkdown(int id) async {
    _texts.finish();
    if (_texts.typing) return;
    final page = _rust.typedPage(id);
    if (page == null || !mounted) return;
    final itemName = _rust.listEmbeds().where((item) => item.id == id).firstOrNull?.name ?? 'Page';
    final name = itemName.trim().isEmpty ? 'Page' : itemName.trim();
    final owned = page.images.toSet();
    Uint8List? readOwned(int asset) => owned.contains(asset) ? _rust.imageAssetBytes(asset) : null;
    final hasPictures = pageHasExportableImages(page.text, readAsset: readOwned);
    final current = hasPictures ? _rust.captureImageScope() : null;
    final suggested = '${stripMarkdownExtension(name)}.md';
    final MarkdownSaveTarget? target;
    try {
      target = await (widget.pickMarkdownSaveTarget?.call(
            suggested,
            hasPictures: hasPictures,
            initialDirectory: _prefs.settings.exportDirectory,
          ) ??
          pickMarkdownSaveLocation(
            suggested,
            hasPictures: hasPictures,
            initialDirectory: _prefs.settings.exportDirectory,
            pickFolder: () async {
              if (widget.onPickFolder case final pick?) return pick();
              if (!mounted) return null;
              await requestStorageAccess(context);
              return getDirectoryPath();
            },
          ));
    } catch (_) {
      if (mounted) _host.toasts.show("Canvelis couldn't open the save dialog.");
      return;
    }
    if (target == null || !mounted) return;
    if (current != null && !current()) {
      _host.toasts.show('$suggested was not saved. Reopen the page and try again.');
      return;
    }
    final result = await saveMarkdownPage(
      pageName: name,
      readAsset: readOwned,
      text: page.text,
      target: target,
      openCanvasPath: widget.canvasPath,
    );
    if (!mounted || result.cancelled) return;
    if (result.fail case final reason?) {
      final why = switch (reason) {
        ExportFailReason.noSpace => ' There is not enough space.',
        ExportFailReason.noPermission => ' You do not have permission to save there.',
        ExportFailReason.placeGone => ' The place you picked is no longer there.',
        ExportFailReason.tooLarge => ' The file is too large.',
        ExportFailReason.isOpenCanvas => ' Choose a different file name.',
        ExportFailReason.other => '',
      };
      _host.toasts.show('$suggested was not saved.$why');
      return;
    }
    final saved = result.saved!;
    final desktop = !kIsWeb && (Platform.isLinux || Platform.isWindows || Platform.isMacOS);
    _host.toasts.show(
      'Saved ${saved.fileName}.',
      actionLabel: desktop ? 'Show in folder' : null,
      onAction: desktop ? () => unawaited(showExportInFolder(saved.path)) : null,
    );
  }

  final _contentContacts = <int>{};
  bool _routeCurrent = false;
  (AssistantPick, Key)? _assistantPick;
  bool get _covered => _picking || _assistantPick != null;

  bool get _busyForPlacement => _contentContacts.isNotEmpty || _picking || _copyArea != null || _pointers.held || _host.input.drawing ||
      _feed.drawingReleasePending || _host.pointing || _rust.gestureActive() || _texts.typing || _maps.busyForPick ||
      _drawing.popoverOpen || _inspector != null || _recorder.recording || _embeds.busyForPick ||
      _feed.lastFrame?.selection != null;

  bool get _pickReady => !_host.ink.enabled && _placementReady;

  bool get _placementReady {
    if (_host.route?.isCurrent != true || _busyForPlacement) return false;
    final shown = _feed.visibleFrame;
    final current = _feed.lastFrame;
    if (shown == null || current == null) return false;
    if (_host.presenter case final ScreenFramePresenter screen) {
      if (!identical(screen.screenFrame, shown)) return false;
    }
    return identical(shown, current) || sameFrame(shown, current);
  }

  void _releaseMap(int id) {
    if (_embeds.actions.selected != id) return;
    _embeds.actions.hideActions(id);
    _controller.clearSelection();
  }

  void _askMap([int id = 0, int? topic]) {
    final owner = _assistant;
    final panel = owner.currentState;
    final revision = _feed.visibleFrame?.assistantRevision;
    if (panel == null || revision == null || _leaving || _covered) return;
    final map = id == 0 ? null : _rust.mindMap(id, revision);
    final root = topic ?? map?.root ?? 0;
    if (id != 0 && map == null || _maps.busyForPick) {
      _host.toasts.show('Finish editing the map and try again.');
      return;
    }
    _drawing.clearPopovers();
    if (id != 0) _releaseMap(id);
    String title(int topicId) {
      final heading = map?.topics.where((item) => item.id == topicId).firstOrNull?.heading;
      return heading != null && heading.isNotEmpty ? heading : '#$topicId';
    }
    final label = map == null
        ? 'New mind map'
        : root == map.root
        ? 'Map · ${title(root)} #$id'
        : 'Branch · ${title(root)} · ${title(map.root)} #$id/$root';
    final target = MapTarget(
      _host.maps,
      () => _canAskMap(owner),
      branch: id == 0 ? null : (map: id, topic: root),
      mapTitle: () {
        final shown = _feed.visibleFrame?.assistantRevision;
        if (shown == null) return null;
        final current = _rust.mindMap(id, shown);
        if (current == null) return null;
        final name = current.topics.where((item) => item.id == current.root).firstOrNull?.heading;
        return name != null && name.isNotEmpty ? name : '#${current.root}';
      },
      label: label,
    );
    if (id != 0 && target.headings == null) {
      _host.toasts.show('Select a smaller branch and try again.');
      return;
    }
    panel.askMap(target);
  }

  MapTarget _assistantMap() {
    final owner = _assistant;
    return MapTarget(_host.maps, () => _canAskMap(owner));
  }

  bool _canAskMap(GlobalKey<AssistantPanelState> owner) =>
      mounted && !_leaving && !_covered && owner == _assistant && !_maps.busyForPick &&
      TickerMode.valuesOf(context).enabled && _host.route?.isCurrent == true;

  List<Rect> _panels() => [
    ?_host.rectInStack(_extensions?.panelContext),
    ?_host.rectInStack(_assistant.currentState?.frameContext),
    ?_drawing.paletteBounds(),
    ?_assistant.currentState?.widget.minimap,
  ];

  MapRoom _mapRoom() {
    MapRect sides(Rect rect) => (rect.left, rect.top, rect.width, rect.height);
    final actions = _embeds.actions;
    final windows = [
      for (final embed in actions.floating)
        if (embed.state == FloatingState.open) ?actions.shownFit(embed.id)?.rect,
    ];
    return (area: sides(actions.area), panels: [for (final panel in [..._panels(), ...windows]) sides(panel)]);
  }

  void _mapChanged(MapTopicRef topic) {
    _frames.changed(FrameReason.image);
    _maps.show(topic);
  }

  Future<void> _addAnswer(AnswerTarget target, String source, bool Function() visible) async {
    final owner = _assistant;
    final revision = _feed.visibleFrame?.assistantRevision;
    bool current() => mounted && !_leaving && owner == _assistant && visible() && TickerMode.valuesOf(context).enabled &&
        _assistantPick == null && _placementReady && _feed.visibleFrame?.assistantRevision == revision;
    if (revision == null || !current()) {
      _host.toasts.show('Finish the current canvas action first.');
      return;
    }
    if (source.trim().isEmpty) {
      _host.toasts.show('The answer is empty.');
      return;
    }
    switch (target) {
      case AnswerTarget.source:
      case AnswerTarget.page:
        _texts.addAnswer(revision, source, page: target == AnswerTarget.page, avoid: _panels());
        return;
      case AnswerTarget.image:
        if (!await AddImages.addRendered(() async => (await renderAnswer(source))?.bytes, current)) {
          if (mounted && owner == _assistant && visible()) _host.toasts.show('Could not add the rendered image.');
          return;
        }
        if (!mounted || owner != _assistant) return;
      case AnswerTarget.map:
        if (_rust.addPopulatedMindMap(revision, answerHeadings(source)) == null) {
          _host.toasts.show('Could not add this mind map here.');
          return;
        }
      case AnswerTarget.visual:
        final area = _embeds.actions.area;
        if (!area.isFinite || area.isEmpty) {
          _host.toasts.show('Move the canvas into view first.');
          return;
        }
        final rect = Rect.fromCenter(center: area.center, width: area.width.clamp(0.0, 440.0).toDouble(),
            height: area.height.clamp(0.0, 360.0).toDouble());
        if (_rust.addAnswerVisual(revision, answerVisual(source), (rect.left, rect.top, rect.width, rect.height)) == null) {
          _host.toasts.show('Could not add the Visual here.');
          return;
        }
    }
    _controller.edited();
    _frames.changed(FrameReason.image);
  }

  void _focusAssistant(WritingTarget target) {
    _assistant.currentState?.startWriting(target);
  }

  NamedReference _captureReference(int id, String name) {
    if (!mounted || _assistantPick == null || !_pickReady) throw ReferenceFailure.stale;
    return _reference(id, name);
  }

  NamedReference _reference(int id, String name) {
    final owner = _assistant;
    final revision = _rust.sourceRevision(id);
    if (revision == null) throw ReferenceFailure.stale;
    return NamedReference.capture(
      _rust,
      id,
      name,
      current: () =>
          mounted &&
          identical(owner, _assistant) &&
          _texts.activeTextId != id &&
          !_embeds.editingSource(id) &&
          _rust.sourceRevision(id) == revision,
    );
  }

  bool _visualReady(int id) {
    if (!mounted || _leaving || _covered || !TickerMode.valuesOf(context).enabled || !_placementReady) return false;
    final viewport = _feed.viewport;
    return viewport != null && _embeds.pickCards()?.any((card) =>
        card.id == id && !card.damaged && card.rect.overlaps(Offset.zero & viewport)) == true;
  }

  VisualEditRequest? _authorizeEdit(int id, String name) {
    if (!mounted || !Platform.isLinux) return null;
    final owner = _assistant;
    final visual = _rust.visual(id);
    final revision = _rust.sourceRevision(id);
    if (visual == null || revision == null || visual.$1.isEmpty) return null;
    bool current() =>
        mounted &&
        identical(owner, _assistant) &&
        _texts.activeTextId != id &&
        !_embeds.editingSource(id) &&
        _rust.sourceRevision(id) == revision &&
        _rust.visual(id) == visual;
    if (!current()) return null;
    try {
      final capture = NamedReference.capture(_rust, id, name, current: current);
      final references = ReferenceRequest([capture], active: () => mounted && identical(owner, _assistant));
      final transaction = VisualTransaction(
        id: references.manifest.single['id']!,
        name: name,
        source: visual.$1,
        read: references.invoke,
        current: () => references.valid && current(),
      );
      return VisualEditRequest(
        id: id,
        name: name,
        transaction: transaction,
        ready: () => _visualReady(id),
        validate: _checkVisualEdit,
        apply: (proposal) => _applyVisualEdit(id, visual, transaction, proposal),
        release: () {
          capture.revoke();
          references.cancel();
        },
      );
    } on ReferenceFailure {
      return null;
    }
  }

  Future<bool> _checkVisualEdit(String code) async {
    if (code.isEmpty) return false;
    final page = _embeds.startVisual(code);
    final loaded = Completer<bool>();
    void finish(bool valid) {
      if (!loaded.isCompleted) loaded.complete(valid);
    }
    void check() {
      if (page.error != null || page.trouble != null) finish(false);
    }
    page.measured = (_, _) => finish(true);
    page.addListener(check);
    try {
      page.resize(360, 480, 1);
      final measured = await loaded.future.timeout(const Duration(seconds: 4), onTimeout: () => false);
      return measured && page.error == null && page.trouble == null;
    } finally {
      page.measured = null;
      page.removeListener(check);
      page.dispose();
    }
  }

  Future<bool> _applyVisualEdit(
    int id,
    (String, int, int) visual,
    VisualTransaction transaction,
    VisualProposal proposal,
  ) async {
    if (!_visualReady(id) || _rust.visual(id) != visual || _embeds.editingSource(id) || _texts.activeTextId == id) {
      return false;
    }
    final String code;
    try {
      code = transaction.confirm(proposal);
    } catch (_) {
      return false;
    }
    if (!_rust.saveVisual(id, code, first: false)) return false;
    _controller.edited();
    _embeds.runApprovedVisual(id, code);
    return true;
  }

  bool _beginPick(AssistantPick request) {
    if (_assistantPick != null || !_pickReady || !_maps.finish()) return false;
    _assistantPick = (request, UniqueKey());
    widget.routes?.addListener(_endPick);
    _frames.changed(FrameReason.tools);
    return true;
  }

  void _endPick() {
    final request = _assistantPick;
    if (request == null) return;
    widget.routes?.removeListener(_endPick);
    _assistantPick = null;
    _frames.changed(FrameReason.tools);
    request.$1.done();
  }

  Object? _copyArea;

  void _startArea() {
    if (_assistantPick != null) return;
    if (_picking || _copyArea != null || _pointers.held || _rust.gestureActive() || !_surfaces.finish()) return;
    _drawing.closePopovers();
    _copyArea = Object();
    _frames.changed(FrameReason.tools);
  }

  void _cancelArea() {
    if (_copyArea == null) return;
    _copyArea = null;
    _frames.changed(FrameReason.tools);
  }

  Future<void> _copyPicture(Rect area) async {
    final request = _copyArea;
    bool active() => mounted && request != null && identical(request, _copyArea);
    if (!active()) return;
    var message = 'Some content in this area is unavailable.';
    try {
      final viewport = _feed.viewport!;
      final snapshot = _rust.exportSnapshot(viewport.width, viewport.height);
      final pictures = await _embeds.areaPictures(_feed.lastFrame!, area);
      if (!active()) return;
      final png = await areaPng(snapshot, area, _settings.highlighterOverlap, _embeds.pdfWindows.exportPictures, pictures);
      if (png.length > EmbedClipboard.maxImageBytes) throw AreaTooLarge();
      message = 'Could not put the picture on the clipboard.';
      if (!_embeds.external) throw StateError('Clipboard unavailable');
      await EmbedClipboard.system.copyPng(png, active);
      message = 'Area copied';
    } on AreaTooLarge {
      message = 'Area too large. Select a smaller area.';
    } catch (error, stack) {
      logFailure('Copying an area failed', error, stack);
    }
    if (!active()) return;
    _cancelArea();
    _host.toasts.show(message);
  }

  Future<void> _openExport() async {
    _texts.finish();
    if (_texts.typing) return;
    unawaited(_embeds.savePdfs());
    await _embeds.renewPictures();
    if (!mounted) return;
    final frame = _feed.lastFrame;
    final viewport = _feed.viewport;
    if (frame == null || viewport == null) return;
    openCanvasExport(context,
        engine: _rust,
        presenter: _host.presenter,
        frame: frame,
        viewport: viewport,
        pages: _host.space.pages,
        prefs: _prefs,
        title: widget.title,
        canvasPath: widget.canvasPath,
        drawPdf: _embeds.pdfWindows.exportPictures,
        pickLocation: widget.pickExportLocation,
        onToast: _host.toasts.show,
        onPrefsChanged: () => _frames.changed(FrameReason.tools));
  }

  Future<void> _reveal(LibraryHit hit) async {
    if (hit.canvasId != widget.canvasIdHex) return;
    if (hit.kind == SearchKind.bookmark) {
      final index = await hit.resolveBookmark(unsaved: hit.revision == 'active' || (widget.autosave?.dirty ?? false));
      if (mounted && index != null) _bookmarks.jump(index);
      return;
    }
    if (hit.id == null) return;
    final item = _rust.listEmbeds().where((e) => e.id == hit.id).firstOrNull;
    if (item == null) return;
    if (hit.kind.itemName) {
      _embeds.actions.goTo(item);
      return;
    }
    if (hit.pdf case final page?) {
      if (!await hit.currentPdf() || !mounted) return;
      _embeds.actions.goTo(item);
      await _frames.drawn;
      if (mounted) await _embeds.showPassage(item.id, page.path, page.page, hit.source.substring(hit.start, hit.end));
      return;
    }
    if (hit.kind == SearchKind.text && await hit.currentText() && mounted && _rust.textEmbed(item.id)?.text == hit.source) {
      _embeds.actions.goTo(item);
      await _frames.drawn;
      if (mounted) _texts.edit(item.id, selection: TextSelection(baseOffset: hit.start, extentOffset: hit.end));
    }
    if (hit.kind == SearchKind.page && await hit.currentText() && mounted && _rust.typedPage(item.id)?.text == hit.source) {
      _embeds.actions.goTo(item);
      await _frames.drawn;
      if (mounted) {
        _texts.editPage(
          item.id,
          wide: _embeds.wideId == item.id,
          selection: TextSelection(baseOffset: hit.start, extentOffset: hit.end),
        );
      }
    }
  }

  Future<void> _changeSearchFilters(Set<String> excluded) async {
    final next = _settings.copyWith(excludedSearchKinds: excluded);
    final write = widget.onEnqueueSettings ?? widget.onUpdateSettings;
    final saved = write == null ? next : await write(next);
    if (mounted) _adoptSettings(saved);
  }

  void _searchCanvas() {
    if (!_maps.finish()) return;
    _embeds.closeSearch();
    _texts.finish();
    _drawing.closePopovers();
    final library = LibrarySearch(_pdfLinks.root ?? '', activeLinks: _pdfLinks);
    unawaited(showCommandBar(
      context: context,
      canvasOnly: true,
      area: _embeds.canvasSearchArea,
      searchPdf: _embeds.searchPdf,
      items: const [],
      excluded: _settings.excludedSearchKinds,
      change: _changeSearchFilters,
      search: (query, kinds, wanted) => library.query(
        query, canvasOnly: true, include: kinds, wanted: wanted,
        activePath: widget.canvasPath, activeId: widget.canvasIdHex,
      ),
      open: (hit) => unawaited(_reveal(hit)),
    ));
  }

  void _openCommandBar() {
    final extra = _extensions?.actions() ?? const <ExtensionAction>[];
    if (extra.isNotEmpty && !_maps.busyForPick && _maps.selection != null) {
      if (!_texts.surface.finish()) return;
    } else if (!_surfaces.finish()) {
      return;
    }
    _drawing.closePopovers();
    final pages = _host.space.pages;
    final folder = _settings.canvasFolder;
    final open = widget.onHit;
    final library = folder == null ? null : LibrarySearch(folder, activeLinks: _pdfLinks);
    unawaited(showCommandBar(
      context: context,
      items: [
        for (final action in extra)
          CommandItem(kind: CommandKind.command, label: action.label, keywords: [action.id], run: action.run),
        ...canvasCommands(
          bookmarks: folder == null || open == null ? _rust.bookmarks() : const [],
          pages: pages,
          images: _embeds.actions.commands(),
          on: CanvasCommandActions(
            jumpBookmark: _bookmarks.jump,
            paper: _pages.setPattern,
            embeds: _embeds.openList,
            addImage: _embeds.add,
            fitAll: _navigation.fitAll,
            fitPage: _navigation.fitPage,
            fitWidth: _navigation.fitWidth,
            addPage: _pages.append,
            previousView: _navigation.viewBack,
            home: _navigation.home,
            addBookmark: () => _bookmarks.add(announce: true),
            toggleMinimap: _host.compact ? _drawing.toggleMap : _minimap.toggle,
            toggleLockZoom: () => _navigation.setLockZoom(!_navigation.lockZoom),
            toggleLockPan: () => _navigation.setLockPan(!_navigation.lockPan),
            settings: () => _openInspector(InspectorSection.paper),
          ),
        ),
      ],
      excluded: _settings.excludedSearchKinds,
      change: folder == null ? null : _changeSearchFilters,
      search: library == null || open == null ? null : (query, kinds, wanted) => library.query(
        query, include: kinds, wanted: wanted, activePath: widget.canvasPath, activeId: widget.canvasIdHex),
      open: open == null ? null : (hit) {
        if (hit.entry.path == widget.canvasPath) {
          unawaited(_reveal(hit));
        } else if (hit.entry.isFolder) {
          unawaited(_handleBack(afterSave: () => open(hit)));
        } else {
          _prefs.saveWaitingBrushes();
          unawaited(_recorder.stop().then((_) => open(hit)));
        }
      },
    ));
  }

  bool _changeAssistantPin(AssistantPinAction action, BigInt revision, Rect shown, double width) {
    if (_leaving || _pointers.held || _host.input.drawing || _rust.gestureActive() ||
        _feed.visibleFrame?.assistantRevision != revision || _feed.lastFrame?.assistantRevision != revision) {
      return false;
    }
    if (action == AssistantPinAction.reveal && _maps.busyForPick) return false;
    final rect = (shown.left, shown.top, shown.width, shown.height);
    final changed = switch (action) {
      AssistantPinAction.pin => _controller.setAssistantPin(revision, rect, width),
      AssistantPinAction.move => _controller.moveAssistantPin(revision, rect, width),
      AssistantPinAction.resize => _controller.resizeAssistantPin(revision, rect, width),
      AssistantPinAction.clear => _controller.clearAssistantPin(revision),
      AssistantPinAction.reveal => _controller.revealAssistantPin(revision),
    };
    if (changed) _frames.changed(FrameReason.view);
    return changed;
  }

  void _undo() {
    if (!_maps.finish()) return;
    if (_texts.typing) return _texts.undo();
    _afterHistory(_controller.undo());
  }

  void _redo() {
    if (!_maps.finish()) return;
    if (_texts.typing) return _texts.redo();
    _afterHistory(_controller.redo());
  }

  void _afterHistory(bool stepped) {
    if (!stepped) return;
    _embeds.followHistory();
    _feed.invalidatePresentation(inkRemoved: true);
    _pages.resetPull();
    _host.space.revision++;
    _bookmarks.reread();
    _frames.changed(FrameReason.history);
    _drawing.closePopovers();
  }

  bool get _canvasHasKeys => _host.focus.hasPrimaryFocus || _maps.holdsKeys;

  bool _pressTaken(PointerDownEvent event) {
    if (_selection.pulling) return true;
    _embeds.unfocus();
    if (!_pointers.held && _maps.secondaryDown(event)) return true;
    if (_embeds.accepts(event) && _texts.pressTaken(event)) {
      _embeds.pressTaken(event, event.localPosition, alone: !_pointers.held, draws: false);
      return true;
    }
    if (_embeds.pressTaken(event, event.localPosition, alone: !_pointers.held)) return true;
    final settingsOpen = switch (_inspector) {
      InspectorSection.view || InspectorSection.paper || InspectorSection.cover || InspectorSection.help => true,
      _ => false,
    };
    if (_host.compact && _inspector != null) {
      _closeInspector();
      return false;
    }
    if (!settingsOpen || event.buttons & kPrimaryButton == 0) return false;
    _closeInspector();
    return true;
  }

  Future<void> _paste() async {
    if (_assistantPick != null) return;
    if (_maps.active) return _maps.paste();
    if (_texts.activePageId != null && await _texts.pasteCopiedImages()) return;
    if (mounted) await _embeds.paste(_pointers.hover);
  }

  Map<ShortcutActivator, VoidCallback> get _shortcuts => canvasShortcuts(
    _settings.shortcutOverrides,
    eraser: _settings.eraserMode.tool,
    on: CanvasKeyActions(
      performance: () {
        final options = _settings.performance;
        final next = options.copyWith(overlay: !options.overlay);
        unawaited(_prefs.keep(_settings.copyWith(performance: next)));
        _frames.changed(FrameReason.tools);
      },
      delete: () {
        if (!_embeds.delete()) _selection.delete();
      },
      closeOrClear: _closeOrClear,
      searchPdf: () {
        if (!_embeds.searchPdf()) _searchCanvas();
      },
      previousView: _navigation.viewBack,
      fitAll: _navigation.fitAll,
      stepPage: _navigation.stepPage,
      undo: _undo,
      redo: _redo,
      tool: _drawing.shortcut,
      commandBar: _openCommandBar,
      copy: () {
        if (!_embeds.copy(cut: false)) _selection.copy();
      },
      cut: () {
        if (!_embeds.copy(cut: true)) _selection.cut();
      },
      duplicate: () {
        if (!_embeds.clone()) _selection.duplicate();
      },
      paste: _paste,
      layer: _embeds.reorder,
      nudge: (step) {
        if (!_embeds.step(move: step)) _selection.nudge(step);
      },
      resize: (step) {
        if (!_embeds.step(resize: step)) _selection.resize(step);
      },
    ),
  );

  void _closeOrClear() {
    if (_assistant.currentState?.cancelDrag() == true) return;
    if (_embeds.actions.cancelWindowDrag()) return;
    if (_embeds.closeSearch()) return;
    if (_pointers.dropShape()) return;
    if (_embeds.dismissMenus()) return;
    if (_extensions?.dismiss() == true) return;
    if (_drawing.popoverOpen) {
      _drawing.closePopovers();
      if (_host.compact) _drawing.toolsFocus.requestFocus();
    } else if (_selection.hasEmbed) {
      _selection.clear();
    } else if (_inspector != null) {
      _closeInspector();
    } else if (!_minimap.collapse()) {
      _selection.clear();
    }
  }

  @override
  void didChangeMetrics() {
    _endPick();
    _cancelArea();
    _finishPick(null);
    _frames.changed(FrameReason.window);
  }

  @override
  void didChangeViewFocus(ui.ViewFocusEvent event) {
    if (event.viewId == View.of(context).viewId && event.state == ui.ViewFocusState.unfocused) {
      if (_host.pointing) _pointers.drain();
      _recorder.background(inactive: true);
      _assistant.currentState?.cancelDrag();
      _embeds.actions.cancelWindowDrag();
      _endPick();
      _cancelArea();
      _finishPick(null);
    }
  }

  @override
  void didHaveMemoryPressure() {
    final hidden = !SchedulerBinding.instance.framesEnabled;
    _feed.memory.relieve(hidden: hidden);
    if (hidden) {
      _host.pictures?.relieve();
      _feed.invalidatePresentation();
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    final away = state != AppLifecycleState.resumed;
    if (!away) {
      _maps.pause(false);
      _statusBar.resume();
    }
    if (SchedulerBinding.instance.framesEnabled && _feed.memory.hidden) {
      _feed.memory.resume();
      _frames.changed(FrameReason.window);
    }
    if (away) _feed.performance?.flush();
    _feed.pause(away: away);
    if (away) {
      _assistant.currentState?.cancelDrag();
      _embeds.actions.cancelWindowDrag();
      _endPick();
      _cancelArea();
      _finishPick(null);
      _pointers.drain();
      if (!_maps.finish()) _controller.typed();
      _maps.pause(true);
      _recorder.background(inactive: state == AppLifecycleState.inactive);
      if (state != AppLifecycleState.inactive) _texts.finish();
      _embeds.settlePdfs();
      unawaited(_embeds.savePdfs());
      if (state == AppLifecycleState.hidden || state == AppLifecycleState.paused) {
        unawaited(_embeds.restVisual().then((_) => _controller.flush()));
      } else {
        unawaited(_controller.flush());
      }
      _frames.changed(FrameReason.window);
    }
  }

  Future<void> _flushForQuit() async {
    _pointers.drain();
    final document = _maps.document;
    bool current() => mounted && _maps.document == document && !_maps.busyForPick;
    if (!await _maps.finishForNavigation() || !current()) throw MapDraftPending();
    _texts.finish();
    _embeds.settlePdfs();
    try {
      await _recorder.stop();
      if (!current()) throw MapDraftPending();
      await _embeds.settleBeforeClose();
      if (!current()) throw MapDraftPending();
      await Future.wait([_controller.flush(), _embeds.savePdfs()]).timeout(_quitSaveTimeout);
    } on MapDraftPending {
      rethrow;
    } catch (error, stack) {
      logFailure('Saving the canvas on quit failed; closing anyway', error, stack);
    }
    if (!kIsWeb && Platform.isLinux) _prefs.saveWaitingBrushes();
    await failuresWritten();
    if (!current()) throw MapDraftPending();
  }

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    if (widget.onRegisterQuitFlush != null) return ui.AppExitResponse.exit;
    try {
      await _flushForQuit();
    } on MapDraftPending {
      return ui.AppExitResponse.cancel;
    }
    return ui.AppExitResponse.exit;
  }

  void _refreshTools() => _frames.changed(FrameReason.tools);

  @override
  void dispose() {
    _extensions?.close();
    _finishPick(null);
    widget.onRegisterQuitFlush?.call(null);
    if (widget.autosave case final autosave? when autosave.beforeSave == _beforeSave) {
      autosave
        ..beforeSave = null
        ..saveLater = null;
    }
    _recorder.dispose();
    _saves.close();
    _frames.close();
    _pointers.cancelHold();
    _embeds.cancelIntake();
    _maps.pause(true);
    _pointers.drain();
    _pointers.dispose();
    _surfaces.dispose();
    _host.toasts.removeListener(_refreshTools);
    if (widget.toasts == null) _host.toasts.dispose();
    _host.dispose();
    _embeds.dispose();
    _drawing.dispose();
    _statusBar.dispose();
    _view.dispose();
    _prefs.dispose();
    WidgetsBinding.instance.removeObserver(this);
    if (_host.records case final records?) SchedulerBinding.instance.removeTimingsCallback(records.timings);
    SchedulerBinding.instance.removeTimingsCallback(_feed.inkTimings);
    _host.ink
      ..clear()
      ..followCompactControls(const [])
      ..followPdfPages(const [])
      ..followPalette(null)
      ..dispose();
    GestureBinding.instance.pointerRouter.removeGlobalRoute(_pointed);
    _laser.dispose();
    LibrarySearch.endDrawing();
    unawaited(_controller.flush());
    _host.presenter.dispose();
    _host.images.dispose();
    _feed.dispose();
    _pages.dispose();
    widget.routes?.removeListener(_endPick);
    _assistantPick = null;
    super.dispose();
  }

  int _paperColor(FrameOut frame) => (frame.infinitePaper ??
      frame.pages.where((page) => page.pageNumber == frame.activePageIndex + 1).firstOrNull?.paper)?.paperColor ?? 0xFFFFFFFF;

  @override
  Widget build(BuildContext context) {
    _monitor();
    _pointers.restoreQuickSelectTool();
    final keyboardShown = MediaQuery.viewInsetsOf(context).bottom > 0;
    if (_statusBar.supported) {
      _statusBar.follow(landscape: MediaQuery.orientationOf(context) == Orientation.landscape, keyboard: keyboardShown);
    }
    Widget canvasKeys(Widget child) => Actions(
      actions: {PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: (_) => _paste())},
      child: CanvasShortcuts(
        bindings: _covered || _copyArea != null ? const {} : _shortcuts,
        extensions: _covered || _copyArea != null || _texts.typing || _maps.busyForPick
            ? const {}
            : _extensions?.shortcuts(_settings.shortcutOverrides) ?? const {},
        areaKeys: _covered ? const [] : _copyArea == null ? AppShortcuts.effective(AppShortcuts.copyArea, _settings.shortcutOverrides).keys
            : const [SingleActivator(LogicalKeyboardKey.escape)],
        onAreaKey: _copyArea == null ? _startArea : _cancelArea,
        child: Focus(focusNode: _host.focus, autofocus: true, onKeyEvent: (node, event) {
          final result = _covered ? KeyEventResult.ignored : _maps.canvasKey(event);
          if (result == KeyEventResult.ignored && event.logicalKey == LogicalKeyboardKey.space && _canvasHasKeys) {
            return KeyEventResult.handled;
          }
          return result == KeyEventResult.ignored ? leaveTypingAlone(node, event) : result;
        }, child: child),
      ),
    );
    final screen = Scaffold(
      backgroundColor: BrandTokens.of(context).surface,
      body: LayoutBuilder(builder: (context, constraints) {
        final viewport = constraints.biggest;
        final padding = MediaQuery.paddingOf(context);
        final refreshRate = View.of(context).display.refreshRate;
        _drawing.followShift();
        final taken = _feed.takeInput(viewport,
            refreshRate: refreshRate, pixelRatio: MediaQuery.devicePixelRatioOf(context));
        if (_pointers.temporarilyErasing && taken.samples.any((sample) => sample.kind == InputKind.down)) {
          _feed.endQuiet();
        }
        final reasons = _frames.take();
        _navigation.finishPinchExit(taken.samples);
        _recorder.prepare();
        final first = _feed.core(() => _rust.frame(viewport.width, viewport.height, taken.intervalUs,
            hidePen: _pointers.temporarilyErasing));
        final frame = _embeds.fitPhone(first, viewport, hidePen: _pointers.temporarilyErasing);
        if (_host.space.follow(frame)) _feed.invalidatePresentation();
        _pages.follow(frame);
        _direct?.texture?.orderAllows = _feed.onDevicePixel && VelloTexture.keepsOrder(frame, liveAbove: true);
        _embeds.layer(frame);
        _recorder.follow(frame, viewport);
        final tokens = BrandTokens.of(context);
        _host.images.theme = tokens;
        final theme = Theme.of(context);
        final dark = theme.brightness == Brightness.dark;
        final pagePaper = dark ? tokens.desk : Colors.white;
        final pageSheet = dark ? tokens.surface : tokens.sheetPlain;
        _feed
          ..present(frame, viewport, reasons: reasons, assets: _pages.paperImages, deskColor: tokens.desk,
              selectionInk: tokens.selection, pageInk: tokens.ink, pagePaper: pagePaper, pageSheet: pageSheet,
              pageLine: tokens.line, pageSubtleInk: tokens.graphite)
          ..record(frame, taken, reasons: reasons, refreshHz: refreshRate, prediction: _prefs.prediction);

        final toolPosition = _view.toolPosition;
        final compact = _host.compact = _settings.compact;
        final showHeader = !compact && !_settings.keepHeaderHidden;
        final showMap = compact ? _drawing.panel == CompactPanel.map : _settings.minimapVisible;
        final gaugePosition = _view.gaugePosition(toolPosition);
        final layout = CanvasChromeLayout(
          pages: _host.space.pages,
          flushHeader: showHeader && (theme.platform == TargetPlatform.android || theme.platform == TargetPlatform.iOS),
          windowControls: showHeader &&
              viewport.width - padding.horizontal >= 360 && DesktopWindow.present(context),
          compact: compact,
          cell: 44 / AppScale.of(context).clamp(minUiScale, 1.0),
          viewport: viewport,
          padding: padding,
          titleWidth: _view.titleWidth(context, widget.title, back: widget.onBack != null),
          toolPosition: toolPosition,
          gaugePosition: _embeds.windowFillsPhone(frame, viewport) || compact && _drawing.panel != CompactPanel.gauge
              ? ZoomGaugePosition.off
              : compact && gaugePosition == ZoomGaugePosition.off
                  ? ZoomGaugePosition.right.availableWith(toolPosition) : gaugePosition,
          rtl: Directionality.of(context) == TextDirection.rtl,
          minimapVisible: showMap,
          minimapPosition: _settings.minimapCorner,
          inspectorOpen: _inspector == InspectorSection.help,
          embedsOverTools: _settings.embedsOverTools,
        );
        if (compact && !showMap) _minimap.resetExpansion();
        final map = !showMap || _embeds.visualFillsPhone(frame, viewport) || _texts.typing && keyboardShown || _embeds.columnFillsPhone(frame, viewport) ? null : _minimap.take(viewport);
        final gauge = _rust.zoomGauge();
        _selection.follow(frame);
        _drawing.follow(selected: _selection.count);
        _embeds.follow(frame, layout, zoomLog10: gauge.currentLog10, selected: _selection.onePicture,
            listOpen: _inspector == InspectorSection.embeds);
        final popoverOpen = _drawing.popoverOpen;
        final dropRegion = _embeds.acceptsDrops
            ? _embeds.dropRegion(blocked: popoverOpen, paletteBounds: _drawing.paletteBounds)
            : null;
        final cursor = _maps.placing ? (kind: null, cursor: SystemMouseCursors.precise) : _drawing.cursor(
          context,
          overlayOpen: _inspector != null,
          grabbing: _pointers.grabbing,
          quickSelecting: _pointers.quickSelecting,
        );

        final dock = _drawing.dock(
          layout,
          title: widget.title,
          onBack: widget.onBack == null ? null : _handleBack,
          onRename: widget.onRename,
          onFull: () => _view.setLayout(_settings.fullLayout),
          onSettings: () => _openInspector(InspectorSection.view),
          onPages: _host.space.pages ? () => _openInspector(InspectorSection.pages) : null,
          onBookmarks: _bookmarks.show,
          panning: _pointers.panning,
          erasing: _pointers.temporarilyErasing,
          canUndo: _texts.typing ? _texts.canUndo : _controller.canUndo,
          canRedo: _texts.typing ? _texts.canRedo : _controller.canRedo,
          onUndo: _undo,
          onRedo: _redo,
        );
        final dockBehindEmbeds = compact && layout.embedsOverTools && map == null;
        final compactDock = Positioned.fill(child: Listener(
          onPointerDown: (_) => _closeInspector(),
          child: dock,
        ));
        final floating = <Widget>[
          _embeds.floatingLayer(
            picking: _assistantPick != null,
            onCopyPage: (id, {required cut}) {
              _controller.selectImages([id]);
              if (cut) {
                _selection.cut();
              } else {
                _selection.copy();
              }
            },
            paletteBounds: _drawing.paletteBounds,
            paper: Color(_paperColor(frame)),
            typing: _texts.floatingId,
            typingPage: _texts.typingPageWindow,
            onPageDone: _texts.finishDone,
            onPageFull: _texts.showFull,
          ),
          if (_texts.floatingId case final id?)
            if (_embeds.actions.shownFit(id) case final fit?) ...[
              _texts.floatingField(fit),
              Positioned.fromRect(rect: fit.rect, child: _embeds.textDrop(id, fit.rect.size)),
            ],
        ];
        final popover = _assistantPick == null ? _drawing.popover(layout, onSearch: _searchCanvas, picking: _picking, onPickColor: _pick, paperColor: _paperColor(frame),
              onAddRecorder: kIsWeb ? null : _recorder.add,
              onAskMindMap: _askMap,
              extra: _extensions?.actions(ExtensionMenu.more) ?? const [],
              onAddMindMap: () {
                _texts.finish(restore: false);
                if (_texts.typing) return;
                if (_controller.handSelected || _controller.tool != CanvasTool.draw || _host.pointing) _drawing.activate(Tool.draw);
                _maps.arm();
              },
              onAddImage: _embeds.add, onAddPdf: _embeds.addPdf, onCopyArea: _startArea,
              onAddWebsite: _embeds.addWebsite, onAddVisual: _embeds.addVisual, onEmbeds: _embeds.openList) : null;
        final raiseMore = popover is DockMoreSlot && !_covered && !_picking && _copyArea == null;
        final content = Stack(key: _host.stackKey, children: [
          _pointers.surface(
            cursor: _pointers.temporarilyErasing ? SystemMouseCursors.none : cursor.cursor,
            child: Semantics(container: true, child: CustomPaint(painter: CanvasPainter(
              frame, _host.presenter, recording: _feed.recording, presentedFrame: _feed.visibleFrame,
              onPainted: _feed.performance?.painted,
              onGoToEmbed: _embeds.actions.goTo, textDirection: Directionality.of(context),
              textOf: (embed) => embed.page
                  ? _host.pictures?.texts.pageOf(
                      embed,
                      ink: tokens.ink,
                      paper: pagePaper,
                      sheetColor: pageSheet,
                      lineColor: tokens.line,
                      subtleInk: tokens.graphite,
                    )?.plain
                  : _host.pictures?.texts.of(embed)?.plain,
            ))),
          ),
          _embeds.livePages(viewport),
          if (_feed.recordingOver case final over?)
            Positioned.fill(child: IgnorePointer(child: CustomPaint(willChange: true, painter: RecordingPainter(over)))),
          if (_direct case final direct? when direct.usedInLastPaint) ...[
            if (direct.texture?.layer case final layer?) Positioned.fill(child: layer),
            if (_feed.recordingBetween case final between?)
              Positioned.fill(
                child: IgnorePointer(child: CustomPaint(willChange: true, painter: RecordingPainter(between))),
              ),
            if (direct.texture?.floatingLayer case final layer?) Positioned.fill(child: layer),
            if (_feed.recordingAbove case final above?)
              Positioned.fill(child: IgnorePointer(child: CustomPaint(willChange: true, painter: RecordingPainter(above)))),
          ],
          if (!_texts.typing && _assistantPick == null) ?dropRegion,
          if (_assistantPick == null && !_pointers.temporarilyErasing) ?_embeds.inkOverlay(),
          if (_assistantPick == null) ?_recorder.layer(_feed.visibleFrame, frame, tokens.accent),
          ?_pages.pullSlot(layout),
          if (!_covered) _drawing.brushCursor(_pointers.position, cursor.kind, erasing: _pointers.temporarilyErasing),
          if (!_covered) ?_drawing.ring,
          _embeds.pinnedEmbeds(viewport,
              recorder: _recorder.box,
              onPillDown: _texts.pressTaken,
              palette: _drawing.paletteBounds(),
              selectionActions: [
                (Icons.library_add, 'Clone', _selection.duplicate),
                (Icons.content_cut, 'Cut', _selection.cut),
                (Icons.content_copy, 'Copy', _selection.copy),
                (Icons.delete_outline, 'Delete', _selection.delete),
              ],
              chrome: _selection.chrome(viewport, (areas) => _pointers.handles(areas, cursor: cursor.cursor)), marks: _selection.marks(viewport),
              onSignal: _pointers.signal, onTouchpad: _pointers.touchpad),
          if (!_covered) ?_embeds.pinnedPrompt(keyboardShown: keyboardShown),
          ..._surfaces.editors((
            viewport: viewport,
            area: layout.floatingArea,
            clearArea: layout.clearArea,
            panels: [
              ?_drawing.paletteBounds(),
              if (layout.gaugeVisible) layout.gaugeBounds,
              if (map != null) layout.minimapBounds,
            ],
            labels: layout.gaugeVisible ? layout.gaugeLabelBounds : null,
            covered: _covered,
          )),
          if (_texts.typing && _assistantPick == null) ?dropRegion,
          if (!layout.embedsOverTools || _host.pointing) ...floating,
          ?_pointers.laserSurface(cursor.cursor),
          if (!_covered) ...[
          if (!compact) _view.topBar(
            layout,
            title: widget.title,
            onBack: widget.onBack == null ? null : _handleBack,
            onRename: widget.onRename,
            onBookmarks: _bookmarks.show,
            onCopyArea: _startArea,
            onSearch: _searchCanvas,
            onAssistant: () {
              _closeInspector();
              _assistant.currentState!.toggle();
            },
            onEmbeds: _embeds.openList,
            onPages: _host.space.pages ? () => _openInspector(InspectorSection.pages) : null,
            onHelp: () => _openInspector(InspectorSection.help),
            onMore: () => _openInspector(InspectorSection.view),
          ),
          if (!compact) DockSlot(layout: layout, child: dock),
          ..._selection.handles(viewport),
          if (!popoverOpen)
            ?_selection.actionBar(layout, onLayer: _embeds.actions.toggleLayerMenu),
          _navigation.lockPill(layout),
          if (layout.gaugeVisible)
            _navigation.gauge(
              layout,
              gauge,
              avoid: _embeds.openControls,
              bookmarkNames: _bookmarks.names,
              onJumpBookmark: _bookmarks.jump,
              onPageMarker: () => _openInspector(InspectorSection.pages),
              onToggleMinimap: compact ? _drawing.toggleMap : _minimap.toggle,
            ),
          if (dockBehindEmbeds) compactDock,
          ],
          if (layout.embedsOverTools && !_host.pointing) ...floating,
          if (!_covered) ...[
          ..._navigation.pinchExit(context, layout, atMin: gauge.atMin),
          if (map != null)
            _minimap.overlay(
              map,
              layout,
              infinitePaperColor: frame.infinitePaper?.paperColor,
              onFitAll: _navigation.fitAll,
              onHome: _navigation.home,
              onJumpBookmark: _bookmarks.jump,
              onSignal: _pointers.zoomFromMinimap,
            ),
          if (compact && !dockBehindEmbeds) compactDock,
          if (!compact) _drawing.palette(layout),
          ],
          if (!raiseMore) ?popover,
          if (!_covered) ...[
          ?(_embeds.inkHint(layout) ?? (compact ? null : _drawing.menuHint(layout))),
          if (_inspector case final section?)
            Positioned(
              key: const ValueKey('inspector-slot'),
              top: compact && toolPosition == ToolPosition.top ? layout.clearTop : layout.wide && !compact ? layout.titleBottom + 14 : 0,
              bottom: compact && toolPosition == ToolPosition.bottom ? layout.clearBottom : 0,
              right: layout.rtl && layout.wide ? null : compact && toolPosition == ToolPosition.right ? layout.clearRight : 0,
              left: !layout.rtl && layout.wide ? null : compact && toolPosition == ToolPosition.left ? layout.clearLeft : 0,
              child: Listener(onPointerDown: (_) => _texts.finish(), child: DefaultTextEditingShortcuts(
                child: Inspector(
                  panelKey: compact ? _host.inspectorKey : null,
                  section: section,
                  isPages: _host.space.pages,
                  wide: layout.wide,
                  onSection: _showSection,
                  onAddBookmark: _bookmarks.add,
                  onClose: _closeInspector,
                  builder: (s) => _inspectorBody(s, toolPosition),
                ),
              )),
            ),
          ..._embeds.pdfPopups(layout),
          ?_embeds.searchBar(),
          ?_embeds.layerMenu(),
          if (_copyArea == null) ?_extensions?.panel(_selection.count),
          if (_host.announcer.text.isNotEmpty) LiveRegion(text: _host.announcer.text),
          if (_host.toasts.shown case final toast?) CanvasToastSlot(layout: layout, child: toast),
          ],
        ]);
        final canvasView = Stack(fit: StackFit.expand, children: [
          ExcludeFocus(excluding: _covered, child: IgnorePointer(ignoring: _covered, child: RepaintBoundary(
            key: _content,
            child: DecoratedBox(decoration: BoxDecoration(color: _picking ? BrandTokens.of(context).surface : null), child: PageSnapshots(
              images: _prepared ? _snapshots! : const {},
              child: Listener(
                onPointerDown: (e) => _contentContacts.add(e.pointer),
                onPointerUp: (e) => _contentContacts.remove(e.pointer),
                onPointerCancel: (e) => _contentContacts.remove(e.pointer),
                onPointerPanZoomStart: (e) => _contentContacts.add(e.pointer),
                onPointerPanZoomEnd: (e) => _contentContacts.remove(e.pointer),
                child: content,
              ),
            )),
          ))),
          if (!_covered && _copyArea == null) ?_recorder.laserLayer(frame, LaserOverlay.replay),
          Positioned.fill(child: Offstage(
            offstage: _covered || _copyArea != null,
            child: LaserOverlay(trail: _laser),
          )),
          if (_copyArea != null) CopyArea(key: ObjectKey(_copyArea), cancel: _cancelArea, copy: _copyPicture),
          if (_assistantPick case (final request, final session))
            AssistantPickSurface(
              key: session, request: request, boundary: _content, finish: _endPick,
              sourceRevision: _rust.sourceRevision,
              cards: () => mounted && _assistantPick?.$2 == session && _pickReady ? _embeds.pickCards() : null,
              reading: (id) => mounted ? _embeds.pdfWindows.excerptSource(id) : null,
              changed: reasons.any((reason) => !reason.leavesCanvas),
              pan: (delta) {
                if (_host.input.lockPan || _assistantPick?.$2 != session) return;
                _controller.pan(delta.dx, delta.dy);
                _frames.changed(FrameReason.view);
              },
              canCapture: () => _direct?.usedInLastPaint != true && _feed.onDevicePixel,
            ),
          if (_picking) CanvasPicker(boundary: _content, prepared: _prepared,
              canvasChanged: reasons.any((reason) => !reason.leavesCanvas),
              navigate: (sample) {
                _host.input.consume(sample);
                _controller.edited();
              },
              fitAll: _navigation.fitAll,
              finish: _finishPick, failed: _pickFailed),
        ]);
        final pin = _feed.visibleFrame?.assistantPin;
        final bounds = pin?.rect;
        return CallbackShortcuts(
          bindings: {if (_assistantPick != null) const SingleActivator(LogicalKeyboardKey.escape): _endPick},
          child: Stack(fit: StackFit.expand, children: [
          canvasKeys(PdfMenuActions(actions: _extensions?.actions(ExtensionMenu.pdf) ?? const [], child: canvasView)),
          AssistantPanel(
            key: _assistant,
            minimap: map == null ? null : layout.minimapBounds,
            controls: _embeds.openControls,
            capture: _captureReference,
            mapTarget: _assistantMap,
            editTarget: Platform.isLinux ? _authorizeEdit : null,
            addAnswer: _addAnswer,
            settings: _settings,
            openSettings: () => _openAiSettings(const AiClient()),
            routes: widget.routes,
            clipboard: _embeds.external ? EmbedClipboard.system : null,
            acceptsDrops: _embeds.acceptsDrops,
            revision: _feed.visibleFrame?.assistantRevision,
            pin: pin == null ? null : (
              rect: bounds == null ? null : Rect.fromLTWH(bounds.$1, bounds.$2, bounds.$3, bounds.$4),
              width: pin.logicalWidth,
            ),
            changePin: _changeAssistantPin,
            skills: widget.skills,
            pick: (request) => CanvasScreen.pick(_assistant.currentContext!, request),
            cancelPick: () => CanvasScreen.cancelPick(_assistant.currentContext!),
            notice: _host.toasts.show,
            layout: layout,
            hidden: _picking || _copyArea != null || _inspector != null || compact,
            focusCanvas: _host.focus.requestFocus,
            applyWriting: _texts.applyWriting,
          ),
          if (raiseMore) popover,
          if (_settings.performance.overlay && _feed.performance != null && !_covered && _copyArea == null)
            InkOverlay(display: _feed.performance!.display, metrics: _settings.performance.metrics),
          ?_recorder.indicator(layout, covered: _covered || _host.pointing),
        ]));
      }),
    );

    return PopScope(
      canPop: widget.onBack == null && _assistantPick == null,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_handleBack());
      },
      child: Builder(builder: (context) {
        _host.route = ModalRoute.of(context);
        final current = _host.route?.isCurrent != false;
        if (current != _routeCurrent) {
          _routeCurrent = current;
          if (!current) {
            _endPick();
            _maps.interrupt();
          }
          if (_maps.busyForPick) _frames.changed(FrameReason.tools);
        }
        return screen;
      }),
    );
  }
}

class _CanvasInputSink implements InputSink {
  _CanvasInputSink(this._controller, this._ink, this._texts, this._embeds, this._selection, this._maps,
      {required this.frames, required this.drawing, required this.monitor, required this.laser, required this.redTrail, required this.pixelRatio, this.onZoom, required this.onPan});

  final CanvasController _controller;
  final InkLayer _ink;
  final CanvasTexts _texts;
  final CanvasEmbeds _embeds;
  final CanvasMindMaps _maps;
  final CanvasSelection _selection;
  final FrameOwner frames;
  final CanvasDrawing drawing;
  final LivePerformance? Function() monitor;
  final LaserTrail? Function() laser;
  final bool Function() redTrail;

  void _applied() {
    final target = monitor();
    if (target != null && (_controller.tool == CanvasTool.draw || _controller.tool == CanvasTool.highlight)) {
      target.applied = true;
    } else if (target != null && (_controller.tool == CanvasTool.erasePart || _controller.tool == CanvasTool.eraseStroke)) {
      target.meter.discardUnpainted();
    }
  }
  final double Function() pixelRatio;
  final VoidCallback? onZoom;
  final void Function(double dx, double dy) onPan;
  final _steps = DevicePixelPan();
  InputSample? _lastPen;
  CanvasTool? _previousBrush;

  void _endStroke() {
    _lastPen = null;
    if (_previousBrush case final brush?) {
      _previousBrush = null;
      _controller.activateTool(brush);
    }
    drawing.strokeEnded();
  }

  void _touched() => frames.changed(_texts.chosen
      ? FrameReason.text
      : _controller.tool == CanvasTool.select ? FrameReason.selection : FrameReason.ink);

  @override
  void cancel() {
    if (laser() case final trail?) return trail.clear();
    LibrarySearch.drawing = false;
    _touched();
    _maps.cancel();
    _embeds.cancelInk();
    _texts.cancel();
    _selection.releasePull();
    monitor()?.meter.cancelStroke();
    _controller.cancelStroke();
    _ink.clear();
    _endStroke();
  }

  @override
  void down(InputSample sample) {
    if (laser() case final trail?) return trail.start(Offset(sample.x, sample.y), red: redTrail());
    LibrarySearch.drawing = true;
    if (sample.device == InputDevice.pen) _lastPen = sample;
    if (_maps.down(sample) || _embeds.beginInk(_point(sample))) return;
    _touched();
    if (_texts.chosen) return _texts.down(_point(sample));
    monitor()?.meter.beginStroke();
    _controller.pointerDown(_point(sample));
    _applied();
    drawing.strokeStarted(Offset(sample.x, sample.y));
  }

  @override
  void move(InputSample sample) {
    if (laser() case final trail?) return trail.move(Offset(sample.x, sample.y));
    if (_maps.move(sample)) return;
    if (_lastPen case final rest? when sample.holdAction == PenHoldAction.erase) {
      _embeds.cancelInk();
      monitor()?.meter.cancelStroke();
      _controller.cancelStroke();
      _ink.clear();
      drawing.hold.cancel();
      _previousBrush = _controller.tool;
      _controller.activateTool(drawing.eraserTool.app);
      final anchor = _point(rest);
      if (!_embeds.beginInk(anchor)) _controller.pointerDown(anchor);
    }
    if (sample.device == InputDevice.pen) _lastPen = sample;
    if (_embeds.moveInk(_point(sample))) return;
    _touched();
    if (_texts.chosen) return _texts.move(_point(sample));
    _controller.pointerMove(_point(sample));
    _applied();
    drawing.hold.move(Offset(sample.x, sample.y));
  }

  @override
  void up(InputSample sample) {
    if (laser() case final trail?) {
      if (sample.kind == InputKind.cancel) return trail.clear();
      return trail.release();
    }
    LibrarySearch.drawing = false;
    _touched();
    if (_maps.up(sample)) {
      _endStroke();
      if (sample.kind == InputKind.up) drawing.eraseReleased();
      return;
    }
    if (_texts.chosen) return _texts.up(cancelled: sample.kind == InputKind.cancel);
    if (sample.kind == InputKind.cancel &&
        (_controller.tool == CanvasTool.select || _controller.tool == CanvasTool.shape || _embeds.startedOnPage)) {
      return cancel();
    }
    if (!_embeds.finishInk()) _controller.pointerUp(sample.pointer, sample.timeUs);
    final released = sample.kind == InputKind.up && _previousBrush == null;
    _endStroke();
    if (released) drawing.eraseReleased();
  }

  @override
  void finish() {
    if (laser() case final trail?) return trail.clear();
    LibrarySearch.drawing = false;
    _touched();
    _maps.cancel();
    _texts.up(cancelled: true);
    if (_selection.pulling) {
      _selection.finishPull(nowUs());
    } else if (!_embeds.finishInk()) {
      _controller.finishStroke();
    }
    _endStroke();
  }

  @override
  void pan(double dx, double dy) {
    if (!_maps.settleView()) return;
    frames.changed(FrameReason.view);
    final (x, y) = _steps.take(dx, dy, pixelRatio(), camera: _controller.navigationRevision);
    if (x != 0 || y != 0) onPan(x, y);
    _steps.moved(_controller.navigationRevision);
    if (laser() != null) _controller.edited();
  }

  @override
  void zoom(double x, double y, double factor) {
    frames.changed(FrameReason.view);
    if (!_maps.settleView()) return;
    _controller.zoomAt(x, y, factor);
    if (laser() != null) _controller.edited();
    onZoom?.call();
  }

  static PointerSample _point(InputSample sample) =>
      PointerSample(pointer: sample.pointer, x: sample.x, y: sample.y, pressure: sample.pressure, timeUs: sample.timeUs);
}
