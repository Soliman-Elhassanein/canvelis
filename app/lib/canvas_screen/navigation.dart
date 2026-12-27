import 'package:flutter/material.dart';

import '../canvas/render/frame_owner.dart';
import '../input.dart';
import '../screens/canvas_controls.dart' show OneTimeHint, ViewLockPill;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart';
import '../screens/canvas_pulls.dart';
import '../screens/depth_gauge.dart';
import '../screens/pages_panel.dart' show PullToAddPageIndicator;
import '../src/rust/api.dart' show ZoomGaugeOut;
import 'canvas_host.dart';

class CanvasNavigation {
  CanvasNavigation(this._host, {required this.canLeave, required this.leave, required this.panLocked});

  final CanvasHost _host;
  final bool Function() canLeave;
  final VoidCallback leave;
  final VoidCallback panLocked;

  final _pinchExit = PinchExit();

  bool get lockZoom => _host.input.lockZoom;
  bool get lockPan => _host.input.lockPan;

  void home() => _host.navigate(_host.controller.home);

  void fitAll() => _host.navigate(_host.controller.fitAll);

  void fitPage() => _host.navigate(() =>
      _host.controller.fitPage(pages: _host.space.pages, activePage: _host.space.activePage));

  void fitWidth() => _host.navigate(() =>
      _host.controller.fitWidth(pages: _host.space.pages, activePage: _host.space.activePage));

  void stepPage(int delta) => _host.navigate(() => _host.controller.stepPage(delta,
      pages: _host.space.pages, activePage: _host.space.activePage, pageCount: _host.space.pageCount));

  void viewBack() => _host.navigate(_host.controller.viewBack);

  void _zoomStep(double factor) {
    if (!lockZoom) _host.navigate(() => _host.controller.zoomStep(factor));
  }

  void _zoomTo(double log10, {required bool recordHistory}) {
    if (!lockZoom) _host.navigate(() => _host.controller.zoomTo(log10, keepHistory: recordHistory));
  }

  void setLockZoom(bool locked) {
    _host.input.lockZoom = locked;
    _host.frames.changed(FrameReason.tools);
  }

  void setLockPan(bool locked) {
    if (locked) panLocked();
    _host.input.lockPan = locked;
    _host.frames.changed(FrameReason.tools);
  }

  void _unlock() {
    _host.input
      ..lockZoom = false
      ..lockPan = false;
    _host.frames.changed(FrameReason.tools);
  }

  bool get _pinchExitAllowed => canLeave() && !lockZoom && !_host.space.infiniteZoom;

  void trackPinchExit(double oldDistance, double newDistance) {
    if (_pinchExitAllowed) _pinchExit.track(oldDistance, newDistance, atMin: _host.engine.zoomGauge().atMin);
  }

  void resetPinchExit() => _pinchExit.overscrollPx = 0;

  void finishPinchExit(List<InputSample> samples) {
    if (!_pinchExit.finish(samples, touching: _host.input.touching)) return;
    _host.dismissHint('pinchExit');
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_host.mounted()) leave();
    });
  }

  Widget lockPill(CanvasChromeLayout layout) => ViewLockSlot(
    layout: layout,
    child: lockZoom || lockPan ? ViewLockPill(lockZoom: lockZoom, lockPan: lockPan, onUnlock: _unlock) : null,
  );

  Widget gauge(
    CanvasChromeLayout layout,
    ZoomGaugeOut gauge, {
    required List<String> bookmarkNames,
    required ValueChanged<int> onJumpBookmark,
    required VoidCallback onAddBookmark,
    required VoidCallback onBookmarks,
    required VoidCallback onPageMarker,
    required VoidCallback onToggleMinimap,
  }) => GaugeSlot(
    layout: layout,
    child: _host.quiet(DepthGauge(
      key: layout.compact ? _host.compactPanelKey : null,
      height: layout.gaugeHeight,
      readout: _host.engine.zoomReadout(),
      gauge: gauge,
      bookmarkNames: bookmarkNames,
      pageCount: _host.space.pages && _host.space.pageCount > 0 ? _host.space.pageCount : null,
      activePage: _host.space.activePage,
      canViewBack: _host.controller.canViewBack,
      minimapOpen: layout.minimapVisible,
      zoomLocked: lockZoom,
      labelsOnLeft: !layout.gaugeOnLeft,
      onJumpBookmark: onJumpBookmark,
      onPage: (page) => _host.navigate(() => _host.controller.jumpToPage(page)),
      onPageMarker: onPageMarker,
      onAddBookmark: onAddBookmark,
      onToggleMinimap: onToggleMinimap,
      onZoomToLog10: _zoomTo,
      onAction: (action) => switch (action) {
        GaugeAction.zoomIn => _zoomStep(1.5),
        GaugeAction.zoomOut => _zoomStep(1 / 1.5),
        GaugeAction.home => home(),
        GaugeAction.fitAll => fitAll(),
        GaugeAction.viewBack => viewBack(),
        GaugeAction.fitPage => fitPage(),
        GaugeAction.fitWidth => fitWidth(),
        GaugeAction.bookmarks => onBookmarks(),
      },
    )),
  );

  List<Widget> pinchExit(BuildContext context, CanvasChromeLayout layout, {required bool atMin}) => [
    if (_pinchExit.overscrollPx > 2.0)
      Positioned.fill(
        child: Center(
          child: PullToAddPageIndicator(
            overscrollPx: _pinchExit.indicatorPx,
            reducedMotion: MediaQuery.disableAnimationsOf(context),
            pullLabel: 'Keep pinching to return to the Desk',
            readyLabel: 'Let go to return to the Desk',
            pullSemantics: 'Pinch out to return to the Desk',
            icon: Icons.grid_view,
            semanticsKey: const ValueKey('pinch-exit-indicator'),
          ),
        ),
      ),
    if (_host.prefs.hintOpen('pinchExit') && _pinchExitAllowed && atMin && _pinchExit.overscrollPx <= 2.0)
      HintSlot(layout: layout, child: _host.quiet(OneTimeHint(
        key: const ValueKey('pinch-exit-hint'),
        text: 'Pinch out to go back to the Desk',
        onDismiss: () => _host.dismissHint('pinchExit'),
      ))),
  ];
}
