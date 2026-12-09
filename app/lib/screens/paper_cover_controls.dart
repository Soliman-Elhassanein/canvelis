import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'cover_painter.dart';
import 'paper_painter.dart';
import '../theme/brand.dart';

/// Reusable paper color, ruling, custom-pattern, and image background picker controls.
class PaperPickerControls extends StatelessWidget {
  const PaperPickerControls({
    super.key,
    required this.spec,
    required this.allowImageBackground,
    required this.allowMargin,
    required this.onChanged,
    this.onPickImage,
    this.imageError,
    this.pickingImage = false,
    this.importedFileName,
  });

  final core.PaperSpecOut spec;
  final bool allowImageBackground;
  final bool allowMargin;
  final ValueChanged<core.PaperSpecOut> onChanged;
  final Future<void> Function()? onPickImage;
  final String? imageError;
  final bool pickingImage;
  final String? importedFileName;

  static const List<core.PaperPattern> _builtInPatterns = [
    core.PaperPattern.blank,
    core.PaperPattern.lined,
    core.PaperPattern.grid,
    core.PaperPattern.dotted,
    core.PaperPattern.cornell,
    core.PaperPattern.music,
    core.PaperPattern.customPattern,
  ];

  core.PaperSpecOut _withPattern(core.PaperPattern next) => core.PaperSpecOut(
    pattern: next,
    paperColor: spec.paperColor,
    basePattern: spec.basePattern,
    spacingMm: spec.spacingMm,
    marginEnabled: spec.marginEnabled,
    marginMm: spec.marginMm,
    lineColor: spec.lineColor,
    imageAssetId: spec.imageAssetId,
    imageCoverFit: spec.imageCoverFit,
  );

  core.PaperSpecOut _with({
    int? paperColor,
    core.PaperPattern? basePattern,
    double? spacingMm,
    bool? marginEnabled,
    double? marginMm,
    int? lineColor,
    bool? imageCoverFit,
  }) => core.PaperSpecOut(
    pattern: spec.pattern,
    paperColor: paperColor ?? spec.paperColor,
    basePattern: basePattern ?? spec.basePattern,
    spacingMm: spacingMm ?? spec.spacingMm,
    marginEnabled: marginEnabled ?? spec.marginEnabled,
    marginMm: marginMm ?? spec.marginMm,
    lineColor: lineColor ?? spec.lineColor,
    imageAssetId: spec.imageAssetId,
    imageCoverFit: imageCoverFit ?? spec.imageCoverFit,
  );

  @override
  Widget build(BuildContext context) {
    final patterns = [
      ..._builtInPatterns,
      if (allowImageBackground) core.PaperPattern.customImage,
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Paper color',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 4,
          runSpacing: 4,
          children: [
            for (final (name, argb) in PaperPalette.colors)
              _ColorSwatchTarget(
                name: name,
                semanticLabel: 'Paper color $name',
                argb: argb,
                selected: spec.paperColor == argb,
                onTap: () => onChanged(_with(paperColor: argb)),
              ),
          ],
        ),
        const SizedBox(height: 12),
        Text(
          'Paper style',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          children: [
            for (final pattern in patterns)
              _PaperCard(
                key: ValueKey('paper-card-${pattern.name}'),
                label: paperPatternLabel(pattern),
                spec: _withPattern(pattern),
                selected: spec.pattern == pattern,
                onTap: () {
                  if (pattern == core.PaperPattern.customImage &&
                      spec.imageAssetId == null &&
                      onPickImage != null) {
                    onPickImage!();
                  } else {
                    onChanged(_withPattern(pattern));
                  }
                },
              ),
          ],
        ),
        if (spec.pattern == core.PaperPattern.customPattern) ...[
          const SizedBox(height: 14),
          Text(
            'Custom pattern',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final (base, label) in const [
                (core.PaperPattern.lined, 'Lines'),
                (core.PaperPattern.grid, 'Grid'),
                (core.PaperPattern.dotted, 'Dots'),
              ])
                _ChoicePill(
                  label: label,
                  selected: spec.basePattern == base,
                  onTap: () => onChanged(_with(basePattern: base)),
                ),
            ],
          ),
          const SizedBox(height: 10),
          Row(
            children: [
              Expanded(
                child: Text(
                  'Spacing',
                  style: TextStyle(fontSize: 13, color: BrandTokens.of(context).ink),
                ),
              ),
              Text(
                '${spec.spacingMm.clamp(3.0, 25.0).toStringAsFixed(1)} mm',
                style: TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                  color: BrandTokens.of(context).graphite,
                ),
              ),
            ],
          ),
          Slider(
            value: spec.spacingMm.clamp(3.0, 25.0),
            min: 3.0,
            max: 25.0,
            divisions: 44,
            activeColor: BrandTokens.of(context).ink,
            onChanged: (value) => onChanged(_with(spacingMm: (value * 2).roundToDouble() / 2)),
          ),
          if (allowMargin) ...[
            SwitchListTile(
              dense: true,
              contentPadding: EdgeInsets.zero,
              title: const Text('Margin line'),
              activeThumbColor: BrandTokens.of(context).ink,
              value: spec.marginEnabled,
              onChanged: (value) => onChanged(_with(marginEnabled: value)),
            ),
            if (spec.marginEnabled) ...[
              Row(
                children: [
                  Expanded(
                    child: Text(
                      'Margin offset',
                      style: TextStyle(fontSize: 13, color: BrandTokens.of(context).ink),
                    ),
                  ),
                  Text(
                    '${spec.marginMm.clamp(10.0, 60.0).round()} mm',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: BrandTokens.of(context).graphite,
                    ),
                  ),
                ],
              ),
              Slider(
                value: spec.marginMm.clamp(10.0, 60.0),
                min: 10.0,
                max: 60.0,
                divisions: 50,
                activeColor: BrandTokens.of(context).ink,
                onChanged: (value) => onChanged(_with(marginMm: value.roundToDouble())),
              ),
            ],
          ],
          const SizedBox(height: 6),
          Text(
            'Line color',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 4,
            runSpacing: 4,
            children: [
              for (final (name, argb) in PaperPalette.lineColors)
                _ColorSwatchTarget(
                  name: name,
                  semanticLabel: 'Line color $name',
                  argb: argb,
                  selected: spec.lineColor == argb,
                  onTap: () => onChanged(_with(lineColor: argb)),
                ),
            ],
          ),
        ],
        if (allowImageBackground && spec.pattern == core.PaperPattern.customImage) ...[
          const SizedBox(height: 12),
          OutlinedButton.icon(
            key: const ValueKey('paper-import-image-button'),
            onPressed: pickingImage ? null : onPickImage,
            style: OutlinedButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(160, 48),
              foregroundColor: BrandTokens.of(context).ink,
              side: BorderSide(color: BrandTokens.of(context).line),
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
                onTap: () => onChanged(_with(imageCoverFit: false)),
              ),
              _ChoicePill(
                label: 'Cover',
                selected: spec.imageCoverFit,
                onTap: () => onChanged(_with(imageCoverFit: true)),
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

/// Reusable cover picker showing None, built-in cover designs, and local image import.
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

  final core.CoverSpecOut cover;
  final String? title;
  final ui.Image? coverImage;
  final ValueChanged<core.CoverSpecOut> onChanged;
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
                  core.CoverSpecOut(
                    hasCover: true,
                    builtInDesign: meta.id,
                    showTitle: cover.showTitle,
                  ),
                ),
                child: CoverPreviewCard(
                  cover: core.CoverSpecOut(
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
            visualDensity: VisualDensity.standard,
            minimumSize: const Size(160, 48),
            foregroundColor: BrandTokens.of(context).ink,
            side: BorderSide(color: BrandTokens.of(context).line),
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
          SwitchListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: const Text('Show title on cover'),
            activeThumbColor: BrandTokens.of(context).ink,
            value: cover.showTitle,
            onChanged: (value) => onChanged(
              core.CoverSpecOut(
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
                color: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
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

class _ColorSwatchTarget extends StatelessWidget {
  const _ColorSwatchTarget({
    required this.name,
    required this.semanticLabel,
    required this.argb,
    required this.selected,
    required this.onTap,
  });

  final String name;
  final String semanticLabel;
  final int argb;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final color = Color(argb);
    final light = color.computeLuminance() > 0.6;
    return Tooltip(
      message: name,
      child: Semantics(
        button: true,
        selected: selected,
        label: semanticLabel,
        excludeSemantics: true,
        child: InkResponse(
          radius: 24,
          onTap: onTap,
          child: SizedBox.square(
            dimension: 48,
            child: Center(
              child: Container(
                width: 28,
                height: 28,
                decoration: BoxDecoration(
                  color: color,
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: BrandTokens.of(context).graphite.withValues(alpha: 0.6),
                    width: 1.5,
                  ),
                  boxShadow: selected
                      ? [
                          BoxShadow(color: BrandTokens.of(context).surface, spreadRadius: 2),
                          BoxShadow(color: BrandTokens.of(context).ink, spreadRadius: 3.5),
                        ]
                      : null,
                ),
                child: selected
                    ? Icon(
                        Icons.check,
                        size: 16,
                        color: light ? BrandTokens.light.ink : Colors.white,
                      )
                    : null,
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// A paper style shown as a small sheet drawn with that pattern and color, named underneath.
class _PaperCard extends StatelessWidget {
  const _PaperCard({
    super.key,
    required this.label,
    required this.spec,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final core.PaperSpecOut spec;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final icon = switch (spec.pattern) {
      core.PaperPattern.customImage => Icons.image_outlined,
      core.PaperPattern.customPattern => Icons.tune,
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
        child: SizedBox(
          width: 64,
          child: Column(mainAxisSize: MainAxisSize.min, children: [
            Container(
              width: 56,
              height: 72,
              margin: const EdgeInsets.only(top: 4),
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(3),
                border: Border.all(color: selected ? t.ink : t.line, width: selected ? 2.5 : 1),
                boxShadow: [BoxShadow(color: Colors.black.withValues(alpha: 0.12), blurRadius: 3, offset: const Offset(0, 1))],
              ),
              clipBehavior: Clip.antiAlias,
              child: CustomPaint(
                painter: _PaperCardPainter(spec),
                child: icon == null ? null : Center(child: Icon(icon, size: 20, color: BrandTokens.light.graphite)),
              ),
            ),
            const SizedBox(height: 4),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: 12, fontWeight: selected ? FontWeight.w600 : FontWeight.w500, color: t.ink),
            ),
          ]),
        ),
      ),
    );
  }
}

class _PaperCardPainter extends CustomPainter {
  const _PaperCardPainter(this.spec);

  final core.PaperSpecOut spec;

  @override
  void paint(Canvas canvas, Size size) => paintPagePaper(
    canvas,
    Offset.zero & size,
    spec,
    pageWidthMm: 105,
    pageHeightMm: 135,
  );

  @override
  bool shouldRepaint(_PaperCardPainter old) => old.spec != spec;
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
      style: OutlinedButton.styleFrom(
        visualDensity: VisualDensity.standard,
        minimumSize: const Size(56, 48),
        padding: const EdgeInsets.symmetric(horizontal: 14),
        backgroundColor: selected ? BrandTokens.of(context).desk : BrandTokens.of(context).surface,
        foregroundColor: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
        side: BorderSide(
          color: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
          width: selected ? 1.5 : 1.0,
        ),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
      child: Text(
        label,
        style: const TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
      ),
    );
  }
}
