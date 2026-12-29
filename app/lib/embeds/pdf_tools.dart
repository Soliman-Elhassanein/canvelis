import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/rust_engine.dart';
import '../canvas/app/canvas_controller.dart';
import '../canvas/app/values.dart';
import '../canvas/render/frame_owner.dart';
import '../canvas_prefs.dart';
import '../settings.dart';
import 'pdf_reading.dart' show PdfPen;
import 'pdf_pages_view.dart' show PdfPress, pdfPenButton;

class PdfTools {
  PdfTools({required this.engine, required this.controller, required this.prefs, required this.canvasIdHex, required this.accepts,
      required this.frames});

  final RustEngine engine;
  final CanvasController controller;
  final CanvasPrefs prefs;
  final String? Function() canvasIdHex;
  final bool Function(PointerDownEvent event) accepts;
  final FrameOwner frames;

  late Map<int, PdfTool> _own = _here(_kept);

  Map<int, PdfTool> get _kept => prefs.settings.pdfTools[canvasIdHex()] ?? const {};

  Map<int, PdfTool> _here(Map<int, PdfTool> tools) => {
    for (final MapEntry(key: id, value: tool) in tools.entries)
      if (engine.pdfEmbed(id) != null) id: tool,
  };

  final _expanded = <int, PdfTool>{};

  void forgetCollapsed() => _expanded.removeWhere((id, _) => engine.pdfEmbed(id)?.fullLength != true);

  PdfTool chosen(int id) => engine.pdfEmbed(id)?.fullLength == true
      ? _expanded[id] ?? PdfTool.canvas
      : _own[id] ?? prefs.settings.defaultPdfTool;

  void choose(int id, PdfTool tool) {
    if (engine.pdfEmbed(id)?.fullLength == true) {
      _expanded[id] = tool;
    } else {
      _own[id] = tool;
      _keep();
    }
    frames.changed(FrameReason.tools);
  }

  void forgetDeleted() {
    _own = _here(_own);
    if (!mapEquals(_own, _kept)) _keep();
  }

  void _keep() {
    final canvas = canvasIdHex();
    if (canvas == null) return;
    final tools = {...prefs.settings.pdfTools, canvas: {..._own}}..removeWhere((_, tools) => tools.isEmpty);
    unawaited(prefs.keep(prefs.settings.copyWith(pdfTools: tools)));
  }

  PdfTool? _inHand(int id) => switch (chosen(id)) {
    PdfTool.canvas when controller.handSelected || controller.tool == CanvasTool.shape => null,
    PdfTool.canvas => switch (controller.tool) {
      CanvasTool.select => PdfTool.select,
      CanvasTool.draw => PdfTool.pen,
      CanvasTool.highlight => PdfTool.highlighter,
      _ => PdfTool.eraser,
    },
    final own => own,
  };

  PdfPress press(int id, PointerDownEvent event) {
    if (pdfPenButton(event) || !accepts(event)) return PdfPress.ignore;
    if (event.kind == PointerDeviceKind.mouse && event.buttons & kMiddleMouseButton != 0) return PdfPress.scroll;
    return switch (_inHand(id)) {
      null => PdfPress.scroll,
      PdfTool.hand => PdfPress.hand,
      PdfTool.select => PdfPress.select,
      _ when event.kind == PointerDeviceKind.touch => PdfPress.scroll,
      PdfTool.eraser => PdfPress.erase,
      _ when event.kind == PointerDeviceKind.stylus && chosen(id) == PdfTool.canvas && prefs.settings.holdToErase =>
        PdfPress.holdToErase,
      _ => PdfPress.draw,
    };
  }

  MouseCursor cursor(int id) => switch (_inHand(id)) {
    null || PdfTool.hand => SystemMouseCursors.grab,
    PdfTool.select => SystemMouseCursors.text,
    _ => SystemMouseCursors.precise,
  };

  PdfPen pen(int id) => _pen(_inHand(id) == PdfTool.highlighter);

  PdfPen get dockPen => _pen(controller.tool == CanvasTool.highlight);

  PdfPen _pen(bool highlighter) {
    final settings = prefs.settings;
    return highlighter
        ? (color: settings.highlighterColor, width: settings.highlighterWidth, highlighter: true)
        : (color: settings.penColor, width: settings.penWidth, highlighter: false);
  }
}
