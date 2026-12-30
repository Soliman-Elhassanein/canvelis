import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../../settings.dart' show PageSizePreset;
import '../../src/rust/api.dart' show TypedPageOut;
import '../../theme/brand.dart' show BrandTokens, documentLine, documentSubtleInk, quoteColor;
import 'text_box.dart';
import 'text_marks.dart';

const typedPagePxPerMm = 96.0 / 25.4;
const typedPageSheetGap = 16.0;
const typedPageTrayInset = 20.0;
const typedPageSheetPadding = EdgeInsets.symmetric(horizontal: 40, vertical: 36);
const typedPageMissingImageHeight = 96.0;
const typedPageContinuousImageMaxHeight = 420.0;
const typedPageFarThreshold = 120.0;

typedef PageImageInfo = (int widthPx, int heightPx)?;

Size typedPagePresetSize(PageSizePreset preset) => Size(
  preset.shortMm * typedPagePxPerMm + 2 * typedPageTrayInset,
  preset.longMm * typedPagePxPerMm + 2 * typedPageTrayInset,
);

Size typedPageImageSize(PageImageInfo natural, double maxWidth, double maxHeight) {
  if (natural == null || natural.$1 <= 0 || natural.$2 <= 0) {
    return Size(math.max(1.0, maxWidth), typedPageMissingImageHeight);
  }
  final natW = natural.$1.toDouble();
  final natH = natural.$2.toDouble();
  final scale = math.min(1.0, math.min(maxWidth / natW, maxHeight / natH));
  return Size(math.max(1.0, natW * scale), math.max(1.0, natH * scale));
}

class PageImageSlice {
  const PageImageSlice({
    required this.assetId,
    required this.alt,
    required this.target,
    required this.rect,
    required this.missing,
    required this.sheet,
  });

  final int? assetId;
  final String alt;
  final String target;
  final Rect rect;
  final bool missing;
  final int sheet;
}

class PageTextSlice {
  const PageTextSlice({
    required this.block,
    required this.sheet,
    required this.origin,
    required this.clipLocal,
    required this.firstLine,
    required this.lastLine,
    required this.sourceDelta,
    this.marker = false,
  });

  final TextBlock block;
  final int sheet;
  final Offset origin;
  final Rect? clipLocal;
  final int firstLine;
  final int lastLine;
  final int sourceDelta;
  final bool marker;

  Rect get area {
    final clip = clipLocal;
    if (clip == null) return origin & block.painter.size;
    return Rect.fromLTWH(origin.dx, origin.dy + clip.top, block.painter.width, clip.height);
  }

  int sourceAt(Offset point) => block.sourceAt(point - origin) + sourceDelta;
}

class _PageBlock {
  _PageBlock({
    required this.raw,
    required this.kind,
    required this.level,
    required this.mark,
    required this.start,
    required this.end,
    required this.text,
    required this.lines,
    required this.listNumber,
    required this.localShapes,
    required this.imageSpec,
    required this.height,
    required this.gapAfter,
    this.isCode = false,
  });

  final String raw;
  final TextLineKind kind;
  final int level;
  final String mark;
  int start;
  int end;
  int sourceDelta = 0;
  final TextBlock? text;
  final List<ui.LineMetrics> lines;
  final TextBlock? listNumber;
  final List<TextShape> localShapes;
  final ({int? assetId, String alt, String target, Size size, bool missing})? imageSpec;
  final double height;
  final double gapAfter;
  final bool isCode;

  int placedSheet = 0;
  double placedY = 0;
  int endSheet = 0;
  double endY = 0;
  List<PageTextSlice> slices = const [];
  List<PageImageSlice> images = const [];
  List<TextShape> shapes = const [];

  void dispose() {
    text?.painter.dispose();
    listNumber?.painter.dispose();
  }
}

class TypedPageLayout {
  TypedPageLayout.fromPage(
    TypedPageOut page,
    double width, {
    required Color ink,
    required Color paper,
    Color? sheetColor,
    Color? lineColor,
    Color? subtleInk,
    bool showMarkdown = false,
    double minHeight = typedPageMinHeight,
    PageImageInfo Function(int assetId)? imageInfo,
  }) {
    update(
      page.text,
      showMarkdown: showMarkdown,
      width: width,
      ink: ink,
      paper: paper,
      sheetColor: sheetColor ?? paper,
      lineColor: lineColor ?? ink.withValues(alpha: 0.25),
      subtleInk: subtleInk ?? ink.withValues(alpha: 0.55),
      paperWidthMm: page.paperWidthMm,
      paperHeightMm: page.paperHeightMm,
      minHeight: minHeight,
      imageInfo: imageInfo,
    );
  }

  TypedPageLayout();

  static TypedPageLayout light(
    TypedPageOut page,
    double width, {
    PageImageInfo Function(int assetId)? imageInfo,
  }) {
    final t = BrandTokens.light;
    return TypedPageLayout.fromPage(
      page,
      width,
      ink: t.ink,
      paper: page.paperWidthMm == null ? Colors.white : t.desk,
      sheetColor: page.paperWidthMm == null ? Colors.white : t.sheetPlain,
      lineColor: documentLine,
      subtleInk: documentSubtleInk,
      imageInfo: imageInfo,
    );
  }

  double _width = 0;
  Color _ink = BrandTokens.light.ink;
  Color _paper = Colors.white;
  Color _sheetColor = Colors.white;
  Color _lineColor = documentLine;
  Color _subtleInk = documentSubtleInk;
  double? _paperWidthMm;
  double? _paperHeightMm;
  double _minHeight = typedPageMinHeight;
  final double _size = typedPageSize;

  final List<_PageBlock> _blocks = [];
  List<Rect> sheets = const [];
  List<TextShape> shapes = const [];
  List<PageTextSlice> slices = const [];
  List<PageImageSlice> images = const [];
  Size box = Size.zero;

  @visibleForTesting
  int lastShapedBlocks = 0;
  @visibleForTesting
  int lastPaginatedBlocks = 0;
  @visibleForTesting
  int get blockCount => _blocks.length;

  bool get paginated => _paperWidthMm != null && _paperHeightMm != null && _paperWidthMm! > 0 && _paperHeightMm! > 0;
  double get width => _width;
  Color get ink => _ink;
  Color get paper => _paper;
  Color get sheetColor => _sheetColor;
  Color get lineColor => _lineColor;
  Color get subtleInk => _subtleInk;
  double? get paperWidthMm => _paperWidthMm;
  double? get paperHeightMm => _paperHeightMm;

  String get plain => _blocks.map((b) => b.text?.text ?? (b.imageSpec != null ? b.imageSpec!.alt : '')).where((s) => s.isNotEmpty).join('\n');

  EdgeInsets get _padding => paginated ? typedPageSheetPadding : typedPagePadding;

  double get _sheetWidth => paginated ? math.max(1.0, _width - 2 * typedPageTrayInset) : _width;

  double get _sheetHeight => paginated ? math.max(120.0, _sheetWidth * (_paperHeightMm! / _paperWidthMm!)) : _minHeight;

  double get _contentWidth => math.max(1.0, _sheetWidth - _padding.horizontal);

  double get _contentHeight => paginated ? math.max(_size * 2, _sheetHeight - _padding.vertical) : double.infinity;

  Rect _sheetRect(int index) {
    if (!paginated) return Offset.zero & box;
    return Rect.fromLTWH(
      typedPageTrayInset,
      typedPageTrayInset + index * (_sheetHeight + typedPageSheetGap),
      _sheetWidth,
      _sheetHeight,
    );
  }

  void update(
    String text, {
    required double width,
    required Color ink,
    required Color paper,
    required Color sheetColor,
    required Color lineColor,
    required Color subtleInk,
    double? paperWidthMm,
    double? paperHeightMm,
    bool showMarkdown = false,
    double minHeight = typedPageMinHeight,
    PageImageInfo Function(int assetId)? imageInfo,
  }) {
    final safeWidth = math.max(1.0, width);
    final configChanged = _blocks.isEmpty ||
        _width != safeWidth ||
        _ink != ink ||
        _paper != paper ||
        _sheetColor != sheetColor ||
        _lineColor != lineColor ||
        _subtleInk != subtleInk ||
        _paperWidthMm != paperWidthMm ||
        _paperHeightMm != paperHeightMm ||
        _minHeight != minHeight;

    _width = safeWidth;
    _ink = ink;
    _paper = paper;
    _sheetColor = sheetColor;
    _lineColor = lineColor;
    _subtleInk = subtleInk;
    _paperWidthMm = paperWidthMm;
    _paperHeightMm = paperHeightMm;
    _minHeight = minHeight;

    final nextLines = showMarkdown ? textLines(text).map(asWritten).toList() : textLines(text);
    final maxImgHeight = paginated ? _contentHeight : typedPageContinuousImageMaxHeight;

    if (configChanged) {
      for (final block in _blocks) {
        block.dispose();
      }
      _blocks.clear();
      for (var i = 0; i < nextLines.length; i++) {
        _blocks.add(_shapeBlock(text, nextLines[i], i + 1 < nextLines.length ? nextLines[i + 1].kind : null, imageInfo, maxImgHeight));
      }
      lastShapedBlocks = nextLines.length;
      _paginateFrom(0, nextLines.length, stopAtStable: false);
      return;
    }

    var prefix = 0;
    while (prefix < _blocks.length && prefix < nextLines.length) {
      final old = _blocks[prefix];
      final line = nextLines[prefix];
      final raw = text.substring(line.start, line.end);
      final nextKind = prefix + 1 < nextLines.length ? nextLines[prefix + 1].kind : null;
      if (!_blockMatches(old, raw, line, nextKind, imageInfo, maxImgHeight)) break;
      prefix++;
    }

    var suffix = 0;
    while (suffix < _blocks.length - prefix && suffix < nextLines.length - prefix) {
      final old = _blocks[_blocks.length - 1 - suffix];
      final lineIdx = nextLines.length - 1 - suffix;
      final line = nextLines[lineIdx];
      final raw = text.substring(line.start, line.end);
      final nextKind = lineIdx + 1 < nextLines.length ? nextLines[lineIdx + 1].kind : null;
      if (!_blockMatches(old, raw, line, nextKind, imageInfo, maxImgHeight)) break;
      suffix++;
    }

    final middleEnd = nextLines.length - suffix;
    final oldMiddleEnd = _blocks.length - suffix;
    final shaped = <_PageBlock>[];
    for (var i = prefix; i < middleEnd; i++) {
      final nextKind = i + 1 < nextLines.length ? nextLines[i + 1].kind : null;
      shaped.add(_shapeBlock(text, nextLines[i], nextKind, imageInfo, maxImgHeight));
    }

    for (var i = prefix; i < oldMiddleEnd; i++) {
      _blocks[i].dispose();
    }
    _blocks.replaceRange(prefix, oldMiddleEnd, shaped);

    for (var i = middleEnd; i < _blocks.length; i++) {
      final line = nextLines[i];
      _blocks[i]
        ..sourceDelta += line.start - _blocks[i].start
        ..start = line.start
        ..end = line.end;
    }

    lastShapedBlocks = shaped.length;
    final suffixChanged = shaped.length != (oldMiddleEnd - prefix);
    if (prefix == _blocks.length && !suffixChanged && lastShapedBlocks == 0) {
      lastPaginatedBlocks = 0;
      return;
    }
    _paginateFrom(prefix, middleEnd, stopAtStable: true);
  }

  bool _blockMatches(
    _PageBlock old,
    String raw,
    TextLine line,
    TextLineKind? nextKind,
    PageImageInfo Function(int assetId)? imageInfo,
    double maxImgHeight,
  ) {
    if (old.raw != raw || old.kind != line.kind || old.level != line.level || old.mark != line.mark) {
      return false;
    }
    if (old.imageSpec case final spec?) {
      final parsed = parseImageLine(raw);
      if (parsed == null) return false;
      final info = parsed.assetId == null ? null : imageInfo?.call(parsed.assetId!);
      final size = typedPageImageSize(info, _contentWidth, maxImgHeight);
      final missing = info == null;
      if (spec.assetId != parsed.assetId || spec.size != size || spec.missing != missing) return false;
    }
    final expectedGap = _gapAfter(line.kind, nextKind, raw);
    return (old.gapAfter - expectedGap).abs() < 1e-6;
  }

  double _gapAfter(TextLineKind kind, TextLineKind? next, String raw) {
    if (kind == TextLineKind.fence || (raw.trim().isEmpty && kind != TextLineKind.code && kind != TextLineKind.image)) {
      return 0;
    }
    if (kind == TextLineKind.rule) return next == null ? 0 : _size * 0.3;
    final together = next == null ||
        kind == TextLineKind.item && next == TextLineKind.item ||
        kind == TextLineKind.code && next == TextLineKind.code;
    return together ? 0 : _size * 0.3;
  }

  _PageBlock _shapeBlock(
    String text,
    TextLine line,
    TextLineKind? nextKind,
    PageImageInfo Function(int assetId)? imageInfo,
    double maxImgHeight,
  ) {
    final raw = text.substring(line.start, line.end);
    final gap = _gapAfter(line.kind, nextKind, raw);
    if (line.kind == TextLineKind.fence) {
      return _PageBlock(
        raw: raw,
        kind: line.kind,
        level: line.level,
        mark: line.mark,
        start: line.start,
        end: line.end,
        text: null,
        lines: const [],
        listNumber: null,
        localShapes: const [],
        imageSpec: null,
        height: 0,
        gapAfter: 0,
      );
    }
    if (line.kind == TextLineKind.image) {
      final parsed = parseImageLine(raw)!;
      final info = parsed.assetId == null ? null : imageInfo?.call(parsed.assetId!);
      final size = typedPageImageSize(info, _contentWidth, maxImgHeight);
      final missing = info == null;
      return _PageBlock(
        raw: raw,
        kind: line.kind,
        level: line.level,
        mark: line.mark,
        start: line.start,
        end: line.end,
        text: null,
        lines: const [],
        listNumber: null,
        localShapes: const [],
        imageSpec: (assetId: parsed.assetId, alt: parsed.alt, target: parsed.target, size: size, missing: missing),
        height: size.height,
        gapAfter: math.max(gap, _size * 0.3),
      );
    }
    if (raw.trim().isEmpty && line.kind != TextLineKind.code) {
      return _PageBlock(
        raw: raw,
        kind: line.kind,
        level: line.level,
        mark: line.mark,
        start: line.start,
        end: line.end,
        text: null,
        lines: const [],
        listNumber: null,
        localShapes: const [],
        imageSpec: null,
        height: 0,
        gapAfter: 0,
      );
    }
    final readable = readableTextColor(_ink, _sheetColor);
    if (line.kind == TextLineKind.rule) {
      final thick = _size * 0.075;
      return _PageBlock(
        raw: raw,
        kind: line.kind,
        level: line.level,
        mark: line.mark,
        start: line.start,
        end: line.end,
        text: null,
        lines: const [],
        listNumber: null,
        localShapes: [
          (box: RRect.fromRectAndRadius(Rect.fromLTWH(0, _size * 0.5, _contentWidth, thick), Radius.zero), line: const [], color: readable.withValues(alpha: readable.a * 0.25), stroke: 0),
        ],
        imageSpec: null,
        height: _size + thick,
        gapAfter: gap,
      );
    }

    final code = line.kind == TextLineKind.code;
    final shown = StringBuffer();
    final parts = <TextPart>[];
    final sources = <int>[];
    for (final (:start, :end, :marks) in textParts(text, line)) {
      if (marks & greyMark != 0) continue;
      final from = shown.length;
      shown.write(text.substring(start, end));
      parts.add((start: from, end: shown.length, marks: marks));
      sources.add(start);
    }
    final words = shown.toString();
    final fromRight = !code && startsFromRight(words);
    final base = line.kind == TextLineKind.quote ? readable.withValues(alpha: readable.a * 0.72) : readable;
    final heading = line.kind == TextLineKind.heading ? line.level : 0;
    final lead = _size * switch (line.kind) {
      TextLineKind.item => 1.3 * (line.level + 1),
      TextLineKind.quote => 0.75,
      TextLineKind.code => 0.7 * codeScale,
      _ => 0,
    };
    final block = TextBlock(
      words,
      parts,
      (marks) => textBoxStyle(base, _size, heading: heading, marks: code ? codeText : marks),
      fromRight: fromRight,
      left: fromRight ? 0 : lead,
      right: fromRight || code ? lead : 0,
      sources: sources.isEmpty ? [line.start] : sources,
    );
    final ownWidth = math.max(1.0, _contentWidth - block.left - block.right);
    block.painter.layout(minWidth: ownWidth, maxWidth: ownWidth);
    final metrics = block.painter.computeLineMetrics();
    final localShapes = <TextShape>[];
    TextBlock? listNumber;

    if (code) {
      final padded = _size * codeScale * 0.5;
      localShapes.add((
        box: RRect.fromRectAndRadius(Rect.fromLTWH(0, -padded * 0.5, _contentWidth, block.painter.height + padded), Radius.circular(_size * 0.2)),
        line: const [],
        color: readable.withValues(alpha: readable.a * 0.08),
        stroke: 0,
      ));
    }
    if (line.kind == TextLineKind.quote) {
      final thick = _size * 0.15;
      localShapes.add((
        box: RRect.fromRectAndRadius(Rect.fromLTWH(block.fromRight ? _contentWidth - thick : 0, 0, thick, block.painter.height), Radius.zero),
        line: const [],
        color: quoteColor,
        stroke: 0,
      ));
    }
    if (line.kind == TextLineKind.item) {
      listNumber = _buildMark(block, line, readable, localShapes);
    }
    _buildGround(block, readable, localShapes, metrics);

    return _PageBlock(
      raw: raw,
      kind: line.kind,
      level: line.level,
      mark: line.mark,
      start: line.start,
      end: line.end,
      text: block,
      lines: metrics,
      listNumber: listNumber,
      localShapes: localShapes,
      imageSpec: null,
      height: block.painter.height,
      gapAfter: gap,
      isCode: code,
    );
  }

  TextBlock? _buildMark(TextBlock block, TextLine line, Color readable, List<TextShape> out) {
    final baseline = block.painter.computeDistanceToActualBaseline(TextBaseline.alphabetic);
    final gap = _size * 0.4;
    double start(double width) => block.fromRight ? _contentWidth - block.right + gap : block.left - gap - width;
    final todo = line.mark.startsWith('[');
    if (!todo && line.mark.length == 1) {
      final side = _size * 0.28;
      out.add((
        box: RRect.fromRectAndRadius(Rect.fromLTWH(start(side), baseline - _size * 0.36 - side / 2, side, side), Radius.circular(side / 2)),
        line: const [],
        color: readable,
        stroke: 0,
      ));
      return null;
    }
    if (!todo) {
      final number = TextBlock(line.mark, [(start: 0, end: line.mark.length, marks: 0)], (_) => textBoxStyle(readable, _size), fromRight: block.fromRight)
        ..painter.layout();
      number.at = Offset(start(number.painter.width), baseline - number.painter.computeDistanceToActualBaseline(TextBaseline.alphabetic));
      return number;
    }
    final side = _size * 0.68;
    final box = Rect.fromLTWH(start(side), baseline - _size * 0.71, side, side);
    out.add((box: RRect.fromRectAndRadius(box, Radius.circular(_size * 0.12)), line: const [], color: readable, stroke: _size * 0.075));
    if (line.mark == '[x]') {
      out.add((
        box: null,
        line: [box.topLeft + Offset(side * 0.22, side * 0.52), box.topLeft + Offset(side * 0.43, side * 0.72), box.topLeft + Offset(side * 0.79, side * 0.3)],
        color: readable,
        stroke: _size * 0.09,
      ));
    }
    return null;
  }

  void _buildGround(TextBlock block, Color readable, List<TextShape> out, List<ui.LineMetrics> metrics) {
    if (block.parts.every((part) => part.marks & groundMarks == 0)) return;
    if (block.parts.length == 1 && block.parts.single.marks == codeText && block.right > 0) return;
    if (metrics.isEmpty) return;
    for (final (:start, :end, :marks) in block.parts) {
      if (marks & groundMarks == 0) continue;
      for (final box in block.painter.getBoxesForSelection(TextSelection(baseOffset: start, extentOffset: end))) {
        var idx = 0;
        final mid = (box.top + box.bottom) / 2;
        while (idx + 1 < metrics.length && mid >= metrics[idx].baseline + metrics[idx].descent) {
          idx++;
        }
        final baseline = metrics[idx].baseline;
        Rect band(double above, double below, double beside) => Rect.fromLTRB(
          block.left + box.left - beside * block.size,
          baseline - above * block.size,
          block.left + box.right + beside * block.size,
          baseline + below * block.size,
        );
        final ink = block.style(marks).color!;
        addInlineShapes(out, marks, ink, band(0.95, 0.27, 0), block.size);
        if (marks & codeText != 0) {
          out.add((box: RRect.fromRectAndRadius(band(0.9, 0.3, 0.14), Radius.circular(_size * 0.2)), line: const [], color: readable.withValues(alpha: readable.a * 0.08), stroke: 0));
        }
        if (marks & struckText != 0) {
          out.add((box: RRect.fromRectAndRadius(band(0.33, -0.26, 0), Radius.zero), line: const [], color: ink, stroke: 0));
        }
      }
    }
  }

  void _paginateFrom(int startIndex, int stableAfter, {required bool stopAtStable}) {
    var sheet = startIndex > 0 ? _blocks[startIndex - 1].endSheet : 0;
    var y = startIndex > 0 ? _blocks[startIndex - 1].endY : 0.0;
    final contentHeight = _contentHeight;
    final pad = _padding;
    var paginatedCount = 0;

    for (var i = startIndex; i < _blocks.length; i++) {
      final block = _blocks[i];
      if (stopAtStable && i >= stableAfter && block.placedSheet == sheet && (block.placedY - y).abs() < 1e-6) {
        if (paginated) break;
        if (block.slices.isEmpty && block.images.isEmpty && block.shapes.isEmpty) break;
        break;
      }
      paginatedCount++;
      block.placedSheet = sheet;
      block.placedY = y;
      final outSlices = <PageTextSlice>[];
      final outImages = <PageImageSlice>[];
      final outShapes = <TextShape>[];

      if (block.height == 0 && block.imageSpec == null && block.text == null) {
        block
          ..endSheet = sheet
          ..endY = y
          ..slices = outSlices
          ..images = outImages
          ..shapes = outShapes;
        continue;
      }

      if (block.imageSpec case final spec?) {
        if (paginated && y > 0 && y + spec.size.height > contentHeight) {
          sheet++;
          y = 0;
        }
        final sheetOrigin = paginated
            ? Offset(typedPageTrayInset + pad.left, typedPageTrayInset + sheet * (_sheetHeight + typedPageSheetGap) + pad.top)
            : Offset(pad.left, pad.top);
        final rect = Rect.fromLTWH(sheetOrigin.dx, sheetOrigin.dy + y, spec.size.width, spec.size.height);
        outImages.add(PageImageSlice(
          assetId: spec.assetId,
          alt: spec.alt,
          target: spec.target,
          rect: rect,
          missing: spec.missing,
          sheet: sheet,
        ));
        y += spec.size.height + block.gapAfter;
      } else if (block.text == null) {
        if (paginated && y > 0 && y + block.height > contentHeight) {
          sheet++;
          y = 0;
        }
        final origin = paginated
            ? Offset(typedPageTrayInset + pad.left, typedPageTrayInset + sheet * (_sheetHeight + typedPageSheetGap) + pad.top + y)
            : Offset(pad.left, pad.top + y);
        for (final shape in block.localShapes) {
          outShapes.add(_shiftShape(shape, origin));
        }
        y += block.height + block.gapAfter;
      } else if (!paginated || block.lines.length <= 1 || y + block.height <= contentHeight) {
        if (paginated && y > 0 && y + block.height > contentHeight) {
          sheet++;
          y = 0;
        }
        final origin = paginated
            ? Offset(typedPageTrayInset + pad.left, typedPageTrayInset + sheet * (_sheetHeight + typedPageSheetGap) + pad.top + y)
            : Offset(pad.left, pad.top + y);
        final textBlock = block.text!;
        outSlices.add(PageTextSlice(
          block: textBlock,
          sheet: sheet,
          origin: origin + Offset(textBlock.left, 0),
          clipLocal: null,
          firstLine: 0,
          lastLine: math.max(0, block.lines.length - 1),
          sourceDelta: block.sourceDelta,
        ));
        if (block.listNumber case final number?) {
          outSlices.add(PageTextSlice(
            block: number,
            sheet: sheet,
            origin: origin + number.at,
            clipLocal: null,
            firstLine: 0,
            lastLine: 0,
            sourceDelta: 0,
            marker: true,
          ));
        }
        for (final shape in block.localShapes) {
          outShapes.add(_shiftShape(shape, origin));
        }
        y += block.height + block.gapAfter;
      } else {
        final metrics = block.lines;
        final textBlock = block.text!;
        var lineIndex = 0;
        while (lineIndex < metrics.length) {
          final sliceStartY = lineIndex == 0 ? 0.0 : metrics[lineIndex - 1].baseline + metrics[lineIndex - 1].descent;
          final firstEndY = metrics[lineIndex].baseline + metrics[lineIndex].descent;
          if (y > 0 && y + (firstEndY - sliceStartY) > contentHeight) {
            sheet++;
            y = 0;
          }
          var lastLine = lineIndex;
          while (lastLine + 1 < metrics.length) {
            final nextEndY = metrics[lastLine + 1].baseline + metrics[lastLine + 1].descent;
            if (y + (nextEndY - sliceStartY) > contentHeight) break;
            lastLine++;
          }
          final sliceEndY = lastLine + 1 == metrics.length
              ? textBlock.painter.height
              : metrics[lastLine].baseline + metrics[lastLine].descent;
          final sliceHeight = math.max(0.0, sliceEndY - sliceStartY);
          final sheetTop = typedPageTrayInset + sheet * (_sheetHeight + typedPageSheetGap) + pad.top;
          final origin = Offset(typedPageTrayInset + pad.left, sheetTop + y - sliceStartY);
          outSlices.add(PageTextSlice(
            block: textBlock,
            sheet: sheet,
            origin: origin + Offset(textBlock.left, 0),
            clipLocal: Rect.fromLTWH(-textBlock.left - 2, sliceStartY, _contentWidth + 4, sliceHeight),
            firstLine: lineIndex,
            lastLine: lastLine,
            sourceDelta: block.sourceDelta,
          ));
          if (lineIndex == 0) {
            if (block.listNumber case final number?) {
              outSlices.add(PageTextSlice(
                block: number,
                sheet: sheet,
                origin: origin + number.at,
                clipLocal: null,
                firstLine: 0,
                lastLine: 0,
                sourceDelta: 0,
                marker: true,
              ));
            }
          }
          for (final shape in block.localShapes) {
            if (shape.box case final rect?) {
              final band = Rect.fromLTWH(0, sliceStartY, _contentWidth, sliceHeight);
              final clipped = rect.outerRect.intersect(band);
              if (!clipped.isEmpty) {
                outShapes.add((box: RRect.fromRectAndRadius(clipped.shift(origin), rect.tlRadius), line: const [], color: shape.color, stroke: shape.stroke));
              }
            } else if (lineIndex == 0) {
              outShapes.add(_shiftShape(shape, origin));
            }
          }
          y += sliceHeight;
          lineIndex = lastLine + 1;
          if (lineIndex < metrics.length) {
            sheet++;
            y = 0;
          }
        }
        y += block.gapAfter;
      }

      block
        ..endSheet = sheet
        ..endY = y
        ..slices = outSlices
        ..images = outImages
        ..shapes = outShapes;
    }

    lastPaginatedBlocks = paginatedCount;
    _rebuildOutputs();
  }

  TextShape _shiftShape(TextShape shape, Offset by) => (
    box: shape.box?.shift(by),
    line: [for (final point in shape.line) point + by],
    color: shape.color,
    stroke: shape.stroke,
  );

  void _rebuildOutputs() {
    final allShapes = <TextShape>[];
    final allSlices = <PageTextSlice>[];
    final allImages = <PageImageSlice>[];
    final lastBlock = _blocks.lastOrNull;
    final sheetCount = paginated ? (lastBlock == null ? 1 : lastBlock.endSheet + 1) : 1;

    if (paginated) {
      final totalHeight = math.max(
        _minHeight,
        typedPageTrayInset * 2 + sheetCount * _sheetHeight + math.max(0, sheetCount - 1) * typedPageSheetGap,
      );
      box = Size(_width, totalHeight);
      sheets = [for (var i = 0; i < sheetCount; i++) _sheetRect(i)];
    } else {
      final endY = lastBlock == null ? 0.0 : lastBlock.endY;
      box = Size(_width, math.max(_minHeight, _padding.top + endY + _padding.bottom));
      sheets = [Offset.zero & box];
    }

    for (final block in _blocks) {
      if (block.sourceDelta != 0 && block.slices.isNotEmpty) {
        block.slices = [
          for (final slice in block.slices)
            PageTextSlice(
              block: slice.block,
              sheet: slice.sheet,
              origin: slice.origin,
              clipLocal: slice.clipLocal,
              firstLine: slice.firstLine,
              lastLine: slice.lastLine,
              sourceDelta: slice.marker ? 0 : block.sourceDelta,
              marker: slice.marker,
            ),
        ];
      }
      allShapes.addAll(block.shapes);
      allSlices.addAll(block.slices);
      allImages.addAll(block.images);
    }
    shapes = allShapes;
    slices = allSlices;
    images = allImages;
  }

  List<TextShape> backgroundShapes() {
    final out = <TextShape>[];
    out.add((box: RRect.fromRectAndRadius(Offset.zero & box, Radius.zero), line: const [], color: _paper, stroke: 0));
    if (paginated) {
      for (final rect in sheets) {
        out.add((box: RRect.fromRectAndRadius(rect, Radius.zero), line: const [], color: _sheetColor, stroke: 0));
        out.add((box: RRect.fromRectAndRadius(rect, Radius.zero), line: const [], color: _lineColor, stroke: 1));
      }
    }
    return out;
  }

  int? sourceAt(Offset point) {
    final candidates = slices.where((slice) => !slice.marker);
    for (final slice in candidates) {
      final area = slice.area;
      if (point.dy >= area.top && point.dy < area.bottom) {
        return slice.sourceAt(point);
      }
    }
    return candidates.lastOrNull?.sourceAt(point);
  }

  void paint(
    Canvas canvas, {
    Rect? seen,
    ui.Image? Function(int assetId, double side)? imageOf,
    bool farPreview = false,
    String? title,
    Size? previewSize,
    bool includeBackground = true,
  }) {
    if (farPreview) {
      _paintFarPreview(canvas, title ?? 'Page', previewSize ?? box, imageOf: imageOf);
      return;
    }
    if (includeBackground) {
      canvas.drawRect(Offset.zero & box, Paint()..color = _paper);
      if (paginated) {
        final shadow = Paint()..color = _ink.withValues(alpha: 0.08);
        final border = Paint()
          ..color = _lineColor
          ..style = PaintingStyle.stroke
          ..strokeWidth = 1;
        final sheetFill = Paint()..color = _sheetColor;
        for (final rect in sheets) {
          if (seen != null && !rect.overlaps(seen)) continue;
          canvas.drawRect(rect.shift(const Offset(0, 2)), shadow);
          canvas.drawRect(rect, sheetFill);
          canvas.drawRect(rect, border);
        }
      }
    }
    for (final (:box, :line, :color, :stroke) in shapes) {
      if (seen != null && box != null && !box.outerRect.overlaps(seen)) continue;
      final paint = Paint()..color = color;
      if (stroke > 0) {
        paint
          ..style = PaintingStyle.stroke
          ..strokeWidth = stroke
          ..strokeCap = StrokeCap.round
          ..strokeJoin = StrokeJoin.round;
      }
      if (box != null) {
        canvas.drawRRect(box, paint);
      } else {
        canvas.drawPath(Path()..addPolygon(line, false), paint);
      }
    }
    for (final slice in slices) {
      if (seen != null && !slice.area.overlaps(seen)) continue;
      if (slice.clipLocal case final clip?) {
        canvas.save();
        canvas.clipRect(clip.shift(slice.origin));
        slice.block.painter.paint(canvas, slice.origin);
        canvas.restore();
      } else {
        slice.block.painter.paint(canvas, slice.origin);
      }
    }
    for (final image in images) {
      if (seen != null && !image.rect.overlaps(seen)) continue;
      paintPageImage(canvas, image, imageOf, ink: _ink, subtle: _subtleInk, line: _lineColor, fill: _paper);
    }
  }

  void _paintFarPreview(Canvas canvas, String title, Size target, {ui.Image? Function(int assetId, double side)? imageOf}) {
    final firstSheet = sheets.isEmpty ? (Offset.zero & box) : sheets.first;
    final drawRect = Offset.zero & target;
    canvas.drawRect(drawRect, Paint()..color = _sheetColor);
    canvas.drawRect(
      drawRect,
      Paint()
        ..color = _lineColor
        ..style = PaintingStyle.stroke
        ..strokeWidth = math.max(1.0, target.width * 0.015),
    );
    final padX = target.width * 0.1;
    var y = target.width * 0.12;
    final heading = TextPainter(
      text: TextSpan(
        text: title,
        style: TextStyle(
          fontFamily: textFamily,
          fontSize: math.max(12.0, target.width * 0.12),
          fontWeight: FontWeight.w700,
          color: _ink,
        ),
      ),
      maxLines: 1,
      ellipsis: '...',
      textDirection: startsFromRight(title) ? TextDirection.rtl : TextDirection.ltr,
    )..layout(maxWidth: math.max(1.0, target.width - 2 * padX));
    heading.paint(canvas, Offset(padX, y));
    y += heading.height + target.width * 0.06;
    heading.dispose();

    final barPaint = Paint()..color = _lineColor;
    final firstImage = images.where((img) => img.sheet == 0).firstOrNull;
    for (var i = 0; i < 4; i++) {
      final lineH = math.max(3.0, target.width * 0.035);
      if (y + lineH > target.height - padX) break;
      final lineW = (target.width - 2 * padX) * (i == 2 ? 0.68 : i == 3 ? 0.82 : 1.0);
      canvas.drawRRect(RRect.fromRectAndRadius(Rect.fromLTWH(padX, y, lineW, lineH), Radius.circular(lineH / 2)), barPaint);
      y += lineH + target.width * 0.045;
    }
    if (firstImage != null && y + target.width * 0.14 < target.height - padX) {
      final aspect = firstImage.rect.height / math.max(1.0, firstImage.rect.width);
      final targetW = math.max(1.0, target.width - 2 * padX);
      final targetH = math.min(target.height - y - padX, math.max(1.0, targetW * aspect));
      final dest = Rect.fromLTWH(padX, y, targetW, targetH);
      final img = firstImage.assetId == null || firstImage.missing ? null : imageOf?.call(firstImage.assetId!, firstSheet.width);
      if (img != null) {
        canvas.drawImageRect(img, Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()), dest, Paint());
      } else {
        canvas.drawRect(dest, Paint()..color = _paper);
      }
    }
  }

  void dispose() {
    for (final block in _blocks) {
      block.dispose();
    }
    _blocks.clear();
  }
}

void paintPageImage(
  Canvas canvas,
  PageImageSlice image,
  ui.Image? Function(int assetId, double side)? imageOf, {
  required Color ink,
  required Color subtle,
  required Color line,
  required Color fill,
}) {
  final id = image.assetId;
  final img = id == null || image.missing ? null : imageOf?.call(id, image.rect.longestSide);
  if (img != null) {
    canvas.drawImageRect(
      img,
      Rect.fromLTWH(0, 0, img.width.toDouble(), img.height.toDouble()),
      image.rect,
      Paint()..filterQuality = FilterQuality.medium,
    );
    return;
  }
  final rect = image.rect;
  final radius = Radius.circular(8);
  final rrect = RRect.fromRectAndRadius(rect, radius);
  canvas.drawRRect(rrect, Paint()..color = fill);
  canvas.drawRRect(
    rrect,
    Paint()
      ..color = line
      ..style = PaintingStyle.stroke
      ..strokeWidth = 1.5,
  );
  final label = image.alt.isNotEmpty ? 'Missing picture: ${image.alt}' : 'Missing picture';
  final painter = TextPainter(
    text: TextSpan(
      text: label,
      style: TextStyle(fontFamily: textFamily, fontSize: 13, color: subtle),
    ),
    maxLines: 2,
    ellipsis: '...',
    textDirection: startsFromRight(label) ? TextDirection.rtl : TextDirection.ltr,
  )..layout(maxWidth: math.max(1.0, rect.width - 28));
  painter.paint(canvas, Offset(rect.left + (rect.width - painter.width) / 2, rect.top + (rect.height - painter.height) / 2));
  painter.dispose();
}
