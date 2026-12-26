import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../canvas/render/frame_owner.dart';
import '../screens/canvas_layout.dart';
import '../screens/canvas_options_sheet.dart';
import '../screens/canvas_overlays.dart';
import '../screens/canvas_pulls.dart';
import '../screens/pages_panel.dart';
import '../screens/paper_images.dart';
import '../src/rust/api.dart' show FrameOut, PaperPattern;
import 'canvas_host.dart';

class CanvasPages {
  CanvasPages(this._host, {required this.title, required this.pickImagePath, required this.openPaper});

  final CanvasHost _host;
  final String Function() title;
  final Future<String?> Function()? Function() pickImagePath;
  final VoidCallback openPaper;

  final _pull = PagePull();
  late final _paperImages = PaperImages(
    memory: _host.images.memory,
    bytesOf: _host.engine.imageAssetBytes,
    coverId: () => _host.engine.canvasSpaceInfo().cover.imageAssetId,
    onLoaded: () => _host.frames.changed(FrameReason.paper),
  );

  Map<int, ui.Image> get paperImages => _paperImages.images;

  void follow(FrameOut frame) {
    _pull.track(frame);
    _paperImages.need(frame);
  }

  void resetPull() => _pull.reset();

  void panned(double dx, double dy) => _pull.step(dx, dy,
      active: _host.space.pages && !_host.input.lockPan,
      viewportHeight: _host.feed.viewport?.height,
      handPanning: _host.input.handPanning);

  void panEnded() {
    if (!_pull.end(active: _host.space.pages && !_host.input.lockPan)) return;
    _host.controller.appendPage();
    _host.frames.changed(FrameReason.paper);
  }

  void append() {
    _host.controller.appendPage();
    _host.spaceChanged();
  }

  void setPattern(PaperPattern pattern) {
    final error = setPaperPattern(_host.engine, pattern, pages: _host.space.pages);
    if (error == null) {
      _paperEdited();
    } else {
      _host.toasts.show(error);
    }
  }

  void _paperEdited() {
    _host.controller.edited();
    _host.spaceChanged();
  }

  Widget paperPanel({required bool cover}) => canvasOptionsSection(
    engine: _host.engine,
    canvasTitle: title(),
    assetImages: paperImages,
    onMutated: _paperEdited,
    revision: _host.space.revision,
    pickImagePath: pickImagePath(),
    cover: cover,
  );

  Widget pagesPanel() => pagesSection(
    controller: _host.controller,
    engine: _host.engine,
    canvasTitle: title(),
    assetImages: paperImages,
    onMutated: _host.spaceChanged,
    revision: _host.space.revision,
    onOpenCanvasOptions: openPaper,
  );

  Widget? pullSlot(CanvasChromeLayout layout) => _host.space.pages && _pull.overscrollPx > 2.0
      ? PagePullSlot(
          layout: layout,
          overscrollPx: _pull.overscrollPx,
          lastPageBottomY: _pull.lastBottomY,
          lastPageCenterX: _pull.centerX,
        )
      : null;

  void dispose() => _paperImages.dispose();
}
