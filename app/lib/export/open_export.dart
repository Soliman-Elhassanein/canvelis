import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/render/flutter_presenter.dart';
import '../canvas/render/frame_presenter.dart';
import '../canvas_prefs.dart';
import '../screens/canvas_toast.dart';
import '../src/rust/api.dart' show FrameOut;
import 'export_choice.dart';
import 'export_runner.dart';
import 'export_sheet.dart';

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
  required DrawPdf drawPdf,
  required PickSaveLocation pickLocation,
  required ShowCanvasToast onToast,
  required VoidCallback onPrefsChanged,
}) {
  final settings = prefs.settings;
  final snapshot = engine.exportSnapshot(viewport.width, viewport.height);
  final useScreen = !pages && !engine.listEmbeds().any((embed) => !embed.floating);
  final opening = useScreen && presenter is FlutterPresenter ? presenter.createExportPresenter() : null;
  final export = CanvasExport(
    snapshot: snapshot,
    pages: pages,
    overlap: settings.highlighterOverlap,
    drawPdf: drawPdf,
    screenPng: useScreen
        ? () => screenPng(opening ?? presenter, frame, viewport, overlap: settings.highlighterOverlap)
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
  ).whenComplete(() => opening?.dispose()));
}
