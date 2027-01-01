import 'dart:async';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart' show Colors;
import 'package:mermaid_core/mermaid_core.dart' as core;
import 'package:mermaid_flutter/mermaid_flutter.dart' as mermaid;
import 'package:val_latex/val_latex.dart' as tex;
import 'package:val_latex_flutter/val_latex_flutter.dart' as texui;

const int richImageMaxSide = 4096;
const _maxPixels = 8 * 1024 * 1024;
const _maxFormulaLength = 1024;
const _maxDiagramLength = 2048;

final class RichImage {
  const RichImage(this.bytes, this.width, this.height);

  final Uint8List bytes;
  final int width;
  final int height;
}

const double richMathMinScale = 0.4;
const double richMermaidMinRatio = 0.25;

final class RichImageBounds {
  const RichImageBounds({this.maxWidth = 2048, this.maxHeight = 2048});

  final double maxWidth;
  final double maxHeight;
}

extension RasterBudget on RichImageBounds {
  bool get valid => maxWidth.isFinite && maxHeight.isFinite && maxWidth >= 1 && maxHeight >= 1;
  double get width => math.min(maxWidth, richImageMaxSide.toDouble()).floorToDouble();
  double get height => math.min(maxHeight, richImageMaxSide.toDouble()).floorToDouble();

  bool accepts(int w, int h) => w > 0 && h > 0 && w <= width && h <= height && w * h <= _maxPixels;
}

final _unsafeFormula = RegExp(
  r'\\(?:includegraphics|href|url|html\w*|def|edef|gdef|xdef|newcommand|renewcommand|require|scalebox|resizebox)\b'
  r'|\d{4,}\s*(?:em|ex|pt|px|cm|mm|in|mu)\b|\*\s*\{\s*\d+\s*\}\s*\{',
);

bool safeFormula(String text) =>
    text.length <= _maxFormulaLength &&
    text.trim().isNotEmpty &&
    !_unsafeFormula.hasMatch(text);

bool safeDiagram(String text) {
  if (text.length > _maxDiagramLength || text.trim().isEmpty) return false;
  if (RegExp(r'%%|@\s*\{|\$\$|\\|<[/a-zA-Z]|\b(?:click|href|style|classDef|linkStyle|callback|javascript|https?|file)\b',
          caseSensitive: false)
      .hasMatch(text)) {
    return false;
  }
  if (RegExp(r'\bsubgraph\b', caseSensitive: false).allMatches(text).length > 8) return false;
  if ('&'.allMatches(text).length > 8 || RegExp(r'[\r\n;]').allMatches(text).length > 96) return false;
  return RegExp(r'[\w\u0080-\uffff]+|[^\s\w]').allMatches(text).length <= 256;
}

bool _supportedDiagram(String text) =>
    RegExp(r'^\s*(?:flowchart|graph|sequenceDiagram|stateDiagram(?:-v2)?|classDiagram(?:-v2)?|erDiagram|mindmap|pie)(?:\s|;|$)',
            caseSensitive: false)
        .hasMatch(text);

core.RenderScene? sceneFor(String source) {
  if (!safeDiagram(source) || !_supportedDiagram(source)) return null;
  try {
    final scene = core.Mermaid(measurer: const mermaid.FlutterTextMeasurer()).render(source);
    final size = scene.size;
    if (!size.width.isFinite || !size.height.isFinite || size.width <= 0 || size.height <= 0 ||
        size.width > 16384 || size.height > 16384) {
      return null;
    }
    return scene;
  } catch (_) {
    return null;
  }
}

final class Formula {
  Formula._(this.layout, this.size, this.width, this.height, this.baseline);

  final tex.MathLayout layout;
  final double size;
  final double width;
  final double height;
  final double baseline;

  static Formula? fit(String source, bool display, double fontSize, double width, double height) {
    if (!safeFormula(source) || width <= 0 || height <= 0 || !fontSize.isFinite || fontSize < 1 || fontSize > 256) {
      return null;
    }
    try {
      final parsed = tex.parseLatex(source, options: const tex.ParseOptions(
        maxTokens: 2048,
        maxNodes: 512,
        maxExpand: 128,
        maxNesting: 24,
        maxSize: 32,
        timeBudget: Duration(milliseconds: 50),
      ));
      if (parsed.diagnostics.any((d) => d.severity == tex.Severity.error || d.code == 'dimensionTooLarge')) return null;
      final layout = tex.layoutFormula(
        parsed,
        options: tex.LayoutOptions(displayMode: display, maxWidth: display ? width / fontSize : null),
      );
      final w = texui.RenderMath.naturalWidthOf(layout, fontSize);
      final ascent = texui.RenderMath.baselineOf(layout, fontSize);
      final h = ascent + texui.RenderMath.depthOf(layout, fontSize);
      if (!w.isFinite || !h.isFinite || w <= 0 || h <= 0 || !ascent.isFinite) return null;
      final scale = math.min(1.0, math.min(width / w, height / h));
      if (scale < richMathMinScale) return null;
      return Formula._(layout, fontSize * scale, math.min(width, w * scale), math.min(height, h * scale), ascent * scale);
    } catch (_) {
      return null;
    }
  }

  Future<void> preload() => texui.MathPainter.preloadFontsOf([
    ...layout.items,
    for (final number in layout.equationNumbers) ...number.box.items,
  ]);

  void paint(ui.Canvas canvas, ui.Offset at, ui.Color color, double ratio) {
    final painter = texui.MathPainter(texui.mathShaperFor(const texui.MathTextFonts()));
    final origin = at.translate(0, baseline);
    final left = layout.leqno != layout.rtl;
    painter.paint(
      canvas,
      left ? origin.translate(width - layout.width * size, 0) : origin,
      layout.items,
      fontSize: size,
      color: color,
      devicePixelRatio: ratio,
    );
    for (final number in layout.equationNumbers) {
      painter.paint(
        canvas,
        origin.translate(left ? 0 : width - number.box.width * size, number.baseline * size),
        number.box.items,
        fontSize: size,
        color: color,
        devicePixelRatio: ratio,
      );
    }
  }
}

Future<RichImage?> raster(int width, int height, void Function(ui.Canvas) paint) async {
  if (width <= 0 || height <= 0 || width > richImageMaxSide || height > richImageMaxSide ||
      width * height > _maxPixels) {
    return null;
  }
  final recorder = ui.PictureRecorder();
  ui.Picture? picture;
  ui.Image? image;
  try {
    paint(ui.Canvas(recorder));
    picture = recorder.endRecording();
    image = await picture.toImage(width, height);
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data == null ? null : RichImage(Uint8List.sublistView(data), width, height);
  } finally {
    image?.dispose();
    picture?.dispose();
    if (recorder.isRecording) recorder.endRecording().dispose();
  }
}

Future<void>? _last;
int _queued = 0;

Future<RichImage?> renderOnce(Future<RichImage?> Function() render) async {
  if (_queued >= 40) return null;
  final previous = _last;
  final done = Completer<void>();
  _last = done.future;
  _queued++;
  try {
    if (previous != null) await previous;
    return await render();
  } catch (_) {
    return null;
  } finally {
    _queued--;
    if (_last == done.future) _last = null;
    done.complete();
  }
}

Future<RichImage?> renderMathImage(
  String source, {
  bool display = true,
  double fontSize = 22,
  ui.Color color = Colors.black,
  RichImageBounds bounds = const RichImageBounds(),
}) {
  if (source.length > _maxFormulaLength) return Future.value();
  return renderOnce(() async {
    if (!bounds.valid) return null;
    final formula = Formula.fit(source, display, fontSize, bounds.width - 16, bounds.height - 16);
    if (formula == null) return null;
    final w = formula.width.ceil() + 16;
    final h = formula.height.ceil() + 16;
    if (!bounds.accepts(w, h)) return null;
    await formula.preload();
    return raster(w, h, (canvas) => formula.paint(canvas, const ui.Offset(8, 8), color, 1));
  });
}

Future<RichImage?> renderMermaidImage(
  String source, {
  double pixelRatio = 2,
  RichImageBounds bounds = const RichImageBounds(),
}) {
  if (source.length > _maxDiagramLength) return Future.value();
  return renderOnce(() async {
    if (!bounds.valid || !pixelRatio.isFinite || pixelRatio < richMermaidMinRatio) return null;
    final scene = sceneFor(source);
    if (scene == null) return null;
    final width = scene.size.width;
    final height = scene.size.height;
    final fit = math.min(bounds.width / width, bounds.height / height);
    final area = math.sqrt(_maxPixels / (width * height));
    var ratio = math.min(math.min(pixelRatio, 8.0), math.min(fit, area));
    if ((width * ratio).ceil() * (height * ratio).ceil() > _maxPixels) {
      ratio = math.min((width * ratio).floor() / width, (height * ratio).floor() / height);
    }
    if (width * ratio > bounds.width || height * ratio > bounds.height) ratio *= 1 - 1e-12;
    if (ratio < richMermaidMinRatio) return null;
    final w = (width * ratio).ceil();
    final h = (height * ratio).ceil();
    if (!bounds.accepts(w, h)) return null;
    final bytes = await mermaid.renderSceneToPng(scene, pixelRatio: ratio);
    return RichImage(bytes, w, h);
  });
}
