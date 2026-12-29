import 'dart:io';

import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/canvas_file.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/pump.dart';

double _percentile(List<int> values, double fraction) {
  final sorted = List<int>.from(values)..sort();
  return sorted[((sorted.length - 1) * fraction).round()].toDouble();
}

double _inkSize([Size viewport = const Size(1000, 800)]) {
  core.invalidateTiles();
  final frame = core.frame(
    width: viewport.width,
    height: viewport.height,
    frameIntervalUs: BigInt.from(16_667),
  );
  return frame.tiles.fold<num>(
    0,
    (sum, tile) => sum + (tile.changedMesh == null ? 0 : tile.changedMesh!.outlinePoints.length),
  ).toDouble();
}

Map<String, List<int>> _snapshotFiles(Directory dir) {
  final out = <String, List<int>>{};
  if (!dir.existsSync()) return out;
  for (final entity in dir.listSync(recursive: true, followLinks: false)) {
    if (entity is File) {
      final rel = entity.path.substring(dir.path.length + 1);
      out[rel] = entity.readAsBytesSync();
    }
  }
  return out;
}

Future<void> _chmod(String path, String mode) async {
  final result = await Process.run('chmod', [mode, path]);
  expect(result.exitCode, 0);
}

Future<Size> _drawStrokes(WidgetTester tester, int count, {double startY = 0}) async {
  final canvas = tester.getRect(find.byWidgetPredicate(
    (widget) => widget is CustomPaint && widget.painter is CanvasPainter,
  ));
  final area = Rect.fromLTRB(canvas.left + 80, canvas.top + 160, canvas.right - 40, canvas.bottom - 40);
  final startX = (area.center.dx - 100).clamp(area.left + 10, area.right - 210);
  final baseY = (area.center.dy - 60 + startY).clamp(area.top + 10, area.bottom - 140);
  for (var i = 0; i < count; i++) {
    final y = baseY + i * 24.0;
    final gesture = await tester.startGesture(Offset(startX, y), kind: PointerDeviceKind.stylus);
    await gesture.moveTo(Offset(startX + 200, y + 6));
    await tester.pump();
    await gesture.up();
    await tester.pump();
  }
  return canvas.size;
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory dataDir;
  late Directory outsideDir;
  late Directory otherDir;
  late Directory journalDir;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-inplace-');
    dataDir = Directory('${root.path}/data')..createSync();
    outsideDir = Directory('${root.path}/outside')..createSync();
    otherDir = Directory('${root.path}/other')..createSync();
    journalDir = Directory('${dataDir.path}/journal')..createSync();
    addTearDown(() async {
      await _chmod(outsideDir.path, '700');
      await root.delete(recursive: true);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  Future<String> createSampleCanvas(String path, {int strokes = 1}) async {
    core.loadScene(seed: BigInt.from(7), strokes: strokes);
    final id = LocalStore.newCanvasId();
    final bytes = await core.saveDocument(canvasId: id);
    await File(path).writeAsBytes(bytes, flush: true);
    return path;
  }

  final TestVariant<Object?> platform;
  if (kDebugMode) {
    platform = const TargetPlatformVariant({TargetPlatform.linux});
  } else {
    platform = const DefaultTestVariant();
  }
  testWidgets('opening an outside file saves 5 strokes in place without touching data folder', (tester) async {
    final dataCanvas = '${dataDir.path}/canvas.cnvl';
    await createSampleCanvas(dataCanvas, strokes: 2);
    final dataBefore = _snapshotFiles(dataDir);

    final outsidePath = '${outsideDir.path}/sketch.cnvl';
    await createSampleCanvas(outsidePath, strokes: 1);
    final originalBytes = await File(outsidePath).readAsBytes();
    final originalId = originalBytes.sublist(6, 22);

    await core.openDocument(bytes: originalBytes);
    final initialInk = _inkSize();

    final session = await openCanvasAtPath(outsidePath, journalDirectory: journalDir.path);
    await tester.pump();
    final viewport = await _drawStrokes(tester, 5);
    await Future<void>.delayed(const Duration(milliseconds: 1400));
    await session.flush();
    await tester.pump();

    expect(session.hasUnsavedChanges, isFalse);

    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();

    final afterBytes = await File(outsidePath).readAsBytes();
    expect(afterBytes.sublist(6, 22), originalId);
    expect(await core.openDocument(bytes: afterBytes), originalId);
    expect(_inkSize(viewport), greaterThan(initialInk));

    expect(_snapshotFiles(outsideDir).keys, ['sketch.cnvl']);
    expect(_snapshotFiles(dataDir), dataBefore);
  }, variant: platform);

  for (final scenario in ['move', 'rename', 'delete', 'readOnly', 'replace']) {
    testWidgets('lost or changed file ($scenario) protects the original and offers recovery', (tester) async {
      final dataCanvas = '${dataDir.path}/canvas.cnvl';
      await createSampleCanvas(dataCanvas, strokes: 1);
      final dataBefore = _snapshotFiles(dataDir);

      final targetPath = '${outsideDir.path}/note.cnvl';
      await createSampleCanvas(targetPath, strokes: 1);
      final savedBytes = await File(targetPath).readAsBytes();

      final outcomes = <core.SaveStatus>[];
      final session = await openCanvasAtPath(
        targetPath,
        journalDirectory: journalDir.path,
        onSaveOutcome: outcomes.add,
      );
      await tester.pump();

      late String movedOrRenamedPath;
      late List<int> expectedUnchangedBytes;
      switch (scenario) {
        case 'move':
          movedOrRenamedPath = '${otherDir.path}/moved.cnvl';
          await File(targetPath).rename(movedOrRenamedPath);
          expectedUnchangedBytes = savedBytes;
        case 'rename':
          movedOrRenamedPath = '${outsideDir.path}/renamed.cnvl';
          await File(targetPath).rename(movedOrRenamedPath);
          expectedUnchangedBytes = savedBytes;
        case 'delete':
          await File(targetPath).delete();
        case 'readOnly':
          await _chmod(targetPath, '444');
          expectedUnchangedBytes = savedBytes;
        case 'replace':
          await File(targetPath).delete();
          final foreignPath = '${otherDir.path}/foreign.cnvl';
          await createSampleCanvas(foreignPath, strokes: 3);
          expectedUnchangedBytes = await File(foreignPath).readAsBytes();
          await File(foreignPath).rename(targetPath);
      }

      await _drawStrokes(tester, 1, startY: 40);
      await Future<void>.delayed(const Duration(milliseconds: 1400));
      await session.flush();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      final retry = scenario == 'readOnly';
      final message = switch (scenario) {
        'readOnly' => "Couldn't save your ink. We'll try again on your next edit.",
        'replace' => 'This canvas changed elsewhere.',
        _ => 'This canvas was moved or deleted.',
      };
      expect(find.text(message), findsOneWidget);
      final action = find.text(retry ? 'Try again' : 'Save a copy');
      expect(action, findsOneWidget);
      if (retry) {
        final attempts = outcomes.length;
        await tester.tap(action);
        await pumpUntil(tester, () => outcomes.length > attempts && session.hasUnsavedChanges);
      } else {
        await session.flush();
        await tester.pump();
      }

      final expectedOutcome = switch (scenario) {
        'move' || 'rename' || 'delete' => core.SaveStatus.gone,
        'readOnly' => core.SaveStatus.readOnly,
        'replace' => core.SaveStatus.replaced,
        _ => throw StateError(scenario),
      };
      expect(outcomes.where((o) => o == expectedOutcome).length, greaterThanOrEqualTo(2));
      expect(session.hasUnsavedChanges, isTrue);
      expect(_snapshotFiles(dataDir), dataBefore);

      if (!retry) {
        await tester.tap(action);
        await pumpUntil(tester, () => outcomes.last == core.SaveStatus.saved);
        expect(session.hasUnsavedChanges, isFalse);
        expect(session.path, isNot(targetPath));
        expect(File(session.path!).existsSync(), isTrue);
      }

      if (scenario == 'move' || scenario == 'rename' || scenario == 'delete') {
        expect(File(targetPath).existsSync(), isFalse);
      }
      if (scenario == 'move' || scenario == 'rename') {
        expect(await File(movedOrRenamedPath).readAsBytes(), expectedUnchangedBytes);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pump();
        final reopened = await openCanvasAtPath(movedOrRenamedPath, journalDirectory: journalDir.path);
        expect(reopened.autosave, isNotNull);
        expect(await File(movedOrRenamedPath).readAsBytes(), savedBytes);
      } else if (scenario == 'readOnly' || scenario == 'replace') {
        expect(await File(targetPath).readAsBytes(), expectedUnchangedBytes);
        if (scenario == 'readOnly') await _chmod(targetPath, '600');
      }

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pump();
    }, variant: platform);
  }

  testWidgets('1,000-stroke open p95 <= 300 ms and save overhead p95 <= 2 ms', (_) async {
    final targetPath = '${outsideDir.path}/thousand.cnvl';
    final baselinePath = '${outsideDir.path}/baseline.cnvl';
    await createSampleCanvas(targetPath, strokes: 1000);
    await File(targetPath).copy(baselinePath);

    final warm = await core.loadCanvasPath(path: targetPath);
    expect(warm.status, core.OpenStatus.ok);
    final id = warm.canvasId;

    final openTimesUs = <int>[];
    late CanvasHandle handle;
    for (var i = 0; i < 20; i++) {
      final sw = Stopwatch()..start();
      final opened = await core.loadCanvasPath(path: targetPath);
      core.invalidateTiles();
      core.frame(width: 1280, height: 720, frameIntervalUs: BigInt.from(8_333));
      sw.stop();
      expect(opened.status, core.OpenStatus.ok);
      expect(opened.canvasId, id);
      openTimesUs.add(sw.elapsedMicroseconds);
      handle = opened.handle!;
    }
    final openP50Ms = _percentile(openTimesUs, 0.50) / 1000.0;
    final openP95Ms = _percentile(openTimesUs, 0.95) / 1000.0;
    debugPrint('open_in_place 1000-stroke open (20 runs): p50=${openP50Ms.toStringAsFixed(2)} ms, '
      'p95=${openP95Ms.toStringAsFixed(2)} ms');
    expect(openP95Ms, lessThanOrEqualTo(300.0));

    Future<int> save({required bool inPlace}) async {
      final sw = Stopwatch()..start();
      final target = inPlace
          ? core.saveTarget(handle: handle, journalDir: journalDir.path)
          : core.pathTarget(path: baselinePath);
      final result = await core.saveCanvas(target: target, canvasId: id);
      sw.stop();
      expect(result.status, core.SaveStatus.saved, reason: result.message);
      if (inPlace) handle = result.handle!;
      return sw.elapsedMicroseconds;
    }

    await save(inPlace: false);
    await save(inPlace: true);
    core.loadScene(seed: BigInt.from(8), strokes: 1000);
    final expected = await core.saveDocument(canvasId: id);
    final baselineUs = <int>[];
    final safeUs = <int>[];
    for (var i = 0; i < 20; i++) {
      if (i.isEven) {
        baselineUs.add(await save(inPlace: false));
        safeUs.add(await save(inPlace: true));
      } else {
        safeUs.add(await save(inPlace: true));
        baselineUs.add(await save(inPlace: false));
      }
    }
    for (final path in [baselinePath, targetPath]) {
      expect(listEquals(await File(path).readAsBytes(), expected), isTrue, reason: path);
      final reopened = await core.loadCanvasPath(path: path);
      expect(reopened.status, core.OpenStatus.ok);
      expect(reopened.canvasId, id);
    }

    final baseP50Ms = _percentile(baselineUs, 0.50) / 1000.0;
    final baseP95Ms = _percentile(baselineUs, 0.95) / 1000.0;
    final safeP50Ms = _percentile(safeUs, 0.50) / 1000.0;
    final safeP95Ms = _percentile(safeUs, 0.95) / 1000.0;
    final overheadP95Ms = safeP95Ms - baseP95Ms;
    debugPrint('open_in_place 1000-stroke save (20 runs): pathTarget p50/p95='
      '${baseP50Ms.toStringAsFixed(2)}/${baseP95Ms.toStringAsFixed(2)} ms, '
      'saveTarget p50/p95=${safeP50Ms.toStringAsFixed(2)}/${safeP95Ms.toStringAsFixed(2)} ms, '
      'p95 overhead=${overheadP95Ms.toStringAsFixed(2)} ms');
    expect(overheadP95Ms, lessThanOrEqualTo(2.0));
  });
}
