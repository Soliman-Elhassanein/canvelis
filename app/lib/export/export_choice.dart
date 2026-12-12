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
  static const ready = [png, canvelis];
}

enum ExportRange {
  screen('What’s on screen'),
  allPages('All pages'),
  wholeCanvas('Whole canvas');

  const ExportRange(this.label);
  final String label;

  /// The ranges this build can export; the sheet offers only these.
  static const ready = [screen];

  bool fits({required bool pages}) => this != allPages || pages;
}

class ExportChoice {
  const ExportChoice(this.format, this.range);

  final ExportFormat format;
  final ExportRange range;

  /// The choice the sheet opens on. Without a usable remembered choice, page canvases start on
  /// PDF and All pages and infinite canvases on PNG and What's on screen; anything this build
  /// cannot export yet falls back to the first thing it can.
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

  ExportChoice withFormat(ExportFormat format) => ExportChoice(format, range);
  ExportChoice withRange(ExportRange range) => ExportChoice(format, range);

  /// The canvas name plus the format's extension; "Canvas" when the name is empty.
  String suggestedName(String canvasName) {
    final name = canvasName.trim();
    return '${name.isEmpty ? 'Canvas' : name}.${format.extension}';
  }

  @override
  bool operator ==(Object other) =>
      other is ExportChoice && other.format == format && other.range == range;

  @override
  int get hashCode => Object.hash(format, range);
}
