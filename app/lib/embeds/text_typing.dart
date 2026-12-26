import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/values.dart' show TextContent;
import '../canvas/render/text_box.dart';
import '../canvas/render/text_marks.dart';
import '../theme/brand.dart' show selectionColor;

const mostTypedLetters = 60000;
const _caretGap = 1.0;
const _hint = 'Type here';

class MarkdownTyping extends TextEditingController {
  MarkdownTyping(String text, {required this.color, required this.size})
    : super.fromValue(TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length)));

  final Color color;
  final double size;

  String? _read;
  List<TextLine> _lines = const [];
  ({String text, TextRange composing, TextSpan span})? _shown;
  Map<(String, TextLineKind, int), double> _widths = {};
  late final _base = textBoxStyle(color, size);
  final _styles = <(bool, int, int, bool), TextStyle?>{};

  TextStyle? _styleOf(TextLine line, int marks, {bool under = false}) {
    final quote = line.kind == TextLineKind.quote;
    final heading = line.kind == TextLineKind.heading ? line.level : 0;
    return _styles.putIfAbsent((quote, heading, marks, under), () {
      final style = textBoxStyle(quote ? color.withValues(alpha: color.a * 0.72) : color, size, marks: marks, heading: heading);
      T? own<T>(T? Function(TextStyle style) of) => of(style) == of(_base) ? null : of(style);
      final change = TextStyle(
        color: own((style) => style.color),
        fontFamily: own((style) => style.fontFamily),
        fontFamilyFallback: style.fontFamily == _base.fontFamily ? null : style.fontFamilyFallback,
        fontSize: own((style) => style.fontSize),
        height: own((style) => style.height),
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
      text: TextSpan(style: _base, children: _spans(line, TextRange.empty)),
      textDirection: TextDirection.ltr,
    )..layout();
    final width = painter.maxIntrinsicWidth;
    painter.dispose();
    return width;
  }

  List<TextSpan> _spans(TextLine line, TextRange composing) => [
    for (final (:start, :end, :marks) in textParts(text, line))
      for (final (from, to) in [
        (start, math.min(end, composing.start)),
        (math.max(start, composing.start), math.min(end, composing.end)),
        (math.max(start, composing.end), end),
      ])
        if (from < to)
          TextSpan(
            text: text.substring(from, to),
            style: _styleOf(line, marks, under: from >= composing.start && to <= composing.end),
          ),
  ];

  @override
  TextSpan buildTextSpan({required BuildContext context, TextStyle? style, required bool withComposing}) {
    final under = withComposing && value.isComposingRangeValid && !value.composing.isCollapsed
        ? value.composing
        : TextRange.collapsed(text.length);
    if (_shown case (:final text, :final composing, :final span) when text == this.text && composing == under) return span;
    final span = TextSpan(style: _base, children: [
      for (final (index, line) in lines.indexed) ...[
        if (index > 0) TextSpan(text: '\n', style: _styleOf(lines[index - 1], 0)),
        ..._spans(line, under),
      ],
    ]);
    _shown = (text: text, composing: under, span: span);
    return span;
  }
}

class _LineEnds extends TextInputFormatter {
  const _LineEnds();

  static String _plain(String text) => text.replaceAll('\r\n', '\n').replaceAll('\r', '\n');

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final TextEditingValue(:text, :selection) = newValue;
    if (!text.contains('\r')) return newValue;
    int at(int offset) => offset < 0 ? offset : _plain(text.substring(0, offset)).length;
    return TextEditingValue(
      text: _plain(text),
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
    if (oldValue.text.length >= mostTypedLetters) return oldValue;
    final whole = newValue.text.codeUnitAt(mostTypedLetters - 1) & 0xFC00 != 0xD800;
    final text = newValue.text.substring(0, whole ? mostTypedLetters : mostTypedLetters - 1);
    return TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
  }
}

class TypedText {
  TypedText({this.id, this.background, String text = '', required this.color, required this.size, required this.wrap, required this.width})
    : typing = MarkdownTyping(text, color: readableTextColor(Color(color), background), size: size);

  final int? id;
  final Color? background;
  final int color;
  final double size;
  double wrap;
  double width;
  final MarkdownTyping typing;
  final undo = UndoHistoryController();
  final focus = FocusNode(debugLabel: 'text box');

  double get shownWidth => wrap == 0
      ? width
      : math.max(textBoxSize * 4 + textBoxPadding.horizontal,
          math.min(wrap, typing.widest(wrap).ceilToDouble() + textBoxPadding.horizontal));

  bool get empty => typing.text.trim().isEmpty;

  TextContent get content => (text: typing.text, color: color, size: size, wrap: wrap);

  Size get box {
    final layout = TextBoxLayout(typing.text, color: Color(color), size: size, width: wrap == 0 ? width : wrap, hug: wrap != 0);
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

class TextTypingField extends StatelessWidget {
  const TextTypingField({super.key, required this.typed, required this.at, required this.scale, required this.onDone,
      required this.onFull});

  final TypedText typed;
  final Offset at;
  final double scale;
  final VoidCallback onDone;
  final VoidCallback onFull;

  @override
  Widget build(BuildContext context) {
    final caret = math.min(2 / scale, textBoxPadding.right - _caretGap);
    final style = textBoxStyle(typed.typing.color, typed.size);
    return Positioned(
      left: at.dx,
      top: at.dy,
      child: Transform.scale(
        scale: scale,
        alignment: Alignment.topLeft,
        child: DecoratedBox(
          decoration: BoxDecoration(
            color: typed.background,
            border: Border.all(color: selectionColor, width: 1.5 / scale, strokeAlign: BorderSide.strokeAlignOutside),
            borderRadius: BorderRadius.circular(3 / scale),
          ),
          child: ListenableBuilder(
            listenable: typed.typing,
            builder: (context, _) => SizedBox(
              width: typed.shownWidth,
              child: Padding(
                padding: textBoxPadding - EdgeInsets.only(right: caret + _caretGap),
                child: Stack(children: [
                  if (typed.typing.text.isEmpty)
                    ExcludeSemantics(child: Text(_hint, maxLines: 1, softWrap: false, textScaler: TextScaler.noScaling,
                        style: style.copyWith(color: style.color!.withValues(alpha: 0.45)))),
                  _field(context, style, caret),
                ]),
              ),
            ),
          ),
        ),
      ),
    );
  }

  Widget _field(BuildContext context, TextStyle style, double caret) => DefaultTextEditingShortcuts(
    child: CallbackShortcuts(
      bindings: {const SingleActivator(LogicalKeyboardKey.escape): onDone},
      child: MediaQuery(
        data: MediaQuery.of(context).copyWith(textScaler: TextScaler.noScaling, boldText: false),
        child: Semantics(
          label: 'Text box',
          child: TextField(
            controller: typed.typing,
            focusNode: typed.focus,
            undoController: typed.undo,
            decoration: null,
            maxLines: null,
            keyboardType: TextInputType.multiline,
            textCapitalization: TextCapitalization.sentences,
            textDirection: startsFromRight(typed.typing.text) ? TextDirection.rtl : TextDirection.ltr,
            style: style,
            strutStyle: StrutStyle.disabled,
            cursorWidth: caret,
            cursorColor: selectionColor,
            scrollPhysics: const NeverScrollableScrollPhysics(),
            inputFormatters: [const _LineEnds(), const _Lists(), _Room(onFull)],
            onTapOutside: (_) {},
          ),
        ),
      ),
    ),
  );
}
