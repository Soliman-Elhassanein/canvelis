import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas_prefs.dart';
import '../screens/canvas_toast.dart';
import '../src/rust/api.dart' show FrameOut;
import 'export_choice.dart';
import 'export_runner.dart';
import 'export_sheet.dart';

/// Opens the Export sheet for the canvas as [frame] shows it on a [viewport]-sized screen. The
/// format, range and folder the user picks are kept in [prefs] for next time; [onPrefsChanged]
/// runs when the folder changed.
void openCanvasExport(
  BuildContext context, {
  required RustEngine engine,
  required FramePresenter presenter,
  required FrameOut frame,
  required Size viewport,
  required bool pages,
  required CanvasPrefs prefs,
  required String title,
  required String? canvasPath,
  required PickSaveLocation pickLocation,
  required ShowCanvasToast onToast,
  required VoidCallback onPrefsChanged,
}) {
  final settings = prefs.settings;
  final export = CanvasExport(
    snapshot: engine.exportSnapshot(viewport.width, viewport.height),
    pages: pages,
    overlap: settings.highlighterOverlap,
    screenPng: !pages && !engine.listEmbeds().any((embed) => !embed.floating)
        ? () => screenPng(presenter, frame, viewport, overlap: settings.highlighterOverlap)
        : null,
  );
  unawaited(showExportSheet(
    context: context,
    viewportWidth: MediaQuery.sizeOf(context).width,
    canvasName: title,
    pages: pages,
    pageCount: pages ? math.max(1, engine.canvasSpaceInfo().pageCount) : 1,
    initialChoice: ExportChoice.opening(
      pages: pages,
      remembered: settings.exportFormat,
      rememberedRange: settings.exportRange,
    ),
    summary: export.summary,
    start: (choice) {
      unawaited(prefs.keep(prefs.settings.copyWith(exportFormat: choice.format, exportRange: choice.range)));
      return ExportJob(choice.format, choice.suggestedName(title), export.bytes(choice), openCanvasPath: canvasPath);
    },
    pickLocation: pickLocation,
    initialDirectory: settings.exportDirectory,
    onToast: onToast,
    onSavedDirectory: (directory) {
      if (!context.mounted || directory.isEmpty || prefs.settings.exportDirectory == directory) return;
      unawaited(prefs.keep(prefs.settings.copyWith(exportDirectory: directory)));
      onPrefsChanged();
    },
  ));
}
