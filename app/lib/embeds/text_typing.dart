import 'dart:async';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, listEquals, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas/app/values.dart' show TextContent;
import '../canvas/render/text_box.dart';
import '../canvas/render/text_marks.dart';
import '../canvas/render/typed_page_layout.dart';
import '../theme/brand.dart' show BrandTokens, highlightColor;
import 'format_toolbar.dart';
import 'markdown_edit.dart';

const mostTypedLetters = 60000;
const _caretGap = 1.0;
const _hint = 'Type here';

class PageImagePaste extends TextEditingValue {
  PageImagePaste(TextEditingValue value, this._lines)
      : super(text: value.text, selection: value.selection, composing: value.composing);

  final Map<int, int> _lines;

  @override
  TextEditingValue copyWith({String? text, TextSelection? selection, TextRange? composing}) {
    final next = super.copyWith(text: text, selection: selection, composing: composing);
    return PageImagePaste(next, _lines);
  }

  Iterable<int> get _images sync* {
    for (final (index, line) in textLines(text).indexed) {
      final id = _lines[index];
      if (id != null && line.kind == TextLineKind.image && parseImageLine(text.substring(line.start, line.end))?.assetId == id) {
        yield id;
      }
    }
  }
}

class _PageValue extends TextEditingValue {
  _PageValue(TextEditingValue value, this.images, [this.repairs = const {}])
      : super(text: value.text, selection: value.selection, composing: value.composing);

  final List<int> images;
  final Map<int, int> repairs;

  bool sameReferences(_PageValue other) => listEquals(images, other.images) && mapEquals(repairs, other.repairs);

  @override
  bool operator ==(Object other) => super == other && (other is! _PageValue || sameReferences(other));

  @override
  int get hashCode => Object.hash(text.hashCode, selection.hashCode, composing.hashCode);

  @override
  TextEditingValue copyWith({String? text, TextSelection? selection, TextRange? composing}) {
    final next = super.copyWith(text: text, selection: selection, composing: composing);
    return next.text == this.text ? _PageValue(next, images, repairs) : next;
  }
}

class MarkdownTyping extends TextEditingController {
  MarkdownTyping(String text, {required Color color, required this.size, this.imageSize, List<int>? images})
    : _base = textBoxStyle(color, size),
      super.fromValue(_initial(text, images));

  int revisions = 0;

  static TextEditingValue _initial(String text, List<int>? images) {
    final initial = TextEditingValue(text: text, selection: TextSelection.collapsed(offset: text.length));
    return images == null ? initial : _PageValue(initial, List.unmodifiable(images));
  }

  List<int> get images => switch (value) {
    _PageValue(:final images) => images,
    _ => const [],
  };

  TextEditingValue formatted(InlineFormat action, {int? color}) {
    final previous = value;
    if (previous is! _PageValue || previous.images.isEmpty && previous.repairs.isEmpty) {
      return formatMarkdown(previous, action, color: color);
    }
    final copied = <int, int>{};
    final next = formatMarkdown(previous, action, color: color, onCopied: (start, end, destination) {
      if (end - start < 7) return;
      for (final token in _assetToken.allMatches(previous.text.substring(start, end))) {
        copied[start + token.start] = destination + token.start;
      }
    });
    if (text == next.text) return next;
    return withImages(next, const [], copied: copied);
  }

  static final _assetToken = RegExp(r'asset:(\d+)');

  TextEditingValue withImages(TextEditingValue next, Iterable<int> inserted, {Map<int, int> copied = const {}}) {
    final previous = value as _PageValue;
    final owned = {...previous.images, ...inserted};
    if (previous.images.isEmpty && previous.repairs.isEmpty) {
      return _PageValue(next, List.unmodifiable(referencedAssetIds(next.text, owned: owned)));
    }

    final anchors = {...previous.repairs};
    if (previous.images.isNotEmpty) {
      final existing = previous.images.toSet();
      var offset = 0;
      for (final line in previous.text.split('\n')) {
        final id = parseImageLine(line)?.assetId;
        if (id != null && existing.contains(id)) anchors[offset + line.lastIndexOf('asset:')] = id;
        offset += line.length + 1;
      }
    }
    final old = previous.text;
    final updated = next.text;
    final limit = math.min(old.length, updated.length);
    final range = previous.selection;
    final replaces = range.isValid && !range.isCollapsed && updated.length >= old.length - (range.end - range.start) &&
        updated.startsWith(old.substring(0, range.start)) && updated.endsWith(old.substring(range.end));
    final prefixLimit = replaces ? range.start : limit;
    var prefix = 0;
    while (prefix < prefixLimit && old.codeUnitAt(prefix) == updated.codeUnitAt(prefix)) {
      prefix++;
    }
    final suffixLimit = replaces ? old.length - range.end : limit - prefix;
    var suffix = 0;
    while (suffix < suffixLimit && old.codeUnitAt(old.length - 1 - suffix) == updated.codeUnitAt(updated.length - 1 - suffix)) {
      suffix++;
    }
    final repairs = <int, int>{};
    for (final MapEntry(key: start, value: id) in anchors.entries) {
      final token = _assetToken.matchAsPrefix(old, start);
      if (token == null || int.tryParse(token[1]!) != id) continue;
      final int at;
      if (copied[start] case final mapped?) {
        at = mapped;
      } else if (token.end <= prefix) {
        at = start;
      } else if (start >= old.length - suffix) {
        at = start + updated.length - old.length;
      } else {
        continue;
      }
      final moved = _assetToken.matchAsPrefix(updated, at);
      if (moved == null || moved[0] != token[0]) continue;
      final end = moved.end;
      final lineStart = at == 0 ? 0 : updated.lastIndexOf('\n', at - 1) + 1;
      final lineEnd = updated.indexOf('\n', end);
      final line = updated.substring(lineStart, lineEnd < 0 ? updated.length : lineEnd);
      if (lineStart + line.lastIndexOf('asset:') == at && parseImageLine(line)?.assetId == id) {
        owned.add(id);
      } else {
        repairs[at] = id;
      }
    }
    return _PageValue(next, List.unmodifiable(referencedAssetIds(updated, owned: owned)), Map.unmodifiable(repairs));
  }

  bool _showMarkdown = false;
  TextSelection? _sourceSelection;
  bool get showMarkdown => _showMarkdown;

  TextSelection _visibleSelection(TextSelection raw) {
    if (!raw.isValid) return raw;
    int boundary(int offset) {
      final line = lines.lastWhere((line) => line.start <= offset);
      var result = offset;
      textParts(text, line, onPair: (a, b, c, d) {
        if (offset > a && offset < b) result = b;
        if (offset > c && offset < d) result = c;
      });
      if (line.kind == TextLineKind.heading || line.kind == TextLineKind.quote) {
        result = math.max(result, line.words);
      }
      return result;
    }
    return raw.copyWith(baseOffset: boundary(raw.baseOffset), extentOffset: boundary(raw.extentOffset));
  }

  set showMarkdown(bool next) {
    if (next == _showMarkdown) return;
    _showMarkdown = next;
    _widths.clear();
    _styles.clear();
    _lineCache.clear();
    _shown = null;
    final target = next ? _sourceSelection ?? selection :
        value.composing.isCollapsed ? _visibleSelection(selection) : selection;
    _sourceSelection = !next && target != selection ? selection : null;
    if (target != selection) {
      super.value = value.copyWith(selection: target);
    } else {
      notifyListeners();
    }
  }

  _PageValue? _compositionStart;

  void restore(TextEditingValue snapshot) {
    _compositionStart = null;
    _sourceSelection = null;
    if (snapshot.text != text) revisions++;
    super.value = snapshot;
  }

  @override
  set value(TextEditingValue next) {
    final previous = value;
    if (previous.text != next.text) revisions++;
    if (previous is _PageValue) {
      if (previous.composing.isCollapsed && !next.composing.isCollapsed) {
        _compositionStart = previous;
      }
      final start = _compositionStart;
      if (next.composing.isCollapsed || next is PageImagePaste) _compositionStart = null;
      if (next is PageImagePaste) {
        next = withImages(next, next._images);
      } else if (start != null && next.composing.isCollapsed && next.text == start.text) {
        next = _PageValue(next, start.images, start.repairs);
      } else if (next is! _PageValue) {
        next = next.text == text ? _PageValue(next, previous.images, previous.repairs) : withImages(next, const []);
      }
    }
    if (next == previous) return;
    _sourceSelection = null;
    if (!showMarkdown && !value.composing.isCollapsed && next.composing.isCollapsed && next.text == text) {
      super.value = next.copyWith(selection: _visibleSelection(next.selection));
      return;
    }
    if (showMarkdown || next.text != text || !next.composing.isCollapsed || !next.selection.isValid ||
        !selection.isValid || next.selection.extentOffset == selection.extentOffset) {
      super.value = next;
      return;
    }
    final extent = next.selection.extentOffset;
    final forward = extent > selection.extentOffset;
    final line = lines.lastWhere((line) => line.start <= extent);
    for (final part in textParts(text, line)) {
      if (!_hidden(line, part.marks, part.start) || extent <= part.start || extent >= part.end) continue;
      final boundary = forward ? part.end : part.start;
      next = next.copyWith(selection: next.selection.copyWith(
        baseOffset: next.selection.isCollapsed ? boundary : next.selection.baseOffset,
        extentOffset: boundary,
      ));
      break;
    }
    super.value = next;
  }

  bool get fromRight {
    if (showMarkdown || !text.contains('<')) return startsFromRight(text);
    for (final line in lines) {
      for (final part in textParts(text, line)) {
        if (_hidden(line, part.marks, part.start)) continue;
        final words = text.substring(part.start, part.end);
        if (words.trim().isNotEmpty) return startsFromRight(words);
      }
    }
    return false;
  }

  String selectedWords({void Function(TextLine, int)? onImage}) {
    if (showMarkdown) return selection.textInside(text);
    final result = StringBuffer();
    for (final line in lines) {
      if (line.end < selection.start || line.start >= selection.end) continue;
      if (line.kind == TextLineKind.image) onImage?.call(line, result.length);
      for (final part in textParts(text, line)) {
        if (_hidden(line, part.marks, part.start)) continue;
        final start = math.max(part.start, selection.start);
        final end = math.min(part.end, selection.end);
        if (end > start) result.write(text.substring(start, end));
      }
      if (line.end < selection.end) result.writeln();
    }
    return result.toString();
  }

  bool _hidden(TextLine line, int marks, int start) => !showMarkdown && marks & greyMark != 0 &&
      (line.kind == TextLineKind.plain || line.kind == TextLineKind.heading ||
       line.kind == TextLineKind.quote || line.kind == TextLineKind.item && start >= line.words);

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
    if (showMarkdown) return under ? const TextStyle(decoration: TextDecoration.underline) : null;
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
        backgroundColor: switch (markBackground(marks)) {
          final fill? => Color(fill),
          null => marks & highlightedText != 0 ? highlightColor : null,
        },
        decoration: TextDecoration.combine([
          if (under || marks & (underlineText | dashedText) != 0) TextDecoration.underline,
          if (marks & struckText != 0) TextDecoration.lineThrough,
        ]),
        decorationStyle: marks & dashedText != 0 ? TextDecorationStyle.dashed : null,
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
    if (showMarkdown || line.kind != TextLineKind.image || imageSize == null) return 0;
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
      if ((showMarkdown || !words.contains('<')) && words.length * size * 0.25 > most) return most;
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
            style: _hidden(line, marks, start) && (from >= composing.end || to <= composing.start)
                ? const TextStyle(fontSize: 0.001, color: Colors.transparent)
                : _styleOf(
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
    final lines = textLines(oldValue.text);
    final line = lines.lastWhere((line) => line.start <= before.start);
    final unfinished = line.kind == TextLineKind.code &&
        !lines.any((other) => other.start > line.start && other.kind == TextLineKind.fence);
    if (line.kind != TextLineKind.item && !unfinished) return newValue;
    final mark = listMark.firstMatch(oldValue.text.substring(line.start, line.end));
    if (mark == null || before.start < line.start + mark.end) return newValue;
    if (oldValue.text.substring(line.start + mark.end, line.end).trim().isEmpty) {
      return TextEditingValue(
        text: newValue.text.replaceRange(line.start, at, ''),
        selection: TextSelection.collapsed(offset: line.start),
      );
    }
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

class _PageHistory extends UndoHistoryController with UndoManagerClient {
  _PageHistory(this.editor, this.focus) : _entries = [editor.value as _PageValue] {
    editor.addListener(_record);
    focus.addListener(_focusChanged);
    if (focus.hasFocus) _focusChanged();
  }

  final MarkdownTyping editor;
  final FocusNode focus;
  final List<_PageValue> _entries;
  int _index = 0;
  Timer? _group;
  bool _restoring = false;
  bool _composing = false;
  bool _disposed = false;

  @override
  bool get canUndo => !_composing && _index > 0;

  @override
  bool get canRedo => !_composing && _index + 1 < _entries.length;

  void _record() {
    if (_restoring) return;
    final current = editor.value as _PageValue;
    final android = defaultTargetPlatform == TargetPlatform.android;
    final wasComposing = _composing;
    final previous = _entries[_index];
    final sameReferences = previous.sameReferences(current);
    final replacing = editor._compositionStart?.selection.isCollapsed == false;
    _composing = !current.composing.isCollapsed && (!android || wasComposing || replacing || !sameReferences);
    if (_composing) {
      if (!wasComposing) {
        _group?.cancel();
        _publish();
      }
      return;
    }
    if (!current.selection.isValid || previous.text == current.text && sameReferences) {
      if (wasComposing) _publish();
      return;
    }
    final next = android ? (current.copyWith(composing: TextRange.empty) as _PageValue) : current;
    _entries.length = _index + 1;
    if (!sameReferences) {
      _group?.cancel();
    } else if (_group?.isActive ?? false) {
      final before = _entries[_index - 1];
      if (before.text == next.text && before.sameReferences(next)) {
        _group?.cancel();
        _entries.removeLast();
        _index--;
        _publish();
      } else {
        _entries[_index] = next;
      }
      return;
    } else {
      _group = Timer(const Duration(milliseconds: 500), () => _group = null);
    }
    _entries.add(next);
    _index++;
    _publish();
  }

  void _focusChanged() {
    if (!focus.hasFocus) {
      if (UndoManager.client == this) UndoManager.client = null;
      return;
    }
    scheduleMicrotask(() {
      if (_disposed || !focus.hasFocus) return;
      UndoManager.client = this;
      _publish();
    });
  }

  void _publish() {
    value = UndoHistoryValue(canUndo: canUndo, canRedo: canRedo);
    if (defaultTargetPlatform == TargetPlatform.iOS && UndoManager.client == this) {
      UndoManager.setUndoState(canUndo: canUndo, canRedo: canRedo);
    }
  }

  void _move(int step) {
    _group?.cancel();
    _index += step;
    _restoring = true;
    try {
      editor.restore(_entries[_index]);
    } finally {
      _restoring = false;
    }
    _publish();
  }

  @override
  void undo() {
    if (canUndo) _move(-1);
  }

  @override
  void redo() {
    if (canRedo) _move(1);
  }

  @override
  void handlePlatformUndo(UndoDirection direction) {
    if (direction == UndoDirection.undo) {
      undo();
    } else {
      redo();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    _group?.cancel();
    if (UndoManager.client == this) UndoManager.client = null;
    editor.removeListener(_record);
    focus.removeListener(_focusChanged);
    super.dispose();
  }
}

class _PageFieldUndo extends UndoHistoryController {
  _PageFieldUndo(this.history);

  final UndoHistoryController history;

  @override
  UndoHistoryValue get value => history.value;

  @override
  void undo() => history.undo();

  @override
  void redo() => history.redo();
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
    this.onCopy,
    this.onImagePaste,
    String text = '',
    required this.color,
    required this.size,
    required this.wrap,
    required this.width,
  }) : typing = MarkdownTyping(
         text,
         images: isPage ? images : null,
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
       ) {
    undo = isPage ? _PageHistory(typing, focus) : UndoHistoryController();
  }

  final int? id;
  final Color? background;
  final bool isPage;
  List<int> get images => typing.images;
  final bool Function(String)? onCopy;
  final Future<bool> Function()? onImagePaste;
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
  bool pickingColor = false;
  late final UndoHistoryController undo;
  late final UndoHistoryController _fieldUndo = isPage ? _PageFieldUndo(undo) : undo;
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

  TextContent get content => (text: typing.text, color: color, background: background?.toARGB32(), size: size, wrap: wrap);

  List<int> get referencedImages => referencedAssetIds(typing.text, owned: images);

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
    if (isPage) _fieldUndo.dispose();
    undo.dispose();
    typing.dispose();
    focus.dispose();
  }
}

class _PageCopy extends Action<CopySelectionTextIntent> {
  _PageCopy(this.typed);

  final TypedText typed;

  @override
  Object? invoke(CopySelectionTextIntent intent) {
    final editor = typed.typing;
    if (!intent.collapseSelection && editor.selection.isValid && !editor.selection.isCollapsed &&
        typed.onCopy?.call(editor.selection.textInside(editor.text)) == true) {
      return null;
    }
    return callingAction?.invoke(intent);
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
    this.onAsk,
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
  final VoidCallback? onAsk;
  final ScrollPhysics scrollPhysics;

  @override
  State<MarkdownField> createState() => _MarkdownFieldState();
}

class _MarkdownFieldState extends State<MarkdownField> {
  final _paintTick = ValueNotifier<int>(0);
  final _moreFor = ValueNotifier<TextSelection?>(null);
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
    _moreFor.dispose();
    _paintTick.dispose();
    super.dispose();
  }

  void _bumpOverlay() {
    final typed = widget.typed;
    final value = typed.typing.value;
    if (!value.selection.isCollapsed && value.selection.isValid && value.composing.isCollapsed && !typed.pickingColor) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || widget.typed != typed || typed.typing.value != value || !typed.focus.hasFocus) return;
        final field = typed.focus.context?.findAncestorStateOfType<EditableTextState>();
        field?.showToolbar();
      });
    }
    if (!typed.isPage) return;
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
      undoController: widget.typed._fieldUndo,
      decoration: null,
      maxLines: null,
      keyboardType: TextInputType.multiline,
      textCapitalization: TextCapitalization.sentences,
      textDirection: widget.typed.typing.fromRight ? TextDirection.rtl : TextDirection.ltr,
      style: widget.style,
      strutStyle: StrutStyle.disabled,
      cursorWidth: widget.caret,
      cursorColor: widget.caretColor,
      scrollPhysics: widget.scrollPhysics,
      inputFormatters: [
        const _LineEnds(),
        if (!widget.typed.typing.showMarkdown) ...[const MarkdownBoundaries(), const _Lists()],
        _Room(widget.onFull),
      ],
      contextMenuBuilder: (context, field) {
        final typed = widget.typed;
        Future<void> paste() async {
          if (await typed.onImagePaste?.call() == true) return;
          if (field.mounted) await field.pasteText(SelectionChangedCause.toolbar);
        }
        if (typed.typing.selection.isCollapsed) {
          if (!typed.isPage) return AdaptiveTextSelectionToolbar.editableText(editableTextState: field);
          return AdaptiveTextSelectionToolbar.buttonItems(
            anchors: field.contextMenuAnchors,
            buttonItems: [
              for (final button in field.contextMenuButtonItems)
                button.type == ContextMenuButtonType.paste ? button.copyWith(onPressed: paste) : button,
            ],
          );
        }
        return FormatToolbar(
          field: field,
          onAsk: widget.onAsk,
          moreFor: _moreFor,
          ink: typed.typing.color,
          copyText: () {
            final words = typed.typing.selectedWords();
            if (typed.onCopy?.call(words) != true) Clipboard.setData(ClipboardData(text: words));
          },
          pasteText: paste,
          picking: (value) => typed.pickingColor = value,
          apply: (action, color) {
            final next = typed.typing.formatted(action, color: color);
            if (next.text.length > mostTypedLetters) return widget.onFull();
            if (next == typed.typing.value) return;
            field.userUpdateTextEditingValue(next, SelectionChangedCause.toolbar);
          },
        );
      },
      onTapOutside: (_) {},
    );
    final typed = widget.typed;
    final body = !typed.isPage
        ? field
        : Stack(children: [
            field,
            if (!typed.typing.showMarkdown)
              Positioned.fill(
                child: IgnorePointer(
                  child: CustomPaint(
                    painter: _InlineImageOverlay(
                      typed: typed,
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
            child: !typed.isPage ? body : Actions(
              actions: {
                if (typed.onCopy != null) CopySelectionTextIntent: _PageCopy(typed),
                UndoTextIntent: CallbackAction<UndoTextIntent>(onInvoke: (_) {
                  typed.undo.undo();
                  return null;
                }),
                RedoTextIntent: CallbackAction<RedoTextIntent>(onInvoke: (_) {
                  typed.undo.redo();
                  return null;
                }),
              },
              child: body,
            ),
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
      required this.onFull, this.imageOf, this.onAsk});

  final TypedText typed;
  final Offset at;
  final double scale;
  final VoidCallback onDone;
  final VoidCallback onFull;
  final ui.Image? Function(int assetId, double side)? imageOf;
  final VoidCallback? onAsk;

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
                onAsk: onAsk,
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
