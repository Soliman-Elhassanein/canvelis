import 'dart:io';

import 'package:canvelis/canvas_session.dart';
import 'package:canvelis/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

List<Object?> _snapshot() {
  core.invalidateTiles();
  final frame = core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
  return [
    for (final tile in frame.tiles)
      {
        'id': tile.id.toInt(),
        'transform': [tile.transform.scale, tile.transform.translateX, tile.transform.translateY],
        'bounds': tile.bounds.toList(),
        'mesh': tile.changedMesh == null
            ? null
            : [tile.changedMesh!.vertices.toList(), tile.changedMesh!.indices.toList()],
      },
  ];
}

void _drawStroke(int id, double y) {
  core.setTool(tool: core.Tool.draw);
  core.pointerDown(id: BigInt.from(id), x: 200, y: y, pressure: 0.5, tUs: BigInt.from(0));
  core.pointerMove(id: BigInt.from(id), x: 320, y: y + 10, pressure: 0.5, tUs: BigInt.from(10));
  core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(20));
}

Future<void> _chmod(String path, String mode) async {
  final result = await Process.run('chmod', [mode, path]);
  expect(result.exitCode, 0);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;
  late Directory elsewhere;
  late Directory journal;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-session-');
    folder = Directory('${root.path}/folder')..createSync();
    elsewhere = Directory('${root.path}/elsewhere')..createSync();
    journal = Directory('${root.path}/journal')..createSync();
    addTearDown(() async {
      await _chmod(folder.path, '700');
      await root.delete(recursive: true);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  Future<String> makeCanvasFile(String path, double strokeY) async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(1, strokeY);
    final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
    await File(path).writeAsBytes(bytes, flush: true);
    return path;
  }

  test('Gone, Replaced, Modified and ReadOnly fail closed and retry saves once restored', () async {
    final targetPath = '${folder.path}/work.cnvl';
    await makeCanvasFile(targetPath, 200);
    final movedPath = '${elsewhere.path}/work-moved.cnvl';

    final outcomes = <core.SaveStatus>[];
    final failures = <Object>[];
    final session = CanvasSession(
      journalDirectory: journal.path,
      onSaveOutcome: outcomes.add,
      onSaveFailure: failures.add,
    );

    expect(await session.openPath(targetPath), CanvasOpenResult.opened);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 260);
    final editedSnapshot = _snapshot();
    session.autosave!.edited();

    // Gone (moved away).
    await File(targetPath).rename(movedPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.gone);
    expect(failures, isNotEmpty);
    expect(session.hasUnsavedChanges, isTrue);
    expect(File(targetPath).existsSync(), isFalse);
    expect(folder.listSync(), isEmpty);

    // Move exact same file back -> Try again (flush) succeeds.
    await File(movedPath).rename(targetPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.saved);
    expect(session.hasUnsavedChanges, isFalse);

    // Replaced by a different file.
    _drawStroke(3, 300);
    final withStroke3 = _snapshot();
    session.autosave!.edited();
    await File(targetPath).rename(movedPath);
    final foreignPath = '${elsewhere.path}/foreign.cnvl';
    await makeCanvasFile(foreignPath, 500);
    final foreignBytes = await File(foreignPath).readAsBytes();
    await File(foreignPath).rename(targetPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.replaced);
    expect(session.hasUnsavedChanges, isTrue);
    expect(await File(targetPath).readAsBytes(), foreignBytes);

    // Restore original and flush.
    await File(targetPath).delete();
    await File(movedPath).rename(targetPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.saved);
    expect(session.hasUnsavedChanges, isFalse);

    // ReadOnly file in writable folder.
    _drawStroke(4, 340);
    final withStroke4 = _snapshot();
    session.autosave!.edited();
    await _chmod(targetPath, '444');
    final roBytes = await File(targetPath).readAsBytes();
    await session.flush();
    expect(outcomes.last, core.SaveStatus.readOnly);
    expect(session.hasUnsavedChanges, isTrue);
    expect(await File(targetPath).readAsBytes(), roBytes);

    await _chmod(targetPath, '600');
    await session.flush();
    expect(outcomes.last, core.SaveStatus.saved);

    // Modified in place by another program.
    _drawStroke(5, 380);
    session.autosave!.edited();
    final currentBytes = await File(targetPath).readAsBytes();
    // Same inode, modified content & size.
    await File(targetPath).writeAsBytes(Uint8List.fromList([...currentBytes, 0, 1]), flush: true);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.modified);
    expect(session.hasUnsavedChanges, isTrue);
    await File(targetPath).writeAsBytes(currentBytes, flush: true);

    expect(await core.openDocument(bytes: await File(targetPath).readAsBytes()), isNotNull);
    expect(_snapshot(), withStroke4);
    expect(withStroke3, isNot(equals(editedSnapshot)));
  });

  test('switching between two canvases 20 times with 5 strokes each preserves all ink and views', () async {
    final pathA = await makeCanvasFile('${folder.path}/a.cnvl', 100);
    final pathB = await makeCanvasFile('${folder.path}/b.cnvl', 400);

    final session = CanvasSession(journalDirectory: journal.path);
    var nextId = 10;
    late List<Object?> lastSnapshotA;
    late List<Object?> lastSnapshotB;

    for (var round = 0; round < 20; round++) {
      expect(await session.openPath(pathA), CanvasOpenResult.opened);
      core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
      if (round > 0) expect(_snapshot(), lastSnapshotA);
      for (var s = 0; s < 5; s++) {
        _drawStroke(++nextId, 120.0 + round * 3 + s);
        session.autosave!.edited();
      }
      core.pan(dx: 12.5, dy: -7.25);
      core.zoomAt(x: 500, y: 400, factor: 1.05);
      session.autosave!.edited();
      lastSnapshotA = _snapshot();

      expect(await session.openPath(pathB), CanvasOpenResult.opened);
      core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
      if (round > 0) expect(_snapshot(), lastSnapshotB);
      for (var s = 0; s < 5; s++) {
        _drawStroke(++nextId, 420.0 + round * 3 + s);
        session.autosave!.edited();
      }
      core.pan(dx: -8.0, dy: 15.0);
      core.zoomAt(x: 400, y: 300, factor: 0.96);
      session.autosave!.edited();
      lastSnapshotB = _snapshot();
    }

    expect(await session.openPath(pathA), CanvasOpenResult.opened);
    expect(_snapshot(), lastSnapshotA);
    expect(await session.openPath(pathB), CanvasOpenResult.opened);
    expect(_snapshot(), lastSnapshotB);
  });

  test('first save creates missing parents on request and later saves refresh the handle', () async {
    final path = '${folder.path}/missing/nested/work.cnvl';
    final outcomes = <core.SaveStatus>[];
    final session = CanvasSession(journalDirectory: journal.path, onSaveOutcome: outcomes.add);
    await session.createAt(path, createParentDirectory: true);
    expect(File(path).parent.existsSync(), isFalse);
    session.autosave!.edited();
    await session.flush();
    expect(session.handle, isNotNull);
    final first = session.handle!;
    expect(first.path, path);
    expect(await core.openDocument(bytes: await File(path).readAsBytes()), session.canvasId);

    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(1, 200);
    final edited = _snapshot();
    session.autosave!.edited();
    await session.flush();
    expect(outcomes, [core.SaveStatus.saved, core.SaveStatus.saved]);
    expect(session.handle!.stamp.ino, isNot(first.stamp.ino));
    expect(journal.listSync(), isEmpty);
    expect(await core.openDocument(bytes: await File(path).readAsBytes()), session.canvasId);
    expect(_snapshot(), edited);
  });

  testWidgets('failed journal save keeps the warning and retry action', (tester) async {
    final path = '${folder.path}/work.cnvl';
    late CanvasSession session;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        await makeCanvasFile(path, 200);
        session = await openCanvasAtPath(path, journalDirectory: journal.path);
      });
      await tester.pump();
      File(path).renameSync('${elsewhere.path}/moved.cnvl');
      session.autosave!.edited();
      await tester.runAsync(session.flush);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(session.hasUnsavedChanges, isTrue);
      expect(find.text("Couldn't save your ink. We'll try again on your next edit."), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('createAt never overwrites an existing file', () async {
    final targetPath = '${folder.path}/existing.cnvl';
    final originalBytes = Uint8List.fromList([1, 2, 3, 4, 5]);
    await File(targetPath).writeAsBytes(originalBytes, flush: true);

    final outcomes = <core.SaveStatus>[];
    final failures = <Object>[];
    final session = CanvasSession(
      journalDirectory: journal.path,
      onSaveOutcome: outcomes.add,
      onSaveFailure: failures.add,
    );
    await session.createAt(targetPath);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(1, 200);
    session.autosave!.edited();
    await session.flush();

    expect(failures, isNotEmpty);
    expect(outcomes.last, core.SaveStatus.replaced);
    expect(await File(targetPath).readAsBytes(), originalBytes);
  });

  test('launchCanvasPath extracts optional single file path argument', () {
    expect(launchCanvasPath(const []), isNull);
    expect(launchCanvasPath(const ['']), isNull);
    expect(launchCanvasPath(const ['/tmp/demo.cnvl']), '/tmp/demo.cnvl');
  });

  testWidgets('openCanvasAtPath reports missing files separately from corrupt files', (tester) async {
    final missingPath = '${folder.path}/does-not-exist.cnvl';
    final corruptPath = '${folder.path}/corrupt.cnvl';
    final corruptBytes = Uint8List.fromList([0, 1, 2, 3, 4, 5]);
    File(corruptPath).writeAsBytesSync(corruptBytes, flush: true);

    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      for (final size in const [Size(375, 740), Size(820, 1180), Size(1440, 900)]) {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = size;
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
        });

        await tester.runAsync(() async {
          await openCanvasAtPath(missingPath, journalDirectory: journal.path);
        });
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull, reason: 'size=$size');
        expect(tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave, isNull);
        expect(
          find.text("Couldn't find that canvas file. New edits won't be saved in this session."),
          findsOneWidget,
        );
        expect(find.textContaining('kept for recovery'), findsNothing);
        expect(File(missingPath).existsSync(), isFalse);
        await tester.pumpWidget(const SizedBox.shrink());
      }

      await tester.runAsync(() async {
        await openCanvasAtPath(corruptPath, journalDirectory: journal.path);
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave, isNull);
      expect(
        find.text("Couldn't open your saved ink. The file was kept for recovery. "
            "New edits won't be saved in this session."),
        findsOneWidget,
      );
      expect(File(corruptPath).readAsBytesSync(), corruptBytes);
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('home, newCanvas, and zoomReadout work synchronously', () {
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(1, 200);
    core.pan(dx: 120, dy: -80);
    core.zoomAt(x: 500, y: 400, factor: 2.5);
    expect(core.zoomReadout(), '2.5×');
    core.home();
    expect(core.zoomReadout(), '1×');
    expect(_snapshot(), isNotEmpty);
    core.newCanvas();
    expect(_snapshot(), isEmpty);
  });

  test('CanvasSession.rename runs 10 renames and keeps ink, id, and save target', () async {
    final startPath = '${folder.path}/notes.cnvl';
    final takenPath = '${folder.path}/taken.cnvl';
    await makeCanvasFile(startPath, 200);
    await makeCanvasFile(takenPath, 400);
    final originalBytes = await File(startPath).readAsBytes();
    final originalId = originalBytes.sublist(6, 22);
    final takenBytes = await File(takenPath).readAsBytes();

    final session = CanvasSession(journalDirectory: journal.path);
    expect(await session.openPath(startPath), CanvasOpenResult.opened);
    final initialSnap = _snapshot();

    for (final bad in ['', '   ', '.', '..', '.hidden.cnvl', 'a/b.cnvl']) {
      final res = await session.rename(bad);
      expect(res.status, core.RenameStatus.invalid);
    }
    final takenRes = await session.rename('taken.cnvl');
    expect(takenRes.status, core.RenameStatus.taken);
    expect(await File(takenPath).readAsBytes(), takenBytes);

    final capRes = await session.rename('Notes.cnvl');
    expect(capRes.status, core.RenameStatus.ok);
    final renamed1 = '${folder.path}/Notes.cnvl';
    expect(File(startPath).existsSync(), isFalse);
    expect((await File(renamed1).readAsBytes()).sublist(6, 22), originalId);

    final secondRes = await session.rename('lecture.cnvl');
    expect(secondRes.status, core.RenameStatus.ok);
    final renamed2 = '${folder.path}/lecture.cnvl';
    expect(File(renamed1).existsSync(), isFalse);

    final thirdRes = await session.rename('lecture_final.cnvl');
    expect(thirdRes.status, core.RenameStatus.ok);
    final finalPath = '${folder.path}/lecture_final.cnvl';
    expect(File(renamed2).existsSync(), isFalse);
    expect(session.path, finalPath);

    // Draw after renaming and flush -> writes to the renamed file, never old paths.
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(9, 320);
    session.autosave!.edited();
    await session.flush();
    expect(session.lastOutcome, core.SaveStatus.saved);
    expect(session.hasUnsavedChanges, isFalse);
    expect(File(startPath).existsSync(), isFalse);
    expect(File(renamed1).existsSync(), isFalse);
    expect(File(renamed2).existsSync(), isFalse);

    final savedBytes = await File(finalPath).readAsBytes();
    expect(savedBytes.sublist(6, 22), originalId);
    expect(await core.openDocument(bytes: savedBytes), originalId);
    expect(_snapshot(), isNot(equals(initialSnap)));
  });

  test('openPath and createAt refuse to discard unsaved ink when flush fails', () async {
    final pathA = await makeCanvasFile('${folder.path}/a.cnvl', 100);
    final pathB = await makeCanvasFile('${folder.path}/b.cnvl', 300);
    final pathC = '${folder.path}/c.cnvl';

    final session = CanvasSession(journalDirectory: journal.path);
    expect(await session.openPath(pathA), CanvasOpenResult.opened);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 220);
    final snapWithUnsavedInk = _snapshot();
    session.autosave!.edited();

    await _chmod(pathA, '444');
    await expectLater(session.openPath(pathB), throwsA(isA<CanvasSaveException>()));
    expect(session.path, pathA);
    expect(session.hasUnsavedChanges, isTrue);
    expect(_snapshot(), snapWithUnsavedInk);

    await expectLater(session.createAt(pathC), throwsA(isA<CanvasSaveException>()));
    expect(session.path, pathA);
    expect(session.hasUnsavedChanges, isTrue);
    expect(File(pathC).existsSync(), isFalse);
    expect(_snapshot(), snapWithUnsavedInk);

    await _chmod(pathA, '600');
    await session.flush();
    expect(session.hasUnsavedChanges, isFalse);
  });
}
