import 'dart:convert';
import 'dart:io';
import 'dart:ui' as ui;

import 'package:canvelis/ai/service.dart';
import 'package:canvelis/canvas/adapters/file_store.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/canvas/render/mind_map.dart' show mapHeadingBox, mapRect;
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas_screen/canvas_screen.dart';
import 'package:canvelis/embeds/map_topic.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/panel.dart';
import 'package:canvelis/extensions/runtime/runtime.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/export.dart' as geo;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/embed_access.dart';
import '../support/extensions.dart';
import '../support/map_canvas.dart';
import '../support/map_loopback.dart';
import '../support/openrouter_reply.dart';
import '../support/pump.dart';
import '../support/text_boxes.dart' show loadTextFonts;

typedef _PreviewSnapshot = ({
  Map<String, Object?> topics,
  MapLanding landing,
});

typedef _ExportOutputs = ({
  Map<String, Object?> canonical,
  Size pageSize,
  Rect embedRect,
  Uint8List svgBytes,
  Uint8List pdfBytes,
  Uint8List pngBytes,
});

typedef _JourneyEvidence = ({
  String client,
  Map<String, Object?> canonical,
  _ExportOutputs exported,
  Map<String, Object?> reopened,
  Rect cardRect,
  Offset rootCenter,
  Rect? covered,
  int undoSteps,
  bool hadPreview,
});

const _baseSettings = DeviceSettings(
  penPopupShown: true,
  seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
);

const _expectedHeadings = ['Journey', 'Travel', 'Stay', 'Tickets', 'Route', 'Hotel', 'Meals'];

const _journeyTree = <String, Object?>{
  'heading': 'Journey',
  'side': core.BranchSide.right,
  'children': [
    {
      'heading': 'Travel',
      'side': core.BranchSide.right,
      'children': [
        {'heading': 'Tickets', 'side': core.BranchSide.right, 'children': <Object?>[]},
        {'heading': 'Route', 'side': core.BranchSide.right, 'children': <Object?>[]},
      ],
    },
    {
      'heading': 'Stay',
      'side': core.BranchSide.left,
      'children': [
        {'heading': 'Hotel', 'side': core.BranchSide.left, 'children': <Object?>[]},
        {'heading': 'Meals', 'side': core.BranchSide.left, 'children': <Object?>[]},
      ],
    },
  ],
};

String _studyToolsPath() {
  final direct = Directory('examples/study-tools');
  if (direct.existsSync()) return direct.absolute.path;
  return '${Directory.current.parent.path}/examples/study-tools';
}

String _hexId(Uint8List id) => [for (final byte in id) byte.toRadixString(16).padLeft(2, '0')].join();

BigInt _revision(Size size) => RustEngine().frame(size.width, size.height, 0).assistantRevision!;

Map<String, Object?> _canonicalMap(core.MindMapOut map) {
  final byId = {for (final topic in map.topics) topic.id: topic};
  final parentHeading = <int, String?>{
    for (final topic in map.topics)
      for (final child in topic.children) child: topic.heading,
  };
  Map<String, Object?> node(core.MapTopicOut topic) => {
    'heading': topic.heading,
    'parent': parentHeading[topic.id],
    'headingAt': topic.headingAt,
    'headingSize': topic.headingSize,
    'centered': topic.centered,
    'rect': topic.rect,
    'connector': topic.connectorEndpoints,
    'side': topic.side,
    'manual': topic.manual,
    'collapsed': topic.collapsed,
    'childCount': topic.childCount,
    'children': [for (final child in topic.children) node(byId[child]!)],
    'items': topic.items.length,
  };
  return {
    'layout': map.layout,
    'bounds': map.bounds,
    'root': node(byId[map.root]!),
  };
}

Map<String, Object?> _structureTree(core.MindMapOut map) {
  final byId = {for (final topic in map.topics) topic.id: topic};
  Map<String, Object?> node(core.MapTopicOut topic) => {
    'heading': topic.heading,
    'side': topic.side,
    'children': [for (final child in topic.children) node(byId[child]!)],
  };
  return node(byId[map.root]!);
}

List<Map<String, Object?>> _rawDocument(Size size) {
  final revision = _revision(size);
  return [
    for (final embed in core.listEmbeds())
      {
        'page': embed.pageIndex,
        'map': _canonicalMap(core.mindMap(id: embed.id, revision: revision)!),
      },
  ];
}

Map<String, Object?> _previewTopicsByHeading(List<MapPreviewTopic> topics) => {
  for (final topic in topics)
    topic.heading: {
      'parent': topic.parent == null ? null : topics[topic.parent!].heading,
      'rect': topic.rect,
      'collapsed': topic.collapsed,
      'headingAt': topic.headingAt,
      'headingSize': topic.headingSize,
      'centered': topic.centered,
      'connector': topic.connector,
      'items': topic.items,
    },
};

Map<String, Object?> _mapTopicsByHeading(core.MindMapOut map) {
  final parentHeading = <int, String?>{
    for (final topic in map.topics)
      for (final child in topic.children) child: topic.heading,
  };
  return {
    for (final topic in map.topics)
      topic.heading: {
        'parent': parentHeading[topic.id],
        'rect': topic.rect,
        'collapsed': topic.collapsed,
        'headingAt': topic.headingAt,
        'headingSize': topic.headingSize,
        'centered': topic.centered,
        'connector': topic.connectorEndpoints,
        'items': topic.items.length,
      },
  };
}

_PreviewSnapshot _snapshotPreview(MapPreview preview) => (
  topics: _previewTopicsByHeading(preview.topics),
  landing: preview.landing!,
);

Future<void> _pumpCanvas(
  WidgetTester tester,
  Size size, {
  ExtensionHost? extensions,
  DeviceSettings settings = _baseSettings,
  Autosave? autosave,
  String? canvasPath,
  String? canvasIdHex,
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
  await tester.pumpWidget(
    MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        autosave: autosave,
        canvasPath: canvasPath,
        canvasIdHex: canvasIdHex,
        extensions: extensions,
        settings: settings,
      ),
    ),
  );
  await settle(tester);
}

Future<void> _unmountCanvas(WidgetTester tester) async {
  await tester.pumpWidget(const SizedBox.shrink());
  await tester.pump();
}

Future<void> _flushFrames(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump(const Duration(milliseconds: 50));
  await tester.pump();
}

Future<void> _history(WidgetTester tester, {bool redo = false}) async {
  if (redo) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await press(tester, LogicalKeyboardKey.keyZ, LogicalKeyboardKey.controlLeft);
  if (redo) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await _flushFrames(tester);
}

Future<void> _enterHeading(WidgetTester tester, String text) async {
  await tester.enterText(mapEditor, text);
  await tester.sendKeyEvent(LogicalKeyboardKey.escape);
  await _flushFrames(tester);
}

Future<void> _tapAddChild(WidgetTester tester) async {
  await tester.tap(find.byTooltip('Add child'));
  await _flushFrames(tester);
}

MapTopic _rootTopic(Size size) {
  final frame = RustEngine().frame(size.width, size.height, 0);
  final revision = frame.assistantRevision!;
  final id = core.listEmbeds().single.id;
  final map = core.mindMap(id: id, revision: revision)!;
  final card = frame.pinned.singleWhere((embed) => embed.id == id);
  return MapTopic(card, map, map.topics.singleWhere((topic) => topic.id == map.root));
}

void _verifyPreviewMatchesApplied(_PreviewSnapshot preview, Size size, {Rect? covered}) {
  final embeds = core.listEmbeds();
  expect(embeds, hasLength(1));
  final embed = embeds.single;
  final frame = RustEngine().frame(size.width, size.height, 0);
  final revision = frame.assistantRevision!;
  final map = core.mindMap(id: embed.id, revision: revision)!;
  final card = frame.pinned.singleWhere((item) => item.id == embed.id);
  final (left, top, width, height) = preview.landing.rect;

  expect(embed.pageIndex, preview.landing.page);
  expect((card.pictureRect.topLeft - Offset(left, top)).distance, lessThan(0.01));
  expect((card.pictureRect.bottomRight - Offset(left + width, top + height)).distance, lessThan(0.01));
  expect((width, height), (map.bounds.$3, map.bounds.$4));
  expect(preview.topics, _mapTopicsByHeading(map));

  final root = MapTopic(card, map, map.topics.singleWhere((topic) => topic.id == map.root));
  expect((Offset.zero & size).contains(root.screen.center), isTrue);
  if (covered != null) {
    expect(covered.contains(root.screen.center), isFalse);
    expect(covered.overlaps(card.pictureRect), isFalse);
  }
}

void _verifyJourneyGeometry(Size size, {Rect? covered}) {
  expect(core.zoomGauge().currentLog10, closeTo(0, 0.001));
  final frame = RustEngine().frame(size.width, size.height, 0);
  final revision = frame.assistantRevision!;
  final id = core.listEmbeds().single.id;
  final map = core.mindMap(id: id, revision: revision)!;
  final card = frame.pinned.singleWhere((embed) => embed.id == id);

  expect(map.layout, core.MapLayout.twoSided);
  expect(_structureTree(map), _journeyTree);
  expect((card.pictureRect.width, card.pictureRect.height), (map.bounds.$3, map.bounds.$4));
  if (size.width == 375) expect(map.bounds.$3, greaterThan(size.width));

  final root = MapTopic(card, map, map.topics.singleWhere((topic) => topic.id == map.root));
  expect(root.topic.heading, 'Journey');
  expect(root.scale, closeTo(1, 0.001));
  expect((Offset.zero & size).contains(root.screen.center), isTrue);
  if (covered != null) {
    expect(covered.contains(root.screen.center), isFalse);
    expect(covered.overlaps(card.pictureRect), isFalse);
  } else {
    expect(root.screen.center.dy, inInclusiveRange(56.0, size.height - 52.0));
  }
  expect(core.mindMapHit(revision: revision, x: root.screen.center.dx, y: root.screen.center.dy), (id, map.root));
}

Future<void> _verifyEditability(WidgetTester tester, Size size, List<Map<String, Object?>> baselineDoc, int baselineUndo) async {
  final root = _rootTopic(size);
  final beforeRootCenter = root.screen.center;
  await tester.tapAt(beforeRootCenter);
  await _flushFrames(tester);

  await _tapAddChild(tester);
  expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo + 1));
  await _enterHeading(tester, 'Packing');
  expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo + 2));
  final withPackingDoc = _rawDocument(size);
  expect(shownMap(size).topics.map((topic) => topic.heading), contains('Packing'));

  await _history(tester);
  expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo + 1));
  await _history(tester);
  expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo));
  expect(_rawDocument(size), baselineDoc);

  await _history(tester, redo: true);
  await _history(tester, redo: true);
  expect(_rawDocument(size), withPackingDoc);
  await _history(tester);
  await _history(tester);
  expect(_rawDocument(size), baselineDoc);

  final screenState = tester.state<State<CanvasScreen>>(find.byType(CanvasScreen));
  final maps = CanvasScreen.mapsOf(screenState);
  final id = core.listEmbeds().single.id;
  final map = shownMap(size);
  final client = maps.open({...MapGrant.values}, branch: (map: id, topic: map.root));
  try {
    final read = client.call(readBranch, ());
    expect(read.status, MapStatus.ready);
    final rootBranch = read.value!;
    expect(rootBranch.heading, 'Journey');
    expect(rootBranch.children.map((child) => child.heading), ['Travel', 'Stay']);

    final frame = RustEngine().frame(size.width, size.height, 0);
    final card = frame.pinned.singleWhere((embed) => embed.id == id);
    Rect topicUnion(Iterable<core.MapTopicOut> topics) => topics
        .map((topic) => MapTopic(card, map, topic).screen)
        .reduce((all, next) => all.expandToInclude(next));
    final bounds = client.call(readBounds, rootBranch);
    expect(bounds.status, MapStatus.ready);
    final scale = bounds.value!.screenPerMapUnit;
    expect(scale, closeTo(1.0, 0.001));
    final screen = bounds.value!.screen;
    final shownBounds = Rect.fromLTWH(screen.$1, screen.$2, screen.$3, screen.$4);
    expect(shownBounds, rectMoreOrLessEquals(topicUnion(map.topics), epsilon: 0.5));
    expect(shownBounds.inflate(24.0 * scale), rectMoreOrLessEquals(card.pictureRect, epsilon: 0.5));

    final travelBounds = client.call(readBounds, rootBranch.children.first);
    expect(travelBounds.status, MapStatus.ready);
    final travelScreen = travelBounds.value!.screen;
    expect(
      Rect.fromLTWH(travelScreen.$1, travelScreen.$2, travelScreen.$3, travelScreen.$4),
      rectMoreOrLessEquals(
        topicUnion(map.topics.where((topic) => const {'Travel', 'Tickets', 'Route'}.contains(topic.heading))),
        epsilon: 0.5,
      ),
    );

    final preview = client.call(addTopic, AddTopic(rootBranch, const MapDraft('Packing'))).value!;
    final previewTopics = _previewTopicsByHeading(preview.topics);
    expect(previewTopics.keys, contains('Packing'));
    expect(shownMap(size).topics, hasLength(7));
    expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo));

    final accepted = maps.session.accept(preview);
    expect(accepted.status, MapStatus.applied);
    coreChanged(tester);
    await _flushFrames(tester);
    expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo + 1));
    expect(previewTopics, _mapTopicsByHeading(shownMap(size)));

    await _history(tester);
    expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo));
    expect(_rawDocument(size), baselineDoc);

    final shift = beforeRootCenter - _rootTopic(size).screen.center;
    if (shift.distance > 0.5) {
      core.pan(dx: shift.dx, dy: shift.dy);
      coreChanged(tester);
      await _flushFrames(tester);
    }
    expect((Offset.zero & size).contains(_rootTopic(size).screen.center), isTrue);
    expect(core.debugSessionStats().undoLen, BigInt.from(baselineUndo));
  } finally {
    client.close();
  }
}

Future<Map<String, Object?>> _verifySaveReopen(
  WidgetTester tester,
  Size size, {
  required FileStore store,
  required String journalDir,
  required String path,
}) async {
  final beforeDoc = _rawDocument(size);
  final beforeCard = shownCard(size);
  final rootCenter = _rootTopic(size).screen.center;

  await tester.runAsync(() => store.flush());
  expect(store.hasUnsavedChanges, isFalse);
  expect(File(path).existsSync(), isTrue);
  final savedId = store.canvasId!;

  await _unmountCanvas(tester);
  core.newCanvas();
  expect(core.listEmbeds(), isEmpty);

  final reopenedStore = FileStore(journalDirectory: journalDir);
  expect(await tester.runAsync(() => reopenedStore.openPath(path)), CanvasOpenResult.opened);
  expect(reopenedStore.canvasId, savedId);

  try {
    await _pumpCanvas(
      tester,
      size,
      autosave: reopenedStore.autosave,
      canvasPath: reopenedStore.path,
      canvasIdHex: _hexId(reopenedStore.canvasId!),
    );
    expect(_rawDocument(size), beforeDoc);
    expect(shownCard(size), beforeCard);
    expect(core.canUndo(), isFalse);
    expect(reopenedStore.hasUnsavedChanges, isFalse);

    await tester.tapAt(rootCenter);
    await _flushFrames(tester);
    await _tapAddChild(tester);
    await _enterHeading(tester, 'Packing');
    expect(shownMap(size).topics.map((topic) => topic.heading), contains('Packing'));
    expect(reopenedStore.hasUnsavedChanges, isTrue);
    await tester.runAsync(() => reopenedStore.flush());
    expect(reopenedStore.hasUnsavedChanges, isFalse);

    await _history(tester);
    await _history(tester);
    expect(_rawDocument(size), beforeDoc);

    return _canonicalMap(shownMap(size));
  } finally {
    await tester.runAsync(() => reopenedStore.flush());
    await _unmountCanvas(tester);
  }
}

String _pdfExtractedText(Uint8List bytes, String pdfText) {
  String streamOf(int id) {
    final objStart = pdfText.indexOf('\n$id 0 obj\n');
    final headEnd = pdfText.indexOf('\nstream\n', objStart);
    final header = pdfText.substring(objStart, headEnd);
    final length = int.parse(RegExp(r'/Length (\d+)').firstMatch(header)!.group(1)!);
    final raw = bytes.sublist(headEnd + 8, headEnd + 8 + length);
    return latin1.decode(header.contains('/FlateDecode') ? zlib.decode(raw) : raw);
  }

  final pageBody = RegExp(r'\n\d+ 0 obj\n(<< /Type /Page\b(?!s).*?>>)\nendobj', dotAll: true).firstMatch(pdfText)!.group(1)!;
  final contentsId = int.parse(RegExp(r'/Contents (\d+) 0 R').firstMatch(pageBody)!.group(1)!);
  final pageContent = streamOf(contentsId);
  expect(pageContent, contains(RegExp(r'Tm \[<[^\]]+\] TJ')));

  final fontSection = RegExp(r'/Font <<([^>]*)>>').firstMatch(pageBody)!.group(1)!;
  final cmaps = <String, Map<String, String>>{};
  for (final fontRef in RegExp(r'/(F\d+) (\d+) 0 R').allMatches(fontSection)) {
    final fontId = int.parse(fontRef.group(2)!);
    final fontStart = pdfText.indexOf('\n$fontId 0 obj\n');
    final fontEnd = pdfText.indexOf('\nendobj', fontStart);
    final cmapId = int.parse(RegExp(r'/ToUnicode (\d+) 0 R').firstMatch(pdfText.substring(fontStart, fontEnd))!.group(1)!);
    final cmapText = streamOf(cmapId);
    cmaps[fontRef.group(1)!] = {
      for (final section in RegExp(r'beginbfchar\n(.*?)endbfchar', dotAll: true).allMatches(cmapText))
        for (final entry in RegExp(r'<([0-9a-fA-F]+)> <([0-9a-fA-F]+)>').allMatches(section.group(1)!))
          entry.group(1)!.toLowerCase(): String.fromCharCodes([
            for (var i = 0; i < entry.group(2)!.length; i += 4)
              int.parse(entry.group(2)!.substring(i, i + 4), radix: 16),
          ]),
    };
  }

  final extracted = StringBuffer();
  for (final block in RegExp(r'\bBT\s+(.*?)\bET\b', dotAll: true).allMatches(pageContent)) {
    final fontName = RegExp(r'/(F\d+) 1 Tf').firstMatch(block.group(1)!)?.group(1);
    final map = fontName == null ? null : cmaps[fontName];
    if (map == null) continue;
    for (final array in RegExp(r'\[([^\]]+)\] TJ').allMatches(block.group(1)!)) {
      for (final hex in RegExp(r'<([0-9a-fA-F]+)>').allMatches(array.group(1)!)) {
        final token = hex.group(1)!.toLowerCase();
        for (var i = 0; i + 4 <= token.length; i += 4) {
          extracted.write(map[token.substring(i, i + 4)] ?? '');
        }
      }
    }
    extracted.write('\n');
  }
  return extracted.toString();
}

bool _hasPngColorNear(ByteData data, int width, int height, Rect region, Color target) {
  final left = region.left.floor().clamp(0, width - 1);
  final right = region.right.ceil().clamp(0, width - 1);
  final top = region.top.floor().clamp(0, height - 1);
  final bottom = region.bottom.ceil().clamp(0, height - 1);
  final argb = target.toARGB32();
  final tr = (argb >> 16) & 0xFF;
  final tg = (argb >> 8) & 0xFF;
  final tb = argb & 0xFF;
  for (var y = top; y <= bottom; y++) {
    for (var x = left; x <= right; x++) {
      final i = (y * width + x) * 4;
      if ((data.getUint8(i) - tr).abs() <= 64 &&
          (data.getUint8(i + 1) - tg).abs() <= 64 &&
          (data.getUint8(i + 2) - tb).abs() <= 64) {
        return true;
      }
    }
  }
  return false;
}

Future<_ExportOutputs> _verifyExport(WidgetTester tester, Size size) async {
  final shown = shownMap(size);
  final geometry = (await tester.runAsync(
    () => core.exportGeometry(
      snapshot: core.exportSnapshot(viewportW: size.width, viewportH: size.height),
      range: geo.ExportRange.wholeCanvas,
      unit: geo.ExportUnit.pt,
    ),
  ))!;
  expect(geometry.pages, hasLength(1));
  final page = geometry.pages.single;
  final exported = page.embeds.single;
  final canonicalExport = _canonicalMap(exported.mindMap!);
  expect(canonicalExport, _canonicalMap(shown));
  final width = exported.right - exported.left;
  final height = exported.bottom - exported.top;
  expect(height / width, closeTo(shown.bounds.$4 / shown.bounds.$3, 1e-6));
  expect(exported.left, greaterThanOrEqualTo(-0.01));
  expect(exported.top, greaterThanOrEqualTo(-0.01));
  expect(exported.right, lessThanOrEqualTo(page.width + 0.01));
  expect(exported.bottom, lessThanOrEqualTo(page.height + 0.01));

  final exporter = CanvasExport(
    snapshot: core.exportSnapshot(viewportW: size.width, viewportH: size.height),
    pages: false,
    overlap: HighlighterOverlap.blend,
    screenPng: null,
  );
  final pngBytes = await tester.runAsync(
    () => exporter.bytes(const ExportChoice(ExportFormat.png, ExportRange.wholeCanvas)),
  );
  expect(pngBytes, isNotNull);

  final pngReady = await tester.runAsync(() async {
    final codec = await ui.instantiateImageCodec(pngBytes!);
    final image = (await codec.getNextFrame()).image;
    try {
      expect(image.width, greaterThan(0));
      expect(image.height, greaterThan(0));
      final data = (await image.toByteData())!;
      final bytes = Uint8List.view(data.buffer, data.offsetInBytes, data.lengthInBytes);
      expect(bytes.any((byte) => byte != 255), isTrue);

      final bounds = mapRect(shown.bounds);
      final mapLeft = exported.left / page.width * image.width;
      final mapTop = exported.top / page.height * image.height;
      final scaleX = width / page.width * image.width / bounds.width;
      final scaleY = height / page.height * image.height / bounds.height;
      for (final topic in shown.topics) {
        final localHeading = mapHeadingBox(topic).shift(mapRect(topic.rect).topLeft - bounds.topLeft);
        final headingPng = Rect.fromLTRB(
          mapLeft + localHeading.left * scaleX,
          mapTop + localHeading.top * scaleY,
          mapLeft + localHeading.right * scaleX,
          mapTop + localHeading.bottom * scaleY,
        );
        final isRoot = topic.id == shown.root;
        if (isRoot) {
          expect(_hasPngColorNear(data, image.width, image.height, headingPng, mapRootFill), isTrue);
        }
        expect(
          _hasPngColorNear(
            data,
            image.width,
            image.height,
            headingPng,
            isRoot ? BrandTokens.light.sheetPlain : darkTextColor,
          ),
          isTrue,
          reason: topic.heading,
        );
      }
      return true;
    } finally {
      image.dispose();
      codec.dispose();
    }
  });
  expect(pngReady, isTrue);

  final svgBytes = await tester.runAsync(
    () => exporter.bytes(const ExportChoice(ExportFormat.svg, ExportRange.wholeCanvas)),
  );
  expect(svgBytes, isNotNull);
  final svgText = utf8.decode(svgBytes!);
  expect(svgText, startsWith('<?xml version="1.0" encoding="UTF-8"?>\n<svg '));
  expect(svgText, endsWith('</svg>\n'));
  expect(svgText, contains('<path'));
  for (final heading in _expectedHeadings) {
    expect(
      svgText,
      matches(RegExp('<g role="img" aria-label="$heading">\\s*<g[^>]*>(?:<use href="#g\\d+-\\d+"[^>]*/>)+</g>')),
    );
  }

  final pdfBytes = await tester.runAsync(
    () => exporter.bytes(const ExportChoice(ExportFormat.pdf, ExportRange.wholeCanvas)),
  );
  expect(pdfBytes, isNotNull);
  final pdfText = latin1.decode(pdfBytes!);
  expect(pdfText, startsWith('%PDF-'));
  expect(pdfText, endsWith('%%EOF\n'));
  expect(pdfText, matches(RegExp(r'/Type /Page\b(?!s)')));
  final pdfExtracted = _pdfExtractedText(pdfBytes, pdfText);
  for (final heading in _expectedHeadings) {
    expect(pdfExtracted, contains(heading));
  }

  return (
    canonical: canonicalExport,
    pageSize: Size(page.width, page.height),
    embedRect: Rect.fromLTRB(exported.left, exported.top, exported.right, exported.bottom),
    svgBytes: svgBytes,
    pdfBytes: pdfBytes,
    pngBytes: pngBytes!,
  );
}

Future<_JourneyEvidence> _verifyContractTail(
  WidgetTester tester,
  Size size, {
  required String client,
  required FileStore store,
  required String journalDir,
  required String path,
  required Rect? covered,
  required int undoSteps,
  required bool hadPreview,
}) async {
  final baselineDoc = _rawDocument(size);
  final canonical = _canonicalMap(shownMap(size));
  final cardRect = shownCard(size);
  final rootCenter = _rootTopic(size).screen.center;

  await _verifyEditability(tester, size, baselineDoc, undoSteps);
  final exported = await _verifyExport(tester, size);
  final reopened = await _verifySaveReopen(tester, size, store: store, journalDir: journalDir, path: path);
  expect(reopened, canonical);

  return (
    client: client,
    canonical: canonical,
    exported: exported,
    reopened: reopened,
    cardRect: cardRect,
    rootCenter: rootCenter,
    covered: covered,
    undoSteps: undoSteps,
    hadPreview: hadPreview,
  );
}

Future<_JourneyEvidence> _runManualClient(WidgetTester tester, Size size) async {
  final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('canvelis-map-clients-manual-')))!;
  final journalDir = '${dir.path}/journal';
  final path = '${dir.path}/journey.cnvl';
  final store = FileStore(journalDirectory: journalDir);
  try {
    await tester.runAsync(() => store.createAt(path));
    await _pumpCanvas(
      tester,
      size,
      autosave: store.autosave,
      canvasPath: store.path,
      canvasIdHex: _hexId(store.canvasId!),
    );

    final steps = <List<Map<String, Object?>>>[_rawDocument(size)];
    void recordStep(int expectedUndo) {
      expect(core.debugSessionStats().undoLen, BigInt.from(expectedUndo));
      steps.add(_rawDocument(size));
    }

    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await _flushFrames(tester);
    await tester.tap(find.text('Add mind map'));
    await _flushFrames(tester);
    final blank = find.text('Start with a blank map');
    await tester.ensureVisible(blank);
    await _flushFrames(tester);
    await tester.tap(blank);
    await settle(tester);
    await tester.tapAt(size.center(Offset.zero));
    await _flushFrames(tester);
    expect(tester.widget<TextField>(mapEditor).focusNode!.hasFocus, isTrue);
    recordStep(1);

    await _enterHeading(tester, 'Journey');
    recordStep(2);

    await _tapAddChild(tester);
    recordStep(3);
    await _enterHeading(tester, 'Travel');
    recordStep(4);

    await _tapAddChild(tester);
    recordStep(5);
    await _enterHeading(tester, 'Tickets');
    recordStep(6);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _flushFrames(tester);
    recordStep(7);
    await _enterHeading(tester, 'Route');
    recordStep(8);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await _flushFrames(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
    await _flushFrames(tester);
    expect(core.debugSessionStats().undoLen, BigInt.from(8));

    await _tapAddChild(tester);
    recordStep(9);
    await _enterHeading(tester, 'Stay');
    recordStep(10);

    await _tapAddChild(tester);
    recordStep(11);
    await _enterHeading(tester, 'Hotel');
    recordStep(12);

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    await _flushFrames(tester);
    recordStep(13);
    await _enterHeading(tester, 'Meals');
    recordStep(14);

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await _flushFrames(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
    await _flushFrames(tester);
    expect(core.debugSessionStats().undoLen, BigInt.from(14));

    _verifyJourneyGeometry(size);

    for (var i = steps.length - 2; i >= 0; i--) {
      await _history(tester);
      expect(core.debugSessionStats().undoLen, BigInt.from(i));
      expect(_rawDocument(size), steps[i]);
    }
    expect(core.canUndo(), isFalse);

    for (var i = 1; i < steps.length; i++) {
      await _history(tester, redo: true);
      expect(core.debugSessionStats().undoLen, BigInt.from(i));
      expect(_rawDocument(size), steps[i]);
    }
    expect(core.canRedo(), isFalse);
    _verifyJourneyGeometry(size);

    return await _verifyContractTail(
      tester,
      size,
      client: 'manual',
      store: store,
      journalDir: journalDir,
      path: path,
      covered: null,
      undoSteps: 14,
      hadPreview: false,
    );
  } finally {
    await tester.runAsync(() => store.flush());
    await _unmountCanvas(tester);
    await tester.runAsync(() => dir.delete(recursive: true));
  }
}

Future<_JourneyEvidence> _runStudyToolsClient(WidgetTester tester, Size size) async {
  final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('canvelis-map-clients-study-')))!;
  final journalDir = '${dir.path}/journal';
  final path = '${dir.path}/journey.cnvl';
  final store = FileStore(journalDirectory: journalDir);
  final host = ExtensionHost(runtime: platformExtensionRuntime()!, store: MemoryExtensionStore());
  try {
    await tester.runAsync(() => store.createAt(path));
    await tester.runAsync(() async {
      final package = await host.add(_studyToolsPath());
      expect(package.id, studyId);
      expect(package.enabled, isFalse);
      expect(package.phase, ExtensionPhase.off);
      expect(package.undecided, {ExtensionPermission.createMap});
      host.decidePermissions(package, package.undecided, allow: true);
      await host.enable(package);
    });
    final package = host.packages.single;
    expect(package.phase, ExtensionPhase.on, reason: package.problem);

    await _pumpCanvas(
      tester,
      size,
      autosave: store.autosave,
      canvasPath: store.path,
      canvasIdHex: _hexId(store.canvasId!),
      extensions: host,
    );

    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await settle(tester);
    final panel = find.text('Study Tools');
    await tester.ensureVisible(panel);
    await settle(tester);
    await tester.tap(panel);
    await settle(tester);
    final covered = tester.getRect(find.byType(ExtensionPanelCard));

    await tester.tap(find.text('Create Journey map').hitTestable());
    final previewFinder = find.byType(NativeMapPreview);
    await pumpUntil(
      tester,
      () => previewFinder.evaluate().isNotEmpty || !package.busy,
      waitingFor: 'Study Tools Journey preview',
    );
    await settle(tester);
    expect(previewFinder, findsOneWidget, reason: package.problem);
    final preview = tester.widget<NativeMapPreview>(previewFinder).preview;
    final previewSnapshot = _snapshotPreview(preview);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canUndo(), isFalse);
    expect(core.debugSessionStats().undoLen, BigInt.zero);

    await tester.tap(find.text('Apply').hitTestable());
    await pumpUntil(tester, () => !package.busy, waitingFor: 'Study Tools Journey apply');
    await settle(tester);
    expect(previewFinder, findsNothing);
    expect(preview.topics, isEmpty);
    expect(preview.landing, isNull);
    expect(core.debugSessionStats().undoLen, BigInt.one);

    _verifyPreviewMatchesApplied(previewSnapshot, size, covered: covered);
    _verifyJourneyGeometry(size, covered: covered);

    await tester.tap(find.descendant(of: find.byType(ExtensionPanelCard), matching: find.byTooltip('Close')));
    await settle(tester);
    await tester.tapAt(_rootTopic(size).screen.center);
    await _flushFrames(tester);

    final id = core.listEmbeds().single.id;
    final beforeUndoDoc = _rawDocument(size);
    await _history(tester);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canUndo(), isFalse);
    expect(core.debugSessionStats().undoLen, BigInt.zero);

    await _history(tester, redo: true);
    expect(core.canRedo(), isFalse);
    expect(core.listEmbeds().single.id, id);
    expect(core.debugSessionStats().undoLen, BigInt.one);
    expect(_rawDocument(size), beforeUndoDoc);
    _verifyJourneyGeometry(size, covered: covered);

    return await _verifyContractTail(
      tester,
      size,
      client: 'studyTools',
      store: store,
      journalDir: journalDir,
      path: path,
      covered: covered,
      undoSteps: 1,
      hadPreview: true,
    );
  } finally {
    await tester.runAsync(() => store.flush());
    await _unmountCanvas(tester);
    host.dispose();
    await tester.runAsync(() => dir.delete(recursive: true));
  }
}

Future<_JourneyEvidence> _runChatToolClient(WidgetTester tester, Size size) async {
  final dir = (await tester.runAsync(() => Directory.systemTemp.createTemp('canvelis-map-clients-chat-')))!;
  final journalDir = '${dir.path}/journal';
  final path = '${dir.path}/journey.cnvl';
  final store = FileStore(journalDirectory: journalDir);
  final bodies = <Map>[];
  final server = (await tester.runAsync(() async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final response = request.response..persistentConnection = false;
      if (request.method == 'GET') {
        response.write(jsonEncode({
          'data': [
            {
              'id': openRouterModel,
              'supported_parameters': ['tools'],
            },
          ],
        }));
      } else {
        final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
        bodies.add(body);
        final branch = jsonDecode(body['messages'].last['content'])['branch'];
        if (branch == null) {
          response.write(openRouterMap([
            {'action': 'root', 'target': 0, 'heading': 'Journey'},
            {'action': 'add', 'target': -1, 'heading': 'Travel'},
            {'action': 'add', 'target': -2, 'heading': 'Tickets'},
            {'action': 'add', 'target': -2, 'heading': 'Route'},
            {'action': 'add', 'target': -1, 'heading': 'Stay'},
            {'action': 'add', 'target': -5, 'heading': 'Hotel'},
            {'action': 'add', 'target': -5, 'heading': 'Meals'},
          ]));
        } else {
          response.write(openRouterMap([
            {'action': 'add', 'target': mapAlias(body), 'heading': 'Packing'},
          ], id: 'call_follow_up'));
        }
      }
      await response.close();
    });
    return server;
  }))!;
  final previous = HttpOverrides.current;
  HttpOverrides.global = MapLoopback(server.port);
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
    (call) async => 'local-key',
  );
  try {
    await tester.runAsync(() => store.createAt(path));
    await _pumpCanvas(
      tester,
      size,
      autosave: store.autosave,
      canvasPath: store.path,
      canvasIdHex: _hexId(store.canvasId!),
      settings: const DeviceSettings(
        aiService: AiService.openRouter,
        aiModel: openRouterModel,
        penPopupShown: true,
        seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
      ),
    );

    await tester.tap(find.byKey(const ValueKey('dock-more-options')));
    await _flushFrames(tester);
    await tester.tap(find.text('Add mind map'));
    await _flushFrames(tester);
    final ask = find.byKey(const ValueKey('map-ask'));
    await tester.ensureVisible(ask);
    await _flushFrames(tester);
    await tester.tap(ask);
    await settle(tester);

    expect(find.text('New mind map'), findsOneWidget);
    final draft = find.byKey(const ValueKey('assistant-draft'));
    expect(draft, findsOneWidget);
    expect(core.listEmbeds(), isEmpty);

    await tester.enterText(draft, 'Create a Journey mind map with seven topics');
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    final previewFinder = find.byType(NativeMapPreview);
    await pumpUntilFound(tester, previewFinder);

    expect(bodies, hasLength(1));
    expect(bodies.single.containsKey('tools'), isTrue);
    expect(jsonDecode(bodies.single['messages'].last['content'])['branch'], isNull);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canUndo(), isFalse);
    expect(core.debugSessionStats().undoLen, BigInt.zero);

    final preview = tester.widget<NativeMapPreview>(previewFinder).preview;
    final previewSnapshot = _snapshotPreview(preview);
    final covered = tester.getRect(find.byKey(const ValueKey('assistant-frame')));

    await tester.ensureVisible(find.text('Apply'));
    await _flushFrames(tester);
    await tester.tap(find.text('Apply'));
    await settle(tester);

    expect(previewFinder, findsNothing);
    expect(preview.topics, isEmpty);
    expect(preview.landing, isNull);
    expect(core.debugSessionStats().undoLen, BigInt.one);

    _verifyPreviewMatchesApplied(previewSnapshot, size, covered: covered);
    _verifyJourneyGeometry(size, covered: covered);

    final createdDoc = _rawDocument(size);
    await tester.enterText(draft, 'Add "Packing" under "Journey"');
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await pumpUntilFound(tester, previewFinder);

    expect(bodies, hasLength(2));
    expect(jsonDecode(bodies.last['messages'].last['content'])['branch'].single[2], 'Journey');
    expect(core.debugSessionStats().undoLen, BigInt.one);
    final followUpTopics = _previewTopicsByHeading(tester.widget<NativeMapPreview>(previewFinder).preview.topics);

    await tester.ensureVisible(find.text('Apply'));
    await _flushFrames(tester);
    await tester.tap(find.text('Apply'));
    await settle(tester);

    expect(previewFinder, findsNothing);
    expect(core.debugSessionStats().undoLen, BigInt.from(2));
    expect(followUpTopics, _mapTopicsByHeading(shownMap(size)));
    final withFollowUpDoc = _rawDocument(size);

    await tester.tap(find.byTooltip('Minimize assistant'));
    await settle(tester);
    await tester.tapAt(_rootTopic(size).screen.center);
    await _flushFrames(tester);

    await _history(tester);
    expect(core.canRedo(), isTrue);
    expect(core.debugSessionStats().undoLen, BigInt.one);
    expect(_rawDocument(size), createdDoc);

    final id = core.listEmbeds().single.id;
    await _history(tester);
    expect(core.listEmbeds(), isEmpty);
    expect(core.canUndo(), isFalse);
    expect(core.canRedo(), isTrue);
    expect(core.debugSessionStats().undoLen, BigInt.zero);

    await _history(tester, redo: true);
    expect(core.canRedo(), isTrue);
    expect(core.listEmbeds().single.id, id);
    expect(core.debugSessionStats().undoLen, BigInt.one);
    expect(_rawDocument(size), createdDoc);

    await _history(tester, redo: true);
    expect(core.canRedo(), isFalse);
    expect(core.debugSessionStats().undoLen, BigInt.from(2));
    expect(_rawDocument(size), withFollowUpDoc);

    await _history(tester);
    expect(core.canRedo(), isTrue);
    expect(core.debugSessionStats().undoLen, BigInt.one);
    expect(_rawDocument(size), createdDoc);
    _verifyJourneyGeometry(size, covered: covered);

    return await _verifyContractTail(
      tester,
      size,
      client: 'chatTool',
      store: store,
      journalDir: journalDir,
      path: path,
      covered: covered,
      undoSteps: 1,
      hadPreview: true,
    );
  } finally {
    await tester.runAsync(() => store.flush());
    await _unmountCanvas(tester);
    HttpOverrides.global = previous;
    await tester.runAsync(() => server.close(force: true));
    await tester.runAsync(() => dir.delete(recursive: true));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets(
      'seven-topic Journey parity across manual UI, Study Tools Lua, and chat tool call at ${width.toInt()} px',
      (tester) async {
        final size = Size(width, 900);
        addTearDown(tester.view.reset);

        final manual = await _runManualClient(tester, size);
        final study = await _runStudyToolsClient(tester, size);
        final chat = await _runChatToolClient(tester, size);

        expect((manual.undoSteps, study.undoSteps, chat.undoSteps), (14, 1, 1));
        expect((manual.hadPreview, study.hadPreview, chat.hadPreview), (false, true, true));

        expect(study.canonical, manual.canonical);
        expect(chat.canonical, manual.canonical);
        expect(study.cardRect.size, manual.cardRect.size);
        expect(chat.cardRect.size, manual.cardRect.size);
        expect(study.exported.canonical, manual.exported.canonical);
        expect(chat.exported.canonical, manual.exported.canonical);
        expect(study.exported.pageSize, manual.exported.pageSize);
        expect(chat.exported.pageSize, manual.exported.pageSize);
        expect(study.exported.embedRect, manual.exported.embedRect);
        expect(chat.exported.embedRect, manual.exported.embedRect);
        expect(study.exported.svgBytes, manual.exported.svgBytes);
        expect(chat.exported.svgBytes, manual.exported.svgBytes);
        expect(study.exported.pdfBytes, manual.exported.pdfBytes);
        expect(chat.exported.pdfBytes, manual.exported.pdfBytes);
        expect(study.exported.pngBytes, manual.exported.pngBytes);
        expect(chat.exported.pngBytes, manual.exported.pngBytes);
        expect(study.reopened, manual.reopened);
        expect(chat.reopened, manual.reopened);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );
  }
}
