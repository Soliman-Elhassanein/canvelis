import 'dart:async';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/library_paths.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

class _SteppedPreviews extends PreviewCache {
  final reads = <String>[];
  int batches = 0;
  int completed = 0;

  @override
  Future<T> runBatch<T>(Future<T> Function() action) {
    batches++;
    return super.runBatch(action).whenComplete(() { completed++; });
  }
  Completer<PreviewResult>? _current;

  @override
  Future<PreviewResult> getPreview(String canvasPath, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    String? title,
  }) {
    reads.add(canvasPath);
    return (_current = Completer<PreviewResult>()).future;
  }

  void finish([PreviewStatus status = PreviewStatus.blank]) =>
      _current!.complete(PreviewResult(status: status));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late List<int> canvas;
  late Directory root;
  late _SteppedPreviews previews;

  setUpAll(() async {
    await RustLib.init();
    core.loadScene(seed: BigInt.zero, strokes: 0);
    canvas = await core.saveDocument(canvasId: LocalStore.newCanvasId());
  });

  setUp(() {
    root = Directory.systemTemp.createTempSync('canvelis-desk-previews-');
    addTearDown(() => root.deleteSync(recursive: true));
    previews = _SteppedPreviews();
  });

  void addCanvases(String folder, int count) {
    Directory(folder).createSync(recursive: true);
    for (var i = 0; i < count; i++) {
      File(LibraryPaths.context.join(folder, 'Canvas ${'$i'.padLeft(4, '0')}.cnvl'))
        ..writeAsBytesSync(canvas)
        ..setLastModifiedSync(DateTime.utc(2026).add(Duration(minutes: i)));
    }
  }

  Future<void> pumpDesk(WidgetTester tester, {int refreshToken = 0, Size size = const Size(1440, 900)}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: ThemeData(extensions: [BrandTokens.light]),
      home: CanvasesScreen(
        rootPath: root.path,
        settings: DeviceSettings(canvasFolder: root.path),
        previewCache: previews,
        refreshToken: refreshToken,
        onOpenCanvas: (_, {origin}) async {},
        onNewCanvas: (_) async {},
        onOpenFile: () async {},
        onSettingsChanged: (updated) async => updated,
        onPickFolder: () async => null,
        onRootMissing: () {},
      ),
    ));
  }

  Future<void> untilRead(WidgetTester tester, int count) =>
      pumpUntil(tester, () => previews.reads.length >= count, waitingFor: 'preview read $count');

  Set<String> onScreen(WidgetTester tester, String prefix) {
    final desk = tester.getRect(find.byKey(const ValueKey('desk')));
    final cards = find.byWidgetPredicate((widget) =>
        widget.key is ValueKey<String> && (widget.key! as ValueKey<String>).value.startsWith(prefix));
    return {
      for (final card in cards.evaluate())
        if (tester.getRect(find.byWidget(card.widget)).overlaps(desk))
          (card.widget.key! as ValueKey<String>).value.substring(prefix.length),
    };
  }

  Future<int> wastedReadsUntilLoaded(WidgetTester tester, Set<String> wanted, {required int from}) async {
    for (var step = 0; step < 60 && !previews.reads.skip(from).toSet().containsAll(wanted); step++) {
      previews.finish();
      await tester.pump();
    }
    final reads = previews.reads.sublist(from);
    expect(reads, containsAll(wanted), reason: 'visible previews after ${reads.length} reads');
    return reads.where((path) => !wanted.contains(path)).length;
  }

  ScrollPosition deskScroll(WidgetTester tester) => tester.state<ScrollableState>(find.descendant(
      of: find.byKey(const ValueKey('desk')), matching: find.byType(Scrollable)).first).position;

  Future<void> scrollToEnd(WidgetTester tester) async {
    deskScroll(tester).jumpTo(deskScroll(tester).maxScrollExtent);
    await tester.pump();
  }

  testWidgets('1000 canvases load what is on screen first after a jump to the end and a refresh', (tester) async {
    addCanvases(root.path, 1000);
    await pumpDesk(tester);
    await untilRead(tester, 1);
    expect(onScreen(tester, 'desk-sheet-'), contains(previews.reads.single));

    await scrollToEnd(tester);
    final end = onScreen(tester, 'desk-sheet-');
    expect(end, hasLength(greaterThan(4)));
    expect(await wastedReadsUntilLoaded(tester, end, from: 1), lessThanOrEqualTo(1));

    final beforeRefresh = previews.reads.length;
    await pumpDesk(tester, refreshToken: 1);
    await untilRead(tester, beforeRefresh + 1);
    previews.finish(PreviewStatus.corrupt);
    await tester.pump();
    await tester.pump();
    expect(find.text('Corrupt'), findsOneWidget);
    expect(await wastedReadsUntilLoaded(tester, end, from: beforeRefresh), lessThanOrEqualTo(1));
  });

  testWidgets('changing sort and view mid-load follows the new order', (tester) async {
    addCanvases(root.path, 60);
    await pumpDesk(tester);
    await untilRead(tester, 1);
    await tester.tap(find.text('Last edited'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Name A–Z').last);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('List view'));
    await tester.pumpAndSettle();
    final named = onScreen(tester, 'desk-sheet-');
    expect(named, contains(endsWith('Canvas 0000.cnvl')));
    expect(await wastedReadsUntilLoaded(tester, named, from: 1), lessThanOrEqualTo(1));
  });

  testWidgets('constant scrolling still advances the rest and every canvas is read once', (tester) async {
    addCanvases(root.path, 120);
    await pumpDesk(tester);
    await untilRead(tester, 1);
    await scrollToEnd(tester);
    final position = deskScroll(tester);
    var offscreen = 0;
    for (var i = 0; i < 27; i++) {
      position.jumpTo(position.maxScrollExtent - i * 100);
      await tester.pump();
      final visible = onScreen(tester, 'desk-sheet-');
      previews.finish();
      await tester.pump();
      if (!visible.contains(previews.reads.last)) offscreen++;
    }
    expect(offscreen, greaterThanOrEqualTo(3));
    while (previews.reads.length < 120) {
      previews.finish();
      await tester.pump();
    }
    previews.finish();
    await tester.pump();
    expect(previews.batches, 1);
    expect(previews.completed, 1);
    expect(previews.reads, hasLength(120));
    expect(previews.reads.toSet(), hasLength(120));
  });

  testWidgets('opening a folder mid-load drops the old queue and its late result', (tester) async {
    final inner = LibraryPaths.context.join(root.path, 'Inner');
    addCanvases(root.path, 60);
    addCanvases(inner, 60);
    await pumpDesk(tester, size: const Size(375, 740));
    await untilRead(tester, 1);
    final late = previews._current!;
    await tester.tap(find.text('Inner'));
    await untilRead(tester, 2);
    late.complete(const PreviewResult(status: PreviewStatus.corrupt));
    await tester.pump();
    expect(find.text('Corrupt'), findsNothing);
    await scrollToEnd(tester);
    final end = onScreen(tester, 'desk-sheet-');
    expect(await wastedReadsUntilLoaded(tester, end, from: 2), lessThanOrEqualTo(1));
    expect(previews.reads.skip(1), everyElement(startsWith(inner)));
  });

  testWidgets('Trash loads what is on screen first', (tester) async {
    final trash = TrashStore();
    addCanvases(root.path, 60);
    final paths = await tester.runAsync(() async {
      for (final file in root.listSync().whereType<File>()) {
        await trash.moveToTrash(root.path, file.path);
      }
      return {for (final item in await trash.list(root.path)) item.id: item.payloadPath};
    });
    await pumpDesk(tester);
    await pumpUntilFound(tester, find.text('No canvases here yet'));
    expect(previews.reads, isEmpty);
    await tester.tap(find.byTooltip('Trash'));
    await untilRead(tester, 1);
    await scrollToEnd(tester);
    final end = {for (final id in onScreen(tester, 'trashed-')) paths![id]!};
    expect(end, isNotEmpty);
    expect(await wastedReadsUntilLoaded(tester, end, from: 1), lessThanOrEqualTo(1));
  });
}
