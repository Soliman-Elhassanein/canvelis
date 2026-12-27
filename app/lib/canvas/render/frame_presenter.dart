import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show EmbedFrame, FrameOut;

enum InkPresentationPath {
  gpuDirect,
  gpuReadback,
  cpuReadback,
  mixed,
  unknown,
}

enum CompositionPresentationPath { velloComposed, flutterPaper, unknown }

abstract interface class FramePresenter {
  set viewport(ui.Size size);

  set overlap(HighlighterOverlap overlap);

  void update(FrameOut frame);

  void paint(
    ui.Canvas canvas,
    FrameOut frame, {
    bool selectionChrome = true,
    double? pixelRatio,
  });

  void dispose();
}

abstract interface class LayeredPresenter {
  set livePages(Set<int> ids);

  void paintOnPage(ui.Canvas canvas, List<EmbedFrame> pinned, int page);

  bool get leftOver;

  void paintOver(ui.Canvas canvas);

  bool get leftBetween;

  void paintBetween(ui.Canvas canvas);

  bool get leftAbove;

  void paintAbove(ui.Canvas canvas);
}

abstract interface class ScreenFramePresenter {
  void paintScreen(
    ui.Canvas canvas,
    FrameOut frame, {
    required double pixelRatio,
    required bool deviceAligned,
    bool selectionChrome = true,
  });

  FrameOut? get screenFrame;

  bool settled(FrameOut frame);

  List<Object?> get ownInputs;

  void invalidateScreen();
}

abstract interface class InkPathReporter {
  String get lastInkPathName;
}

abstract interface class ScreenStyle {
  set pixelRatio(double ratio);

  set deskColor(ui.Color color);
  set selectionInk(ui.Color color);
  set pageInk(ui.Color color);
  set pagePaper(ui.Color color);
  set pageSheet(ui.Color color);
  set pageLine(ui.Color color);
  set pageSubtleInk(ui.Color color);

  set pageWidthMm(double mm);
  set pageHeightMm(double mm);

  set assets(Map<int, ui.Image> images);
}
