import '../src/rust/api.dart' show SkipReason;

/// The messages when nothing was added for one reason.
const _single = {
  SkipReason.notImage: 'Canvelis can add PNG and JPEG images.',
  SkipReason.damaged: "That image is damaged and can't be opened.",
  SkipReason.tooLarge: 'That image is too large. The limit is 50 MB and 100 megapixels.',
  SkipReason.unreadable: "Canvelis couldn't read that file.",
  SkipReason.embedLimit: 'This canvas already has 200 embeds, the most it can hold.',
  SkipReason.byteLimit: 'This canvas has no room for more images. The limit is 100 MB.',
};

String _plural(int n, String one, String many) => '$n ${n == 1 ? one : many}';

String _phrase(SkipReason reason, int n) => switch (reason) {
  SkipReason.notImage => _plural(n, "file that isn't a PNG or JPEG image", "files that aren't PNG or JPEG images"),
  SkipReason.damaged => _plural(n, 'damaged image', 'damaged images'),
  SkipReason.tooLarge => _plural(n, 'image over 50 MB or 100 megapixels', 'images over 50 MB or 100 megapixels'),
  SkipReason.unreadable => _plural(n, "file Canvelis couldn't read", "files Canvelis couldn't read"),
  SkipReason.overTwenty => '$n because you can add up to 20 images at once',
  SkipReason.embedLimit => '$n because this canvas holds at most 200 embeds',
  SkipReason.byteLimit => '$n because this canvas has no room for more images',
};

/// One message for an add of [total] files that added [added] and skipped the counts in
/// [skipped], with reasons in [SkipReason] order; null when nothing was skipped.
String? addMessage(int added, int total, Map<SkipReason, int> skipped) {
  final reasons = [
    for (final reason in SkipReason.values)
      if ((skipped[reason] ?? 0) > 0) reason,
  ];
  if (reasons.isEmpty) return null;
  if (added == 0 && reasons.length == 1) {
    final reason = reasons.single;
    return _single[reason] ?? 'Skipped ${_phrase(reason, skipped[reason]!)}.';
  }
  if (reasons case [SkipReason.notImage]) {
    final n = skipped[SkipReason.notImage]!;
    return 'Added $added of $total. ${n == 1 ? "1 file isn't a PNG or JPEG image." : "$n files aren't PNG or JPEG images."}';
  }
  final parts = [for (final reason in reasons) _phrase(reason, skipped[reason]!)];
  final list = parts.length == 1
      ? parts.single
      : '${parts.sublist(0, parts.length - 1).join(', ')}, and ${parts.last}';
  return 'Added $added of $total. Skipped $list.';
}

/// Read out after an add that needed no message.
String addedAnnouncement(int added) =>
    'Added ${_plural(added, 'image', 'images')}, pinned and selected.';

/// Read out when Cancel stops an add.
const addCancelledAnnouncement = 'Adding cancelled. Nothing was added.';

/// The progress toast's text.
String addingMessage(int images) => 'Adding ${_plural(images, 'image', 'images')}…';
