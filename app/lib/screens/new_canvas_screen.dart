import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';

import '../canvas_folder.dart';
import '../settings.dart';
import '../src/rust/api.dart' as core;
import 'cover_painter.dart';
import 'image_import.dart';
import 'instant_dropdown.dart';
import 'paper_cover_controls.dart';
import 'paper_painter.dart';
import 'zoom_range_controls.dart';
import '../theme/brand.dart';

/// Result returned when the user finishes configuring a new canvas.
class NewCanvasResult {
  const NewCanvasResult({
    required this.title,
    required this.config,
    required this.updatedDefaults,
  });

  final String? title;
  final core.NewCanvasConfig config;
  final CanvasSetupDefaults updatedDefaults;
}

/// Opens the New canvas setup screen as a dialog on desktop/tablet (`>= 720 px`)
/// and a full-screen page on phones (`< 720 px`).
Future<NewCanvasResult?> showNewCanvasScreen({
  required BuildContext context,
  required DeviceSettings settings,
  required double viewportWidth,
  Future<String?> Function()? pickImagePath,
}) {
  if (viewportWidth < 720) {
    return Navigator.of(context).push<NewCanvasResult>(
      MaterialPageRoute<NewCanvasResult>(
        fullscreenDialog: true,
        builder: (context) => Scaffold(
          backgroundColor: BrandTokens.of(context).surface,
          body: SafeArea(
            child: _NewCanvasSetupBody(
              initialDefaults: settings.setupDefaults,
              pickImagePath: pickImagePath,
              compact: true,
              onCancel: () => Navigator.of(context).pop(),
              onConfirm: (res) => Navigator.of(context).pop(res),
            ),
          ),
        ),
      ),
    );
  }

  return showDialog<NewCanvasResult>(
    context: context,
    builder: (context) => Dialog(
      backgroundColor: BrandTokens.of(context).surface,
      surfaceTintColor: Colors.transparent,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 780, maxHeight: 680),
        child: _NewCanvasSetupBody(
          initialDefaults: settings.setupDefaults,
          pickImagePath: pickImagePath,
          compact: false,
          onCancel: () => Navigator.of(context).pop(),
          onConfirm: (res) => Navigator.of(context).pop(res),
        ),
      ),
    ),
  );
}

enum _SetupTab { pages, cover }

enum _DimensionUnit { mm, inches }

class _NewCanvasSetupBody extends StatefulWidget {
  const _NewCanvasSetupBody({
    required this.initialDefaults,
    required this.compact,
    required this.onCancel,
    required this.onConfirm,
    this.pickImagePath,
  });

  final CanvasSetupDefaults initialDefaults;
  final bool compact;
  final VoidCallback onCancel;
  final ValueChanged<NewCanvasResult> onConfirm;
  final Future<String?> Function()? pickImagePath;

  @override
  State<_NewCanvasSetupBody> createState() => _NewCanvasSetupBodyState();
}

class _NewCanvasSetupBodyState extends State<_NewCanvasSetupBody> {
  static const double _mmPerInch = 25.4;
  static const int _coverTempAssetId = 1;
  static const int _paperTempAssetId = 2;

  late final TextEditingController _titleController = TextEditingController();
  late final TextEditingController _customWController = TextEditingController(
    text: widget.initialDefaults.customWidthMm.round().toString(),
  );
  late final TextEditingController _customHController = TextEditingController(
    text: widget.initialDefaults.customHeightMm.round().toString(),
  );
  late final TextEditingController _zoomMinController = TextEditingController(
    text: formatZoomInput(widget.initialDefaults.zoomMinMag),
  );
  late final TextEditingController _zoomMaxController = TextEditingController(
    text: formatZoomInput(widget.initialDefaults.zoomMaxMag),
  );

  late core.SpaceKind _spaceKind = widget.initialDefaults.spaceKind;
  late PageSizePreset _preset = widget.initialDefaults.pagePreset;
  late bool _landscape = widget.initialDefaults.landscape;
  late bool _infiniteZoom = widget.initialDefaults.infiniteZoom;
  late core.PaperSpecOut _paper = widget.initialDefaults.toPaperSpec();
  late core.CoverSpecOut _cover = widget.initialDefaults.coverDesignId != null
      ? core.CoverSpecOut(
          hasCover: true,
          builtInDesign: widget.initialDefaults.coverDesignId,
          showTitle: widget.initialDefaults.coverShowTitle,
        )
      : PaperPalette.noCover;

  _SetupTab _tab = _SetupTab.pages;
  _DimensionUnit _unit = _DimensionUnit.mm;

  ImportedImageAsset? _coverImport;
  ui.Image? _coverPreviewImage;
  String? _coverImportError;
  bool _pickingCover = false;
  int _coverPickSeq = 0;

  ImportedImageAsset? _paperImport;
  ui.Image? _paperPreviewImage;
  String? _paperImportError;
  bool _pickingPaper = false;
  int _paperPickSeq = 0;

  @override
  void dispose() {
    _titleController.dispose();
    _customWController.dispose();
    _customHController.dispose();
    _zoomMinController.dispose();
    _zoomMaxController.dispose();
    _coverPreviewImage?.dispose();
    _paperPreviewImage?.dispose();
    super.dispose();
  }

  String? get _titleError {
    final trimmed = _titleController.text.trim();
    if (trimmed.isEmpty) return null;
    if (!CanvasFolder.isValidEntryName(trimmed)) {
      return 'Use a valid name without / or \\.';
    }
    return null;
  }

  double? _parseMm(String raw) {
    final parsed = double.tryParse(raw.trim());
    if (parsed == null || !parsed.isFinite) return null;
    return _unit == _DimensionUnit.inches ? parsed * _mmPerInch : parsed;
  }

  String? get _customError {
    if (_spaceKind != core.SpaceKind.pages || _preset != PageSizePreset.custom) {
      return null;
    }
    final w = _parseMm(_customWController.text);
    final h = _parseMm(_customHController.text);
    if (w == null || h == null || w <= 0 || h <= 0) {
      return 'Enter positive numbers for width and height.';
    }
    if (w < 50.0 || w > 2000.0 || h < 50.0 || h > 2000.0) {
      return 'Width and height must be between 50 and 2000 mm (about 2.0 to 78.7 in).';
    }
    return null;
  }

  (double, double) get _resolvedSizeMm {
    if (_preset == PageSizePreset.custom) {
      final w = _parseMm(_customWController.text) ?? 210.0;
      final h = _parseMm(_customHController.text) ?? 297.0;
      return (w.clamp(50.0, 2000.0), h.clamp(50.0, 2000.0));
    }
    return resolvePageSizeMm(
      _preset,
      landscape: _landscape,
      customWidthMm: 210.0,
      customHeightMm: 297.0,
    );
  }

  bool get _hasZoomRangeFields =>
      _spaceKind == core.SpaceKind.infinite && !_infiniteZoom;

  ({double? min, double? max, String? error}) get _zoomRangeValidation => _hasZoomRangeFields
      ? validateZoomRange(_zoomMinController.text, _zoomMaxController.text)
      : (min: kMinLimitedZoom, max: kMaxLimitedZoom, error: null);

  bool get _canCreate =>
      _titleError == null &&
      _customError == null &&
      _zoomRangeValidation.error == null &&
      !_pickingCover &&
      !_pickingPaper;

  void _selectPreset(PageSizePreset next) {
    setState(() {
      _preset = next;
      if (next != PageSizePreset.custom) {
        _landscape = next.defaultLandscape;
      }
    });
  }

  void _toggleOrientation(bool landscape) {
    setState(() {
      if (_preset == PageSizePreset.custom && landscape != _landscape) {
        final wText = _customWController.text;
        _customWController.text = _customHController.text;
        _customHController.text = wText;
      }
      _landscape = landscape;
    });
  }

  void _switchUnit(_DimensionUnit next) {
    if (next == _unit) return;
    final wMm = _parseMm(_customWController.text);
    final hMm = _parseMm(_customHController.text);
    setState(() {
      _unit = next;
      if (wMm != null) {
        _customWController.text = next == _DimensionUnit.mm
            ? wMm.round().toString()
            : (wMm / _mmPerInch).toStringAsFixed(1);
      }
      if (hMm != null) {
        _customHController.text = next == _DimensionUnit.mm
            ? hMm.round().toString()
            : (hMm / _mmPerInch).toStringAsFixed(1);
      }
    });
  }

  Future<void> _importCoverImage() async {
    if (_pickingCover) return;
    final seq = ++_coverPickSeq;
    setState(() {
      _pickingCover = true;
      _coverImportError = null;
    });
    final res = await pickAndPrepareImage(
      maxDimensionPx: 1800,
      pickImagePath: widget.pickImagePath,
    );
    if (!mounted) return;
    if (res.error != null || res.asset == null) {
      setState(() {
        _pickingCover = false;
        if (seq == _coverPickSeq && res.error != null) _coverImportError = res.error;
      });
      return;
    }
    final decoded = await decodeUiImage(res.asset!.bytes);
    if (!mounted) {
      decoded?.dispose();
      return;
    }
    if (decoded == null) {
      setState(() {
        _pickingCover = false;
        if (seq == _coverPickSeq) _coverImportError = 'Choose a valid PNG or JPEG image.';
      });
      return;
    }
    if (seq != _coverPickSeq) {
      decoded.dispose();
      setState(() => _pickingCover = false);
      return;
    }
    setState(() {
      _pickingCover = false;
      _coverPreviewImage?.dispose();
      _coverPreviewImage = decoded;
      _coverImport = res.asset;
      _cover = core.CoverSpecOut(
        hasCover: true,
        builtInDesign: null,
        showTitle: _cover.showTitle,
        imageAssetId: _coverTempAssetId,
      );
    });
  }

  Future<void> _importPaperImage() async {
    if (_pickingPaper) return;
    final seq = ++_paperPickSeq;
    setState(() {
      _pickingPaper = true;
      _paperImportError = null;
    });
    final res = await pickAndPrepareImage(
      maxDimensionPx: 2400,
      pickImagePath: widget.pickImagePath,
    );
    if (!mounted) return;
    if (res.error != null || res.asset == null) {
      setState(() {
        _pickingPaper = false;
        if (seq == _paperPickSeq && res.error != null) _paperImportError = res.error;
      });
      return;
    }
    final decoded = await decodeUiImage(res.asset!.bytes);
    if (!mounted) {
      decoded?.dispose();
      return;
    }
    if (decoded == null) {
      setState(() {
        _pickingPaper = false;
        if (seq == _paperPickSeq) _paperImportError = 'Choose a valid PNG or JPEG image.';
      });
      return;
    }
    if (seq != _paperPickSeq) {
      decoded.dispose();
      setState(() => _pickingPaper = false);
      return;
    }
    setState(() {
      _pickingPaper = false;
      _paperPreviewImage?.dispose();
      _paperPreviewImage = decoded;
      _paperImport = res.asset;
      _paper = core.PaperSpecOut(
        pattern: core.PaperPattern.customImage,
        paperColor: _paper.paperColor,
        basePattern: _paper.basePattern,
        spacingMm: _paper.spacingMm,
        marginEnabled: _paper.marginEnabled,
        marginMm: _paper.marginMm,
        lineColor: _paper.lineColor,
        imageAssetId: _paperTempAssetId,
        imageCoverFit: _paper.imageCoverFit,
      );
    });
  }

  void _confirm() {
    if (!_canCreate) return;
    final (wMm, hMm) = _resolvedSizeMm;
    final effectivePaper = _spaceKind == core.SpaceKind.infinite &&
            _paper.pattern == core.PaperPattern.customImage
        ? core.PaperSpecOut(
            pattern: core.PaperPattern.blank,
            paperColor: _paper.paperColor,
            basePattern: _paper.basePattern,
            spacingMm: _paper.spacingMm,
            marginEnabled: false,
            marginMm: _paper.marginMm,
            lineColor: _paper.lineColor,
            imageCoverFit: false,
          )
        : _paper;

    final assets = <core.ImageAssetIn>[
      if (_spaceKind == core.SpaceKind.pages &&
          _cover.hasCover &&
          _cover.imageAssetId == _coverTempAssetId &&
          _coverImport != null)
        core.ImageAssetIn(
          id: _coverTempAssetId,
          mimeIsJpeg: _coverImport!.mimeIsJpeg,
          widthPx: _coverImport!.widthPx,
          heightPx: _coverImport!.heightPx,
          bytes: _coverImport!.bytes,
        ),
      if (_spaceKind == core.SpaceKind.pages &&
          effectivePaper.pattern == core.PaperPattern.customImage &&
          effectivePaper.imageAssetId == _paperTempAssetId &&
          _paperImport != null)
        core.ImageAssetIn(
          id: _paperTempAssetId,
          mimeIsJpeg: _paperImport!.mimeIsJpeg,
          widthPx: _paperImport!.widthPx,
          heightPx: _paperImport!.heightPx,
          bytes: _paperImport!.bytes,
        ),
    ];

    final effectiveCover = _spaceKind == core.SpaceKind.pages ? _cover : PaperPalette.noCover;
    final zoomBounds = _zoomRangeValidation;
    final zoomMinMag = _hasZoomRangeFields ? (zoomBounds.min ?? kMinLimitedZoom) : widget.initialDefaults.zoomMinMag;
    final zoomMaxMag = _hasZoomRangeFields ? (zoomBounds.max ?? kMaxLimitedZoom) : widget.initialDefaults.zoomMaxMag;
    final config = core.NewCanvasConfig(
      spaceKind: _spaceKind,
      pageWidthMm: wMm,
      pageHeightMm: hMm,
      infiniteZoom: _spaceKind == core.SpaceKind.pages ? false : _infiniteZoom,
      zoomMinMag: _hasZoomRangeFields ? zoomMinMag : null,
      zoomMaxMag: _hasZoomRangeFields ? zoomMaxMag : null,
      defaultPaper: effectivePaper,
      cover: effectiveCover,
      assets: assets,
    );

    final updatedDefaults = CanvasSetupDefaults(
      spaceKind: _spaceKind,
      pagePreset: _preset,
      customWidthMm: wMm,
      customHeightMm: hMm,
      landscape: _landscape,
      paperPattern: effectivePaper.pattern == core.PaperPattern.customImage
          ? core.PaperPattern.blank
          : effectivePaper.pattern,
      paperColor: effectivePaper.paperColor,
      customBasePattern: effectivePaper.basePattern,
      customSpacingMm: effectivePaper.spacingMm,
      customMarginEnabled: effectivePaper.marginEnabled,
      customMarginMm: effectivePaper.marginMm,
      customLineColor: effectivePaper.lineColor,
      coverDesignId: _cover.hasCover && _cover.imageAssetId == null ? _cover.builtInDesign : null,
      coverShowTitle: _cover.showTitle,
      infiniteZoom: _infiniteZoom,
      zoomMinMag: zoomMinMag,
      zoomMaxMag: zoomMaxMag,
    );

    final trimmed = _titleController.text.trim();
    widget.onConfirm(
      NewCanvasResult(
        title: trimmed.isEmpty ? null : trimmed,
        config: config,
        updatedDefaults: updatedDefaults,
      ),
    );
  }

  Widget _buildHeader() {
    return Padding(
      padding: const EdgeInsets.fromLTRB(8, 10, 12, 10),
      child: Row(
        children: [
          IconButton(
            tooltip: 'Cancel',
            style: IconButton.styleFrom(
              visualDensity: VisualDensity.standard,
              minimumSize: const Size(48, 48),
            ),
            icon: Icon(Icons.close, color: BrandTokens.of(context).ink, semanticLabel: 'Cancel setup'),
            onPressed: widget.onCancel,
          ),
          const SizedBox(width: 4),
          Expanded(
            child: TextField(
              key: const ValueKey('setup-title-field'),
              controller: _titleController,
              onChanged: (_) => setState(() {}),
              decoration: InputDecoration(
                hintText: 'Untitled canvas',
                isDense: true,
                contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
                border: OutlineInputBorder(
                  borderRadius: BorderRadius.circular(10),
                  borderSide: BorderSide(color: BrandTokens.of(context).line),
                ),
                errorText: _titleError,
              ),
            ),
          ),
          const SizedBox(width: 8),
          Semantics(
            button: true,
            label: 'Create canvas',
            child: FilledButton(
              key: const ValueKey('setup-create-button'),
              onPressed: _canCreate ? _confirm : null,
              style: FilledButton.styleFrom(
                visualDensity: VisualDensity.standard,
                backgroundColor: BrandTokens.of(context).ink,
                minimumSize: const Size(76, 48),
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
              child: const Text('Create'),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildLivePreviewStrip() {
    final (wMm, hMm) = _resolvedSizeMm;
    final ratio = (wMm / hMm).clamp(0.42, 1.85);
    const baseHeight = 112.0;
    final cardWidth = (baseHeight * ratio).clamp(52.0, 148.0);
    final previewTitle = _titleController.text.trim().isEmpty
        ? 'Untitled canvas'
        : _titleController.text.trim();

    if (_spaceKind == core.SpaceKind.infinite) {
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: BrandTokens.of(context).desk,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: BrandTokens.of(context).line),
        ),
        child: Row(
          children: [
            Container(
              width: 92,
              height: 112,
              decoration: BoxDecoration(
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: BrandTokens.of(context).line),
              ),
              clipBehavior: Clip.antiAlias,
              child: PaperPreviewCard(spec: _paper, infinite: true),
            ),
            const SizedBox(width: 14),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    'Infinite space',
                    style: TextStyle(fontSize: 15, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
                  ),
                  SizedBox(height: 4),
                  Text(
                    'Endless pan in every direction with adaptive paper rulings.',
                    style: TextStyle(fontSize: 13, color: BrandTokens.of(context).graphite),
                  ),
                ],
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: BrandTokens.of(context).desk,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: BrandTokens.of(context).line),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final maxPairWidth = ((constraints.maxWidth - 16.0) / 2.0).clamp(40.0, 200.0);
          final fitWidth = cardWidth > maxPairWidth ? maxPairWidth : cardWidth;
          final fitHeight = (fitWidth / ratio).clamp(44.0, baseHeight);
          return Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: [
              Column(
                children: [
                  InkWell(
                    onTap: () => setState(() => _tab = _SetupTab.cover),
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      width: fitWidth,
                      height: fitHeight,
                      decoration: BoxDecoration(
                        color: BrandTokens.of(context).surface,
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: _tab == _SetupTab.cover
                              ? BrandTokens.of(context).ink
                              : BrandTokens.of(context).line,
                          width: _tab == _SetupTab.cover ? 2.0 : 1.0,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: _cover.hasCover
                          ? CoverPreviewCard(
                              cover: _cover,
                              title: previewTitle,
                              coverImage: _coverPreviewImage,
                            )
                          : Center(
                              child: Column(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(Icons.add, size: 18, color: BrandTokens.of(context).graphite),
                                  SizedBox(height: 2),
                                  Text(
                                    'No cover',
                                    style: TextStyle(fontSize: 11, color: BrandTokens.of(context).graphite),
                                  ),
                                ],
                              ),
                            ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Cover',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: BrandTokens.of(context).graphite),
                  ),
                ],
              ),
              const SizedBox(width: 16),
              Column(
                children: [
                  InkWell(
                    onTap: () => setState(() => _tab = _SetupTab.pages),
                    borderRadius: BorderRadius.circular(6),
                    child: Container(
                      width: fitWidth,
                      height: fitHeight,
                      decoration: BoxDecoration(
                        borderRadius: BorderRadius.circular(6),
                        border: Border.all(
                          color: _tab == _SetupTab.pages
                              ? BrandTokens.of(context).ink
                              : BrandTokens.of(context).line,
                          width: _tab == _SetupTab.pages ? 2.0 : 1.0,
                        ),
                      ),
                      clipBehavior: Clip.antiAlias,
                      child: PaperPreviewCard(
                        spec: _paper,
                        pageWidthMm: wMm,
                        pageHeightMm: hMm,
                        backgroundImage: _paperPreviewImage,
                      ),
                    ),
                  ),
                  const SizedBox(height: 4),
                  Text(
                    'Page 1',
                    style: TextStyle(fontSize: 12, fontWeight: FontWeight.w500, color: BrandTokens.of(context).graphite),
                  ),
                ],
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildStructureControls() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'Space mode (locked after creation)',
          style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
        ),
        const SizedBox(height: 6),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: _SpaceCard(
                key: const ValueKey('setup-space-pages'),
                label: 'Pages',
                caption: 'Sheets in order',
                selected: _spaceKind == core.SpaceKind.pages,
                picture: const _SpacePicture(pages: true),
                onTap: () => setState(() => _spaceKind = core.SpaceKind.pages),
              ),
            ),
            const SizedBox(width: 10),
            Expanded(
              child: _SpaceCard(
                key: const ValueKey('setup-space-infinite'),
                label: 'Infinite',
                caption: 'One space, no edges',
                selected: _spaceKind == core.SpaceKind.infinite,
                picture: const _SpacePicture(pages: false),
                onTap: () => setState(() => _spaceKind = core.SpaceKind.infinite),
              ),
            ),
          ],
        ),
        if (_spaceKind == core.SpaceKind.pages) ...[
          const SizedBox(height: 14),
          Text(
            'Page size & orientation (locked)',
            style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
          ),
          const SizedBox(height: 6),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              for (final p in const [
                PageSizePreset.a5,
                PageSizePreset.a4,
                PageSizePreset.a3,
                PageSizePreset.letter,
                PageSizePreset.slide16x9,
              ])
                ChoiceChip(
                  key: ValueKey('setup-size-chip-${p.name}'),
                  label: Text(p == PageSizePreset.slide16x9 ? '16:9' : p.label),
                  selected: _preset == p,
                  showCheckmark: false,
                  materialTapTargetSize: MaterialTapTargetSize.padded,
                  selectedColor: BrandTokens.of(context).ink,
                  backgroundColor: BrandTokens.of(context).surface,
                  side: BorderSide(color: _preset == p ? BrandTokens.of(context).ink : BrandTokens.of(context).line),
                  labelStyle: TextStyle(
                    fontWeight: FontWeight.w600,
                    color: _preset == p ? BrandTokens.of(context).onInk : BrandTokens.of(context).ink,
                  ),
                  onSelected: (_) => _selectPreset(p),
                ),
            ],
          ),
          const SizedBox(height: 8),
          Row(
            children: [
              Expanded(
                child: InputDecorator(
                  decoration: InputDecoration(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 12, vertical: 2),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: BrandTokens.of(context).line),
                    ),
                  ),
                  child: InstantDropdown<PageSizePreset>(
                    key: const ValueKey('setup-size-dropdown'),
                    value: _preset,
                    isExpanded: true,
                    underline: const SizedBox.shrink(),
                    items: [
                      for (final p in PageSizePreset.values)
                        DropdownMenuItem(
                          value: p,
                          child: Text(
                            p == PageSizePreset.custom
                                ? 'Custom'
                                : '${p.label} (${p.shortMm.round()} × ${p.longMm.round()} mm)',
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (next) {
                      if (next != null) _selectPreset(next);
                    },
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: 'Portrait',
                child: Semantics(
                  button: true,
                  selected: !_landscape,
                  label: 'Portrait orientation',
                  excludeSemantics: true,
                  child: IconButton(
                    key: const ValueKey('setup-orient-portrait'),
                    onPressed: () => _toggleOrientation(false),
                    style: _orientButtonStyle(!_landscape),
                    icon: const Icon(Icons.crop_portrait),
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Tooltip(
                message: 'Landscape',
                child: Semantics(
                  button: true,
                  selected: _landscape,
                  label: 'Landscape orientation',
                  excludeSemantics: true,
                  child: IconButton(
                    key: const ValueKey('setup-orient-landscape'),
                    onPressed: () => _toggleOrientation(true),
                    style: _orientButtonStyle(_landscape),
                    icon: const Icon(Icons.crop_landscape),
                  ),
                ),
              ),
            ],
          ),
          if (_preset == PageSizePreset.custom) ...[
            const SizedBox(height: 10),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    key: const ValueKey('setup-custom-width'),
                    controller: _customWController,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: 'Width (${_unit == _DimensionUnit.mm ? 'mm' : 'in'})',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: TextField(
                    key: const ValueKey('setup-custom-height'),
                    controller: _customHController,
                    keyboardType: const TextInputType.numberWithOptions(decimal: true),
                    onChanged: (_) => setState(() {}),
                    decoration: InputDecoration(
                      labelText: 'Height (${_unit == _DimensionUnit.mm ? 'mm' : 'in'})',
                      isDense: true,
                      border: const OutlineInputBorder(),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                OutlinedButton(
                  onPressed: () => _switchUnit(
                    _unit == _DimensionUnit.mm ? _DimensionUnit.inches : _DimensionUnit.mm,
                  ),
                  style: OutlinedButton.styleFrom(
                    visualDensity: VisualDensity.standard,
                    minimumSize: const Size(52, 48),
                    foregroundColor: BrandTokens.of(context).ink,
                  ),
                  child: Text(_unit == _DimensionUnit.mm ? 'mm' : 'in'),
                ),
              ],
            ),
            if (_customError != null) ...[
              const SizedBox(height: 6),
              Text(
                _customError!,
                key: const ValueKey('setup-custom-error'),
                style: TextStyle(fontSize: 13, color: BrandTokens.of(context).danger),
              ),
            ],
          ],
        ],
        if (_spaceKind == core.SpaceKind.infinite) ...[
          const SizedBox(height: 10),
          SwitchListTile(
            key: const ValueKey('setup-infinite-zoom-switch'),
            dense: true,
            contentPadding: EdgeInsets.zero,
            title: Text(
              'Infinite zoom',
              style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
            ),
            subtitle: Text(
              'Off uses 1/10× to 16× zoom. This choice is fixed after creation.',
              style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
            ),
            value: _infiniteZoom,
            onChanged: (value) => setState(() => _infiniteZoom = value),
          ),
          if (!_infiniteZoom) ...[
            const SizedBox(height: 8),
            Text(
              'Zoom gauge range',
              style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600, color: BrandTokens.of(context).ink),
            ),
            const SizedBox(height: 2),
            Text(
              'Customize drag endpoints inside 1/10× to 16×.',
              style: TextStyle(fontSize: 12, color: BrandTokens.of(context).graphite),
            ),
            const SizedBox(height: 8),
            ZoomRangeFields(
              minController: _zoomMinController,
              maxController: _zoomMaxController,
              minFieldKey: const ValueKey('setup-zoom-min'),
              maxFieldKey: const ValueKey('setup-zoom-max'),
              resetButtonKey: const ValueKey('setup-zoom-reset'),
              errorKey: const ValueKey('setup-zoom-error'),
              errorText: _zoomRangeValidation.error,
              onChanged: () => setState(() {}),
              onReset: () => setState(() {
                _zoomMinController.text = formatZoomInput(kMinLimitedZoom);
                _zoomMaxController.text = formatZoomInput(kMaxLimitedZoom);
              }),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildStylingControls() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (_spaceKind == core.SpaceKind.pages) ...[
          Row(
            children: [
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('setup-tab-pages'),
                  onPressed: () => setState(() => _tab = _SetupTab.pages),
                  style: _modeButtonStyle(_tab == _SetupTab.pages),
                  child: const Text('Paper'),
                ),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: OutlinedButton(
                  key: const ValueKey('setup-tab-cover'),
                  onPressed: () => setState(() => _tab = _SetupTab.cover),
                  style: _modeButtonStyle(_tab == _SetupTab.cover),
                  child: const Text('Cover'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 12),
        ],
        if (_spaceKind == core.SpaceKind.pages && _tab == _SetupTab.cover)
          CoverPickerControls(
            cover: _cover,
            title: _titleController.text.trim().isEmpty
                ? 'Untitled canvas'
                : _titleController.text.trim(),
            coverImage: _coverPreviewImage,
            onChanged: (next) {
              _coverPickSeq++;
              setState(() => _cover = next);
            },
            onPickImage: _importCoverImage,
            imageError: _coverImportError,
            pickingImage: _pickingCover,
          )
        else
          PaperPickerControls(
            spec: _paper,
            allowImageBackground: _spaceKind == core.SpaceKind.pages,
            allowMargin: _spaceKind == core.SpaceKind.pages,
            onChanged: (next) {
              _paperPickSeq++;
              setState(() => _paper = next);
            },
            onPickImage: _importPaperImage,
            imageError: _paperImportError,
            pickingImage: _pickingPaper,
            importedFileName: _paperImport?.fileName,
          ),
      ],
    );
  }

  ButtonStyle _modeButtonStyle(bool selected) => OutlinedButton.styleFrom(
    visualDensity: VisualDensity.standard,
    minimumSize: const Size(0, 48),
    backgroundColor: selected ? BrandTokens.of(context).desk : BrandTokens.of(context).surface,
    foregroundColor: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
    side: BorderSide(
      color: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
      width: selected ? 1.5 : 1.0,
    ),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
  );

  ButtonStyle _orientButtonStyle(bool selected) => IconButton.styleFrom(
    visualDensity: VisualDensity.standard,
    minimumSize: const Size(48, 48),
    backgroundColor: selected ? BrandTokens.of(context).desk : BrandTokens.of(context).surface,
    foregroundColor: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).ink,
    side: BorderSide(
      color: selected ? BrandTokens.of(context).ink : BrandTokens.of(context).line,
      width: selected ? 1.5 : 1.0,
    ),
    shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
  );

  @override
  Widget build(BuildContext context) {
    return Column(
      children: [
        _buildHeader(),
        Divider(height: 1, color: BrandTokens.of(context).line),
        Expanded(
          child: widget.compact
              ? SingleChildScrollView(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      _buildLivePreviewStrip(),
                      const SizedBox(height: 16),
                      _buildStructureControls(),
                      const SizedBox(height: 12),
                      Divider(height: 1, color: BrandTokens.of(context).line),
                      const SizedBox(height: 12),
                      _buildStylingControls(),
                    ],
                  ),
                )
              : Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: 312,
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            _buildLivePreviewStrip(),
                            const SizedBox(height: 16),
                            _buildStructureControls(),
                          ],
                        ),
                      ),
                    ),
                    VerticalDivider(width: 1, color: BrandTokens.of(context).line),
                    Expanded(
                      child: SingleChildScrollView(
                        padding: const EdgeInsets.all(16),
                        child: _buildStylingControls(),
                      ),
                    ),
                  ],
                ),
        ),
      ],
    );
  }
}

/// Pages or Infinite, chosen by its picture.
class _SpaceCard extends StatelessWidget {
  const _SpaceCard({
    super.key,
    required this.label,
    required this.caption,
    required this.selected,
    required this.picture,
    required this.onTap,
  });

  final String label;
  final String caption;
  final bool selected;
  final Widget picture;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      button: true,
      selected: selected,
      label: '$label, $caption',
      excludeSemantics: true,
      child: Material(
        color: t.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: selected ? t.ink : t.line, width: selected ? 2 : 1),
        ),
        child: InkWell(
          onTap: onTap,
          borderRadius: BorderRadius.circular(14),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
            child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
              SizedBox(height: 40, child: picture),
              const SizedBox(height: 6),
              Text(label, style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: t.ink)),
              Text(caption, style: TextStyle(fontSize: 11.5, color: t.graphite)),
            ]),
          ),
        ),
      ),
    );
  }
}

class _SpacePicture extends StatelessWidget {
  const _SpacePicture({required this.pages});

  final bool pages;

  @override
  Widget build(BuildContext context) => CustomPaint(
    size: const Size(double.infinity, 40),
    painter: _SpacePicturePainter(pages: pages, tokens: BrandTokens.of(context)),
  );
}

class _SpacePicturePainter extends CustomPainter {
  const _SpacePicturePainter({required this.pages, required this.tokens});

  final bool pages;
  final BrandTokens tokens;

  @override
  void paint(Canvas canvas, Size size) {
    final sheet = Paint()..color = tokens.sheetPlain;
    final edge = Paint()
      ..color = tokens.line
      ..style = PaintingStyle.stroke;
    if (pages) {
      for (var i = 0; i < 3; i++) {
        final r = Rect.fromLTWH(i * 22.0, 6 - i * 3.0, 20, 30);
        canvas.drawRect(r, sheet);
        canvas.drawRect(r, edge);
      }
      return;
    }
    final dot = Paint()..color = tokens.graphite;
    for (var x = 4.0; x < size.width; x += 8) {
      for (var y = 4.0; y < size.height; y += 8) {
        final fade = 1 - ((Offset(x, y) - Offset(size.width * 0.35, size.height / 2)).distance / (size.width * 0.6));
        if (fade <= 0) continue;
        dot.color = tokens.graphite.withValues(alpha: fade.clamp(0.0, 1.0) * 0.8);
        canvas.drawCircle(Offset(x, y), 1.1, dot);
      }
    }
  }

  @override
  bool shouldRepaint(_SpacePicturePainter old) => old.pages != pages || old.tokens != tokens;
}
