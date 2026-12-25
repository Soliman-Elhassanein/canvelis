import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_clipboard.dart';
import 'package:canvelis/embeds/embed_messages.dart';
import 'package:canvelis/screens/image_import.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

String _rustConstExpr(String path, String name) {
  final source = File(path).readAsStringSync();
  final match = RegExp('pub const $name\\s*:[^=]+=\\s*([^;]+);').firstMatch(source);
  expect(match, isNotNull, reason: 'missing pub const $name in $path');
  return match!.group(1)!.trim();
}

int _rustIntTerm(String raw) {
  final cleaned = raw.replaceAll('_', '').trim();
  if (cleaned.contains('<<')) {
    final parts = cleaned.split('<<');
    expect(parts, hasLength(2));
    return int.parse(parts[0].trim()) << int.parse(parts[1].trim());
  }
  return int.parse(cleaned);
}

int _rustInt(String path, String name) =>
    _rustConstExpr(path, name).split('*').map(_rustIntTerm).reduce((a, b) => a * b);

double _rustDouble(String path, String name) =>
    double.parse(_rustConstExpr(path, name).replaceAll('_', ''));

int _extractInt(String text, RegExp pattern) {
  final match = pattern.firstMatch(text);
  expect(match, isNotNull, reason: 'pattern ${pattern.pattern} not found in "$text"');
  return int.parse(match!.group(1)!);
}

void main() {
  setUpAll(() => RustLib.init());

  test('limits typed in both Dart and Rust match', () async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final rustMaxEmbeds = core.embedsLeft();
    expect(
      _extractInt(addMessage(0, 1, {core.SkipReason.embedLimit: 1})!, RegExp(r'(\d+) embeds')),
      rustMaxEmbeds,
      reason: 'single embedLimit message vs Rust MAX_EMBEDS',
    );
    expect(
      _extractInt(addMessage(1, 2, {core.SkipReason.embedLimit: 1})!, RegExp(r'(\d+) embeds')),
      rustMaxEmbeds,
      reason: 'mixed embedLimit message vs Rust MAX_EMBEDS',
    );

    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.zero);
    final png = File('test/fixtures/embeds/clean/1x1.png').readAsBytesSync();
    final ticket = core.beginAddImages(at: null);
    try {
      final budget = core.addBudget(ticket: ticket);
      Future<List<core.IntakeItem>> makeItems(int count) async {
        final items = <core.IntakeItem>[];
        for (var i = 0; i < count; i++) {
          final result = await core.intakeBytes(bytes: png, budgetLeft: budget);
          items.add(result.item!);
        }
        return items;
      }

      expect(
        core.addImages(ticket: ticket, items: await makeItems(AddImages.maxImages + 1)).status,
        core.AddStatus.failed,
        reason: 'Rust must reject AddImages.maxImages + 1 images',
      );
      final accepted = core.addImages(ticket: ticket, items: await makeItems(AddImages.maxImages));
      expect(accepted.status, core.AddStatus.added, reason: 'Rust must accept AddImages.maxImages images');
      expect(accepted.added, hasLength(AddImages.maxImages));
    } finally {
      ticket.dispose();
    }
    expect(
      _extractInt(
        addMessage(1, AddImages.maxImages + 1, {core.SkipReason.overTwenty: 1})!,
        RegExp(r'up to (\d+) images at once'),
      ),
      AddImages.maxImages,
      reason: 'overTwenty message vs AddImages.maxImages',
    );

    final rustMaxInputBytes = _rustInt('rust/crates/canvas_model/src/embed.rs', 'MAX_INPUT_BYTES');
    expect(EmbedClipboard.maxImageBytes, rustMaxInputBytes, reason: 'EmbedClipboard.maxImageBytes vs MAX_INPUT_BYTES');
    final rustMaxInputMb = rustMaxInputBytes ~/ (1024 * 1024);
    expect(
      _extractInt(addMessage(0, 1, {core.SkipReason.tooLarge: 1})!, RegExp(r'(\d+) MB')),
      rustMaxInputMb,
      reason: 'single tooLarge message vs MAX_INPUT_BYTES',
    );
    expect(
      _extractInt(addMessage(1, 2, {core.SkipReason.tooLarge: 1})!, RegExp(r'(\d+) MB')),
      rustMaxInputMb,
      reason: 'singular mixed tooLarge message vs MAX_INPUT_BYTES',
    );
    expect(
      _extractInt(addMessage(1, 3, {core.SkipReason.tooLarge: 2})!, RegExp(r'(\d+) MB')),
      rustMaxInputMb,
      reason: 'plural mixed tooLarge message vs MAX_INPUT_BYTES',
    );

    core.loadScene(seed: BigInt.zero, strokes: 0);
    const pngMagic = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];
    final exactStored = Uint8List(maxStoredAssetBytes)..setAll(0, pngMagic);
    final overStored = Uint8List(maxStoredAssetBytes + 1)..setAll(0, pngMagic);
    expect(
      core.registerImageAsset(bytes: exactStored, widthPx: 1, heightPx: 1, mimeIsJpeg: false),
      greaterThan(0),
      reason: 'Rust must accept maxStoredAssetBytes',
    );
    expect(
      () => core.registerImageAsset(bytes: overStored, widthPx: 1, heightPx: 1, mimeIsJpeg: false),
      throwsA(anything),
      reason: 'Rust must reject maxStoredAssetBytes + 1',
    );
    core.loadScene(seed: BigInt.zero, strokes: 0);

    const defaults = DeviceSettings();
    const strokePath = 'rust/crates/canvas_model/src/stroke.rs';
    final rustPenColor = _rustInt(strokePath, 'DEFAULT_PEN_COLOR');
    final rustPenWidth = _rustDouble(strokePath, 'PEN_WIDTH_PX');
    final rustHighlighterColor = _rustInt(strokePath, 'DEFAULT_HIGHLIGHTER_COLOR');
    final rustHighlighterWidth = _rustDouble(strokePath, 'HIGHLIGHTER_WIDTH_PX');
    expect(defaults.penColor, rustPenColor);
    expect(DrawingPresets.pen.defaultColor, rustPenColor);
    expect(defaults.penWidth, rustPenWidth);
    expect(DrawingPresets.pen.defaultWidth, rustPenWidth);
    expect(defaults.highlighterColor, rustHighlighterColor);
    expect(DrawingPresets.highlighter.defaultColor, rustHighlighterColor);
    expect(defaults.highlighterWidth, rustHighlighterWidth);
    expect(DrawingPresets.highlighter.defaultWidth, rustHighlighterWidth);

    core.newConfiguredCanvas(
      config: const core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 0.0,
        pageHeightMm: 1e9,
        infiniteZoom: false,
        defaultPaper: core.PaperSpecOut(
          pattern: core.PaperPattern.customPattern,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.grid,
          spacingMm: 0.0,
          marginEnabled: true,
          marginMm: 0.0,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: PaperPalette.noCover,
        assets: [],
      ),
    );
    final low = core.canvasSpaceInfo();
    core.newConfiguredCanvas(
      config: const core.NewCanvasConfig(
        spaceKind: core.SpaceKind.pages,
        pageWidthMm: 0.0,
        pageHeightMm: 1e9,
        infiniteZoom: false,
        defaultPaper: core.PaperSpecOut(
          pattern: core.PaperPattern.customPattern,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.grid,
          spacingMm: 1e6,
          marginEnabled: true,
          marginMm: 1e6,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        cover: PaperPalette.noCover,
        assets: [],
      ),
    );
    final high = core.canvasSpaceInfo();

    expect(PaperPalette.minPageMm, low.pageWidthMm);
    expect(PaperPalette.maxPageMm, low.pageHeightMm);
    expect(
      resolvePageSizeMm(PageSizePreset.custom, landscape: false, customWidthMm: 0.0, customHeightMm: 1e9),
      (low.pageWidthMm, low.pageHeightMm),
    );
    final pageDefaults = CanvasSetupDefaults.fromJson({'customWidthMm': 0.0, 'customHeightMm': 1e9});
    expect((pageDefaults.customWidthMm, pageDefaults.customHeightMm), (low.pageWidthMm, low.pageHeightMm));

    expect(PaperPalette.minSpacingMm, low.defaultPaper.spacingMm);
    expect(PaperPalette.maxSpacingMm, high.defaultPaper.spacingMm);
    expect(const CanvasSetupDefaults(customSpacingMm: 0.0).toPaperSpec().spacingMm, low.defaultPaper.spacingMm);
    expect(const CanvasSetupDefaults(customSpacingMm: 1e6).toPaperSpec().spacingMm, high.defaultPaper.spacingMm);
    expect(CanvasSetupDefaults.fromJson({'customSpacingMm': 0.0}).customSpacingMm, low.defaultPaper.spacingMm);
    expect(CanvasSetupDefaults.fromJson({'customSpacingMm': 1e6}).customSpacingMm, high.defaultPaper.spacingMm);

    expect(PaperPalette.minMarginMm, low.defaultPaper.marginMm);
    expect(PaperPalette.maxMarginMm, high.defaultPaper.marginMm);
    expect(const CanvasSetupDefaults(customMarginMm: 0.0).toPaperSpec().marginMm, low.defaultPaper.marginMm);
    expect(const CanvasSetupDefaults(customMarginMm: 1e6).toPaperSpec().marginMm, high.defaultPaper.marginMm);
    expect(CanvasSetupDefaults.fromJson({'customMarginMm': 0.0}).customMarginMm, low.defaultPaper.marginMm);
    expect(CanvasSetupDefaults.fromJson({'customMarginMm': 1e6}).customMarginMm, high.defaultPaper.marginMm);
  });
}
