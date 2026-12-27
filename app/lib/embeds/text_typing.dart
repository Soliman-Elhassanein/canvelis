import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/values.dart' show TextContent;
import '../canvas/render/text_box.dart';
import '../canvas/render/text_marks.dart';
import '../canvas/render/typed_page_layout.dart';
import '../theme/brand.dart' show BrandTokens;

const mostTypedLetters = 60000;
const _caretGap = 1.0;
const _hint = 'Type here';

class MarkdownTyping extends TextEditingController {
  MarkdownTyping(String text, {required Color color, required this.size, this.imageSize})
    : _base = textBoxStyle(color, size),
      super.fromValue(TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length)));

  Color get color => _base.color!;
  final double size;
  final Size? Function(int? assetId, String target)? imageSize;

  String? _read;
  List<TextLine> _lines = const [];
  ({String text, TextRange composing, TextSpan span})? _shown;
  Map<(String, TextLineKind, int), double> _widths = {};
  Map<(String, TextLineKind, int, double), TextSpan> _lineCache = {};
  TextStyle _base;
  final _styles = <(bool, int, int, bool, double), TextStyle?>{};

  TextStyle? _styleOf(TextLine line, int marks, {bool under = false, double? lineHeight}) {
    final quote = line.kind == TextLineKind.quote;
    final heading = line.kind == TextLineKind.heading ? line.level : 0;
    final h = lineHeight ?? 0;
    return _styles.putIfAbsent((quote, heading, marks, under, h), () {
      final style = textBoxStyle(quote ? color.withValues(alpha: color.a * 0.72) : color, size, marks: marks, heading: heading);
      T? own<T>(T? Function(TextStyle style) of) => of(style) == of(_base) ? null : of(style);
      final change = TextStyle(
        color: own((style) => style.color),
        fontFamily: own((style) => style.fontFamily),
        fontFamilyFallback: style.fontFamily == _base.fontFamily ? null : style.fontFamilyFallback,
        fontSize: own((style) => style.fontSize),
        height: h > 0 ? h : own((style) => style.height),
        fontWeight: own((style) => style.fontWeight),
        fontStyle: own((style) => style.fontStyle),
        decoration: under ? TextDecoration.underline : null,
      );
      return change == const TextStyle() ? null : change;
    });
  }

  List<TextLine> get lines {
    if (_read != text) {
      _read = text;
      _lines = textLines(text);
    }
    return _lines;
  }

  double _imageHeightOf(TextLine line) {
    if (line.kind != TextLineKind.image || imageSize == null) return 0;
    final parsed = parseImageLine(text.substring(line.start, line.end));
    if (parsed == null) return 0;
    final reserved = imageSize!(parsed.assetId, parsed.target);
    if (reserved == null) return 0;
    return math.max(1.4, (reserved.height + 24) / size);
  }

  void clearLineCache() {
    _lineCache = {};
    _shown = null;
    notifyListeners();
  }

  double widest(double most) {
    final widths = <(String, TextLineKind, int), double>{};
    var widest = 0.0;
    for (final line in lines) {
      final words = text.substring(line.start, line.end);
      if (words.length * size * 0.25 > most) return most;
      final key = (words, line.kind, line.level);
      widest = math.max(widest, widths[key] ??= _widths[key] ?? _measure(line));
    }
    _widths = widths;
    return math.min(widest, most);
  }

  double _measure(TextLine line) {
    final painter = TextPainter(
      text: TextSpan(style: _base, children: _spans(line, TextRange.empty, _imageHeightOf(line))),
      textDirection: TextDirection.ltr,
    )..layout();
    final width = painter.maxIntrinsicWidth;
    painter.dispose();
    return width;
  }

  List<TextSpan> _spans(TextLine line, TextRange composing, double lineHeight) => [
    for (final (:start, :end, :marks) in textParts(text, line))
      for (final (from, to) in [
        (start, math.min(end, composing.start)),
        (math.max(start, composing.start), math.min(end, composing.end)),
        (math.max(start, composing.end), end),
      ])
        if (from < to)
          TextSpan(
            text: text.substring(from, to),
            style: _styleOf(
              line,
              marks,
              under: from >= composing.start && to <= composing.end,
              lineHeight: lineHeight > 0 ? lineHeight : null,
            ),
          ),
  ];

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    if (style?.color case final ink? when ink != color) {
      _base = textBoxStyle(ink, size);
      _styles.clear();
      _lineCache.clear();
      _shown = null;
    }
    final under = withComposing && value.isComposingRangeValid && !value.composing.isCollapsed
        ? value.composing
        : TextRange.collapsed(text.length);
    if (_shown case (:final text, :final composing, :final span) when text == this.text && composing == under) return span;
    final nextCache = <(String, TextLineKind, int, double), TextSpan>{};
    final children = <InlineSpan>[];
    for (final (index, line) in lines.indexed) {
      if (index > 0) children.add(TextSpan(text: '\n', style: _styleOf(lines[index - 1], 0)));
      final lineHeight = _imageHeightOf(line);
      final touchesComposing = line.start < under.end && line.end > under.start;
      if (touchesComposing) {
        children.addAll(_spans(line, TextRange(start: under.start, end: under.end), lineHeight));
      } else {
        final raw = text.substring(line.start, line.end);
        final key = (raw, line.kind, line.level, lineHeight);
        final span = nextCache[key] ??= _lineCache[key] ?? TextSpan(children: _spans(line, TextRange.empty, lineHeight));
        children.add(span);
      }
    }
    _lineCache = nextCache;
    final span = TextSpan(style: _base, children: children);
    _shown = (text: text, composing: under, span: span);
    return span;
  }
}

String plainLines(String text) => text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

class _LineEnds extends TextInputFormatter {
  const _LineEnds();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final TextEditingValue(:text, :selection) = newValue;
    if (!text.contains('\r')) return newValue;
    int at(int offset) => offset < 0 ? offset : plainLines(text.substring(0, offset)).length;
    return TextEditingValue(
      text: plainLines(text),
      selection: selection.copyWith(baseOffset: at(selection.baseOffset), extentOffset: at(selection.extentOffset)),
    );
  }
}

class _Lists extends TextInputFormatter {
  const _Lists();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final at = newValue.selection.baseOffset;
    final before = oldValue.selection;
    if (!newValue.selection.isCollapsed || !before.isValid || at != before.start + 1 || newValue.text[at - 1] != '\n' ||
        newValue.text.length != oldValue.text.length - (before.end - before.start) + 1) {
      return newValue;
    }
    final line = textLines(oldValue.text).lastWhere((line) => line.start <= before.start);
    if (line.kind != TextLineKind.item || before.start < line.words) return newValue;
    if (oldValue.text.substring(line.words, line.end).trim().isEmpty) {
      return TextEditingValue(
        text: newValue.text.replaceRange(line.start, at, ''),
        selection: TextSelection.collapsed(offset: line.start),
      );
    }
    final mark = listMark.firstMatch(oldValue.text.substring(line.start, line.end))!;
    final number = mark[3];
    final next = '${mark[1]}${number == null ? mark[2] : '${int.parse(number) + 1}.'} ${mark[4] == null ? '' : '[ ] '}';
    return TextEditingValue(
      text: newValue.text.replaceRange(at, at, next),
      selection: TextSelection.collapsed(offset: at + next.length),
    );
  }
}

class _Room extends TextInputFormatter {
  const _Room(this.onFull);

  final VoidCallback onFull;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    if (newValue.text.length <= mostTypedLetters) return newValue;
    onFull();
    return oldValue;
  }
}

class TypedText {
  TypedText({
    this.id,
    this.background,
    this.isPage = false,
    List<int> images = const [],
    this.paperWidthMm,
    this.paperHeightMm,
    this.minHeight = 0,
    this.storedWidth,
    this.imageInfo,
    String text = '',
    required this.color,
    required this.size,
    required this.wrap,
    required this.width,
  }) : images = List<int>.of(images),
       typing = MarkdownTyping(
         text,
         color: readableTextColor(Color(color), background),
         size: size,
         imageSize: isPage && imageInfo != null
             ? (assetId, _) {
                 final info = assetId == null ? null : imageInfo(assetId);
                 final maxW = math.max(
                   1.0,
                   width - (paperWidthMm != null ? 2 * typedPageTrayInset + typedPageSheetPadding.horizontal : typedPagePadding.horizontal),
                 );
                 final maxH = paperWidthMm != null && paperHeightMm != null && paperWidthMm > 0
                     ? math.max(size * 2, (width - 2 * typedPageTrayInset) * (paperHeightMm / paperWidthMm) - typedPageSheetPadding.vertical)
                     : typedPageContinuousImageMaxHeight;
                 return typedPageImageSize(info, maxW, maxH);
               }
             : null,
       );

  final int? id;
  final Color? background;
  final bool isPage;
  final List<int> images;
  final double? paperWidthMm;
  final double? paperHeightMm;
  final double minHeight;
  final double? storedWidth;
  final PageImageInfo Function(int assetId)? imageInfo;
  final int color;
  final double size;
  double wrap;
  double width;
  final MarkdownTyping typing;
  final undo = UndoHistoryController();
  final focus = FocusNode(debugLabel: 'text box');

  bool get paginated => paperWidthMm != null && paperHeightMm != null && paperWidthMm! > 0 && paperHeightMm! > 0;

  EdgeInsets get padding => isPage ? (paginated ? typedPageSheetPadding : typedPagePadding) : textBoxPadding;

  double get shownWidth => isPage
      ? width
      : wrap == 0
      ? width
      : math.max(textBoxSize * 4 + textBoxPadding.horizontal,
          math.min(wrap, typing.widest(wrap).ceilToDouble() + textBoxPadding.horizontal));

  bool get empty => typing.text.trim().isEmpty;

  TextContent get content => (text: typing.text, color: color, size: size, wrap: wrap);

  List<int> get referencedImages => referencedAssetIds(typing.text);

  Size get box {
    final targetWidth = storedWidth ?? (isPage || wrap == 0 ? width : wrap);
    if (isPage) {
      final layout = TypedPageLayout()
        ..update(
          typing.text,
          width: targetWidth,
          ink: Color(color),
          paper: background ?? Colors.white,
          sheetColor: background ?? Colors.white,
          lineColor: Color(color).withValues(alpha: 0.25),
          subtleInk: Color(color).withValues(alpha: 0.55),
          paperWidthMm: paperWidthMm,
          paperHeightMm: paperHeightMm,
          minHeight: minHeight,
          imageInfo: imageInfo,
        );
      final size = layout.box;
      layout.dispose();
      return size;
    }
    final layout = TextBoxLayout(
      typing.text,
      color: Color(color),
      size: size,
      width: targetWidth,
      hug: wrap != 0,
      padding: padding,
      minHeight: minHeight,
    );
    final box = layout.box;
    layout.dispose();
    return box;
  }

  void dispose() {
    typing.dispose();
    undo.dispose();
    focus.dispose();
  }
}

class MarkdownField extends StatefulWidget {
  const MarkdownField({
    super.key,
    required this.typed,
    required this.style,
    required this.caret,
    required this.caretColor,
    required this.label,
    required this.onDone,
    required this.onFull,
    this.imageOf,
    this.scrollPhysics = const NeverScrollableScrollPhysics(),
  });

  final TypedText typed;
  final TextStyle style;
  final double caret;
  final Color caretColor;
  final String label;
  final VoidCallback onDone;
  final VoidCallback onFull;
  final ui.Image? Function(int assetId, double side)? imageOf;
  final ScrollPhysics scrollPhysics;

  @override
  State<MarkdownField> createState() => _MarkdownFieldState();
}

class _MarkdownFieldState extends State<MarkdownField> {
  final _paintTick = ValueNotifier<int>(0);
  final _fieldKey = GlobalKey();

  @override
  void initState() {
    super.initState();
    widget.typed.typing.addListener(_bumpOverlay);
    if (widget.typed.isPage) _bumpOverlay();
  }

  @override
  void didUpdateWidget(MarkdownField oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.typed != widget.typed) {
      oldWidget.typed.typing.removeListener(_bumpOverlay);
      widget.typed.typing.addListener(_bumpOverlay);
    }
    if (widget.typed.isPage) _bumpOverlay();
  }

  @override
  void dispose() {
    widget.typed.typing.removeListener(_bumpOverlay);
    _paintTick.dispose();
    super.dispose();
  }

  void _bumpOverlay() {
    if (!widget.typed.isPage) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _paintTick.value++;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final paper = Theme.of(context).brightness == Brightness.dark ? t.desk : Colors.white;
    final field = TextField(
      key: _fieldKey,
      controller: widget.typed.typing,
      focusNode: widget.typed.focus,
      undoController: widget.typed.undo,
      decoration: null,
      maxLines: null,
      keyboardType: TextInputType.multiline,
      textCapitalization: TextCapitalization.sentences,
      textDirection: startsFromRight(widget.typed.typing.text) ? TextDirection.rtl : TextDirection.ltr,
      style: widget.style,
      strutStyle: StrutStyle.disabled,
      cursorWidth: widget.caret,
      cursorColor: widget.caretColor,
      scrollPhysics: widget.scrollPhysics,
      inputFormatters: [const _LineEnds(), const _Lists(), _Room(widget.onFull)],
      onTapOutside: (_) {},
    );
    final body = !widget.typed.isPage
        ? field
        : Stack(children: [
            field,
            Positioned.fill(
              child: IgnorePointer(
                child: CustomPaint(
                  painter: _InlineImageOverlay(
                    typed: widget.typed,
                    fieldKey: _fieldKey,
                    tick: _paintTick,
                    imageOf: widget.imageOf,
                    ink: t.ink,
                    subtle: t.graphite,
                    line: t.line,
                    fill: paper,
                  ),
                ),
              ),
            ),
          ]);
    return DefaultTextEditingShortcuts(
      child: CallbackShortcuts(
        bindings: {const SingleActivator(LogicalKeyboardKey.escape): widget.onDone},
        child: MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling, boldText: false),
          child: Semantics(
            label: widget.label,
            child: body,
          ),
        ),
      ),
    );
  }
}

class _InlineImageOverlay extends CustomPainter {
  _InlineImageOverlay({
    required this.typed,
    required this.fieldKey,
    required this.tick,
    required this.imageOf,
    required this.ink,
    required this.subtle,
    required this.line,
    required this.fill,
  }) : super(repaint: tick);

  final TypedText typed;
  final GlobalKey fieldKey;
  final ValueNotifier<int> tick;
  final ui.Image? Function(int assetId, double side)? imageOf;
  final Color ink;
  final Color subtle;
  final Color line;
  final Color fill;

  @override
  void paint(Canvas canvas, Size size) {
    final context = fieldKey.currentContext;
    if (context == null) return;
    EditableTextState? editable;
    void find(Element element) {
      if (editable != null) return;
      if (element is StatefulElement && element.state is EditableTextState) {
        editable = element.state as EditableTextState;
        return;
      }
      element.visitChildren(find);
    }
    context.visitChildElements(find);
    final render = editable?.renderEditable;
    if (render == null || !render.hasSize) return;
    final text = typed.typing.text;
    for (final entry in typed.typing.lines) {
      if (entry.kind != TextLineKind.image || entry.end <= entry.start) continue;
      final parsed = parseImageLine(text.substring(entry.start, entry.end));
      if (parsed == null) continue;
      final boxes = render.getBoxesForSelection(TextSelection(baseOffset: entry.start, extentOffset: entry.end));
      if (boxes.isEmpty) continue;
      final top = boxes.first.top;
      final bottom = boxes.last.bottom;
      final availH = math.max(1.0, bottom - top - 24);
      final info = parsed.assetId == null ? null : typed.imageInfo?.call(parsed.assetId!);
      final imgSize = typedPageImageSize(info, math.max(1.0, size.width), math.max(24.0, availH));
      final rect = Rect.fromLTWH(0, top + 4, imgSize.width, math.min(imgSize.height, availH));
      paintPageImage(
        canvas,
        PageImageSlice(
          assetId: parsed.assetId,
          alt: parsed.alt,
          target: parsed.target,
          rect: rect,
          missing: info == null,
          sheet: 0,
        ),
        imageOf,
        ink: ink,
        subtle: subtle,
        line: line,
        fill: fill,
      );
    }
  }

  @override
  bool shouldRepaint(_InlineImageOverlay old) =>
      typed != old.typed || imageOf != old.imageOf || ink != old.ink || subtle != old.subtle || line != old.line || fill != old.fill;
}

class TextTypingField extends StatelessWidget {
  const TextTypingField({super.key, required this.typed, required this.at, required this.scale, required this.onDone,
      required this.onFull, this.imageOf});

  final TypedText typed;
  final Offset at;
  final double scale;
  final VoidCallback onDone;
  final VoidCallback onFull;
  final ui.Image? Function(int assetId, double side)? imageOf;

  @override
  Widget build(BuildContext context) {
    final padding = typed.padding;
    final caret = math.min(2 / scale, padding.right - _caretGap);
    final tokens = BrandTokens.of(context);
    final style = textBoxStyle(typed.isPage ? tokens.ink : typed.typing.color, typed.size);
    final paper = Theme.of(context).brightness == Brightness.dark ? tokens.desk : Colors.white;
    final caretColor = typed.isPage ? tokens.accent : tokens.selection;
    final content = ListenableBuilder(
      listenable: typed.typing,
      builder: (context, _) => SizedBox(
        width: typed.shownWidth,
        child: ConstrainedBox(
          constraints: BoxConstraints(minHeight: typed.minHeight),
          child: Padding(
            padding: padding - EdgeInsets.only(right: caret + _caretGap),
            child: Stack(children: [
              if (typed.typing.text.isEmpty)
                ExcludeSemantics(child: Text(_hint, maxLines: 1, softWrap: false, textScaler: TextScaler.noScaling,
                    style: style.copyWith(color: style.color!.withValues(alpha: 0.45)))),
              MarkdownField(
                typed: typed,
                style: style,
                caret: caret,
                caretColor: caretColor,
                label: typed.isPage ? 'Page' : 'Text box',
                onDone: onDone,
                onFull: onFull,
                imageOf: imageOf,
              ),
            ]),
          ),
        ),
      ),
    );
    return Positioned(
      left: at.dx,
      top: at.dy,
      child: Transform.scale(
        scale: scale,
        alignment: Alignment.topLeft,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: typed.isPage ? paper : typed.background,
            border: typed.isPage
                ? null
                : Border.all(color: tokens.selection, width: 1.5 / scale, strokeAlign: BorderSide.strokeAlignOutside),
            borderRadius: typed.isPage ? null : BorderRadius.circular(3 / scale),
          ),
          child: content,
        ),
      ),
    );
  }
}
