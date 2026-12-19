enum ExportFormat {
  png('Image (PNG)', 'png', 'image/png'),
  pdf('PDF', 'pdf', 'application/pdf'),
  svg('SVG', 'svg', 'image/svg+xml'),
  canvelis('Canvelis file', 'cnvl', 'application/octet-stream');

  const ExportFormat(this.label, this.extension, this.mimeType);
  final String label;
  final String extension;
  final String mimeType;

  /// The formats this build can write; the sheet offers only these.
  static const ready = [png, pdf, svg, canvelis];
}

enum ExportRange {
  screen('What’s on screen'),
  allPages('All pages'),
  pageRange('Pages'),
  wholeCanvas('Whole canvas');

  const ExportRange(this.label);
  final String label;

  /// The ranges this build can export; the sheet offers only these.
  static const ready = [allPages, pageRange, screen, wholeCanvas];

  bool fits({required bool pages}) => switch (this) {
    ExportRange.screen => true,
    ExportRange.allPages || ExportRange.pageRange => pages,
    ExportRange.wholeCanvas => !pages,
  };
}

class ExportChoice {
  const ExportChoice(this.format, this.range, {this.pageFrom, this.pageTo});

  final ExportFormat format;
  final ExportRange range;
  final int? pageFrom;
  final int? pageTo;

  /// The choice the sheet opens on. Without a usable remembered choice, page canvases start on
  /// PDF and All pages and infinite canvases on PNG and What's on screen; anything this build
  /// cannot export falls back to the first thing it can.
  factory ExportChoice.opening({
    required bool pages,
    ExportFormat? remembered,
    ExportRange? rememberedRange,
  }) {
    final format = [?remembered, pages ? ExportFormat.pdf : ExportFormat.png]
        .firstWhere(ExportFormat.ready.contains, orElse: () => ExportFormat.ready.first);
    final range = [
      if (rememberedRange != null && rememberedRange.fits(pages: pages)) rememberedRange,
      pages ? ExportRange.allPages : ExportRange.screen,
    ].firstWhere(ExportRange.ready.contains, orElse: () => ExportRange.ready.first);
    return ExportChoice(format, range);
  }

  ExportChoice withFormat(ExportFormat format) =>
      ExportChoice(format, range, pageFrom: pageFrom, pageTo: pageTo);

  ExportChoice withRange(ExportRange range, {int? pageFrom, int? pageTo}) => ExportChoice(
    format,
    range,
    pageFrom: range == ExportRange.pageRange ? (pageFrom ?? this.pageFrom) : null,
    pageTo: range == ExportRange.pageRange ? (pageTo ?? this.pageTo) : null,
  );

  ExportChoice withPages(int from, int to) =>
      ExportChoice(format, range, pageFrom: from, pageTo: to);

  /// The canvas name plus the format's extension; "Canvas" when the name is empty.
  String suggestedName(String canvasName) {
    final name = canvasName.trim();
    return '${name.isEmpty ? 'Canvas' : name}.${format.extension}';
  }

  @override
  bool operator ==(Object other) =>
      other is ExportChoice &&
      other.format == format &&
      other.range == range &&
      other.pageFrom == pageFrom &&
      other.pageTo == pageTo;

  @override
  int get hashCode => Object.hash(format, range, pageFrom, pageTo);
}

/// What the sheet shows for one choice: whether the range has ink, how much ink is too deep for
/// other apps, and the image size, which [pngLimited] marks as cut down by this device's cap.
class ExportSummary {
  const ExportSummary({
    required this.hasInk,
    this.deepInk = 0,
    this.hasDeepEmbed = false,
    this.floatingLeftOut = 0,
    this.pngSize = (0, 0),
    this.pngLimited = false,
  });

  final bool hasInk;
  final int deepInk;
  final bool hasDeepEmbed;
  final int floatingLeftOut;
  final (int, int) pngSize;
  final bool pngLimited;
}
