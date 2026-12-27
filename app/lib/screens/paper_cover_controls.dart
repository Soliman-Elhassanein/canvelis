import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../settings.dart';
import '../src/rust/api.dart' show CoverSpecOut, PaperPattern, PaperSpecOut;
import 'cover_painter.dart';
import '../canvas/render/paper_painter.dart';
import '../theme/brand.dart';
import 'compact_switch.dart';
import 'paper_color.dart';

PaperSpecOut copyPaper(
  PaperSpecOut spec, {
  PaperPattern? pattern,
  int? paperColor,
  PaperPattern? basePattern,
  double? spacingMm,
  bool? marginEnabled,
  double? marginMm,
  int? lineColor,
  int? imageAssetId,
  bool? imageCoverFit,
}) {
  final nextPattern = pattern ?? spec.pattern;
  return PaperSpecOut(
    pattern: nextPattern,
    paperColor: paperColor ?? spec.paperColor,
    basePattern: basePattern ?? spec.basePattern,
    spacingMm: spacingMm ?? spec.spacingMm,
    marginEnabled: marginEnabled ?? spec.marginEnabled,
    marginMm: marginMm ?? spec.marginMm,
    lineColor: lineColor ?? spec.lineColor,
    imageAssetId: nextPattern == PaperPattern.customImage ? (imageAssetId ?? spec.imageAssetId) : null,
    imageCoverFit: imageCoverFit ?? spec.imageCoverFit,
  );
}

PaperSpecOut paperWithPattern(PaperSpecOut spec, PaperPattern pattern) =>
    copyPaper(spec, pattern: pattern);

class PaperPickerControls extends StatelessWidget {
  const PaperPickerControls({
    super.key,
    required this.spec,
    required this.allowImageBackground,
    required this.allowMargin,
    this.colors = const [],
    this.onAddColor,
    required this.onChanged,
    this.onPickImage,
    this.imageError,
    this.pickingImage = false,
    this.importedFileName,
  });

  final PaperSpecOut spec;
  final bool allowImageBackground;
  final bool allowMargin;
  final List<int> colors;
  final ValueChanged<int>? onAddColor;
  final ValueChanged<PaperSpecOut> onChanged;
  final Future<void> Function()? onPickImage;
  final String? imageError;
  final bool pickingImage;
  final String? importedFileName;

  static const List<PaperPattern> _builtInPatterns = [
    PaperPattern.blank,
    PaperPattern.lined,
    PaperPattern.dotted,
    PaperPattern.grid,
    PaperPattern.cornell,
    PaperPattern.music,
  ];

  @override
  Widget build(BuildContext context) {
    final patterns = [
      ..._builtInPatterns,
      if (allowImageBackground) PaperPattern.customImage,
    ];

    final t = BrandTokens.of(context);
    final edited = spec.pattern == PaperPattern.customPattern;
    final selected = edited ? spec.basePattern : spec.pattern;
    bool adjustable(PaperPattern p) => p == PaperPattern.lined || p == PaperPattern.grid || p == PaperPattern.dotted;
    final custom = edited || !adjustable(selected) ? spec : copyPaper(
      spec,
      pattern: PaperPattern.customPattern,
      basePattern: selected,
      spacingMm: !allowMargin || selected == PaperPattern.lined ? 8 : 5,
      lineColor: paperRuleColor(spec, infinite: !allowMargin).toARGB32(),
      marginEnabled: false,
    );
    final opacity = (Color(custom.lineColor).a * 100).roundToDouble().clamp(5.0, 100.0);
    final spacing = custom.spacingMm.clamp(PaperPalette.minSpacingMm, PaperPalette.maxSpacingMm);
    PaperSpecOut choice(PaperPattern pattern) => edited && adjustable(pattern)
        ? copyPaper(custom, basePattern: pattern)
        : paperWithPattern(spec, pattern);
    Widget heading(String label, [String? value]) => Row(children: [
      Expanded(child: Text(label, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.ink))),
      if (value != null) Text(value, style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.accent)),
    ]);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(children: [
          Expanded(child: heading('Paper style')),
          TextButton(
            onPressed: !edited ? null : () => onChanged(copyPaper(
              PaperPalette.defaultPaperSpec,
              pattern: selected,
              paperColor: spec.paperColor,
            )),
            child: const Text('Reset'),
          ),
        ]),
        const SizedBox(height: 6),
        LayoutBuilder(builder: (context, constraints) {
          final columns = constraints.maxWidth >= 248 ? 4 : 3;
          final width = (constraints.maxWidth - 6 * (columns - 1)) / columns;
          return Wrap(spacing: 6, runSpacing: 6, children: [
            for (final pattern in patterns)
              SizedBox(
                width: width,
                child: _PaperCard(
                  key: ValueKey('paper-card-${pattern.name}'),
                  label: paperPatternLabel(pattern),
                  spec: choice(pattern),
                  selected: selected == pattern,
                  onTap: () {
                    if (pattern == PaperPattern.customImage && spec.imageAssetId == null && onPickImage != null) {
                      onPickImage!();
                    } else {
                      onChanged(choice(pattern));
                    }
                  },
                ),
              ),
          ]);
        }),
        if (allowImageBackground)
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            minTileHeight: 40,
            shape: const Border(),
            collapsedShape: const Border(),
            title: Text(pageTemplates.contains(selected) ? paperPatternLabel(selected) : 'More templates',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: t.ink)),
            children: [
              LayoutBuilder(builder: (context, constraints) {
                final columns = (constraints.maxWidth / 100).floor().clamp(2, 6);
                final width = (constraints.maxWidth - (columns - 1) * 6) / columns;
                return Wrap(spacing: 6, runSpacing: 6, children: [
                  for (final pattern in pageTemplates)
                    SizedBox(width: width, child: _PaperCard(
                      key: ValueKey('paper-card-${pattern.name}'),
                      label: paperPatternLabel(pattern),
                      spec: choice(pattern),
                      selected: selected == pattern,
                      onTap: () => onChanged(choice(pattern)),
                    )),
                ]);
              }),
            ],
          ),
        const SizedBox(height: 8),
        PaperColorRow(
          pattern: false, value: spec.paperColor, colors: colors, onAdd: onAddColor,
          defaultColor: PaperPalette.defaultPaperSpec.paperColor,
          onChanged: (argb) => onChanged(copyPaper(spec, paperColor: argb)),
        ),
        if (adjustable(selected)) ...[
          Divider(height: 8, color: t.line),
          PaperColorRow(
            pattern: true, value: custom.lineColor | 0xFF000000, colors: colors, onAdd: onAddColor,
            defaultColor: paperRuleColor(copyPaper(spec, pattern: selected), infinite: !allowMargin).toARGB32(),
            onChanged: (argb) => onChanged(copyPaper(custom, lineColor: (custom.lineColor & 0xFF000000) | (argb & 0xFFFFFF))),
          ),
          const SizedBox(height: 8),
          heading('Opacity', '${opacity.round()}%'),
          Slider(
            key: const ValueKey('paper-opacity'),
            value: opacity,
            min: 5,
            max: 100,
            activeColor: t.accent,
            onChanged: (value) => onChanged(copyPaper(custom,
                lineColor: Color(custom.lineColor).withValues(alpha: value.round() / 100).toARGB32())),
          ),
          heading('Spacing', '${spacing.toStringAsFixed(1)} mm'),
          Slider(
            key: const ValueKey('paper-spacing'),
            value: spacing,
            min: PaperPalette.minSpacingMm,
            max: PaperPalette.maxSpacingMm,
            activeColor: t.accent,
            onChanged: (value) => onChanged(copyPaper(custom, spacingMm: (value * 2).roundToDouble() / 2)),
          ),
        ],
        if (adjustable(selected) && allowMargin) ...[
          CompactSwitchTile(
            title: const Text('Margin line'),
            value: custom.marginEnabled,
            onChanged: (value) => onChanged(copyPaper(custom, marginEnabled: value)),
          ),
          if (custom.marginEnabled) ...[
            heading('Margin offset', '${custom.marginMm.round()} mm'),
            Slider(
              value: custom.marginMm.clamp(PaperPalette.minMarginMm, PaperPalette.maxMarginMm),
              min: PaperPalette.minMarginMm,
              max: PaperPalette.maxMarginMm,
              activeColor: t.accent,
              onChanged: (value) => onChanged(copyPaper(custom, marginMm: value.roundToDouble())),
            ),
          ],
        ],
        if (allowImageBackground && spec.pattern == PaperPattern.customImage) ...[
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const ValueKey('paper-import-image-button'),
            onPressed: pickingImage ? null : onPickImage,
            style: OutlinedButton.styleFrom(
              minimumSize: const Size(160, 48),
              foregroundColor: BrandTokens.of(context).ink,
            ),
            icon: const Icon(Icons.image_outlined, size: 18),
            label: Text(
              pickingImage
                  ? 'Importing image...'
                  : (importedFileName != null ? 'Image: $importedFileName' : 'Import image background'),
            ),
          ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              _ChoicePill(
                label: 'Contain',
                selected: !spec.imageCoverFit,
                onTap: () => onChanged(copyPaper(spec, imageCoverFit: false)),
              ),
              _ChoicePill(
                label: 'Cover',
                selected: spec.imageCoverFit,
                onTap: () => onChanged(copyPaper(spec, imageCoverFit: true)),
              ),
            ],
          ),
        ],
        if (imageError != null) ...[
          const SizedBox(height: 8),
          Text(
            imageError!,
            style: TextStyle(fontSize: 13, color: BrandTokens.of(context).danger),
          ),
        ],
      ],
    );
  }
}

class CoverPickerControls extends StatelessWidget {
  const CoverPickerControls({
    super.key,
    required this.cover,
    required this.title,
    required this.coverImage,
    required this.onChanged,
    this.onPickImage,
    this.imageError,
    this.pickingImage = false,
  });

  final CoverSpecOut cover;
  final String? title;
  final ui.Image? coverImage;
  final ValueChanged<CoverSpecOut> onChanged;
  final Future<void> Function()? onPickImage;
  final String? imageError;
  final bool pickingImage;

  @override
  Widget build(BuildContext context) {
    final noneSelected = !cover.hasCover;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Cover design',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
        ),
        const SizedBox(height: 8),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            _CoverOptionTile(
              label: 'None',
              selected: noneSelected,
              onTap: () => onChanged(PaperPalette.noCover),
              child: Column(
                mainAxisAlignment: MainAxisAlignment.center,
                children: [
                  Icon(Icons.not_interested, size: 20, color: BrandTokens.of(context).graphite),
                  SizedBox(height: 4),
                  Text(
                    'None',
                    style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, color: BrandTokens.of(context).graphite),
                  ),
                ],
              ),
            ),
            for (final meta in builtInCovers)
              _CoverOptionTile(
                label: meta.name,
                selected: cover.hasCover &&
                    cover.imageAssetId == null &&
                    cover.builtInDesign == meta.id,
                onTap: () => onChanged(
                  CoverSpecOut(
                    hasCover: true,
                    builtInDesign: meta.id,
                    showTitle: cover.showTitle,
                  ),
                ),
                child: CoverPreviewCard(
                  cover: CoverSpecOut(
                    hasCover: true,
                    builtInDesign: meta.id,
                    showTitle: false,
                  ),
                  title: title,
                ),
              ),
            if (cover.hasCover && cover.imageAssetId != null)
              _CoverOptionTile(
                label: 'Imported cover',
                selected: true,
                onTap: () {},
                child: CoverPreviewCard(
                  cover: cover,
                  title: title,
                  coverImage: coverImage,
                ),
              ),
          ],
        ),
        const SizedBox(height: 12),
        OutlinedButton.icon(
          key: const ValueKey('cover-import-image-button'),
          onPressed: pickingImage ? null : onPickImage,
          style: OutlinedButton.styleFrom(
            minimumSize: const Size(160, 48),
            foregroundColor: BrandTokens.of(context).ink,
          ),
          icon: const Icon(Icons.add_photo_alternate_outlined, size: 18),
          label: Text(pickingImage ? 'Importing cover...' : 'Import cover image'),
        ),
        if (imageError != null) ...[
          const SizedBox(height: 8),
          Text(
            imageError!,
            style: TextStyle(fontSize: 13, color: BrandTokens.of(context).danger),
          ),
        ],
        if (cover.hasCover) ...[
          const SizedBox(height: 6),
          CompactSwitchTile(
            title: const Text('Show title on cover'),
            value: cover.showTitle,
            onChanged: (value) => onChanged(
              CoverSpecOut(
                hasCover: cover.hasCover,
                builtInDesign: cover.builtInDesign,
                showTitle: value,
                imageAssetId: cover.imageAssetId,
                pdfPageIndex: cover.pdfPageIndex,
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _CoverOptionTile extends StatelessWidget {
  const _CoverOptionTile({
    required this.label,
    required this.selected,
    required this.onTap,
    required this.child,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: label,
      child: Semantics(
        button: true,
        selected: selected,
        label: 'Cover $label',
        excludeSemantics: true,
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(8),
          child: Container(
            width: 64,
            height: 84,
            decoration: BoxDecoration(
              color: BrandTokens.of(context).surface,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(
                color: selected ? BrandTokens.of(context).accent : BrandTokens.of(context).edge,
                width: selected ? 2.2 : 1.0,
              ),
            ),
            clipBehavior: Clip.antiAlias,
            child: child,
          ),
        ),
      ),
    );
  }
}

class _PaperCard extends StatelessWidget {
  const _PaperCard({
    super.key,
    required this.label,
    required this.spec,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final PaperSpecOut spec;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final template = pageTemplates.contains(spec.pattern);
    final icon = switch (spec.pattern) {
      PaperPattern.customImage => Icons.image_outlined,
      _ => null,
    };
    return Semantics(
      button: true,
      selected: selected,
      label: 'Paper style $label',
      excludeSemantics: true,
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Ink(
          decoration: BoxDecoration(
            color: selected ? t.selected : t.desk,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: selected ? t.accent : t.line, width: selected ? 1.5 : 1),
          ),
          padding: const EdgeInsets.symmetric(vertical: 8, horizontal: 4),
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: template ? 60 : 48,
              height: template ? 82 : 32,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(4),
                border: Border.all(color: t.line),
              ),
              clipBehavior: Clip.antiAlias,
              child: icon == null
                  ? PaperPreviewCard(
                      spec: spec.pattern == PaperPattern.customPattern
                          ? copyPaper(spec, lineColor: (spec.lineColor & 0xFFFFFF) | 0xFF000000)
                          : spec,
                      pageWidthMm: template ? 150 : spec.pattern == PaperPattern.music ? 64 : 42,
                      pageHeightMm: template ? 205 : spec.pattern == PaperPattern.music ? 44 : 28,
                    )
                  : Icon(icon, size: 20, color: t.ink),
            ),
            const SizedBox(height: 5),
            SizedBox(
              height: template ? MediaQuery.textScalerOf(context).scale(12) * 2.6 : null,
              child: Center(child: Text(
                label,
                maxLines: template ? 2 : 1,
                textAlign: TextAlign.center,
                overflow: TextOverflow.ellipsis,
                style: TextStyle(fontSize: 12, height: 1.25, fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                    color: selected ? t.accent : t.ink),
              )),
            ),
          ]),
        ),
      ),
    );
  }
}

ButtonStyle selectedButtonStyle(
  BuildContext context, {
  required bool selected,
  Size minimumSize = const Size(48, 48),
  EdgeInsetsGeometry? padding,
}) {
  final t = BrandTokens.of(context);
  return OutlinedButton.styleFrom(
    minimumSize: minimumSize,
    padding: padding,
    backgroundColor: selected ? t.selected : t.surface,
    foregroundColor: t.ink,
    side: BorderSide(color: selected ? t.accent : t.edge, width: selected ? 1.5 : 1.0),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
  );
}

class _ChoicePill extends StatelessWidget {
  const _ChoicePill({
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return OutlinedButton(
      onPressed: onTap,
      style: selectedButtonStyle(
        context,
        selected: selected,
        minimumSize: const Size(56, 48),
        padding: const EdgeInsets.symmetric(horizontal: 14),
      ),
      child: Text(
        label,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    );
  }
}
