import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart' hide RichText;
import 'package:mermaid_flutter/mermaid_flutter.dart' as mermaid;

import '../rich/rich_image.dart';
import '../rich/rich_source.dart';

const double answerImageWidth = 640;
const double answerTextSize = 16;
const double answerMathSize = 20;
const double answerPadding = 12;
const double answerGap = 8;
const double answerDiagramMaxScale = 2;

const _maxAnswerLength = 16384;

List<RichSpan>? planAnswer(String source) {
  if (source.length > _maxAnswerLength || '\$'.allMatches(source).length > 128) return null;
  final spans = scanRichSpans(source);
  if (spans.length > 96) return null;
  var formulas = 0;
  var diagrams = 0;
  var work = 0;
  for (final span in spans) {
    switch (span) {
      case RichMath(:final tex):
        if (++formulas > 32 || !safeFormula(tex)) return null;
        work += tex.length;
      case RichDiagram(:final source):
        if (++diagrams > 4 || !safeDiagram(source)) return null;
        work += source.length * 2;
      case RichText():
        continue;
    }
    if (work > 4096) return null;
  }
  return formulas + diagrams == 0 ? null : spans;
}

bool canRenderAnswer(String source) => planAnswer(source) != null;

typedef _Block = ({double height, void Function(ui.Canvas canvas, double y) paint});

int _latestAnswer = 0;

Future<RichImage?> renderAnswer(
  String source, {
  double width = answerImageWidth,
  double pixelRatio = 2,
  RichImageBounds bounds = const RichImageBounds(),
  ui.Color background = Colors.white,
  ui.Color ink = Colors.black,
}) {
  if (source.length > _maxAnswerLength) return Future.value();
  final request = ++_latestAnswer;
  return renderOnce(() async {
    if (request != _latestAnswer) return null;
    if (!bounds.valid || !width.isFinite || width < 64 || !pixelRatio.isFinite || pixelRatio < 0.25 || pixelRatio > 8) {
      return null;
    }
    final logicalWidth = math.min(width, bounds.width / pixelRatio);
    if (logicalWidth < 64) return null;
    final content = logicalWidth - 2 * answerPadding;
    final spans = planAnswer(source);
    if (spans == null) return null;
    final paragraphs = <TextPainter>[];
    final blocks = <_Block>[];
    final pixelWidth = (logicalWidth * pixelRatio).ceil();
    var height = 2 * answerPadding + answerGap * (spans.length - 1);

    _Block literal(String text) {
      final painter = TextPainter(
        text: TextSpan(
          text: text,
          style: TextStyle(fontSize: answerTextSize, color: ink, fontFamily: 'InstrumentSans', height: 1.4),
        ),
        textDirection: ui.TextDirection.ltr,
      );
      paragraphs.add(painter);
      painter.layout(maxWidth: content);
      return (height: painter.height, paint: (canvas, y) => painter.paint(canvas, ui.Offset(answerPadding, y)));
    }

    Future<_Block> measure(RichSpan span) async {
      switch (span) {
        case RichText(:final text):
          return literal(text);
        case RichMath(:final tex, :final display):
          final formula = Formula.fit(tex, display, answerMathSize, content, bounds.height / pixelRatio);
          if (formula != null) {
            try {
              await formula.preload();
            } catch (_) {
              return literal(source.substring(span.start, span.end));
            }
            final x = answerPadding + (display ? (content - formula.width) / 2 : 0);
            return (
              height: formula.height,
              paint: (canvas, y) => formula.paint(canvas, ui.Offset(x, y), ink, pixelRatio),
            );
          }
        case RichDiagram(source: final diagram):
          final scene = sceneFor(diagram);
          if (scene != null) {
            final scale = math.min(answerDiagramMaxScale, content / scene.size.width);
            if (scale >= richMermaidMinRatio) {
              final x = answerPadding + (content - scene.size.width * scale) / 2;
              return (
                height: scene.size.height * scale,
                paint: (canvas, y) {
                  canvas.save();
                  canvas.translate(x, y);
                  canvas.scale(scale);
                  mermaid.ScenePainter(scene).paint(canvas, ui.Size(scene.size.width, scene.size.height));
                  canvas.restore();
                },
              );
            }
          }
      }
      return literal(source.substring(span.start, span.end));
    }

    try {
      for (final span in spans) {
        if (request != _latestAnswer || height * pixelRatio >= bounds.height) return null;
        final block = await measure(span);
        if (!block.height.isFinite || block.height <= 0) return null;
        height += block.height;
        if (!bounds.accepts(pixelWidth, (height * pixelRatio).ceil())) return null;
        blocks.add(block);
      }
      if (request != _latestAnswer) return null;
      final image = await raster(pixelWidth, (height * pixelRatio).ceil(), (canvas) {
        canvas.scale(pixelRatio);
        canvas.drawColor(background, ui.BlendMode.src);
        var y = answerPadding;
        for (final block in blocks) {
          block.paint(canvas, y);
          y += block.height + answerGap;
        }
      });
      return request == _latestAnswer ? image : null;
    } finally {
      for (final painter in paragraphs) {
        painter.dispose();
      }
    }
  });
}
