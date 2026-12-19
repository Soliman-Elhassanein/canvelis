import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';

/// The visible ink, overlap order and view of a frame, for exact comparisons.
List<Object?> snapshot() {
  core.invalidateTiles();
  final frame = core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
  return [for (final tile in frame.tiles) {
    'id': tile.id.toInt(),
    'transform': [tile.transform.scale, tile.transform.translateX, tile.transform.translateY],
    'bounds': tile.bounds.toList(),
    'mesh': tile.changedMesh == null ? null
      : [tile.changedMesh!.vertices.toList(), tile.changedMesh!.indices.toList()],
    'styles': tile.changedStyles?.map((run) =>
      [run.color, run.isHighlighter, run.indexStart, run.indexCount]).toList(),
  }];
}

double inkSize() => snapshot().fold<num>(0, (total, tile) =>
  total + ((tile as Map)['mesh'] == null ? 0 : (tile['mesh'] as List)[0].length as num)).toDouble();

class Session {
  int pointer = 0;

  void stroke(List<List<double>> points, {double? pressure, core.Tool? tool}) {
    core.setTool(tool: tool ?? core.Tool.draw);
    final id = ++pointer;
    core.pointerDown(id: BigInt.from(id), x: points[0][0], y: points[0][1],
      pressure: pressure, tUs: BigInt.from(0));
    for (var index = 1; index < points.length; index++) {
      core.pointerMove(id: BigInt.from(id), x: points[index][0], y: points[index][1],
        pressure: pressure, tUs: BigInt.from(index));
    }
    core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(points.length));
  }

  /// Begins a stroke and leaves it unfinished, as a pen still on the glass.
  void start(List<double> point) {
    core.setTool(tool: core.Tool.draw);
    final id = ++pointer;
    core.pointerDown(id: BigInt.from(id), x: point[0], y: point[1],
      pressure: 0.5, tUs: BigInt.from(0));
    for (var index = 0; index < 5; index++) {
      core.pointerMove(id: BigInt.from(id), x: point[0] + index * 2.0, y: point[1],
        pressure: 0.5, tUs: BigInt.from(index));
    }
  }
  /// Begins an erase over the stroke and leaves the gesture held, as a pen still
  /// sweeping the eraser across the glass.
  void startErase(List<List<double>> points) {
    core.setTool(tool: core.Tool.erasePart);
    final id = ++pointer;
    core.pointerDown(id: BigInt.from(id), x: points[0][0], y: points[0][1],
      pressure: 0.5, tUs: BigInt.from(0));
    for (var index = 1; index < points.length; index++) {
      core.pointerMove(id: BigInt.from(id), x: points[index][0], y: points[index][1],
        pressure: 0.5, tUs: BigInt.from(index));
    }
  }
}

/// A store whose writes wait for the test, to edit while a save is running.
class ControlledStore extends LocalStore {
  ControlledStore(String directory) : super(directory: directory);

  final writes = <Uint8List>[];
  Completer<void>? gate;

  @override
  Future<void> save() async {
    await super.save();
    writes.add((await read())!);
    final pending = gate;
    if (pending != null) {
      gate = null;
      await pending.future;
    }
  }
}

Future<void> chmod(String path, String mode) async {
  final result = await Process.run('chmod', [mode, path]);
  expect(result.exitCode, 0);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Session pen;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvas-store-');
    addTearDown(() async {
      await chmod(root.path, '700');
      await root.delete(recursive: true);
    });
    pen = Session();
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  test('a new canvas starts blank when no file exists', () async {
    final store = LocalStore(directory: root.path);
    expect(await store.read(), isNull);
    expect(snapshot(), isEmpty);
  });

  test('a saved canvas reopens with the same ink, order and view after mixed edits', () async {
    final store = LocalStore(directory: root.path);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    // Thirty mixed actions: crossing strokes, erases, undo and redo at several depths.
    for (var index = 0; index < 24; index++) {
      final y = 200.0 + (index % 4) * 100;
      pen.stroke([[200.0 + index * 20, y], [400.0 + index * 20, y + 80], [600.0 + index * 20, y]],
        pressure: 0.3 + (index % 5) * 0.15);
    }
    pen.stroke([[400.0, 150.0], [400.0, 650.0]], tool: core.Tool.erasePart);
    pen.stroke([[300.0, 200.0], [320.0, 200.0]], tool: core.Tool.eraseStroke);
    core.undo();
    core.undo();
    core.redo();
    core.pan(dx: -120.5, dy: 77.25);
    core.zoomAt(x: 500.0, y: 400.0, factor: 1.5);
    pen.stroke([[600.0, 300.0], [640.0, 340.0]]);
    core.zoomAt(x: 500.0, y: 400.0, factor: 1e50);
    pen.stroke([[500.0, 400.0], [520.0, 400.0]]);
    final before = snapshot();

    final id = LocalStore.newCanvasId();
    await store.write(await core.saveDocument(canvasId: id));
    final saved = await store.read();
    expect(await File('${store.path}.tmp').exists(), isFalse);
    expect(await core.openDocument(bytes: saved!), id);
    expect(snapshot(), before);
  });

  test('pen colors, sizes and highlights survive erase, undo, redo and reopening', () async {
    final store = LocalStore(directory: root.path);
    addTearDown(() {
      core.setPenStyle(color: 0xFF202020, widthPx: 3);
      core.setHighlighterStyle(color: 0xFFF5C518, widthPx: 20);
    });
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    core.setPenStyle(color: 0xFFD93025, widthPx: 8);
    pen.stroke([[200.0, 300.0], [700.0, 300.0]], pressure: 1);
    core.setHighlighterStyle(color: 0xFF38BDF8, widthPx: 28);
    pen.stroke([[200.0, 320.0], [700.0, 320.0]], pressure: 0.1, tool: core.Tool.highlight);
    core.setPenStyle(color: 0xFF188038, widthPx: 1.5);
    pen.stroke([[200.0, 500.0], [700.0, 500.0]]);
    pen.stroke([[450.0, 200.0], [450.0, 600.0]], tool: core.Tool.erasePart);
    List<Object?> runs() => [for (final tile in snapshot()) ...?((tile as Map)['styles'] as List?)]
      .map((run) => (run as List).sublist(0, 2)).toList();
    final cut = [[0xFFD93025, false], [0xFF38BDF8, true], [0xFF188038, false]];
    expect(runs(), cut, reason: 'each cut piece keeps its style; pieces of one stroke share a run');
    final before = snapshot();
    core.undo();
    expect(runs(), [[0xFFD93025, false], [0xFF38BDF8, true], [0xFF188038, false]]);
    core.redo();
    expect(snapshot(), before);

    final id = LocalStore.newCanvasId();
    await store.write(await core.saveDocument(canvasId: id));
    core.loadScene(seed: BigInt.zero, strokes: 0);
    expect(await core.openDocument(bytes: (await store.read())!), id);
    expect(snapshot(), before);
  });

  test('a stroke still in progress is not captured half-drawn', () async {
    final store = LocalStore(directory: root.path);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    pen.stroke([[300.0, 400.0], [500.0, 400.0]]);
    final settled = snapshot();
    pen.start([600.0, 300.0]);
    await store.write(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
    await core.openDocument(bytes: (await store.read())!);
    expect(snapshot(), settled);
  });

  test('each interruption state leaves a complete canvas to reopen', () async {
    final store = LocalStore(directory: root.path);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    pen.stroke([[300.0, 400.0], [500.0, 400.0]]);
    final id = LocalStore.newCanvasId();
    final older = await core.saveDocument(canvasId: id);
    await store.write(older);
    await core.openDocument(bytes: older);
    final olderState = snapshot();
    pen.stroke([[300.0, 500.0], [500.0, 500.0]]);
    final newer = await core.saveDocument(canvasId: id);
    await core.openDocument(bytes: newer);
    final newerState = snapshot();
    expect(newerState, isNot(equals(olderState)));

    // Interrupted mid-write: a partial temporary exists, the canvas file keeps the older state.
    await File('${store.path}.tmp').writeAsBytes(newer.sublist(0, newer.length - 20));
    await core.openDocument(bytes: (await store.read())!);
    expect(snapshot(), olderState);

    // Interrupted after a complete temporary write but before the rename.
    await File('${store.path}.tmp').writeAsBytes(newer, flush: true);
    await core.openDocument(bytes: (await store.read())!);
    expect(snapshot(), olderState);

    // After the atomic rename, the newer complete state is there.
    await File('${store.path}.tmp').rename(store.path!);
    await core.openDocument(bytes: (await store.read())!);
    expect(snapshot(), newerState);
  });

  test('a failed write preserves the previously saved canvas', () async {
    final store = LocalStore(directory: root.path);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    pen.stroke([[300.0, 400.0], [500.0, 400.0]]);
    final id = LocalStore.newCanvasId();
    await store.write(await core.saveDocument(canvasId: id));
    pen.stroke([[300.0, 500.0], [500.0, 500.0]]);
    final saved = await File(store.path!).readAsBytes();

    await chmod(root.path, '500');
    Object? failure;
    final autosave = Autosave(LocalStore(directory: root.path, canvasId: id),
      onFailure: (error) => failure = error);
    autosave.edited();
    await autosave.flush();
    await chmod(root.path, '700');
    expect(failure, isNotNull, reason: 'the write fails without write permission');
    expect(await File(store.path!).readAsBytes(), saved,
      reason: 'the previous saved canvas is untouched');
    expect(await File('${store.path}.tmp').exists(), isFalse);
  });

  test('an unreadable canvas is reported and kept byte for byte', () async {
    final store = LocalStore(directory: root.path);
    final garbage = Uint8List.fromList(List.generate(500, (index) => index % 251));
    await File(store.path!).writeAsBytes(garbage, flush: true);
    await expectLater(core.openDocument(bytes: (await store.read())!), throwsA(isA<Object>()));
    expect(await File(store.path!).readAsBytes(), garbage);

    final futureFormat = Uint8List.fromList(List.generate(500, (index) => index % 251));
    futureFormat.setAll(0, 'CNVL'.codeUnits);
    futureFormat.setAll(4, [2, 0]);
    await File(store.path!).writeAsBytes(futureFormat, flush: true);
    await expectLater(core.openDocument(bytes: (await store.read())!), throwsA(isA<Object>()));
    expect(await File(store.path!).readAsBytes(), futureFormat);
  });

  test('edits made while a save runs reach the next successful save', () async {
    final store = ControlledStore(root.path);
    final firstWriteGate = Completer<void>();
    store.gate = firstWriteGate;
    final autosave = Autosave(store..canvasId = LocalStore.newCanvasId());
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    pen.stroke([[300.0, 400.0], [400.0, 400.0]]);
    autosave.edited();
    while (store.writes.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    // The first save is now waiting inside its write: an edit lands while it runs.
    pen.stroke([[300.0, 500.0], [400.0, 500.0]]);
    autosave.edited();
    firstWriteGate.complete();
    await autosave.flush();
    expect(store.writes.length, 2, reason: 'the edit during the save triggers a second save');
    await core.openDocument(bytes: store.writes[0]);
    final firstSave = inkSize();
    await core.openDocument(bytes: (await store.read())!);
    expect(inkSize(), greaterThan(firstSave),
      reason: 'the stroke drawn during the first save is in the reopened canvas');
  });

  test('an inaccessible save directory is a read failure', () async {
    final store = LocalStore(directory: root.path);
    await File(store.path!).writeAsBytes([42]);
    await chmod(root.path, '000');
    try {
      await expectLater(store.read(), throwsA(isA<PathAccessException>()));
    } finally {
      await chmod(root.path, '700');
    }
  });

  test('the canvas id stays stable across saves', () async {
    final store = LocalStore(directory: root.path);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    pen.stroke([[300.0, 400.0], [500.0, 400.0]]);
    final id = LocalStore.newCanvasId();
    await store.write(await core.saveDocument(canvasId: id));
    final first = await File(store.path!).readAsBytes();
    await core.openDocument(bytes: (await store.read())!);
    pen.stroke([[300.0, 600.0], [500.0, 600.0]]);
    await store.write(await core.saveDocument(canvasId: id));
    final second = await File(store.path!).readAsBytes();
    expect(second.sublist(6, 22), first.sublist(6, 22));
    expect(await core.openDocument(bytes: second), id);
  });

  test('a save through the app API during a held erase restores the committed ink', () async {
    final store = LocalStore(directory: root.path);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    pen.stroke([[300.0, 400.0], [500.0, 400.0]]);
    final settled = snapshot();
    pen.startErase([[400.0, 380.0], [400.0, 420.0], [440.0, 420.0]]);
    await store.write(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
    core.cancelStroke();
    expect(snapshot(), settled, reason: 'the cancel restores the ink');
    await core.openDocument(bytes: (await store.read())!);
    expect(snapshot(), settled, reason: 'the file saved mid-erase reopens with the committed ink');
  });

  /// Pumps the app the way the app itself does, with the Linux platform the app runs on.
  Future<void> pumpApp(WidgetTester tester, Autosave? autosave) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    await tester.pumpWidget(SpikeApp(autosave: autosave));
  }

  Future<void> drawStroke(WidgetTester tester, {bool waitForAutosave = true}) async {
    final gesture = await tester.startGesture(const Offset(300, 400),
      kind: PointerDeviceKind.stylus);
    for (var step = 1; step <= 5; step++) {
      await gesture.moveTo(Offset(300.0 + step * 20.0, 400.0));
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
    if (waitForAutosave) await tester.pump(const Duration(seconds: 2));
  }

  testWidgets('a rejected saved file is never overwritten by the fallback session', (tester) async {
    final store = LocalStore(directory: root.path);
    final futureFormat = Uint8List.fromList(List.generate(500, (index) => index % 251));
    futureFormat.setAll(0, 'CNVL'.codeUnits);
    futureFormat.setAll(4, [2, 0]);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        await File(store.path!).writeAsBytes(futureFormat, flush: true);
        await openLocalCanvas(store);
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave, isNull);
      expect(find.textContaining("Couldn't open your saved ink"), findsOneWidget);
      await drawStroke(tester);
      await tester.runAsync(() async {
        expect(await File(store.path!).readAsBytes(), futureFormat,
          reason: 'drawing in the fallback session leaves the original bytes unchanged');
      });
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('the app stays usable when the saved file cannot be read', (tester) async {
    final store = LocalStore(directory: root.path);
    final garbage = Uint8List.fromList(List.generate(500, (index) => index % 251));
    late CanvasStartup startup;
    await tester.runAsync(() async {
      await File(store.path!).writeAsBytes(garbage, flush: true);
      await chmod(store.path!, '000');
      startup = await CanvasStartup.open(store);
      await chmod(store.path!, '600');
    });
    expect(startup.autosave, isNull, reason: 'an unreadable file is not handed to the autosave');
    try {
      await pumpApp(tester, startup.autosave);
      await drawStroke(tester);
      expect(inkSize(), greaterThan(0), reason: 'the fallback session takes ink');
      await tester.runAsync(() async {
        expect(await File(store.path!).readAsBytes(), garbage,
          reason: 'the unreadable file is kept byte for byte');
      });
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  for (final width in [375.0, 768.0, 1280.0]) {
    testWidgets('save errors fit and can be retried at ${width.toInt()} px', (tester) async {
      final store = LocalStore(directory: root.path);
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 812);
      try {
        await tester.runAsync(() async {
          await openLocalCanvas(store);
          await chmod(root.path, '500');
        });
        await tester.pump();
        await drawStroke(tester, waitForAutosave: false);
        final autosave = tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave!;
        await tester.runAsync(autosave.flush);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        final retry = find.text('Try again');
        expect(retry, findsOneWidget);
        expect(tester.getRect(retry).right, lessThanOrEqualTo(width));
        await tester.runAsync(() async {
          await chmod(root.path, '700');
          await tester.tap(retry);
          for (var attempt = 0; attempt < 40 && await store.read() == null; attempt++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(await store.read(), isNotNull);
        });
        await tester.pumpWidget(const SizedBox.shrink());
      } finally {
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    });
  }

  testWidgets('queued edits persist at the quit boundary', (tester) async {
    final store = LocalStore(directory: root.path);
    Object? failure;
    final autosave = Autosave(store, onFailure: (error) => failure = error);
    try {
      await pumpApp(tester, autosave);
      // Pointer events sit in the queue with no frame to consume them.
      final gesture = await tester.startGesture(const Offset(300, 400),
        kind: PointerDeviceKind.stylus);
      await gesture.moveTo(const Offset(340, 400));

      late Uint8List? saved;
      await tester.runAsync(() async {
        await tester.binding.handleRequestAppExit();
        saved = await store.read();
        expect(await core.openDocument(bytes: saved!), isNotNull);
        expect(inkSize(), greaterThan(0), reason: 'the reopened canvas holds the stroke');
      });

      expect(failure, isNull);
      expect(saved, isNotNull, reason: 'the queued stroke is saved before the app closes');
      await gesture.up();
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
