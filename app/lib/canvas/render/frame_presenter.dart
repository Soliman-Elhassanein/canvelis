import 'dart:ui' as ui;

import '../../settings.dart' show HighlighterOverlap;
import '../../src/rust/api.dart' show FrameOut;

enum InkPresentationPath {
  gpuDirect,
  gpuReadback,
  cpuReadback,
  mixed,
  unknown,
}

enum CompositionPresentationPath { velloComposed, flutterPaper, unknown }

/// Puts frames on screen. Bottom to top: desk, paper, pinned images in list order, committed ink
/// in tile order, live stroke, selection floating content, selection chrome.
abstract interface class FramePresenter {
  /// Viewport bounds in logical pixels, set before [paint].
  set viewport(ui.Size size);

  /// How highlighters overlap in content recorded from here on.
  set overlap(HighlighterOverlap overlap);

  /// Takes the frame's new tile content and drops tiles the frame no longer lists.
  void update(FrameOut frame);

  void paint(
    ui.Canvas canvas,
    FrameOut frame, {
    bool selectionChrome = true,
    double? pixelRatio,
  });

  /// Releases every image and picture. The presenter is not painted again.
  void dispose();
}

abstract interface class LayeredPresenter {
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

  void invalidateScreen();
}

abstract interface class InkPathReporter {
  String get lastInkPathName;
}

/// What a presenter that paints with Flutter takes from the screen besides frames. The screen
/// sets these only on a presenter that has them.
abstract interface class ScreenStyle {
  /// Device pixels per logical pixel, the resolution images are decoded at.
  set pixelRatio(double ratio);

  /// Shown behind page sheets.
  set deskColor(ui.Color color);

  /// Physical page size for fixed-page rulings.
  set pageWidthMm(double mm);
  set pageHeightMm(double mm);

  /// Decoded page background images by asset id.
  set assets(Map<int, ui.Image> images);
}
