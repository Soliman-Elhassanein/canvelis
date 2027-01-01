import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show listEquals;

import 'ai/chat_skills.dart';
import 'ai/service.dart';
import 'canvas/app/values.dart' show PenKind;
import 'export/export_choice.dart';
import 'canvas/adapters/failure_log.dart';
import 'performance.dart';
import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;
import 'keyboard_shortcuts.dart';
import 'theme/palette.dart';
import 'src/rust/api.dart' as core;
import 'src/rust/canvas_file.dart';

export 'canvas/app/values.dart' show PenKind;

enum CanvasLayout { full, hideHeader, compact }

enum ToolPosition { left, right, top, bottom }

enum ZoomGaugePosition {
  left, right, off;

  ZoomGaugePosition availableWith(ToolPosition toolbar) => switch ((this, toolbar)) {
    (left, ToolPosition.left) => right,
    (right, ToolPosition.right) => left,
    _ => this,
  };
}

enum MinimapPosition { topLeft, topRight, bottomLeft, bottomRight, off }

enum EraserMode {
  part(core.Tool.erasePart),
  stroke(core.Tool.eraseStroke);

  const EraserMode(this.tool);
  final core.Tool tool;
}

enum PdfTool {
  select('Select'),
  hand('Hand'),
  pen('Pen'),
  highlighter('Highlighter'),
  eraser('Eraser'),
  canvas('Same as canvas');

  const PdfTool(this.label);

  final String label;
}

enum ThemeChoice { system, light, dark }

const double minUiScale = 0.50;

const double maxUiScale = 1.50;

const double defaultUiScale = 1.0;

const double uiScaleStep = 0.05;

double normalizeUiScale(double scale) {
  if (!scale.isFinite) return defaultUiScale;
  final clamped = scale.clamp(minUiScale, maxUiScale).toDouble();
  const steps = 1 / uiScaleStep;
  return (clamped * steps).round() / steps;
}

double parseUiScale(Object? raw) =>
    raw is num ? normalizeUiScale(raw.toDouble()) : defaultUiScale;

class RecentCanvas {
  const RecentCanvas({required this.id, required this.path});

  final String id;
  final String path;

  static const maxEntries = 8;

  Map<String, Object?> toJson() => {'id': id, 'path': path};

  static RecentCanvas? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = raw['id'];
    final path = raw['path'];
    if (id is! String || id.isEmpty || path is! String || path.isEmpty) return null;
    return RecentCanvas(id: id, path: path);
  }

  @override
  bool operator ==(Object other) => other is RecentCanvas && other.id == id && other.path == path;

  @override
  int get hashCode => Object.hash(id, path);
}

enum HighlighterOverlap {
  blend('Blend together'),
  darken('Get darker');

  const HighlighterOverlap(this.label);

  final String label;
}

class BrushPresets {
  const BrushPresets({
    required this.name,
    required this.isHighlighter,
    required this.colors,
    required this.sizes,
    required this.minWidth,
    required this.maxWidth,
    required this.defaultColor,
    required this.defaultWidth,
  });

  final String name;
  final bool isHighlighter;
  final List<(String, int)> colors;
  final List<double> sizes;
  final double minWidth;
  final double maxWidth;
  final int defaultColor;
  final double defaultWidth;

  String colorName(int color) {
    for (final (name, value) in colors) {
      if (value == color) return name;
    }
    return customName(color);
  }

  static String customName(int color) =>
      'Custom #${(color & 0xFFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

  static const quickColorCount = 6;
  static const quickSizeCount = 4;
  static const savedColorLimit = 12;
  static const savedSizeLimit = 8;

  BrushPresets withPalette(List<int>? palette, {List<double>? savedSizes}) =>
      palette == null && savedSizes == null ? this : BrushPresets(
    name: name,
    isHighlighter: isHighlighter,
    colors: palette == null ? colors : [
      for (final value in palette)
        (colors.where((entry) => entry.$2 == value).firstOrNull?.$1 ?? customName(value), value),
    ],
    sizes: savedSizes ?? sizes,
    minWidth: minWidth,
    maxWidth: maxWidth,
    defaultColor: defaultColor,
    defaultWidth: defaultWidth,
  );

  List<int>? readPalette(Object? raw, {required bool legacy}) {
    if (raw is! List) return null;
    final palette = <int>[];
    for (final value in raw) {
      if (palette.length >= savedColorLimit) break;
      if (_opaqueColor(value) && !palette.contains(value)) palette.add(value as int);
    }
    if (legacy) {
      for (final (_, value) in colors) {
        if (palette.length >= savedColorLimit) break;
        if (!palette.contains(value)) palette.add(value);
      }
    }
    return palette;
  }

  List<double>? readSizes(Object? raw) {
    if (raw is! List) return null;
    return <double>{
      for (final value in raw)
        if (value is num && value.isFinite && value >= minWidth && value <= maxWidth)
          value.toDouble(),
    }.take(savedSizeLimit).toList();
  }

  static bool _opaqueColor(Object? value) =>
      value is int && value >= 0xFF000000 && value <= 0xFFFFFFFF;

  int readColor(Object? raw, {bool allowUnsaved = false}) =>
      raw is int && (allowUnsaved ? _opaqueColor(raw) : colors.any((entry) => entry.$2 == raw))
          ? raw : defaultColor;

  double readWidth(Object? raw) =>
      raw is num && raw.isFinite ? raw.toDouble().clamp(minWidth, maxWidth) : defaultWidth;
}

abstract final class DrawingPresets {
  static const darkInk = 0xFF202020;
  static const whiteInk = 0xFFF5F5F7;
  static const penWidth = 3.0;
  static const yellow = 0xFFF5C518;
  static const highlighterWidth = 20.0;

  static const pen = BrushPresets(
    name: 'Pen',
    isHighlighter: false,
    colors: [
      ('Dark ink', darkInk),
      ('Blue', 0xFF1E64E8),
      ('Red', 0xFFD93025),
      ('Green', 0xFF188038),
      ('Purple', 0xFF7E3AF2),
      ('Orange', 0xFFE65100),
      ('White', whiteInk),
    ],
    sizes: [1.5, 3.0, 5.0, 8.0],
    minWidth: 1.0,
    maxWidth: 16.0,
    defaultColor: darkInk,
    defaultWidth: penWidth,
  );

  static const highlighter = BrushPresets(
    name: 'Highlighter',
    isHighlighter: true,
    colors: [
      ('Yellow', yellow),
      ('Green', 0xFF34C759),
      ('Blue', 0xFF38BDF8),
      ('Pink', 0xFFF472B6),
      ('Orange', 0xFFFB923C),
    ],
    sizes: [12.0, 20.0, 28.0, 40.0],
    minWidth: 8.0,
    maxWidth: 48.0,
    defaultColor: yellow,
    defaultWidth: highlighterWidth,
  );
}

enum PageSizePreset {
  a5('A5', 148.0, 210.0, false),
  a4('A4', 210.0, 297.0, false),
  a3('A3', 297.0, 420.0, false),
  a2('A2', 420.0, 594.0, false),
  a1('A1', 594.0, 841.0, false),
  letter('Letter', 215.9, 279.4, false),
  legal('Legal', 215.9, 355.6, false),
  slide16x9('Slide 16:9', 190.5, 338.67, true),
  slide4x3('Slide 4:3', 190.5, 254.0, true),
  custom('Custom', 210.0, 297.0, false);

  const PageSizePreset(this.label, this.shortMm, this.longMm, this.defaultLandscape);

  final String label;
  final double shortMm;
  final double longMm;
  final bool defaultLandscape;
}

(double widthMm, double heightMm) resolvePageSizeMm(
  PageSizePreset preset, {
  required bool landscape,
  required double customWidthMm,
  required double customHeightMm,
}) {
  if (preset == PageSizePreset.custom) {
    final w = customWidthMm.isFinite
        ? customWidthMm.clamp(PaperPalette.minPageMm, PaperPalette.maxPageMm)
        : 210.0;
    final h = customHeightMm.isFinite
        ? customHeightMm.clamp(PaperPalette.minPageMm, PaperPalette.maxPageMm)
        : 297.0;
    return (w, h);
  }
  return landscape ? (preset.longMm, preset.shortMm) : (preset.shortMm, preset.longMm);
}

String describePageDimensions(double widthMm, double heightMm) {
  final w = widthMm.isFinite ? widthMm : 210.0;
  final h = heightMm.isFinite ? heightMm : 297.0;
  final orientation = w > h + 0.5 ? 'Landscape' : 'Portrait';
  for (final preset in PageSizePreset.values) {
    if (preset == PageSizePreset.custom) continue;
    final matchPortrait = (w - preset.shortMm).abs() <= 0.8 && (h - preset.longMm).abs() <= 0.8;
    final matchLandscape = (w - preset.longMm).abs() <= 0.8 && (h - preset.shortMm).abs() <= 0.8;
    if (matchPortrait || matchLandscape) {
      return '${preset.label} $orientation (${w.round()} × ${h.round()} mm)';
    }
  }
  return 'Custom (${w.round()} × ${h.round()} mm)';
}

abstract final class PaperPalette {
  static const darkCharcoal = 0xFF23262E;
  static const minPageMm = 50.0;
  static const maxPageMm = 2000.0;
  static const minSpacingMm = 3.0;
  static const maxSpacingMm = 25.0;
  static const minMarginMm = 10.0;
  static const maxMarginMm = 60.0;

  static const List<(String, int)> colors = [
    ('White', 0xFFFFFFFF),
    ('Warm cream', 0xFFFDF6E3),
    ('Soft gray', 0xFFF2F4F7),
    ('Pale blue', 0xFFEEF4FF),
    ('Pale green', 0xFFEEF7EE),
    ('Dark charcoal', darkCharcoal),
  ];

  static const List<(String, int)> lineColors = [
    ('Slate', 0xFFCBD5E1),
    ('Graphite', 0xFF64748B),
    ('Indigo', 0xFF6366F1),
    ('Teal', 0xFF14B8A6),
    ('Coral', 0xFFEF4444),
    ('Light chalk', 0xFFE2E8F0),
  ];

  static const defaultPaperSpec = core.PaperSpecOut(
    pattern: core.PaperPattern.blank,
    paperColor: 0xFFFFFFFF,
    basePattern: core.PaperPattern.grid,
    spacingMm: 8.0,
    marginEnabled: false,
    marginMm: 25.0,
    lineColor: 0xFFCBD5E1,
    imageCoverFit: false,
  );

  static const noCover = core.CoverSpecOut(
    hasCover: false,
    showTitle: false,
  );
}

const pageTemplates = [
  core.PaperPattern.calligraphyGuide,
  core.PaperPattern.checklist,
  core.PaperPattern.dailyPlanner,
  core.PaperPattern.dotGrid,
  core.PaperPattern.engineeringPaper,
  core.PaperPattern.guitarTablature,
  core.PaperPattern.handwritingPractice,
  core.PaperPattern.hexagonGrid,
  core.PaperPattern.isometricDots,
  core.PaperPattern.isometricGrid,
  core.PaperPattern.pleadingPaper,
  core.PaperPattern.polarGrid,
  core.PaperPattern.ruledWithMargin,
  core.PaperPattern.semiLogPaper,
  core.PaperPattern.seyes,
  core.PaperPattern.storyboard,
  core.PaperPattern.twoPointPerspective,
  core.PaperPattern.weeklyPlanner,
];

String paperPatternLabel(core.PaperPattern pattern) => switch (pattern) {
  core.PaperPattern.blank => 'Blank',
  core.PaperPattern.lined => 'Lined',
  core.PaperPattern.grid => 'Grid',
  core.PaperPattern.dotted => 'Dotted',
  core.PaperPattern.cornell => 'Cornell',
  core.PaperPattern.music => 'Music',
  core.PaperPattern.calligraphyGuide => 'Calligraphy guide',
  core.PaperPattern.checklist => 'Checklist',
  core.PaperPattern.dailyPlanner => 'Daily planner',
  core.PaperPattern.dotGrid => 'Dot grid',
  core.PaperPattern.engineeringPaper => 'Engineering paper',
  core.PaperPattern.guitarTablature => 'Guitar tablature',
  core.PaperPattern.handwritingPractice => 'Handwriting practice',
  core.PaperPattern.hexagonGrid => 'Hexagon grid',
  core.PaperPattern.isometricDots => 'Isometric dots',
  core.PaperPattern.isometricGrid => 'Isometric grid',
  core.PaperPattern.pleadingPaper => 'Pleading paper',
  core.PaperPattern.polarGrid => 'Polar grid',
  core.PaperPattern.ruledWithMargin => 'Ruled with margin',
  core.PaperPattern.semiLogPaper => 'Semi-log paper',
  core.PaperPattern.seyes => 'Seyès',
  core.PaperPattern.storyboard => 'Storyboard',
  core.PaperPattern.twoPointPerspective => 'Two-point perspective',
  core.PaperPattern.weeklyPlanner => 'Weekly planner',
  core.PaperPattern.customPattern => 'Custom',
  core.PaperPattern.customImage => 'Image',
};

class CanvasSetupDefaults {
  const CanvasSetupDefaults({
    this.spaceKind = core.SpaceKind.pages,
    this.pagePreset = PageSizePreset.a4,
    this.customWidthMm = 210.0,
    this.customHeightMm = 297.0,
    this.landscape = false,
    this.paperPattern = core.PaperPattern.blank,
    this.paperColor = 0xFFFFFFFF,
    this.customBasePattern = core.PaperPattern.grid,
    this.customSpacingMm = 8.0,
    this.customMarginEnabled = false,
    this.customMarginMm = 25.0,
    this.customLineColor = 0xFFCBD5E1,
    this.coverDesignId,
    this.coverShowTitle = true,
    this.infiniteZoom = false,
  });

  final core.SpaceKind spaceKind;
  final PageSizePreset pagePreset;
  final double customWidthMm;
  final double customHeightMm;
  final bool landscape;
  final core.PaperPattern paperPattern;
  final int paperColor;
  final core.PaperPattern customBasePattern;
  final double customSpacingMm;
  final bool customMarginEnabled;
  final double customMarginMm;
  final int customLineColor;
  final int? coverDesignId;
  final bool coverShowTitle;
  final bool infiniteZoom;

  CanvasSetupDefaults copyWith({
    core.SpaceKind? spaceKind,
    PageSizePreset? pagePreset,
    double? customWidthMm,
    double? customHeightMm,
    bool? landscape,
    core.PaperPattern? paperPattern,
    int? paperColor,
    core.PaperPattern? customBasePattern,
    double? customSpacingMm,
    bool? customMarginEnabled,
    double? customMarginMm,
    int? customLineColor,
    int? coverDesignId,
    bool clearCoverDesign = false,
    bool? coverShowTitle,
    bool? infiniteZoom,
  }) => CanvasSetupDefaults(
    spaceKind: spaceKind ?? this.spaceKind,
    pagePreset: pagePreset ?? this.pagePreset,
    customWidthMm: customWidthMm ?? this.customWidthMm,
    customHeightMm: customHeightMm ?? this.customHeightMm,
    landscape: landscape ?? this.landscape,
    paperPattern: paperPattern ?? this.paperPattern,
    paperColor: paperColor ?? this.paperColor,
    customBasePattern: customBasePattern ?? this.customBasePattern,
    customSpacingMm: customSpacingMm ?? this.customSpacingMm,
    customMarginEnabled: customMarginEnabled ?? this.customMarginEnabled,
    customMarginMm: customMarginMm ?? this.customMarginMm,
    customLineColor: customLineColor ?? this.customLineColor,
    coverDesignId: clearCoverDesign ? null : (coverDesignId ?? this.coverDesignId),
    coverShowTitle: coverShowTitle ?? this.coverShowTitle,
    infiniteZoom: infiniteZoom ?? this.infiniteZoom,
  );

  core.PaperSpecOut toPaperSpec() => core.PaperSpecOut(
    pattern: paperPattern == core.PaperPattern.customImage ||
        (spaceKind == core.SpaceKind.infinite && pageTemplates.contains(paperPattern))
        ? core.PaperPattern.blank : paperPattern,
    paperColor: paperColor,
    basePattern: customBasePattern,
    spacingMm: customSpacingMm.clamp(PaperPalette.minSpacingMm, PaperPalette.maxSpacingMm),
    marginEnabled: customMarginEnabled,
    marginMm: customMarginMm.clamp(PaperPalette.minMarginMm, PaperPalette.maxMarginMm),
    lineColor: customLineColor,
    imageCoverFit: false,
  );

  core.NewCanvasConfig toNewCanvasConfig() {
    final (wMm, hMm) = resolvePageSizeMm(
      pagePreset,
      landscape: landscape,
      customWidthMm: customWidthMm,
      customHeightMm: customHeightMm,
    );
    final cover = spaceKind == core.SpaceKind.pages && coverDesignId != null
        ? core.CoverSpecOut(
            hasCover: true,
            builtInDesign: coverDesignId,
            showTitle: coverShowTitle,
          )
        : PaperPalette.noCover;
    return core.NewCanvasConfig(
      spaceKind: spaceKind,
      pageWidthMm: wMm,
      pageHeightMm: hMm,
      infiniteZoom: infiniteZoom,
      defaultPaper: toPaperSpec(),
      cover: cover,
      assets: const [],
    );
  }

  String shortSummary() {
    final patternName = paperPatternLabel(
      paperPattern == core.PaperPattern.customImage ? core.PaperPattern.blank : paperPattern,
    );
    if (spaceKind == core.SpaceKind.infinite) {
      return 'Infinite · $patternName';
    }
    final sizePart = pagePreset == PageSizePreset.custom
        ? '${customWidthMm.round()}×${customHeightMm.round()}'
        : '${pagePreset.label}${landscape ? ' wide' : ''}';
    return '$sizePart · $patternName';
  }

  Map<String, Object?> toJson() => {
    'spaceKind': spaceKind.name,
    'pagePreset': pagePreset.name,
    'customWidthMm': customWidthMm,
    'customHeightMm': customHeightMm,
    'landscape': landscape,
    'paperPattern': (paperPattern == core.PaperPattern.customImage
            ? core.PaperPattern.blank
            : paperPattern)
        .name,
    'paperColor': paperColor,
    'customBasePattern': customBasePattern.name,
    'customSpacingMm': customSpacingMm,
    'customMarginEnabled': customMarginEnabled,
    'customMarginMm': customMarginMm,
    'customLineColor': customLineColor,
    'coverDesignId': coverDesignId,
    'coverShowTitle': coverShowTitle,
    'infiniteZoom': infiniteZoom,
  };

  factory CanvasSetupDefaults.fromJson(Object? raw) {
    if (raw is! Map) return const CanvasSetupDefaults();
    final spaceKind = core.SpaceKind.values.asNameMap()[raw['spaceKind']] ?? core.SpaceKind.pages;
    final pagePreset = PageSizePreset.values.asNameMap()[raw['pagePreset']] ?? PageSizePreset.a4;
    final rawW = raw['customWidthMm'];
    final rawH = raw['customHeightMm'];
    final customWidthMm = rawW is num && rawW.isFinite
        ? rawW.toDouble().clamp(PaperPalette.minPageMm, PaperPalette.maxPageMm)
        : 210.0;
    final customHeightMm = rawH is num && rawH.isFinite
        ? rawH.toDouble().clamp(PaperPalette.minPageMm, PaperPalette.maxPageMm)
        : 297.0;
    final landscape = raw['landscape'] is bool ? raw['landscape'] as bool : false;
    var paperPattern =
        core.PaperPattern.values.asNameMap()[raw['paperPattern']] ?? core.PaperPattern.blank;
    if (paperPattern == core.PaperPattern.customImage) {
      paperPattern = core.PaperPattern.blank;
    }
    final rawColor = raw['paperColor'];
    final paperColor = rawColor is int && rawColor >> 24 == 0xFF
        ? rawColor
        : 0xFFFFFFFF;
    var basePattern =
        core.PaperPattern.values.asNameMap()[raw['customBasePattern']] ?? core.PaperPattern.grid;
    if (basePattern != core.PaperPattern.lined &&
        basePattern != core.PaperPattern.grid &&
        basePattern != core.PaperPattern.dotted) {
      basePattern = core.PaperPattern.grid;
    }
    final rawSpacing = raw['customSpacingMm'];
    final customSpacingMm = rawSpacing is num && rawSpacing.isFinite
        ? rawSpacing.toDouble().clamp(PaperPalette.minSpacingMm, PaperPalette.maxSpacingMm)
        : 8.0;
    final customMarginEnabled =
        raw['customMarginEnabled'] is bool ? raw['customMarginEnabled'] as bool : false;
    final rawMargin = raw['customMarginMm'];
    final customMarginMm = rawMargin is num && rawMargin.isFinite
        ? rawMargin.toDouble().clamp(PaperPalette.minMarginMm, PaperPalette.maxMarginMm)
        : 25.0;
    final rawLine = raw['customLineColor'];
    final customLineColor = rawLine is int ? rawLine : 0xFFCBD5E1;
    final rawCover = raw['coverDesignId'];
    final coverDesignId = rawCover is int && rawCover >= 0 && rawCover < 7 ? rawCover : null;
    final coverShowTitle = raw['coverShowTitle'] is bool ? raw['coverShowTitle'] as bool : true;
    final infiniteZoom = raw['infiniteZoom'] is bool ? raw['infiniteZoom'] as bool : false;
    return CanvasSetupDefaults(
      spaceKind: spaceKind,
      pagePreset: pagePreset,
      customWidthMm: customWidthMm,
      customHeightMm: customHeightMm,
      landscape: landscape,
      paperPattern: paperPattern,
      paperColor: paperColor,
      customBasePattern: basePattern,
      customSpacingMm: customSpacingMm,
      customMarginEnabled: customMarginEnabled,
      customMarginMm: customMarginMm,
      customLineColor: customLineColor,
      coverDesignId: coverDesignId,
      coverShowTitle: coverShowTitle,
      infiniteZoom: infiniteZoom,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CanvasSetupDefaults &&
          runtimeType == other.runtimeType &&
          spaceKind == other.spaceKind &&
          pagePreset == other.pagePreset &&
          customWidthMm == other.customWidthMm &&
          customHeightMm == other.customHeightMm &&
          landscape == other.landscape &&
          paperPattern == other.paperPattern &&
          paperColor == other.paperColor &&
          customBasePattern == other.customBasePattern &&
          customSpacingMm == other.customSpacingMm &&
          customMarginEnabled == other.customMarginEnabled &&
          customMarginMm == other.customMarginMm &&
          customLineColor == other.customLineColor &&
          coverDesignId == other.coverDesignId &&
          coverShowTitle == other.coverShowTitle &&
          infiniteZoom == other.infiniteZoom;

  @override
  int get hashCode => Object.hash(
    spaceKind,
    pagePreset,
    customWidthMm,
    customHeightMm,
    landscape,
    paperPattern,
    paperColor,
    customBasePattern,
    customSpacingMm,
    customMarginEnabled,
    customMarginMm,
    customLineColor,
    coverDesignId,
    coverShowTitle,
    infiniteZoom,
  );
}

String canvasIdToHex(List<int> bytes) {
  final out = StringBuffer();
  for (final byte in bytes) {
    out.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

Map<String, String> _readChatSkills(Object? raw) {
  if (raw is! Map) return const {};
  final skills = <String, String>{};
  final names = <String>{};
  for (final entry in raw.entries) {
    final name = entry.key;
    final instructions = entry.value;
    if (name is! String || instructions is! String) continue;
    final title = name.trim();
    final text = instructions.trim();
    if (title.isNotEmpty && text.isNotEmpty && names.add(title.toLowerCase())) skills[title] = text;
  }
  return Map.unmodifiable(skills);
}

class DeviceSettings {
  const DeviceSettings({
    this.canvasFolder,
    this.defaultToolPosition,
    this.microphoneAllowed = false,
    this.palmRejection = true,
    this.fingerToPan = false,
    this.holdToStraighten = true,
    this.highlighterHoldToStraighten = false,
    this.textOnce = false,
    this.eraserOnce = false,
    this.holdToErase = true,
    this.performance = const PerformanceOptions(),
    this.penPopupShown = false,
    this.perCanvasPositions = const {},
    this.defaultPdfTool = PdfTool.select,
    this.pdfTools = const {},
    this.pdfHighlightColor,
    this.penKind = PenKind.fountain,
    int? ballpointColor,
    int? dashedColor,
    double? ballpointWidth,
    double? dashedWidth,
    int penColor = DrawingPresets.darkInk,
    double penWidth = DrawingPresets.penWidth,
    this.highlighterColor = DrawingPresets.yellow,
    this.highlighterWidth = DrawingPresets.highlighterWidth,
    this.highlighterOverlap = HighlighterOverlap.blend,
    this.penSmoothing = 0.5,
    this.penPrediction = false,
    this.highlighterSmoothing = 0.5,
    this.highlighterPrediction = false,
    this.penPalette,
    this.highlighterPalette,
    this.penSizes,
    this.highlighterSizes,
    this.selectMode = core.SelectMode.lasso,
    this.shapeDashed = false,
    this.shapeFill = false,
    this.shapeFillOpacity = 25,
    this.shapeKind = core.ShapeKind.rectangle,
    this.eraserMode = EraserMode.part,
    this.minimapVisible = true,
    this.floatingPaletteVisible = true,
    this.embedsOverTools = false,
    this.minimapCorner = MinimapPosition.bottomRight,
    this.zoomGaugePosition,
    this.compact = false,
    this.keepHeaderHidden = false,
    this.excludedSearchKinds = const {},
    this.autoUpdate = true,
    this.paperColors = const [],
    this.setupDefaults = const CanvasSetupDefaults(),
    this.themeChoice = ThemeChoice.system,
    this.themes = const ThemeLibrary(),
    this.uiScale = defaultUiScale,
    this.recent = const [],
    this.seenHints = const {},
    this.aiService = AiService.claude,
    this.aiModel = defaultModel,
    this.aiAddress = '',
    this.chatSkills = const {},
    this.visualHashes = const {},
    this.microphoneSites = const {},
    this.shortcutOverrides = const {},
    this.exportFormat,
    this.exportRange,
    this.exportDirectory,
  }) : fountainColor = penColor,
       fountainWidth = penWidth,
       ballpointColor = ballpointColor ?? penColor,
       dashedColor = dashedColor ?? penColor,
       ballpointWidth = ballpointWidth ?? penWidth,
       dashedWidth = dashedWidth ?? penWidth;

  final String? canvasFolder;
  final ToolPosition? defaultToolPosition;
  final bool microphoneAllowed;
  final bool palmRejection;
  final bool fingerToPan;
  final bool holdToStraighten;
  final bool highlighterHoldToStraighten;
  final bool textOnce;
  final bool eraserOnce;
  final bool holdToErase;
  final PerformanceOptions performance;
  final bool penPopupShown;
  final Map<String, ToolPosition> perCanvasPositions;
  final PdfTool defaultPdfTool;
  final Map<String, Map<int, PdfTool>> pdfTools;
  final int? pdfHighlightColor;
  final PenKind penKind;
  final int fountainColor;
  final double fountainWidth;
  final int ballpointColor;
  final int dashedColor;
  final double ballpointWidth;
  final double dashedWidth;

  int get penColor => colorFor(penKind);
  double get penWidth => widthFor(penKind);

  int colorFor(PenKind kind) => switch (kind) {
    PenKind.fountain => fountainColor,
    PenKind.ballpoint => ballpointColor,
    PenKind.dashed => dashedColor,
  };

  double widthFor(PenKind kind) => switch (kind) {
    PenKind.fountain => fountainWidth,
    PenKind.ballpoint => ballpointWidth,
    PenKind.dashed => dashedWidth,
  };
  final int highlighterColor;
  final double highlighterWidth;
  final HighlighterOverlap highlighterOverlap;
  final double penSmoothing;
  final bool penPrediction;
  final double highlighterSmoothing;
  final bool highlighterPrediction;

  final List<int>? penPalette;
  final List<int>? highlighterPalette;
  final List<double>? penSizes;
  final List<double>? highlighterSizes;

  BrushPresets get penPresets => DrawingPresets.pen.withPalette(penPalette, savedSizes: penSizes);
  BrushPresets get highlighterPresets => DrawingPresets.highlighter.withPalette(highlighterPalette, savedSizes: highlighterSizes);
  final core.SelectMode selectMode;
  final bool shapeDashed;
  final bool shapeFill;
  final int shapeFillOpacity;
  final core.ShapeKind shapeKind;
  final EraserMode eraserMode;
  final bool minimapVisible;
  final bool floatingPaletteVisible;
  final bool embedsOverTools;
  final MinimapPosition minimapCorner;
  final ZoomGaugePosition? zoomGaugePosition;
  final bool compact;
  final bool keepHeaderHidden;

  CanvasLayout get fullLayout => keepHeaderHidden ? CanvasLayout.hideHeader : CanvasLayout.full;
  CanvasLayout get layout => compact ? CanvasLayout.compact : fullLayout;

  DeviceSettings withLayout(CanvasLayout value) => copyWith(
    compact: value == CanvasLayout.compact,
    keepHeaderHidden: value == CanvasLayout.compact ? keepHeaderHidden : value == CanvasLayout.hideHeader,
  );

  final Set<String> excludedSearchKinds;
  final bool autoUpdate;
  final List<int> paperColors;
  final CanvasSetupDefaults setupDefaults;
  final ThemeChoice themeChoice;
  final ThemeLibrary themes;

  DeviceSettings restoreTheme() => copyWith(themeChoice: ThemeChoice.system, themes: themes.select(AppPalette.canvelis.name));
  final double uiScale;

  final List<RecentCanvas> recent;

  final Set<String> seenHints;

  final AiService aiService;
  final String aiModel;
  final String aiAddress;
  final Map<String, String> chatSkills;
  final Set<String> visualHashes;
  final Set<String> microphoneSites;

  final Map<String, List<StoredKey>> shortcutOverrides;

  final ExportFormat? exportFormat;
  final ExportRange? exportRange;
  final String? exportDirectory;

  DeviceSettings withRecent(RecentCanvas entry) => copyWith(recent: List.unmodifiable([
    entry,
    ...recent.where((r) => r.id != entry.id),
  ].take(RecentCanvas.maxEntries)));

  ToolPosition get effectiveDefaultPosition =>
      defaultToolPosition ?? ToolPosition.bottom;

  ToolPosition effectivePosition({required String? canvasIdHex}) {
    if (canvasIdHex != null) {
      final override = perCanvasPositions[canvasIdHex];
      if (override != null) return override;
    }
    return effectiveDefaultPosition;
  }

  DeviceSettings withAiFrom(DeviceSettings settings) => copyWith(
    aiService: settings.aiService,
    aiModel: settings.aiModel,
    aiAddress: settings.aiAddress,
  );

  DeviceSettings copyWith({
    String? canvasFolder,
    bool clearCanvasFolder = false,
    ToolPosition? defaultToolPosition,
    bool clearDefaultToolPosition = false,
    bool? microphoneAllowed,
    bool? palmRejection,
    bool? fingerToPan,
    bool? holdToStraighten,
    bool? highlighterHoldToStraighten,
    bool? textOnce,
    bool? eraserOnce,
    bool? holdToErase,
    PerformanceOptions? performance,
    bool? penPopupShown,
    Map<String, ToolPosition>? perCanvasPositions,
    PdfTool? defaultPdfTool,
    Map<String, Map<int, PdfTool>>? pdfTools,
    int? pdfHighlightColor,
    int? ballpointColor,
    int? dashedColor,
    double? ballpointWidth,
    double? dashedWidth,
    PenKind? penKind,
    int? penColor,
    double? penWidth,
    int? highlighterColor,
    double? highlighterWidth,
    HighlighterOverlap? highlighterOverlap,
    double? penSmoothing,
    bool? penPrediction,
    double? highlighterSmoothing,
    bool? highlighterPrediction,
    List<int>? penPalette,
    List<int>? highlighterPalette,
    List<double>? penSizes,
    List<double>? highlighterSizes,
    core.SelectMode? selectMode,
    bool? shapeDashed,
    bool? shapeFill,
    int? shapeFillOpacity,
    core.ShapeKind? shapeKind,
    EraserMode? eraserMode,
    bool? minimapVisible,
    bool? floatingPaletteVisible,
    bool? embedsOverTools,
    MinimapPosition? minimapCorner,
    ZoomGaugePosition? zoomGaugePosition,
    bool? compact,
    bool? keepHeaderHidden,
    Set<String>? excludedSearchKinds,
    bool? autoUpdate,
    List<int>? paperColors,
    CanvasSetupDefaults? setupDefaults,
    ThemeChoice? themeChoice,
    ThemeLibrary? themes,
    double? uiScale,
    List<RecentCanvas>? recent,
    Set<String>? seenHints,
    AiService? aiService,
    String? aiModel,
    String? aiAddress,
    Map<String, String>? chatSkills,
    Set<String>? visualHashes,
    Set<String>? microphoneSites,
    Map<String, List<StoredKey>>? shortcutOverrides,
    ExportFormat? exportFormat,
    ExportRange? exportRange,
    String? exportDirectory,
  }) => DeviceSettings(
    canvasFolder: clearCanvasFolder ? null : (canvasFolder ?? this.canvasFolder),
    defaultToolPosition: clearDefaultToolPosition
        ? null
        : (defaultToolPosition ?? this.defaultToolPosition),
    microphoneAllowed: microphoneAllowed ?? this.microphoneAllowed,
    palmRejection: palmRejection ?? this.palmRejection,
    fingerToPan: fingerToPan ?? this.fingerToPan,
    holdToStraighten: holdToStraighten ?? this.holdToStraighten,
    highlighterHoldToStraighten: highlighterHoldToStraighten ?? this.highlighterHoldToStraighten,
    textOnce: textOnce ?? this.textOnce,
    eraserOnce: eraserOnce ?? this.eraserOnce,
    holdToErase: holdToErase ?? this.holdToErase,
    performance: performance ?? this.performance,
    penPopupShown: penPopupShown ?? this.penPopupShown,
    perCanvasPositions: perCanvasPositions ?? this.perCanvasPositions,
    defaultPdfTool: defaultPdfTool ?? this.defaultPdfTool,
    pdfTools: pdfTools ?? this.pdfTools,
    pdfHighlightColor: pdfHighlightColor ?? this.pdfHighlightColor,
    penKind: penKind ?? this.penKind,
    penColor: penColor ?? fountainColor,
    penWidth: penWidth ?? fountainWidth,
    ballpointColor: ballpointColor ?? this.ballpointColor,
    dashedColor: dashedColor ?? this.dashedColor,
    ballpointWidth: ballpointWidth ?? this.ballpointWidth,
    dashedWidth: dashedWidth ?? this.dashedWidth,
    highlighterColor: highlighterColor ?? this.highlighterColor,
    highlighterWidth: highlighterWidth ?? this.highlighterWidth,
    highlighterOverlap: highlighterOverlap ?? this.highlighterOverlap,
    penSmoothing: penSmoothing ?? this.penSmoothing,
    penPrediction: penPrediction ?? this.penPrediction,
    highlighterSmoothing: highlighterSmoothing ?? this.highlighterSmoothing,
    highlighterPrediction: highlighterPrediction ?? this.highlighterPrediction,
    penPalette: penPalette ?? this.penPalette,
    highlighterPalette: highlighterPalette ?? this.highlighterPalette,
    penSizes: penSizes ?? this.penSizes,
    highlighterSizes: highlighterSizes ?? this.highlighterSizes,
    selectMode: selectMode ?? this.selectMode,
    shapeDashed: shapeDashed ?? this.shapeDashed,
    shapeFill: shapeFill ?? this.shapeFill,
    shapeFillOpacity: shapeFillOpacity ?? this.shapeFillOpacity,
    shapeKind: shapeKind ?? this.shapeKind,
    eraserMode: eraserMode ?? this.eraserMode,
    minimapVisible: minimapVisible ?? this.minimapVisible,
    floatingPaletteVisible: floatingPaletteVisible ?? this.floatingPaletteVisible,
    embedsOverTools: embedsOverTools ?? this.embedsOverTools,
    minimapCorner: minimapCorner ?? this.minimapCorner,
    zoomGaugePosition: zoomGaugePosition ?? this.zoomGaugePosition,
    compact: compact ?? this.compact,
    keepHeaderHidden: keepHeaderHidden ?? this.keepHeaderHidden,
    excludedSearchKinds: excludedSearchKinds ?? this.excludedSearchKinds,
    autoUpdate: autoUpdate ?? this.autoUpdate,
    paperColors: paperColors ?? this.paperColors,
    setupDefaults: setupDefaults ?? this.setupDefaults,
    themeChoice: themeChoice ?? this.themeChoice,
    themes: themes ?? this.themes,
    uiScale: uiScale != null ? normalizeUiScale(uiScale) : this.uiScale,
    recent: recent ??
        (clearCanvasFolder || (canvasFolder != null && canvasFolder != this.canvasFolder) ? const [] : this.recent),
    seenHints: seenHints ?? this.seenHints,
    aiService: aiService ?? this.aiService,
    aiModel: aiModel ?? this.aiModel,
    aiAddress: aiAddress ?? this.aiAddress,
    chatSkills: chatSkills == null ? this.chatSkills : Map.unmodifiable(chatSkills),
    visualHashes: visualHashes ?? this.visualHashes,
    microphoneSites: microphoneSites ?? this.microphoneSites,
    shortcutOverrides: shortcutOverrides ?? this.shortcutOverrides,
    exportFormat: exportFormat ?? this.exportFormat,
    exportRange: exportRange ?? this.exportRange,
    exportDirectory: exportDirectory ?? this.exportDirectory,
  );

  Map<String, Object?> toJson() => {
    'canvasFolder': canvasFolder,
    'defaultToolPosition': defaultToolPosition?.name,
    'microphoneAllowed': microphoneAllowed,
    'palmRejection': palmRejection,
    'fingerToPan': fingerToPan,
    'oneFingerChoice': true,
    'holdToStraighten': holdToStraighten,
    'highlighterHoldToStraighten': highlighterHoldToStraighten,
    'textOnce': textOnce,
    'eraserOnce': eraserOnce,
    'holdToErase': holdToErase,
    'performance': performance.toJson(),
    'penPopupShown': penPopupShown,
    'perCanvasPositions': {
      for (final entry in perCanvasPositions.entries) entry.key: entry.value.name,
    },
    'defaultPdfTool': defaultPdfTool.name,
    'pdfTools': {
      for (final MapEntry(key: canvas, value: tools) in pdfTools.entries)
        canvas: {for (final MapEntry(key: id, value: tool) in tools.entries) '$id': tool.name},
    },
    'pdfHighlightColor': pdfHighlightColor,
    'penKind': penKind.name,
    'penColor': fountainColor,
    'penWidth': fountainWidth,
    'ballpointColor': ballpointColor,
    'dashedColor': dashedColor,
    'ballpointWidth': ballpointWidth,
    'dashedWidth': dashedWidth,
    'highlighterColor': highlighterColor,
    'highlighterWidth': highlighterWidth,
    'highlighterOverlap': highlighterOverlap.name,
    'penSmoothing': penSmoothing,
    'penPrediction': penPrediction,
    'highlighterSmoothing': highlighterSmoothing,
    'highlighterPrediction': highlighterPrediction,
    if (penPalette != null) 'penPalette': penPalette,
    if (highlighterPalette != null) 'highlighterPalette': highlighterPalette,
    'paletteVersion': 3,
    if (penSizes != null) 'penSizes': penSizes,
    if (highlighterSizes != null) 'highlighterSizes': highlighterSizes,
    'selectMode': selectMode.name,
    'shapeKind': shapeKind.name,
    'shapeDashed': shapeDashed,
    'shapeFill': shapeFill,
    'shapeFillOpacity': shapeFillOpacity,
    'eraserMode': eraserMode.name,
    'minimapVisible': minimapVisible,
    'floatingPaletteVisible': floatingPaletteVisible,
    'embedsOverTools': embedsOverTools,
    'minimapCorner': minimapCorner.name,
    'zoomGaugePosition': zoomGaugePosition?.name,
    'compact': compact,
    'keepHeaderHidden': keepHeaderHidden,
    'excludedSearchKinds': excludedSearchKinds.toList(),
    'autoUpdate': autoUpdate,
    if (paperColors.isNotEmpty) 'paperColors': paperColors,
    'setupDefaults': setupDefaults.toJson(),
    'themeMode': themeChoice.name,
    'themes': themes.toJson(),
    'uiScale': uiScale,
    'recent': [for (final entry in recent) entry.toJson()],
    'seenHints': [...seenHints],
    'aiService': aiService.name,
    'aiModel': aiModel,
    'aiAddress': aiAddress,
    'chatSkills': chatSkills,
    'visualHashes': [...visualHashes],
    'microphoneSites': [...microphoneSites],
    'shortcutOverrides': StoredKey.overridesToJson(shortcutOverrides),
    'exportFormat': exportFormat?.name,
    'exportRange': exportRange?.name,
    'exportDirectory': exportDirectory,
  };

  static ToolPosition? _parsePosition(Object? raw) {
    if (raw is! String) return null;
    for (final pos in ToolPosition.values) {
      if (pos.name == raw) return pos;
    }
    return null;
  }

  static Map<int, PdfTool> _parsePdfTools(Map<Object?, Object?> raw) => {
    for (final MapEntry(key: id, value: tool) in raw.entries)
      if ((int.tryParse('$id'), PdfTool.values.asNameMap()[tool]) case (final id?, final tool?)) id: tool,
  };

  static double _parseSmoothing(Object? raw) =>
      raw is num && raw.isFinite ? raw.toDouble().clamp(0.0, 1.0) : 0.5;

  static List<RecentCanvas> _parseRecent(Object? raw) {
    if (raw is! List) return const [];
    final seen = <String>{};
    final out = <RecentCanvas>[];
    for (final item in raw) {
      final entry = RecentCanvas.fromJson(item);
      if (entry == null || !seen.add(entry.id)) continue;
      out.add(entry);
      if (out.length == RecentCanvas.maxEntries) break;
    }
    return List.unmodifiable(out);
  }

  factory DeviceSettings.fromJson(Map<String, Object?> json) {
    final rawPositions = json['perCanvasPositions'];
    final positions = <String, ToolPosition>{};
    if (rawPositions is Map) {
      for (final entry in rawPositions.entries) {
        final key = entry.key;
        final pos = _parsePosition(entry.value);
        if (key is String && pos != null) {
          positions[key] = pos;
        }
      }
    }
    final pickedColors = json['paletteVersion'] == 3;
    final legacyPalette = !pickedColors && json['paletteVersion'] != 2;
    final penPalette = DrawingPresets.pen.readPalette(json['penPalette'], legacy: legacyPalette);
    final highlighterPalette = DrawingPresets.highlighter.readPalette(json['highlighterPalette'], legacy: legacyPalette);
    final pdfTools = json['pdfTools'];
    final pdfHighlightColor = json['pdfHighlightColor'];
    return DeviceSettings(
      canvasFolder: json['canvasFolder'] is String ? json['canvasFolder'] as String : null,
      defaultToolPosition: _parsePosition(json['defaultToolPosition']),
      microphoneAllowed: json['microphoneAllowed'] == true,
      palmRejection: json['palmRejection'] is bool ? json['palmRejection'] as bool : true,
      fingerToPan: json['fingerToPan'] == true && (json['oneFingerChoice'] == true || json['penPopupShown'] == true),
      holdToStraighten: json['holdToStraighten'] is bool ? json['holdToStraighten'] as bool : true,
      highlighterHoldToStraighten: json['highlighterHoldToStraighten'] == true,
      textOnce: json['textOnce'] == true,
      eraserOnce: json['eraserOnce'] == true,
      holdToErase: json['holdToErase'] is bool ? json['holdToErase'] as bool : true,
      performance: PerformanceOptions.fromJson(json['performance']),
      penPopupShown: json['penPopupShown'] is bool ? json['penPopupShown'] as bool : false,
      perCanvasPositions: Map.unmodifiable(positions),
      defaultPdfTool: PdfTool.values.asNameMap()[json['defaultPdfTool']] ?? PdfTool.select,
      pdfTools: {
        if (pdfTools is Map)
          for (final MapEntry(key: canvas, value: tools) in pdfTools.entries)
            if (canvas is String && tools is Map) canvas: _parsePdfTools(tools),
      },
      pdfHighlightColor: BrushPresets._opaqueColor(pdfHighlightColor) ? pdfHighlightColor as int : null,
      penKind: PenKind.values.asNameMap()[json['penKind']] ?? PenKind.fountain,
      ballpointColor: json['ballpointColor'] == null ? null : DrawingPresets.pen.withPalette(penPalette)
          .readColor(json['ballpointColor'], allowUnsaved: pickedColors || !legacyPalette && penPalette != null),
      dashedColor: json['dashedColor'] == null ? null : DrawingPresets.pen.withPalette(penPalette)
          .readColor(json['dashedColor'], allowUnsaved: pickedColors || !legacyPalette && penPalette != null),
      ballpointWidth: json['ballpointWidth'] == null ? null : DrawingPresets.pen.readWidth(json['ballpointWidth']),
      dashedWidth: json['dashedWidth'] == null ? null : DrawingPresets.pen.readWidth(json['dashedWidth']),
      penColor: DrawingPresets.pen.withPalette(penPalette).readColor(json['penColor'], allowUnsaved: pickedColors || !legacyPalette && penPalette != null),
      penWidth: DrawingPresets.pen.readWidth(json['penWidth']),
      highlighterColor: DrawingPresets.highlighter.withPalette(highlighterPalette).readColor(json['highlighterColor'], allowUnsaved: pickedColors || !legacyPalette && highlighterPalette != null),
      penPalette: penPalette,
      highlighterPalette: highlighterPalette,
      penSizes: DrawingPresets.pen.readSizes(json['penSizes']),
      highlighterSizes: DrawingPresets.highlighter.readSizes(json['highlighterSizes']),
      highlighterWidth: DrawingPresets.highlighter.readWidth(json['highlighterWidth']),
      highlighterOverlap: HighlighterOverlap.values.asNameMap()[json['highlighterOverlap']] ??
        HighlighterOverlap.blend,
      penSmoothing: _parseSmoothing(json['penSmoothing']),
      penPrediction: json['penPrediction'] == true,
      highlighterSmoothing: _parseSmoothing(json['highlighterSmoothing']),
      highlighterPrediction: json['highlighterPrediction'] == true,
      selectMode: core.SelectMode.values.asNameMap()[json['selectMode']] ?? core.SelectMode.lasso,
      shapeDashed: json['shapeDashed'] == true,
      shapeFill: json['shapeFill'] == true,
      shapeFillOpacity: switch (json['shapeFillOpacity']) {
        final int value when value >= 0 && value <= 100 => value,
        _ => 25,
      },
      shapeKind: core.ShapeKind.values.asNameMap()[json['shapeKind']] ?? core.ShapeKind.rectangle,
      eraserMode: EraserMode.values.asNameMap()[json['eraserMode']] ?? EraserMode.part,
      minimapVisible: json['minimapVisible'] is bool ? json['minimapVisible'] as bool : true,
      floatingPaletteVisible: json['floatingPaletteVisible'] is bool ? json['floatingPaletteVisible'] as bool : true,
      embedsOverTools: json['embedsOverTools'] is bool ? json['embedsOverTools'] as bool : false,
      minimapCorner: MinimapPosition.values.where((value) =>
        value != MinimapPosition.off && value.name == json['minimapCorner']).firstOrNull
          ?? MinimapPosition.bottomRight,
      zoomGaugePosition: ZoomGaugePosition.values.where((value) =>
        value.name == json['zoomGaugePosition']).firstOrNull,
      compact: json['compact'] == true,
      keepHeaderHidden: json['keepHeaderHidden'] == true,
      excludedSearchKinds: json['excludedSearchKinds'] is List
          ? (json['excludedSearchKinds'] as List).whereType<String>().toSet()
          : const {},
      autoUpdate: json['autoUpdate'] is bool ? json['autoUpdate'] as bool : true,
      paperColors: switch (json['paperColors']) {
        final List values => values.whereType<int>().where((v) => v >> 24 == 0xFF).toSet().toList(),
        _ => const [],
      },
      setupDefaults: CanvasSetupDefaults.fromJson(json['setupDefaults']),
      themeChoice: ThemeChoice.values.asNameMap()[json['themeMode']] ?? ThemeChoice.system,
      themes: ThemeLibrary.read(json['themes']),
      uiScale: parseUiScale(json['uiScale']),
      recent: _parseRecent(json['recent']),
      seenHints: json['seenHints'] is List
          ? Set.unmodifiable((json['seenHints'] as List).whereType<String>())
          : const {},
      aiService: AiService.values.where((s) => s.name == json['aiService']).firstOrNull ?? AiService.claude,
      aiModel: json['aiModel'] is String ? json['aiModel'] as String : defaultModel,
      aiAddress: json['aiAddress'] is String ? json['aiAddress'] as String : '',
      chatSkills: _readChatSkills(json['chatSkills']),
      visualHashes: json['visualHashes'] is List
          ? Set.unmodifiable((json['visualHashes'] as List).whereType<String>())
          : const {},
      microphoneSites: json['microphoneSites'] is List
          ? Set.unmodifiable((json['microphoneSites'] as List).whereType<String>())
          : const {},
      shortcutOverrides: StoredKey.overridesFromJson(json['shortcutOverrides']),
      exportFormat: ExportFormat.values.asNameMap()[json['exportFormat']],
      exportRange: ExportRange.values.asNameMap()[json['exportRange']],
      exportDirectory: json['exportDirectory'] is String && (json['exportDirectory'] as String).isNotEmpty
          ? json['exportDirectory'] as String
          : null,
    );
  }
}

class SettingsStore {
  SettingsStore({String? directory}) : directory = directory ?? platform.dataDirectory();

  final String? directory;
  DeviceSettings? _current;
  ChatSkillLibrary? _skills;
  int _generation = 0;
  Uint8List? _lastBytes;
  static Future<void> _directWrites = Future.value();

  ChatSkillLibrary get skills {
    final current = _current;
    if (current == null) return ChatSkillLibrary();
    return _skills ??= _library(current);
  }

  ChatSkillLibrary _library(DeviceSettings current) {
    final generation = _generation;
    return ChatSkillLibrary(
      initial: current.chatSkills,
      write: path == null ? null : (items) => _queueWrite(generation, () => _current!.copyWith(chatSkills: items)),
    );
  }

  CanvasHandle? _handle;
  bool _corruptOnLoad = false;
  Future<void> _saveChain = Future.value();
  Future<void> get pendingSaves => _saveChain;

  String? get path => directory == null ? null : '$directory/settings.json';
  String? get _journalDirectory => directory == null ? null : '$directory/journal';

  Future<DeviceSettings> load() {
    final run = _saveChain.then((_) async {
      final loaded = await _load();
      _generation++;
      if (_current != null) _skills = _library(loaded);
      _current = loaded;
      return loaded;
    });
    _saveChain = run.then((_) {}, onError: (Object _, StackTrace _) {});
    return run;
  }

  Future<DeviceSettings> _load() async {
    _corruptOnLoad = false;
    final filePath = path;
    if (filePath == null) return const DeviceSettings();
    Uint8List? raw;
    if (platform.isLinuxCanvasFileSupported) {
      final journalDir = _journalDirectory;
      if (journalDir != null) {
        await core.canvasFileRecover(journalDir: journalDir);
      }
      final opened = await core.canvasFileOpen(path: filePath);
      switch (opened.status) {
        case core.OpenStatus.notFound:
          _handle = null;
          return const DeviceSettings();
        case core.OpenStatus.denied:
        case core.OpenStatus.other:
          logFailure('Reading settings failed; using defaults and keeping file', (opened.status, opened.message));
          _handle = null;
          return const DeviceSettings();
        case core.OpenStatus.ok:
          _handle = opened.handle;
          raw = opened.bytes;
      }
    } else {
      try {
        _lastBytes = null;
        raw = await platform.readFile(filePath);
        _lastBytes = raw;
      } catch (error, stack) {
        logFailure('Reading settings failed; using defaults', error, stack);
        return const DeviceSettings();
      }
      if (raw == null) return const DeviceSettings();
    }

    try {
      final decoded = jsonDecode(utf8.decode(raw));
      if (decoded is Map<String, Object?>) {
        return DeviceSettings.fromJson(decoded);
      }
      if (decoded is Map) {
        return DeviceSettings.fromJson(decoded.map((k, v) => MapEntry(k.toString(), v)));
      }
    } catch (error, stack) {
      logFailure('Parsing settings failed; using defaults and keeping file', error, stack);
    }
    _corruptOnLoad = true;
    return const DeviceSettings();
  }

  Future<void> _moveCorruptFileAside(String filePath) async {
    if (!platform.isLinuxCanvasFileSupported) {
      await platform.moveCorruptAside(filePath);
      _lastBytes = null;
      _corruptOnLoad = false;
      _handle = null;
      return;
    }
    final handle = _handle;
    if (handle == null) throw const SettingsSaveException('Missing settings handle');
    for (var n = 1; ; n++) {
      final backupName = n == 1 ? 'settings.json.corrupt' : 'settings.json.corrupt.$n';
      final out = await core.canvasFileRename(handle: handle, newName: backupName);
      switch (out.status) {
        case core.RenameStatus.ok:
          _corruptOnLoad = false;
          _handle = null;
          return;
        case core.RenameStatus.taken:
          continue;
        case core.RenameStatus.invalid:
        case core.RenameStatus.unsupported:
        case core.RenameStatus.failed:
          final probe = await core.canvasFileOpen(path: filePath);
          if (probe.status == core.OpenStatus.notFound) {
            _corruptOnLoad = false;
            _handle = null;
            return;
          }
          throw SettingsSaveException(out.message ?? 'could not move corrupt settings file aside');
      }
    }
  }

  DeviceSettings? get aiSettings => _current == null ? null : const DeviceSettings().withAiFrom(_current!);

  Future<DeviceSettings> saveAi(DeviceSettings next) async {
    await _queueWrite(_generation, () => _current!.withAiFrom(next));
    return next;
  }

  Future<void> save(DeviceSettings settings) {
    final snapshot = _skills == null ? settings : settings.copyWith(chatSkills: _skills!.items);
    return _queueWrite(_generation, () => snapshot);
  }

  Future<void> _queueWrite(int generation, DeviceSettings Function() snapshot) {
    final run = _saveChain.then((_) async {
      if (generation != _generation) throw const SettingsSaveException('Settings reloaded');
      final settings = snapshot();
      if (platform.isLinuxCanvasFileSupported) {
        await _write(settings);
      } else {
        final write = _directWrites.then((_) => _write(settings));
        _directWrites = write.catchError((Object _, StackTrace _) {});
        await write;
      }
      _current = settings;
    });
    _saveChain = run.catchError((Object _, StackTrace _) {});
    return run;
  }

  Future<void> _write(DeviceSettings settings) async {
    final filePath = path;
    if (filePath == null) return;
    if (!platform.isLinuxCanvasFileSupported && _current != null &&
        !listEquals(_lastBytes, await platform.readFile(filePath))) {
      throw const SettingsSaveException('Settings changed on disk');
    }
    if (_corruptOnLoad) {
      await _moveCorruptFileAside(filePath);
    }
    final bytes = Uint8List.fromList(utf8.encode('${jsonEncode(settings.toJson())}\n'));
    if (!platform.isLinuxCanvasFileSupported) {
      await platform.writeFile(filePath, bytes);
      _lastBytes = bytes;
      return;
    }
    final journalDir = _journalDirectory!;
    await platform.ensureParentDirectory(filePath);
    final handle = _handle;
    if (handle == null) {
      final created = await core.canvasFileCreate(path: filePath, bytes: bytes, journalDir: journalDir);
      if (created.status == core.CreateStatus.ok) {
        _handle = created.handle;
        return;
      }
      if (created.status != core.CreateStatus.exists) {
        throw SettingsSaveException(created.message ?? 'could not create settings file');
      }
      if (_current != null) throw const SettingsSaveException('Settings changed on disk');
      final existing = await core.canvasFileOpen(path: filePath);
      if (existing.status != core.OpenStatus.ok || existing.handle == null) {
        throw SettingsSaveException(existing.message ?? 'could not open existing settings file');
      }
      _handle = existing.handle;
    }
    final saved = await core.canvasFileSave(handle: _handle!, bytes: bytes, journalDir: journalDir);
    if (saved.status != core.SaveStatus.saved) {
      throw SettingsSaveException(saved.message ?? 'could not save settings (${saved.status.name})');
    }
    _handle = saved.handle;
  }
}

class SettingsSaveException implements Exception {
  const SettingsSaveException(this.message);

  final String message;

  @override
  String toString() => 'SettingsSaveException($message)';
}
