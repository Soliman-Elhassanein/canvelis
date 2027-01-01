import '../canvas/render/text_marks.dart' show TextLineKind, parseImageLine, textLines;

enum WritingAction { explain, shorten, translate }

enum WritingApply { replaceRange, insertBelow }

enum WritingRefusal { stale, full, cut, same }

enum WritingFault { empty, outside }

final class WritingTarget {
  const WritingTarget({
    required this.name,
    required this.source,
    required this.start,
    required this.end,
    required this.current,
    this.id,
    this.page = false,
  });

  final int? id;
  final bool page;
  final String name;
  final String source;
  final int start;
  final int end;
  final bool Function() current;

  WritingFault? get fault {
    if (source.isEmpty || start < 0 || end < start || end > source.length) return WritingFault.outside;
    if (start == end || source.substring(start, end).trim().isEmpty) return WritingFault.empty;
    return null;
  }

  String? get excerpt => fault == null ? source.substring(start, end) : null;
}

sealed class WritingResult {
  const WritingResult();
}

final class WritingChanged extends WritingResult {
  const WritingChanged(this.text);

  final String text;
}

final class WritingRefused extends WritingResult {
  const WritingRefused(this.refusal);

  final WritingRefusal refusal;
}

String writingDirection(String draft) => draft.trim().replaceAll(RegExp(r'[.。]\s*$'), '');

String writingQuestion(WritingAction action, String draft, {String? excerpt, String? reference}) {
  final lead = excerpt == null ? 'the “$reference” reference' : 'this text';
  final verb = switch (action) {
    WritingAction.explain => 'Explain',
    WritingAction.shorten => 'Shorten',
    WritingAction.translate => 'Translate',
  };
  final direction = writingDirection(draft);
  final asked = direction.isEmpty ? '$verb $lead.' : '$verb $lead, $direction.';
  return excerpt == null ? asked : '$asked\n\n$excerpt';
}

String writingDraftQuestion(String draft, String excerpt) => '${draft.trim()}\n\n$excerpt';

List<(int, int)> writingProtectedSpans(String source) => [
  for (final line in textLines(source))
    if (line.kind == TextLineKind.image) (line.start, line.end),
];

WritingResult writingProposal({
  required WritingTarget target,
  required WritingApply apply,
  required String answer,
  required int most,
}) =>
    writingEdit(
      captured: target.source,
      current: target.source,
      start: target.start,
      end: target.end,
      answer: answer,
      apply: apply,
      most: most,
      protected: writingProtectedSpans(target.source),
    );

bool _keepsPictures(String current, String result, int start, int end, int at, WritingApply apply, String answer) {
  Map<int, (String, bool)> pictures(String source) {
    final found = <int, (String, bool)>{};
    for (final line in textLines(source)) {
      final text = source.substring(line.start, line.end);
      final visible = line.kind == TextLineKind.image;
      if (visible || parseImageLine(text)?.assetId != null) found[line.start] = (text, visible);
    }
    return found;
  }

  final after = pictures(result);
  for (final entry in pictures(current).entries) {
    final from = entry.key;
    final to = from + entry.value.$1.length;
    final int shift;
    if (apply == WritingApply.insertBelow) {
      shift = to <= at ? 0 : answer.length + 1;
    } else if (to <= start) {
      shift = 0;
    } else if (from >= end) {
      shift = answer.length - (end - start);
    } else if (start <= from && end >= to) {
      continue;
    } else {
      return false;
    }
    if (after.remove(from + shift) != entry.value) return false;
  }
  return after.isEmpty;
}

WritingResult writingEdit({
  required String captured,
  required String current,
  required int start,
  required int end,
  required String answer,
  required WritingApply apply,
  required int most,
  Iterable<(int, int)> protected = const [],
}) {
  if (captured != current || start < 0 || end < start || end > current.length || start == end) {
    return const WritingRefused(WritingRefusal.stale);
  }
  if (answer.trim().isEmpty) return const WritingRefused(WritingRefusal.stale);
  if (apply == WritingApply.replaceRange) {
    bool cuts((int, int) span) => start < span.$2 && span.$1 < end && (span.$1 < start || span.$2 > end);
    if (protected.any(cuts)) return const WritingRefused(WritingRefusal.cut);
  }
  final anchor = apply == WritingApply.insertBelow ? current.indexOf('\n', end - 1) : end;
  final at = apply == WritingApply.insertBelow && anchor < 0 ? current.length : anchor;
  final text = switch (apply) {
    WritingApply.replaceRange => current.replaceRange(start, end, answer),
    WritingApply.insertBelow => current.replaceRange(at, at, '\n$answer'),
  };
  if (text == current) return const WritingRefused(WritingRefusal.same);
  if (text.length > most) return const WritingRefused(WritingRefusal.full);
  if (!_keepsPictures(current, text, start, end, at, apply, answer)) return const WritingRefused(WritingRefusal.cut);
  return WritingChanged(text);
}

String writingRefusalMessage(WritingRefusal refusal, String noun) => switch (refusal) {
  WritingRefusal.stale => 'The $noun changed while you waited. Select the text again.',
  WritingRefusal.full => 'This $noun is full. Go on in a new one.',
  WritingRefusal.cut => 'Picture lines must stay whole. Select text around them.',
  WritingRefusal.same => 'That answer leaves the $noun unchanged.',
};
