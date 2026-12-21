import 'dart:ffi' as ffi;
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

/// Canvases saved by an earlier build, with the bytes and pixels that build exported from them.
/// Every later build must open, re-save and export them identically. Regenerate only on a tree
/// whose saving and exporting are known good: `flutter test test/compatibility_corpus_test.dart
/// --dart-define=CORPUS_WRITE=1`.
const _write = String.fromEnvironment('CORPUS_WRITE') == '1';
const _dir = 'test/fixtures/corpus';
const _viewport = (1280.0, 800.0);
final _canvasId = Uint8List.fromList(List.generate(16, (i) => 0xC0 + i));
const _images = 'test/fixtures/embeds/clean';

// glibc 2.43 changed atan2f rounding in stroke joins. Select the pre-refactor
// baseline by the host math result before inspecting any exported bytes.
bool _legacyAtan2f() {
  if (!Platform.isLinux) return false;
  final atan2f = ffi.DynamicLibrary.process()
      .lookupFunction<ffi.Float Function(ffi.Float, ffi.Float), double Function(double, double)>('atan2f');
  return atan2f(4, -1) == 1.815774917602539;
}

File _reference(String filename) {
  if ((filename == 'infinite_seeded_strokes.svg' || filename == 'pages_paper_cover.pdf') && _legacyAtan2f()) {
    return File('$_dir/glibc-legacy/$filename');
  }
  return File('$_dir/$filename');
}

var _pointer = 0;
var _time = 0;

void _frame() => core.frame(width: _viewport.$1, height: _viewport.$2, frameIntervalUs: BigInt.zero);

void _gesture(List<(double, double)> points, {double? pressure}) {
  final id = BigInt.from(++_pointer);
  _time += 100000;
  core.pointerDown(id: id, x: points.first.$1, y: points.first.$2, pressure: pressure, tUs: BigInt.from(_time));
  for (final (x, y) in points.skip(1)) {
    _time += 8000;
    core.pointerMove(id: id, x: x, y: y, pressure: pressure, tUs: BigInt.from(_time));
  }
  _time += 8000;
  core.pointerUp(id: id, tUs: BigInt.from(_time));
  _frame();
}

List<(double, double)> _wave(double x, double y, double length, {int steps = 24, double amplitude = 30}) => [
  for (var i = 0; i <= steps; i++) (x + length * i / steps, y + amplitude * ((i % 4) - 1.5)),
];

void _ink({int lines = 6, double top = 140, double left = 160, double length = 900}) {
  core.setTool(tool: core.Tool.draw);
  for (var i = 0; i < lines; i++) {
    core.setPenStyle(color: 0xFF000000 | (0x1F4E79 * (i + 1) & 0xFFFFFF), widthPx: 2.0 + i);
    _gesture(_wave(left, top + 70.0 * i, length, steps: 18 + i), pressure: 0.3 + 0.1 * i);
  }
  core.setTool(tool: core.Tool.highlight);
  core.setHighlighterStyle(color: 0x80FFD400, widthPx: 22);
  _gesture(_wave(left + 40, top + 30, length * 0.75, amplitude: 8));
  core.setHighlighterStyle(color: 0x8000C8FF, widthPx: 30);
  _gesture(_wave(left + 100, top + 100, length * 0.5, amplitude: 12));
}

core.NewCanvasConfig _config(core.SpaceKind kind, {core.PaperSpecOut? paper, core.CoverSpecOut? cover}) =>
    core.NewCanvasConfig(
      spaceKind: kind,
      pageWidthMm: 210,
      pageHeightMm: 297,
      infiniteZoom: kind == core.SpaceKind.infinite,
      defaultPaper: paper ?? PaperPalette.defaultPaperSpec,
      cover: cover ?? PaperPalette.noCover,
      assets: const [],
    );

Future<void> _addImages(List<String> names, {(double, double)? at}) async {
  final ticket = core.beginAddImages(at: at);
  final items = [
    for (final name in names)
      (await core.intakeBytes(bytes: File('$_images/$name').readAsBytesSync(), budgetLeft: core.addBudget(ticket: ticket)))
          .item!,
  ];
  expect(core.addImages(ticket: ticket, items: items).status, core.AddStatus.added);
}

/// Each canvas in the corpus, built through the bridge from fixed input only.
final _canvases = <String, Future<void> Function()>{
  'infinite_ink_bookmarks': () async {
    core.newConfiguredCanvas(config: _config(core.SpaceKind.infinite));
    _frame();
    _ink();
    expect(core.saveBookmark(name: 'Start'), isNull);
    core.pan(dx: -400, dy: 250);
    _ink(lines: 3, top: 300);
    expect(core.saveBookmark(name: 'Lower left'), isNull);
  },
  'infinite_seeded_strokes': () async {
    core.loadScene(seed: BigInt.from(15), strokes: 400);
    _frame();
  },
  'pages_paper_cover': () async {
    core.newConfiguredCanvas(
      config: _config(
        core.SpaceKind.pages,
        paper: const core.PaperSpecOut(
          pattern: core.PaperPattern.lined,
          paperColor: 0xFFFFF8E7,
          basePattern: core.PaperPattern.lined,
          spacingMm: 7,
          marginEnabled: true,
          marginMm: 20,
          lineColor: 0xFF9DB4D6,
          imageCoverFit: false,
        ),
        cover: const core.CoverSpecOut(hasCover: true, builtInDesign: 2, showTitle: true),
      ),
    );
    _frame();
    _ink(lines: 4, left: 460, length: 360);
    core.addPage(afterActive: true);
    expect(
      core.setPaper(
        spec: const core.PaperSpecOut(
          pattern: core.PaperPattern.grid,
          paperColor: 0xFFFFFFFF,
          basePattern: core.PaperPattern.grid,
          spacingMm: 5,
          marginEnabled: false,
          marginMm: 25,
          lineColor: 0xFFCBD5E1,
          imageCoverFit: false,
        ),
        allPages: false,
      ),
      isNull,
    );
    expect(core.jumpToPage(index: 1, fitMode: 1), isTrue);
    _frame();
    _ink(lines: 3, top: 200, left: 460, length: 360);
    core.addPage(afterActive: true);
  },
  'images_pinned_floating': () async {
    core.newConfiguredCanvas(config: _config(core.SpaceKind.infinite));
    _frame();
    _ink(lines: 2);
    await _addImages(['opaque.png', 'baseline.jpg'], at: (400, 300));
    await _addImages(['transparent.png', '1x1.png'], at: (900, 500));
    core.clearSelection();
    final ids = [for (final e in core.listEmbeds()) e.id]..sort();
    expect(core.floatEmbed(id: ids[2]), isTrue);
    expect(core.moveFloatingEmbed(id: ids[2], rect: [120.5, 80.25, 240, 180], commit: true), isTrue);
    expect(core.reorderEmbed(id: ids[0], step: core.LayerStep.top), isTrue);
    _frame();
  },
  'deep_zoom_in': () async {
    core.newConfiguredCanvas(config: _config(core.SpaceKind.infinite));
    _frame();
    expect(core.setZoomLog10(targetLog10: 100, keepHistory: false), isTrue);
    _frame();
    _ink(lines: 3);
  },
  'deep_zoom_out': () async {
    core.newConfiguredCanvas(config: _config(core.SpaceKind.infinite));
    _frame();
    expect(core.setZoomLog10(targetLog10: -100, keepHistory: false), isTrue);
    _frame();
    _ink(lines: 3);
  },
};

/// The opened canvas's SVG, PDF and PNG of its whole canvas or all its pages.
Future<Map<String, Uint8List>> _exports() async {
  final pages = core.canvasSpaceInfo().spaceKind == core.SpaceKind.pages;
  final export = CanvasExport(
    snapshot: core.exportSnapshot(viewportW: _viewport.$1, viewportH: _viewport.$2),
    pages: pages,
    overlap: HighlighterOverlap.blend,
    screenPng: null,
  );
  final range = pages ? ExportRange.allPages : ExportRange.wholeCanvas;
  return {
    for (final format in [ExportFormat.svg, ExportFormat.pdf, ExportFormat.png])
      format.extension: await export.bytes(ExportChoice(format, range)),
  };
}

Future<(int, int, Uint8List)> _pixels(Uint8List png) async {
  final codec = await ui.instantiateImageCodec(png);
  final image = (await codec.getNextFrame()).image;
  try {
    final data = (await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba))!;
    return (image.width, image.height, data.buffer.asUint8List());
  } finally {
    image.dispose();
    codec.dispose();
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test('write the corpus', () async {
    Directory('$_dir/glibc-legacy').createSync(recursive: true);
    for (final MapEntry(key: name, value: build) in _canvases.entries) {
      await build();
      final saved = await core.saveDocument(canvasId: _canvasId);
      File('$_dir/$name.cnvl').writeAsBytesSync(saved);
      await core.openDocument(bytes: saved);
      for (final MapEntry(key: extension, value: bytes) in (await _exports()).entries) {
        _reference('$name.$extension').writeAsBytesSync(bytes);
      }
    }
  }, skip: !_write);

  for (final name in _canvases.keys) {
    test('$name opens, re-saves and matches Vello PNG and vector export references', () async {
      final file = File('$_dir/$name.cnvl');
      expect(file.existsSync(), isTrue, reason: '${file.path} is missing; the corpus is recorded with CORPUS_WRITE=1');
      final original = file.readAsBytesSync();
      expect(await core.openDocument(bytes: original), _canvasId);
      expect(listEquals(await core.saveDocument(canvasId: _canvasId), original), isTrue,
          reason: '$name re-saved to different bytes');
      final exports = await _exports();
      for (final extension in ['svg', 'pdf']) {
        expect(listEquals(exports[extension], _reference('$name.$extension').readAsBytesSync()), isTrue,
            reason: '$name.$extension changed');
      }
      final (width, height, pixels) = await _pixels(exports['png']!);
      final (oldWidth, oldHeight, oldPixels) = await _pixels(File('$_dir/$name.png').readAsBytesSync());
      expect((width, height), (oldWidth, oldHeight), reason: '$name.png changed size');
      expect(listEquals(pixels, oldPixels), isTrue, reason: '$name.png changed pixels');
    }, skip: _write);
  }
}
