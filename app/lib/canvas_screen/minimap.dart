import 'package:flutter/gestures.dart' show PointerSignalEvent;
import 'package:flutter/widgets.dart';

import '../canvas/render/frame_owner.dart';
import '../screens/canvas_layout.dart';
import '../screens/minimap.dart';
import '../settings.dart';
import '../src/rust/api.dart' show MinimapSnapshot;
import 'canvas_host.dart';

class CanvasMinimap {
  CanvasMinimap(this._host);

  final CanvasHost _host;
  final _snapshots = MinimapSnapshots();
  bool _expanded = false;
  double _aspect = 1;

  void resetExpansion() => _expanded = false;

  bool collapse() {
    if (!_expanded) return false;
    _expanded = false;
    _host.frames.changed(FrameReason.tools);
    return true;
  }

  Future<void> setVisible(bool visible, {MinimapPosition? corner}) {
    if (!visible) {
      _expanded = false;
      _snapshots.clear();
    }
    return _host.keep(_host.settings.copyWith(minimapVisible: visible, minimapCorner: corner));
  }

  Future<void> toggle() => setVisible(!_host.settings.minimapVisible);

  void setPosition(MinimapPosition position) => setVisible(
    position != MinimapPosition.off,
    corner: position == MinimapPosition.off ? null : position,
  );

  bool _navigating = false;

  void _begin() {
    _navigating = _host.settle();
    if (!_navigating) return;
    if (!_host.compact) _host.closePopovers();
    _host.controller.beginMinimap(_aspect);
  }

  void _jump(double nx, double ny) {
    if (!_navigating) return;
    _host.controller.jumpMinimap(nx, ny);
    _host.frames.changed(FrameReason.view);
  }

  void _end() {
    if (!_navigating) return;
    _navigating = false;
    _host.controller.endMinimap();
    _host.frames.changed(FrameReason.view);
  }

  MinimapSnapshot? take(Size viewport) {
    _aspect = CanvasMinimapOverlay.aspectForViewport(viewport.width, viewport.height, expanded: _expanded);
    if (!_host.compact && !_host.settings.minimapVisible) return null;
    return _snapshots.takeUpdate(
      (_host.controller.navigationRevision, _aspect, viewport.width, viewport.height),
      (knownInkRev) => _host.engine.minimapUpdate(_aspect, knownInkRev),
    );
  }

  Widget overlay(
    MinimapSnapshot snapshot,
    CanvasChromeLayout layout, {
    required int? infinitePaperColor,
    required VoidCallback onFitAll,
    required VoidCallback onHome,
    required ValueChanged<int> onJumpBookmark,
    required ValueChanged<PointerSignalEvent> onSignal,
  }) => CanvasMinimapOverlay(
    compactPanelKey: layout.compact ? _host.compactPanelKey : null,
    viewportWidth: layout.viewport.width,
    viewportHeight: layout.viewport.height,
    corner: layout.minimapCorner,
    insets: layout.minimapInsets,
    snapshot: snapshot,
    inkScale: _snapshots.inkScale,
    inkDx: _snapshots.inkDx,
    inkDy: _snapshots.inkDy,
    onRefineInk: () {
      _snapshots.invalidateInk();
      _host.frames.changed(FrameReason.tools);
    },
    infinitePaperColor: infinitePaperColor,
    highlighterOverlap: _host.settings.highlighterOverlap,
    expanded: _expanded,
    onBeginNavigation: _begin,
    onJumpNormalized: _jump,
    onEndNavigation: _end,
    onExpand: () {
      if (!_host.compact) _host.closePopovers();
      _expanded = true;
      _host.frames.changed(FrameReason.tools);
    },
    onCollapse: collapse,
    onFitAll: onFitAll,
    onHome: onHome,
    onJumpBookmark: onJumpBookmark,
    onSignal: onSignal,
  );
}
