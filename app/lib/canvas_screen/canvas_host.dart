import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;
import 'package:flutter/widgets.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/canvas_session.dart';
import '../canvas/app/map_registry.dart';
import '../canvas/app/map_requests.dart';
import '../canvas/app/values.dart' show CanvasTool;
import '../canvas/render/embed_images.dart';
import '../canvas/render/flutter_presenter.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas_feed.dart';
import '../canvas_prefs.dart';
import '../ink_layer.dart';
import '../input.dart';
import '../keyboard_shortcuts.dart';
import '../records.dart';
import '../screens/canvas_toast.dart';
import '../screens/live_announcer.dart';
import '../settings.dart';
import '../src/rust/api.dart' show CanvasSpaceInfo, FrameOut, SpaceKind;

class CanvasSpace {
  SpaceKind kind = SpaceKind.infinite;
  bool infiniteZoom = false;
  int activePage = 0;
  int pageCount = 0;
  int revision = 0;

  bool get pages => kind == SpaceKind.pages;

  void read(CanvasSpaceInfo info) {
    kind = info.spaceKind;
    infiniteZoom = info.infiniteZoom;
    activePage = info.activePageIndex;
    pageCount = info.pageCount;
  }

  bool follow(FrameOut frame) {
    final reshaped = frame.spaceKind != kind || frame.pageCount != pageCount;
    if (frame.activePageIndex != activePage || frame.pageCount != pageCount) revision++;
    kind = frame.spaceKind;
    activePage = frame.activePageIndex;
    pageCount = frame.pageCount;
    return reshaped;
  }
}

class CanvasHost {
  CanvasHost({
    required this.frames,
    required this.toasts,
    required this.editingSource,
    required this.changeVisual,
    required this.controller,
    required this.engine,
    required this.prefs,
    required this.images,
    required this.presenter,
    required this.records,
    required this.ink,
    required this.context,
    required this.mounted,
    required this.settle,
    required this.spaceChanged,
    required this.closePopovers,
    required this.writableRevision,
    required this.mapRoom,
    required this.mapSelection,
    required this.mapBounds,
    required this.mapChanged,
    required this.newMapLayout,
  });

  final ValueChanged<int> editingSource;
  final bool Function(int, String) changeVisual;
  final FrameOwner frames;
  final CanvasController controller;
  final RustEngine engine;
  final CanvasPrefs prefs;
  final EmbedImages images;
  final FramePresenter presenter;
  final RunRecords? records;
  final InkLayer ink;
  late final CanvasInput input;
  late final CanvasFeed feed;

  ModalRoute<dynamic>? route;
  final BuildContext Function() context;
  final bool Function() mounted;
  final bool Function() settle;
  final VoidCallback spaceChanged;
  final VoidCallback closePopovers;
  final BigInt? Function() writableRevision;
  final MapRoom Function() mapRoom;
  final MapSelection? Function() mapSelection;
  final MapResult<MapBounds> Function(int map, Set<int> topics) mapBounds;
  final ValueChanged<MapTopicRef> mapChanged;
  final NewMapLayout Function() newMapLayout;

  MapRegistry? _maps;
  MapRegistry get maps {
    if (_maps case final maps? when maps.session.open) return maps;
    closeDocument();
    return _maps = MapRegistry(
      engine,
      controller,
      platform: kIsWeb ? null : _platform(defaultTargetPlatform),
      shown: writableRevision,
      room: mapRoom,
      selected: mapSelection,
      bounds: mapBounds,
      changed: mapChanged,
      layout: newMapLayout,
    );
  }

  CanvasSession get document => maps.session;

  void closeDocument() {
    _maps?.close();
    _maps = null;
  }

  static MapPlatform? _platform(TargetPlatform platform) => switch (platform) {
    TargetPlatform.android => MapPlatform.android,
    TargetPlatform.iOS => MapPlatform.ios,
    TargetPlatform.linux => MapPlatform.linux,
    TargetPlatform.macOS => MapPlatform.macos,
    TargetPlatform.windows => MapPlatform.windows,
    TargetPlatform.fuchsia => null,
  };

  final space = CanvasSpace();
  final announcer = LiveAnnouncer();
  final CanvasToasts toasts;
  final focus = FocusNode(debugLabel: 'canvas');
  final stackKey = GlobalKey();
  final compactPanelKey = GlobalKey();
  final inspectorKey = GlobalKey();

  DeviceSettings get settings => prefs.settings;
  bool compact = false;
  bool laserSelected = false;
  bool redTrail = false;
  bool get pointing => laserSelected || redTrail && !controller.handSelected && controller.tool == CanvasTool.highlight;

  FlutterPresenter? get pictures => switch (presenter) {
    final FlutterPresenter pictures => pictures,
    _ => null,
  };

  void readSpace() {
    final info = engine.canvasSpaceInfo();
    space.read(info);
    if (presenter case final ScreenStyle style) {
      style
        ..pageWidthMm = info.pageWidthMm
        ..pageHeightMm = info.pageHeightMm;
    }
  }

  void navigate(bool Function() action) {
    if (settle() && action()) frames.changed(FrameReason.view);
  }

  void announce(String text) {
    if (mounted()) announcer.announce(context(), text);
  }

  Future<void> keep(DeviceSettings next) {
    final saved = prefs.keep(next);
    frames.changed(FrameReason.tools);
    return saved;
  }

  void dismissHint(String id) {
    if (prefs.dismissHint(id)) frames.changed(FrameReason.tools);
  }

  String keyText(KeyboardShortcut shortcut) {
    final keys = AppShortcuts.effective(shortcut, settings.shortcutOverrides).keys;
    return keys.isEmpty ? '' : AppShortcuts.capNames(keys.first).join('+');
  }

  Rect? rectInStack(BuildContext? context) {
    final box = context?.findRenderObject() as RenderBox?;
    final stackBox = stackKey.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || stackBox == null || !box.hasSize || !stackBox.hasSize) return null;
    return Rect.fromPoints(box.localToGlobal(Offset.zero, ancestor: stackBox),
        box.localToGlobal(box.size.bottomRight(Offset.zero), ancestor: stackBox));
  }

  Widget quiet(Widget child, {double opacity = 0}) => ValueListenableBuilder<bool>(
    valueListenable: feed.quiet,
    builder: (context, quiet, child) => AnimatedOpacity(
      opacity: quiet ? opacity : 1,
      duration: MediaQuery.disableAnimationsOf(context)
          ? Duration.zero
          : Duration(milliseconds: quiet ? 120 : 200),
      child: IgnorePointer(ignoring: quiet, child: child),
    ),
    child: child,
  );

  void dispose() {
    closeDocument();
    announcer.dispose();
    focus.dispose();
  }
}
