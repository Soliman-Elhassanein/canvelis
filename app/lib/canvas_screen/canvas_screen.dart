import 'dart:async';
import 'dart:developer' as developer;
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';

import '../ai/client.dart';
import '../canvas/adapters/failure_log.dart';
import '../canvas/adapters/helper_page.dart';
import '../canvas/adapters/rust_engine.dart';
import '../canvas/adapters/sealed_page.dart';
import '../canvas/adapters/web_page.dart';
import '../canvas/adapters/web_pages.dart';
import '../canvas/app/autosave.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/ports.dart';
import '../canvas/app/values.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/flutter_presenter.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas/render/renderer_policy.dart';
import '../canvas/render/vello_scheduler.dart';
import '../canvas/render/vello_texture.dart';
import '../canvas_feed.dart';
import '../canvas_prefs.dart';
import '../embeds/web_window.dart';
import '../export/export_runner.dart';
import '../export/open_export.dart';
import '../ink_layer.dart';
import '../input.dart';
import '../records.dart';
import '../screens/canvas_commands.dart';
import '../screens/canvas_controls.dart' show canvasViewSection;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/canvas_picker.dart';
import '../screens/canvas_shortcuts.dart';
import '../screens/canvas_toast.dart';
import '../screens/command_bar.dart';
import '../screens/inspector.dart';
import '../screens/live_announcer.dart';
import '../screens/settings_sheet.dart';
import '../screens/unsaved_leave_dialog.dart';
import '../screens/tool_controls.dart' show CompactPanel;
import '../settings.dart';
import '../src/rust/api.dart' show FrameOut, Tool;
import '../theme/app_scale.dart';
import '../theme/brand.dart';
import '../updates/app_updates.dart';
import 'bookmarks.dart';
import 'canvas_host.dart';
import 'drawing.dart';
import 'embeds.dart';
import 'minimap.dart';
import 'navigation.dart';
import 'pages.dart';
import 'pointer_input.dart';
import 'selection.dart';
import 'texts.dart';
import 'view_options.dart';

class CanvasScreen extends StatefulWidget {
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
    this.settings,
    this.onBack,
    this.onRename,
    this.onUpdateSettings,
    this.onEnqueueSettings,
    this.onPickFolder,
    this.updates,
    this.onOpenPath,
    this.pickImageFile,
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
  final DeviceSettings? settings;
  final VoidCallback? onBack;
  final VoidCallback? onRename;
  final Future<DeviceSettings> Function(DeviceSettings updated)? onUpdateSettings;

  final Future<DeviceSettings> Function(DeviceSettings updated)? onEnqueueSettings;

  final Future<void> Function(String path)? onOpenPath;
  final Future<String?> Function()? pickImageFile;
  final PickSaveLocation pickExportLocation;
  final WebPage Function(String address) startPage;
  final SealedPage Function(String code) startVisual;
  final ValueChanged<Future<void> Function()?>? onRegisterQuitFlush;

  @override
  State<CanvasScreen> createState() => _CanvasScreenState();
}

class _CanvasScreenState extends State<CanvasScreen> with WidgetsBindingObserver {
  static const _quitSaveTimeout = Duration(seconds: 5);
  final _rust = RustEngine();
  static final _rendererPolicy = RendererPolicy.fromEnvironment();

  late final CanvasHost _host;
  late final CanvasController _controller;
  late final CanvasFeed _feed;
  late final CanvasPrefs _prefs;
  late final FrameOwner _frames = FrameOwner(
    redraw: () {
      if (mounted) setState(() {});
    },
    everyFrame: () {
      _feed.align(_host.stackKey);
      _view.remeasure();
      _drawing.remeasure();
      if (InkLayer.supported) _embeds.followNativeInk();
    },
    penDown: () => _host.input.drawing,
  );
  late final _saves = VelloScheduler<Autosave>(_frames.work, (autosave) => autosave.saveNow(), maxActive: 1);

  late final CanvasBookmarks _bookmarks = CanvasBookmarks(
    _host,
    open: () => _openInspector(InspectorSection.bookmarks),
    isOpen: () => _inspector == InspectorSection.bookmarks,
  );
  late final CanvasDrawing _drawing = CanvasDrawing(
    _host,
    inkSelected: () => _selection.hasInk,
    toolChanging: () {
      _texts.finish();
      _pointers.toolChanging();
      _navigation.resetPinchExit();
    },
  );
  Future<void> _openAiSettings(AiClient client) => showSettingsSheet(
    context: context,
    initialSection: SettingsSection.ai,
    aiClient: client,
    initialSettings: _prefs.settings,
    viewportWidth: MediaQuery.sizeOf(context).width,
    updates: widget.updates,
    onPickFolder: widget.onPickFolder ?? () async => null,
    onSettingsChanged: (next) async {
      final write = widget.onEnqueueSettings ?? widget.onUpdateSettings;
      final saved = write == null ? next : await write(next);
      if (mounted) _prefs.adopt(saved);
      return saved;
    },
  );

  late final CanvasEmbeds _embeds = CanvasEmbeds(
    _host,
    undo: _undo,
    activateSelect: () => _drawing.activate(Tool.select),
    preparePaste: _drawing.prepareSelect,
    clearPopovers: _drawing.clearPopovers,
    openList: () => _openInspector(InspectorSection.embeds),
    closeInspector: _closeInspector,
    startPage: widget.startPage,
    startVisual: widget.startVisual,
    canvasInput: (event, {draw = false}) {
      final canvas = _host.stackKey.currentContext!.findRenderObject()! as RenderBox;
      final local = event.transformed(Matrix4.inverted(canvas.getTransformTo(null)));
      if (draw) {
        _pointers.drawFromVisual(local);
      } else if (local is PointerSignalEvent) {
        _pointers.signal(local);
      } else if (local is PointerMoveEvent) {
        if (!_host.input.lockPan) {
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
    editText: _texts.edit,
    pasteText: (at, text) => _texts.paste(at, text),
    dropText: (at, text) => _texts.drop(at, text),
    joinText: (id, text) => _texts.join(id, text),
  );
  late final CanvasTexts _texts = CanvasTexts(
    _host,
    activateSelect: () => _drawing.activate(Tool.select),
    onSignal: (event) => _pointers.signal(event),
    onTouchpad: (event) => _pointers.touchpad(event),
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
    activate: _drawing.activate,
    selectionBox: () => _selection.box,
    mayPaste: _embeds.mayPaste,
    canPaste: _embeds.canPaste,
    paste: _embeds.pasteAt,
    pressTaken: _pressTaken,
    pages: _embeds.presses,
  );
  late final CanvasSelection _selection = CanvasSelection(
    _host,
    systemClipboard: () => _embeds.external,
    pictureName: () => _embeds.selectedName,
    accepts: _embeds.accepts,
  );
  late final CanvasViewOptions _view = CanvasViewOptions(_host, canvasIdHex: () => widget.canvasIdHex);

  InspectorSection? _inspector;
  bool _leaving = false;
  final _content = GlobalKey();
  Completer<int?>? _pickResult;
  Map<WebPage, ui.Image?>? _snapshots;
  bool _prepared = false;

  bool get _picking => _snapshots != null;

  Future<int?> _pick() {
    if (_picking) return Future.value();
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

  DirectVelloTiles? get _direct => switch (_host.pictures?.vello) {
    final DirectVelloTiles direct => direct,
    _ => null,
  };

  void _pointed(PointerEvent event) {
    if (event is PointerDownEvent) _pointers.otherPointerDown(event);
    _frames.pointed();
  }

  @override
  void initState() {
    super.initState();
    _rust.invalidateTiles();
    _controller = CanvasController(widget.engine?.call(_rust) ?? _rust, autosave: widget.autosave);
    _prefs = CanvasPrefs(
      widget.settings ?? const DeviceSettings(),
      highlighting: () => _controller.tool == CanvasTool.highlight,
      writers: () => (enqueue: widget.onEnqueueSettings, update: widget.onUpdateSettings),
    );
    final images = EmbedImages((id) => _rust.imageAssetBytes(id), frames: _frames);
    final records = widget.records ?? RunRecords.unlessRelease();
    _host = CanvasHost(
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
        frames: _frames,
        drawing: _drawing,
        pixelRatio: () => _feed.pixelRatio,
        onZoom: _pages.resetPull,
        onPan: _pages.panned,
      ),
      palmRejection: _settings.palmRejection,
      fingerToPan: _settings.fingerToPan,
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
  }

  void _beforeSave() {
    _texts.keep();
    unawaited(_embeds.savePdfs());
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
    _frames
      ..shown = TickerMode.valuesOf(context).enabled
      ..changed(FrameReason.window);
  }

  @override
  void didUpdateWidget(CanvasScreen oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.canvasPath != widget.canvasPath || oldWidget.autosave != widget.autosave) {
      _feed.invalidatePresentation();
      _rust.invalidateTiles();
    }
    if (oldWidget.onRegisterQuitFlush != widget.onRegisterQuitFlush) {
      oldWidget.onRegisterQuitFlush?.call(null);
      widget.onRegisterQuitFlush?.call(_flushForQuit);
    }
    if (widget.settings != null && widget.settings != oldWidget.settings) {
      _prefs.adopt(widget.settings!);
      _host.input.palmRejection = _settings.palmRejection;
      _host.input.fingerToPan = _settings.fingerToPan;
    }
    _frames.changed(FrameReason.tools);
  }

  void _settle() {
    _pointers.cancelHold();
    _pointers.drain();
    _host.ink.clear();
    _pages.resetPull();
    _frames.changed(FrameReason.ink);
  }

  void _spaceChanged() {
    _pages.resetPull();
    _bookmarks.reread();
    if (!mounted) return;
    _host.space.revision++;
    _host.readSpace();
    _frames.changed(FrameReason.paper);
  }

  Future<void> _handleBack() async {
    if (_picking) return _finishPick(null);
    final onBack = widget.onBack;
    if (onBack == null || _leaving) return;
    _leaving = true;
    try {
      _pointers.drain();
      _texts.finish();
      _embeds.settlePdfs();
      _host.ink.clear();
      await _embeds.settleBeforeClose();
      if (!mounted) return;
      Future<UnsavedLeaveAction?> ask() async => mounted ? askLeaveUnsaved(context) : null;
      final leave = await _controller.saveBeforeLeaving(
        ask,
        failed: (error, stack, {required retry}) => logFailure(
            retry ? 'Retrying save before leaving canvas failed' : 'Saving before leaving canvas failed',
            error,
            stack),
      );
      if (!mounted || !leave || !await _embeds.mayLeavePdfs(ask) || !mounted) return;
      _prefs.saveWaitingBrushes();
      onBack();
    } finally {
      _leaving = false;
    }
  }

  void _openInspector(InspectorSection section) {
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
    InspectorSection.embeds => _embeds.panel(),
    InspectorSection.bookmarks => _bookmarks.panel(),
    InspectorSection.view => canvasViewSection(
      toolPosition: toolPosition,
      toolPositionOverride: _view.toolPositionOverride,
      showInkToggle: InkLayer.supported && !InkLayer.enabledByDefault,
      inkWanted: _drawing.inkWanted,
      minimapPosition: _settings.minimapVisible ? _settings.minimapCorner : MinimapPosition.off,
      zoomGaugePosition: _view.gaugePosition(toolPosition),
      layout: _settings.layout,
      lockZoom: _navigation.lockZoom,
      lockPan: _navigation.lockPan,
      onMinimapPositionChanged: _minimap.setPosition,
      onZoomGaugePositionChanged: _view.setGaugePosition,
      onLayoutChanged: (value) {
        _view.setLayout(value);
        _closeInspector();
      },
      onLockZoomChanged: _navigation.setLockZoom,
      onLockPanChanged: _navigation.setLockPan,
      onSelectToolPosition: _view.setToolPosition,
      onInkChanged: _drawing.wantInk,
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

  void _openCommandBar() {
    _drawing.closePopovers();
    final pages = _host.space.pages;
    final folder = _settings.canvasFolder;
    final open = widget.onOpenPath;
    unawaited(showCommandBar(
      context: context,
      items: canvasCommands(
        bookmarks: _rust.bookmarks(),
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
          addBookmark: _bookmarks.add,
          toggleMinimap: _settings.compact ? _drawing.toggleMap : _minimap.toggle,
          toggleLockZoom: () => _navigation.setLockZoom(!_navigation.lockZoom),
          toggleLockPan: () => _navigation.setLockPan(!_navigation.lockPan),
          settings: () => _openInspector(InspectorSection.paper),
        ),
      ),
      search: folder == null || open == null
          ? null
          : canvasSearch(folder, (path) {
              _prefs.saveWaitingBrushes();
              unawaited(open(path));
            }),
    ));
  }

  void _undo() => _texts.typing ? _texts.undo() : _afterHistory(_controller.undo());

  void _redo() => _texts.typing ? _texts.redo() : _afterHistory(_controller.redo());

  void _afterHistory(bool stepped) {
    if (!stepped) return;
    _embeds.followHistory();
    _feed.invalidatePresentation();
    _pages.resetPull();
    _host.space.revision++;
    _bookmarks.reread();
    _frames.changed(FrameReason.history);
    _drawing.closePopovers();
  }

  bool _pressTaken(PointerDownEvent event) {
    _embeds.unfocus();
    if (_embeds.accepts(event) && _texts.pressTaken(event)) {
      _embeds.pressTaken(event, event.localPosition, alone: !_pointers.held, draws: false);
      return true;
    }
    if (_embeds.pressTaken(event, event.localPosition, alone: !_pointers.held)) return true;
    final settingsOpen = switch (_inspector) {
      InspectorSection.view || InspectorSection.paper || InspectorSection.cover => true,
      _ => false,
    };
    if (_settings.compact && _inspector != null) {
      _closeInspector();
      return false;
    }
    if (!settingsOpen || event.buttons & kPrimaryButton == 0) return false;
    _closeInspector();
    return true;
  }

  Future<void> _paste() => _embeds.paste(_pointers.hover);

  Map<ShortcutActivator, VoidCallback> get _shortcuts => canvasShortcuts(
    _settings.shortcutOverrides,
    eraser: _settings.eraserMode.tool,
    on: CanvasKeyActions(
      delete: () {
        if (!_embeds.delete()) _selection.delete();
      },
      closeOrClear: _closeOrClear,
      searchPdf: _embeds.searchPdf,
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
    if (_embeds.closeSearch()) return;
    if (_pointers.dropShape()) return;
    if (_embeds.dismissMenus()) return;
    if (_drawing.popoverOpen) {
      _drawing.closePopovers();
      if (_settings.compact) _drawing.toolsFocus.requestFocus();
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
    _finishPick(null);
    _frames.changed(FrameReason.window);
  }

  @override
  void didChangeViewFocus(ui.ViewFocusEvent event) {
    if (event.viewId == View.of(context).viewId && event.state == ui.ViewFocusState.unfocused) _finishPick(null);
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
    if (SchedulerBinding.instance.framesEnabled && _feed.memory.hidden) {
      _feed.memory.resume();
      _frames.changed(FrameReason.window);
    }
    _feed.pause(away: away);
    if (away) {
      _finishPick(null);
      _pointers.drain();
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
    _texts.finish();
    _embeds.settlePdfs();
    try {
      await _embeds.settleBeforeClose();
      await Future.wait([_controller.flush(), _embeds.savePdfs()]).timeout(_quitSaveTimeout);
    } catch (error, stack) {
      logFailure('Saving the canvas on quit failed; closing anyway', error, stack);
    }
    if (!kIsWeb && Platform.isLinux) _prefs.saveWaitingBrushes();
    await failuresWritten();
  }

  @override
  Future<ui.AppExitResponse> didRequestAppExit() async {
    if (widget.onRegisterQuitFlush != null) return ui.AppExitResponse.exit;
    await _flushForQuit();
    return ui.AppExitResponse.exit;
  }

  void _refreshTools() => _frames.changed(FrameReason.tools);

  @override
  void dispose() {
    _finishPick(null);
    widget.onRegisterQuitFlush?.call(null);
    if (widget.autosave case final autosave? when autosave.beforeSave == _beforeSave) {
      autosave
        ..beforeSave = null
        ..saveLater = null;
    }
    _saves.close();
    _frames.close();
    _pointers.cancelHold();
    _embeds.cancelIntake();
    _pointers.dispose();
    _host.toasts.removeListener(_refreshTools);
    if (widget.toasts == null) _host.toasts.dispose();
    _host.dispose();
    _embeds.dispose();
    _texts.dispose();
    _drawing.dispose();
    _view.dispose();
    _bookmarks.dispose();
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
    _pointers.drain();
    unawaited(_controller.flush());
    _host.presenter.dispose();
    _host.images.dispose();
    _feed.dispose();
    _pages.dispose();
    super.dispose();
  }

  int _paperColor(FrameOut frame) => (frame.infinitePaper ??
      frame.pages.where((page) => page.pageNumber == frame.activePageIndex + 1).firstOrNull?.paper)?.paperColor ?? 0xFFFFFFFF;

  @override
  Widget build(BuildContext context) {
    _pointers.restoreQuickSelectTool();
    final keyboardShown = MediaQuery.viewInsetsOf(context).bottom > 0;
    final screen = Actions(
      actions: {PasteTextIntent: CallbackAction<PasteTextIntent>(onInvoke: (_) => _paste())},
      child: CallbackShortcuts(bindings: _picking ? const {} : _shortcuts, child: Focus(focusNode: _host.focus, autofocus: true, onKeyEvent: leaveTypingAlone, child: Scaffold(
      backgroundColor: BrandTokens.of(context).surface,
      body: LayoutBuilder(builder: (context, constraints) {
        final viewport = Size(constraints.maxWidth, constraints.maxHeight);
        final refreshRate = View.of(context).display.refreshRate;
        _drawing.followShift();
        final taken = _feed.takeInput(viewport,
            refreshRate: refreshRate, pixelRatio: MediaQuery.devicePixelRatioOf(context));
        final reasons = _frames.take();
        _navigation.finishPinchExit(taken.samples);
        final first = _feed.core(() => _rust.frame(viewport.width, viewport.height, taken.intervalUs));
        final frame = _embeds.fitPhone(first, viewport);
        if (_host.space.follow(frame)) _feed.invalidatePresentation();
        _pages.follow(frame);
        _direct?.texture?.orderAllows = _feed.onDevicePixel && VelloTexture.keepsOrder(frame, liveAbove: true);
        _embeds.layer(frame);
        _feed
          ..present(frame, viewport, reasons: reasons, assets: _pages.paperImages, deskColor: BrandTokens.of(context).desk)
          ..record(frame, taken, reasons: reasons, refreshHz: refreshRate, prediction: _prefs.prediction);

        final minimized = CanvasEmbeds.minimizedIn(frame);
        final toolPosition = _view.toolPosition;
        final compact = _settings.compact;
        final showMap = compact ? _drawing.panel == CompactPanel.map : _settings.minimapVisible;
        final gaugePosition = _view.gaugePosition(toolPosition);
        final layout = CanvasChromeLayout(
          compact: compact,
          cell: 44 / AppScale.of(context).clamp(minUiScale, 1.0),
          viewport: viewport,
          padding: MediaQuery.paddingOf(context),
          titleWidth: _view.titleWidth(context, widget.title, back: widget.onBack != null),
          toolPosition: toolPosition,
          gaugePosition: _embeds.windowFillsPhone(frame, viewport) || compact && _drawing.panel != CompactPanel.gauge
              ? ZoomGaugePosition.off
              : compact && gaugePosition == ZoomGaugePosition.off
                  ? ZoomGaugePosition.right.availableWith(toolPosition) : gaugePosition,
          rtl: Directionality.of(context) == TextDirection.rtl,
          minimapVisible: showMap,
          minimapPosition: _settings.minimapCorner,
          hasMinimized: minimized.isNotEmpty,
          inspectorOpen: _inspector != null,
        );
        if (compact && !showMap) _minimap.resetExpansion();
        final map = !showMap || _embeds.visualFillsPhone(viewport) || _texts.typing && keyboardShown || _embeds.columnFillsPhone(frame, viewport) ? null : _minimap.take(viewport);
        final gauge = _rust.zoomGauge();
        _selection.follow(frame);
        _drawing.follow(selected: _selection.count);
        _embeds.follow(frame, layout, selected: _selection.onePicture,
            listOpen: _inspector == InspectorSection.embeds);
        final popoverOpen = _drawing.popoverOpen;
        final dropRegion = _embeds.acceptsDrops
            ? _embeds.dropRegion(blocked: popoverOpen, paletteBounds: _drawing.paletteBounds)
            : null;
        final cursor = _drawing.cursor(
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
          canUndo: _texts.typing ? _texts.canUndo : _controller.canUndo,
          canRedo: _texts.typing ? _texts.canRedo : _controller.canRedo,
          onUndo: _undo,
          onRedo: _redo,
        );
        final content = Stack(key: _host.stackKey, children: [
          _pointers.surface(
            cursor: _pointers.temporarilyErasing ? SystemMouseCursors.none : cursor.cursor,
            child: Semantics(container: true, child: CustomPaint(painter: CanvasPainter(
              frame, _host.presenter, recording: _feed.recording, presentedFrame: _feed.visibleFrame,
              onGoToEmbed: _embeds.actions.goTo, textDirection: Directionality.of(context),
              textOf: (embed) => _host.pictures?.texts.of(embed)?.plain,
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
          if (!_texts.typing) ?dropRegion,
          ?_embeds.inkOverlay(viewport),
          ?_pages.pullSlot(layout),
          if (!_picking) _drawing.brushCursor(_pointers.position, cursor.kind, erasing: _pointers.temporarilyErasing),
          if (!_picking) ?_drawing.ring,
          _embeds.pinnedEmbeds(viewport, cornersOn: _selection.embedAlone,
              chrome: _selection.chrome(viewport, (areas) => _pointers.handles(areas, cursor: cursor.cursor)), marks: _selection.marks(viewport),
              onSignal: _pointers.signal, onTouchpad: _pointers.touchpad),
          ?_texts.field(viewport, layout.floatingArea),
          if (_texts.typing) ?dropRegion,
          _embeds.floatingLayer(paletteBounds: _drawing.paletteBounds, paper: Color(_paperColor(frame)), typing: _texts.floatingId),
          if (_texts.floatingId case final id?)
            if (_embeds.actions.shownFit(id) case final fit?) ...[
              _texts.floatingField(fit),
              Positioned.fromRect(rect: fit.rect, child: _embeds.textDrop(id, fit.rect.size)),
            ],
          if (!_picking) ...[
          if (layout.showMinimized) _embeds.minimizedButton(layout, minimized),
          if (!compact) _view.topBar(
            layout,
            title: widget.title,
            onBack: widget.onBack == null ? null : _handleBack,
            onRename: widget.onRename,
            onMore: () => _openInspector(InspectorSection.view),
          ),
          if (!compact) DockSlot(layout: layout, child: dock),
          ..._selection.handles(viewport),
          if (!popoverOpen)
            ?_selection.actionBar(layout, onFloat: _embeds.actions.float, onLayer: _embeds.actions.toggleLayerMenu, onRename: _embeds.askName),
          _navigation.lockPill(layout),
          if (layout.gaugeVisible)
            _navigation.gauge(
              layout,
              gauge,
              bookmarkNames: _bookmarks.names,
              onJumpBookmark: _bookmarks.jump,
              onAddBookmark: _bookmarks.add,
              onBookmarks: _bookmarks.show,
              onPageMarker: () => _openInspector(InspectorSection.pages),
              onToggleMinimap: compact ? _drawing.toggleMap : _minimap.toggle,
            ),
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
          if (compact) Positioned.fill(child: Listener(
            onPointerDown: (_) => _closeInspector(),
            child: dock,
          )) else _drawing.palette(layout),
          ],
          ?_drawing.popover(layout, picking: _picking, onPickColor: _pick, paperColor: _paperColor(frame), onAddImage: _embeds.add, onAddPdf: _embeds.addPdf,
              onAddWebsite: _embeds.addWebsite, onAddVisual: _embeds.addVisual, onEmbeds: _embeds.openList),
          if (!_picking) ...[
          ?(_embeds.inkHint(layout) ?? (compact ? null : _drawing.menuHint(layout))),
          if (_inspector case final section?)
            Positioned(
              top: compact && toolPosition == ToolPosition.top ? layout.clearTop : 0,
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
                  onClose: _closeInspector,
                  builder: (s) => _inspectorBody(s, toolPosition),
                ),
              )),
            ),
          ..._embeds.pdfPopups(layout),
          ?_embeds.pinnedPrompt(),
          ?_embeds.searchBar(),
          ?_embeds.layerMenu(),
          if (_host.announcer.text.isNotEmpty) LiveRegion(text: _host.announcer.text),
          if (_host.toasts.shown case final toast?) CanvasToastSlot(layout: layout, child: toast),
          ],
        ]);
        return Stack(fit: StackFit.expand, children: [
          ExcludeFocus(excluding: _picking, child: IgnorePointer(ignoring: _picking, child: RepaintBoundary(
            key: _content,
            child: DecoratedBox(decoration: BoxDecoration(color: _picking ? BrandTokens.of(context).surface : null), child: PageSnapshots(
              images: _prepared ? _snapshots! : const {}, child: content,
            )),
          ))),
          if (_picking) CanvasPicker(boundary: _content, prepared: _prepared,
              canvasChanged: reasons.any((reason) => !reason.leavesCanvas),
              navigate: (sample) {
                _host.input.consume(sample);
                _controller.edited();
              },
              fitAll: _navigation.fitAll,
              finish: _finishPick, failed: _pickFailed),
        ]);
      }),
    ))));

    if (widget.onBack == null) return screen;
    return PopScope(
      canPop: false,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) unawaited(_handleBack());
      },
      child: screen,
    );
  }
}

class _CanvasInputSink implements InputSink {
  _CanvasInputSink(this._controller, this._ink, this._texts, this._embeds,
      {required this.frames, required this.drawing, required this.pixelRatio, this.onZoom, this.onPan});

  final CanvasController _controller;
  final InkLayer _ink;
  final CanvasTexts _texts;
  final CanvasEmbeds _embeds;
  final FrameOwner frames;
  final CanvasDrawing drawing;
  final double Function() pixelRatio;
  final VoidCallback? onZoom;
  final void Function(double dx, double dy)? onPan;
  final _steps = DevicePixelPan();

  void _touched() => frames.changed(_texts.chosen
      ? FrameReason.text
      : _controller.tool == CanvasTool.select ? FrameReason.selection : FrameReason.ink);

  @override
  void cancel() {
    _touched();
    _embeds.cancelInk();
    _texts.cancel();
    _controller.cancelStroke();
    _ink.clear();
    drawing.strokeEnded();
  }

  @override
  void down(InputSample sample) {
    if (_embeds.beginInk(_point(sample))) return;
    _touched();
    if (_texts.chosen) return _texts.down(_point(sample));
    _controller.pointerDown(_point(sample));
    drawing.strokeStarted(Offset(sample.x, sample.y));
  }

  @override
  void move(InputSample sample) {
    if (_embeds.moveInk(_point(sample))) return;
    _touched();
    if (_texts.chosen) return _texts.move(_point(sample));
    _controller.pointerMove(_point(sample));
    drawing.hold.move(Offset(sample.x, sample.y));
  }

  @override
  void up(InputSample sample) {
    _touched();
    if (_texts.chosen) return _texts.up();
    if (sample.kind == InputKind.cancel && (_controller.tool == CanvasTool.shape || _embeds.startedOnPage)) return cancel();
    if (!_embeds.finishInk()) _controller.pointerUp(sample.pointer, sample.timeUs);
    drawing.strokeEnded();
  }

  @override
  void finish() {
    _touched();
    _texts.up();
    if (!_embeds.finishInk()) _controller.finishStroke();
    drawing.strokeEnded();
  }

  @override
  void pan(double dx, double dy) {
    frames.changed(FrameReason.view);
    final (x, y) = _steps.take(dx, dy, pixelRatio(), camera: _controller.navigationRevision);
    if (x != 0 || y != 0) _controller.pan(x, y);
    _steps.moved(_controller.navigationRevision);
    onPan?.call(dx, dy);
  }

  @override
  void zoom(double x, double y, double factor) {
    frames.changed(FrameReason.view);
    _controller.zoomAt(x, y, factor);
    onZoom?.call();
  }

  static PointerSample _point(InputSample sample) =>
      PointerSample(pointer: sample.pointer, x: sample.x, y: sample.y, pressure: sample.pressure, timeUs: sample.timeUs);
}
