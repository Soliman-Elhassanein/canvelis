import 'dart:math' as math;

import 'pdf_layout.dart';

typedef PdfHeading = ({int depth, String title, int? page, bool midPage});
typedef PdfBook = ({int pageCount, List<PdfHeading> headings, bool signed});
typedef PdfPages = ({int first, int count});

enum PdfSaveProblem { cannotOpen, changedElsewhere, cannotAppend, markRefused, cannotWrite }

class PdfSaveFailed implements Exception {
  const PdfSaveFailed(this.problem, [this.cause]) : replacement = null, restored = null;
  const PdfSaveFailed.changed(PdfStamp stamp)
      : problem = PdfSaveProblem.changedElsewhere, replacement = stamp, restored = null, cause = null;
  const PdfSaveFailed.rolledBack(PdfStamp stamp, this.cause)
      : problem = PdfSaveProblem.cannotWrite, replacement = null, restored = stamp;

  final PdfStamp? replacement;
  final PdfStamp? restored;

  final PdfSaveProblem problem;
  final Object? cause;

  @override
  String toString() => 'PdfSaveFailed: ${problem.name}${cause == null ? '' : ' ($cause)'}';
}

class PdfNeedsPassword implements Exception {
  const PdfNeedsPassword();
}

typedef PdfStamp = ({int length, DateTime modified, String digest});
typedef PdfContents = ({PdfBook book, List<PdfPageSize> sizes, bool readOnly, PdfStamp stamp});

class PdfMissing implements Exception {
  const PdfMissing();
}

class PdfJobDropped implements Exception {
  const PdfJobDropped();
}

class PdfChapter {
  const PdfChapter({required this.title, required this.first, required this.last, required this.parts});

  final String title;
  final int first;
  final int last;
  final List<PdfChapter> parts;

  Iterable<PdfChapter> get leaves => parts.isEmpty ? [this] : parts.expand((part) => part.leaves);
}

class _Entry {
  _Entry(this.heading);

  final PdfHeading heading;
  final parts = <_Entry>[];

  ({int page, bool midPage})? place(int pageCount) {
    final page = heading.page;
    if (page != null && page >= 0 && page < pageCount) return (page: page, midPage: heading.midPage);
    for (final part in parts) {
      if (part.place(pageCount) case final place?) return place;
    }
    return null;
  }
}

List<PdfChapter> pdfChapters(PdfBook book) {
  final top = <_Entry>[];
  final open = <_Entry>[];
  for (final heading in book.headings) {
    while (open.isNotEmpty && open.last.heading.depth >= heading.depth) {
      open.removeLast();
    }
    final entry = _Entry(heading);
    (open.isEmpty ? top : open.last.parts).add(entry);
    open.add(entry);
  }
  return _chapters(top, book.pageCount, book.pageCount - 1);
}

List<PdfChapter> _chapters(List<_Entry> entries, int pageCount, int lastPage) {
  final placed = [
    for (final entry in entries)
      if (entry.place(pageCount) case final place?) (entry: entry, place: place),
  ];
  return [
    for (final (i, (:entry, :place)) in placed.indexed)
      () {
        final next = i + 1 < placed.length ? placed[i + 1].place : null;
        final end = next == null ? lastPage : next.page - (next.midPage ? 0 : 1);
        final parts = _chapters(entry.parts, pageCount, math.max(place.page, end));
        final title = entry.heading.title.replaceAll(RegExp(r'\s+'), ' ').trim();
        return PdfChapter(
          title: title.isEmpty ? 'Page ${place.page + 1}' : title,
          first: parts.fold(place.page, (first, part) => math.min(first, part.first)),
          last: parts.fold(math.max(place.page, end), (last, part) => math.max(last, part.last)),
          parts: parts,
        );
      }(),
  ];
}

typedef PdfContentsRow = ({String title, int depth, int page});

List<PdfContentsRow> contentsRows(List<PdfChapter> chapters, List<int> shown, [int depth = 0]) => [
  for (final chapter in chapters)
    if (shown.where((page) => page >= chapter.first && page <= chapter.last).firstOrNull case final page?) ...[
      (title: chapter.title, depth: depth, page: page),
      ...contentsRows(chapter.parts, shown, depth + 1),
    ],
];

int? currentRow(List<PdfContentsRow> rows, int page) {
  int? best;
  for (final (index, row) in rows.indexed) {
    if (row.page <= page && (best == null || row.page >= rows[best].page)) best = index;
  }
  return best;
}

bool? chapterTicked(PdfChapter chapter, Set<PdfChapter> ticked) {
  final leaves = chapter.leaves;
  if (leaves.every(ticked.contains)) return true;
  return leaves.any(ticked.contains) ? null : false;
}

Set<PdfChapter> toggleChapter(PdfChapter chapter, Set<PdfChapter> ticked) => chapterTicked(chapter, ticked) == true
    ? ticked.difference(chapter.leaves.toSet())
    : ticked.union(chapter.leaves.toSet());

List<PdfChapter> pickedChapters(List<PdfChapter> chapters, Set<PdfChapter> ticked) => [
  for (final chapter in chapters)
    if (chapterTicked(chapter, ticked) == true) chapter else ...pickedChapters(chapter.parts, ticked),
];

List<PdfPages> chapterPages(List<PdfChapter> picked) {
  final pages = <PdfPages>[];
  for (final chapter in [...picked]..sort((a, b) => a.first.compareTo(b.first))) {
    final before = pages.lastOrNull;
    if (before != null && chapter.first <= before.first + before.count) {
      final end = math.max(before.first + before.count, chapter.last + 1);
      pages.last = (first: before.first, count: end - before.first);
    } else {
      pages.add((first: chapter.first, count: chapter.last - chapter.first + 1));
    }
  }
  return pages;
}

PdfPages? typedPages(String from, String to, int pageCount) {
  final first = int.tryParse(from);
  final last = int.tryParse(to);
  if (first == null || last == null || first < 1 || last < first || last > pageCount) return null;
  return (first: first - 1, count: last - first + 1);
}

int countPages(List<PdfPages> pages) => pages.fold(0, (sum, part) => sum + part.count);

String pageCountText(int count) => count == 1 ? '1 page' : '$count pages';

String pageSpan(int first, int last) => first == last ? '${first + 1}' : '${first + 1}–${last + 1}';
