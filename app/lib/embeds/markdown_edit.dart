import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show StringCharacters;

import '../canvas/render/text_marks.dart';

enum InlineFormat { bold, italic, strike, underline, dashed, font, highlight, clear }

int _apply(int marks, InlineFormat action, int? color, bool remove) {
  final flag = switch (action) {
    InlineFormat.bold => boldText,
    InlineFormat.italic => slantedText,
    InlineFormat.strike => struckText,
    InlineFormat.underline => underlineText,
    InlineFormat.dashed => dashedText,
    InlineFormat.font => colorMark(color!, fill: false),
    InlineFormat.highlight => colorMark(color!, fill: true),
    InlineFormat.clear => 0,
  };
  final mask = switch (action) {
    InlineFormat.font => inkMask,
    InlineFormat.highlight => fillMask | highlightedText,
    InlineFormat.underline || InlineFormat.dashed => underlineText | dashedText,
    InlineFormat.clear => -1,
    _ => flag,
  };
  return (marks & ~mask) | (remove ? 0 : flag);
}

String _hex(int value) => (value & 0xffffff).toRadixString(16).padLeft(6, '0');

(String, String) _wrap(int marks, String words, {required bool adjacent}) {
  var lead = '', trail = '';
  void pair(String open, [String? close]) {
    lead += open;
    trail = (close ?? open) + trail;
  }
  final html = adjacent || words.contains(RegExp(r'[*~]'));
  if (marks & boldText != 0) {
    html ? pair('<strong>', '</strong>') : pair('**');
  }
  if (marks & slantedText != 0) {
    html ? pair('<em>', '</em>') : pair('*');
  }
  if (marks & struckText != 0) {
    html ? pair('<s>', '</s>') : pair('~~');
  }
  if (marks & highlightedText != 0) pair('==');
  if (marks & underlineText != 0) pair('<u>', '</u>');
  if (marks & dashedText != 0) pair('<u style="text-decoration: underline dashed">', '</u>');
  if (markInk(marks) case final ink?) pair('<span style="color: #${_hex(ink)}">', '</span>');
  if (markBackground(marks) case final fill?) pair('<mark style="background-color: #${_hex(fill)}">', '</mark>');
  return (lead, trail);
}

TextEditingValue formatMarkdown(TextEditingValue value, InlineFormat action, {
  int? color,
  void Function(int start, int end, int destination)? onCopied,
}) {
  final TextEditingValue(:text, :selection, :composing) = value;
  if (!selection.isValid || selection.isCollapsed || !composing.isCollapsed || selection.end > text.length) return value;
  if (color == null && (action == InlineFormat.font || action == InlineFormat.highlight)) return value;
  var boundary = 0;
  for (final grapheme in text.characters) {
    final next = boundary + grapheme.length;
    if (selection.start > boundary && selection.start < next || selection.end > boundary && selection.end < next) return value;
    if (next >= selection.end) break;
    boundary = next;
  }
  final edits = <({int start, int end, List<TextPart> parts})>[];
  final selected = <TextPart>{};
  final lines = textLines(text);
  String key(String label) => label.trim().replaceAll(RegExp(r'\s+'), ' ').toLowerCase();
  final definitions = {
    for (final line in lines)
      if (line.kind == TextLineKind.raw && line.mark.isNotEmpty) key(line.mark),
  };
  final references = <({int start, int suffix, int end})>[];
  for (final line in lines) {
    if (line.end <= selection.start || line.words >= selection.end ||
        const {TextLineKind.code, TextLineKind.raw, TextLineKind.fence, TextLineKind.image, TextLineKind.rule}.contains(line.kind)) {
      continue;
    }
    final groups = <(int, int)>[];
    final parts = textParts(text, line, editing: true,
        onGroup: (start, end) => groups.add((start, end)),
        onImplicitReference: (start, suffix, end) {
          if (definitions.contains(key(text.substring(start, suffix)))) {
            references.add((start: start, suffix: suffix, end: end));
          }
        });
    var index = 0;
    void segment(int start, int end) {
      final runs = <TextPart>[];
      final chosen = <TextPart>[];
      while (index < parts.length && parts[index].start < end) {
        final part = parts[index++];
        if (part.start < start || part.marks & greyMark != 0) continue;
        if (part.marks & codeText != 0) {
          runs.add(part);
          continue;
        }
        void split(int from, int to, bool editable) {
          if (to <= from) return;
          final run = (start: from, end: to, marks: part.marks);
          runs.add(run);
          if (editable && from >= selection.start && to <= selection.end && text.substring(from, to).trim().isNotEmpty) {
            chosen.add(run);
          }
        }
        final a = selection.start.clamp(part.start, part.end);
        final b = selection.end.clamp(part.start, part.end);
        split(part.start, a, false);
        split(a, b, true);
        split(b, part.end, false);
      }
      if (chosen.isEmpty) return;
      selected.addAll(chosen);
      edits.add((start: start, end: end, parts: runs));
    }
    var at = line.words;
    for (final (start, end) in groups) {
      segment(at, start);
      segment(start, end);
      at = end;
    }
    segment(at, line.end);
  }
  if (edits.isEmpty) return value;
  final remove = action != InlineFormat.font && action != InlineFormat.highlight &&
      selected.every((part) => _apply(part.marks, action, color, false) == part.marks);
  final additions = <({int start, int end, List<TextPart> parts})>[];
  for (final edit in edits) {
    final changed = edit.parts.where(selected.contains);
    bool onlyAdds(TextPart part) {
      if (action == InlineFormat.font && part.marks & inkMask != 0 ||
          action == InlineFormat.highlight && part.marks & (fillMask | highlightedText) != 0) {
        return false;
      }
      final next = _apply(part.marks, action, color, remove);
      return next != part.marks && (part.marks & next) == part.marks;
    }
    if (edit.parts.any((part) => part.marks & codeText != 0) && changed.every(onlyAdds)) {
      for (final part in changed) {
        final inner = (start: part.start, end: part.end, marks: 0);
        selected.add(inner);
        additions.add((start: part.start, end: part.end, parts: [inner]));
      }
    } else {
      additions.add(edit);
    }
  }
  final suffixes = <({int start, int end, String key})>[];
  var reference = 0;
  for (final part in additions.expand((edit) => edit.parts)) {
    while (reference < references.length && references[reference].suffix <= part.start) {
      reference++;
    }
    if (reference == references.length) break;
    final ref = references[reference];
    if (part.start < ref.start || part.end > ref.suffix || part.marks & codeText != 0) continue;
    final rendered = selected.contains(part) ? _apply(part.marks, action, color, remove) : part.marks;
    if (rendered == 0 && (part.marks == 0 || part.start == ref.start && part.end == ref.suffix)) continue;
    suffixes.add((start: ref.suffix, end: ref.end, key: text.substring(ref.start, ref.suffix)));
    reference++;
  }
  var suffix = 0;
  final chunks = <(int, int, int)>[];
  String source(int start, int end) {
    if (suffix == suffixes.length || suffixes[suffix].start >= end) {
      if (onCopied != null) chunks.add((start, end, 0));
      return text.substring(start, end);
    }
    final out = StringBuffer();
    while (suffix < suffixes.length && suffixes[suffix].start < end) {
      final ref = suffixes[suffix++];
      if (onCopied != null) chunks.add((start, ref.start, out.length));
      out..write(text.substring(start, ref.start))..write('][${ref.key}]');
      start = ref.end;
    }
    if (onCopied != null) chunks.add((start, end, out.length));
    return (out..write(text.substring(start, end))).toString();
  }

  final result = StringBuffer();
  void copied(int left, int right) {
    if (onCopied == null) return;
    for (final (start, end, offset) in chunks) {
      final from = math.max(offset, left);
      final to = math.min(offset + end - start, right);
      if (from < to) onCopied(start + from - offset, start + to - offset, result.length + from - left);
    }
    chunks.clear();
  }

  void appendSource(int start, int end) {
    final words = source(start, end);
    copied(0, words.length);
    result.write(words);
  }

  var cursor = 0;
  int? first, last;
  var adjacent = false;
  for (final edit in additions) {
    if (cursor != edit.start) adjacent = '*~'.contains(text[edit.start - 1]);
    appendSource(cursor, edit.start);
    for (final part in edit.parts) {
      final active = selected.contains(part);
      final marks = active ? _apply(part.marks, action, color, remove) : part.marks;
      final words = source(part.start, part.end);
      final left = words.length - words.trimLeft().length;
      final right = math.max(left, words.trimRight().length);
      final body = words.substring(left, right);
      final (open, close) = _wrap(body.isEmpty ? 0 : marks, body,
          adjacent: adjacent && left == 0 || edit.end < text.length && '*~'.contains(text[edit.end]));
      result..write(words.substring(0, left))..write(open);
      if (active) first ??= result.length;
      copied(left, right);
      result.write(body);
      if (active) last = result.length;
      result..write(close)..write(words.substring(right));
      final tail = close.isEmpty ? words : close;
      adjacent = (tail.endsWith('*') || tail.endsWith('~')) && right == words.length;
    }
    cursor = edit.end;
  }
  appendSource(cursor, text.length);
  if (first == null || last == null) return value;
  final forward = selection.baseOffset < selection.extentOffset;
  return value.copyWith(text: result.toString(), selection: selection.copyWith(
    baseOffset: forward ? first : last, extentOffset: forward ? last : first,
  ));
}

class MarkdownBoundaries extends TextInputFormatter {
  const MarkdownBoundaries();

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final TextEditingValue(:text, :selection, :composing) = oldValue;
    if (!selection.isValid || !newValue.selection.isValid || !newValue.selection.isCollapsed ||
        !composing.isCollapsed || !newValue.composing.isCollapsed || text == newValue.text) {
      return newValue;
    }
    final caret = newValue.selection.extentOffset;
    if (caret > newValue.text.length || selection.end > text.length) return newValue;
    final deleted = text.length - newValue.text.length;
    var start = selection.start;
    var end = selection.end;
    final backspace = caret < start;
    final removing = selection.isCollapsed && deleted > 0;
    if (selection.isCollapsed && !removing &&
        (caret < start || !newValue.text.substring(start, caret).contains('\n'))) {
      return newValue;
    }
    if (removing) {
      start = caret;
      end = caret + deleted;
    }
    if (caret < start || end > text.length || !newValue.text.startsWith(text.substring(0, start)) ||
        newValue.text.substring(caret) != text.substring(end)) {
      return newValue;
    }
    if (removing && deleted > 1 && text.substring(start, end).contains('\n')) return newValue;
    final pairs = <(int, int, int, int)>[];
    for (final line in textLines(text)) {
      if (line.end < start || line.start > end) continue;
      textParts(text, line, onPair: (a, b, c, d) => pairs.add((a, b, c, d)));
    }
    if (pairs.isEmpty) return newValue;
    if (removing) {
      final hidden = [
        for (final (a, b, c, d) in pairs) ...[(a, b), (c, d)],
      ]..sort((a, b) => a.$1.compareTo(b.$1));
      if (backspace) {
        for (final (a, b) in hidden.reversed) {
          if (end > a && end <= b) end = a;
        }
        if (end == 0) return oldValue;
        if (end != selection.start) start = end - text.substring(0, end).characters.last.length;
      } else {
        for (final (a, b) in hidden) {
          if (start >= a && start < b) start = b;
        }
        if (start == text.length) return oldValue;
        if (start != selection.start) end = start + text.substring(start).characters.first.length;
      }
    }
    final inserted = removing ? '' : newValue.text.substring(start, caret);
    if (inserted.isNotEmpty) {
      for (final (a, b, c, d) in pairs) {
        if (start <= a && end >= d) continue;
        if (start >= a && start <= b && end >= b && end <= d) start = b;
        if (end >= c && end <= d && start >= b && start <= c) end = c;
      }
    }
    final close = StringBuffer();
    final open = StringBuffer();
    for (final (a, b, c, d) in pairs.reversed) {
      if (start > a && start < b) start = b;
      if (end > c && end < d) end = c;
      if (start <= b && end >= c && (inserted.isEmpty || start < a)) {
        start = math.min(start, a);
        end = math.max(end, d);
      } else if (start >= b && start < d && end >= d) {
        close.write(text.substring(c, d));
      }
    }
    for (final (a, b, c, _) in pairs) {
      if (start <= a && end > a && end < c) open.write(text.substring(a, b));
    }
    if (end < start) return oldValue;
    var replacement = inserted;
    var position = start + inserted.length;
    if (inserted.contains('\n')) {
      for (final (a, b, c, d) in pairs.reversed) {
        if (start < b || end > c) continue;
        final lead = text.substring(a, b);
        final trail = text.substring(c, d);
        if (inserted.contains('$trail\n$lead')) return newValue;
        final body = text.substring(b, start) + replacement + text.substring(end, c);
        final offset = position - b;
        final output = StringBuffer();
        var at = 0;
        position = a + offset;
        for (final line in body.split('\n')) {
          if (at > 0) output.writeln();
          final words = line.trim();
          if (words.isEmpty) {
            output.write(line);
          } else {
            final left = line.length - line.trimLeft().length;
            final right = left + words.length;
            output..write(line.substring(0, left))..write(lead)..write(words)..write(trail)..write(line.substring(right));
            if (offset >= at + left) position += lead.length;
            if (offset > at + right) position += trail.length;
          }
          at += line.length + 1;
        }
        start = a;
        end = d;
        replacement = output.toString();
      }
    }
    return newValue.copyWith(
      text: text.replaceRange(start, end, '$replacement$close$open'),
      selection: TextSelection.collapsed(offset: position),
    );
  }
}
