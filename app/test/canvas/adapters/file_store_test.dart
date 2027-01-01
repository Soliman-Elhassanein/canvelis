import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/canvas_save_exception.dart';
import 'package:canvelis/canvas/adapters/file_store.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/ai/chat_skills.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/screens/canvas_toast.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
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
            : [tile.changedMesh!.outlinePoints.toList(), tile.changedMesh!.outlineCounts.toList()],
      },
  ];
}

void _drawStroke(int id, double y) {
  core.setTool(tool: core.Tool.draw);
  core.pointerDown(id: BigInt.from(id), x: 200, y: y, pressure: 0.5, tUs: BigInt.from(0));
  core.pointerMove(id: BigInt.from(id), x: 320, y: y + 10, pressure: 0.5, tUs: BigInt.from(10));
  core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(20));
}

double _inkSize() => _snapshot().fold<num>(
  0,
  (total, tile) =>
      total + ((tile as Map)['mesh'] == null ? 0 : (tile['mesh'] as List)[0].length as num),
).toDouble();

void _startStroke(int id, double x, double y) {
  core.setTool(tool: core.Tool.draw);
  core.pointerDown(id: BigInt.from(id), x: x, y: y, pressure: 0.5, tUs: BigInt.from(0));
  for (var index = 0; index < 5; index++) {
    core.pointerMove(
      id: BigInt.from(id),
      x: x + index * 2.0,
      y: y,
      pressure: 0.5,
      tUs: BigInt.from(index),
    );
  }
}

void _startErase(int id, List<List<double>> points) {
  core.setTool(tool: core.Tool.erasePart);
  core.pointerDown(
    id: BigInt.from(id),
    x: points[0][0],
    y: points[0][1],
    pressure: 0.5,
    tUs: BigInt.from(0),
  );
  for (var index = 1; index < points.length; index++) {
    core.pointerMove(
      id: BigInt.from(id),
      x: points[index][0],
      y: points[index][1],
      pressure: 0.5,
      tUs: BigInt.from(index),
    );
  }
}

String _journalJson({
  required String token,
  required String target,
  required String newPath,
  required String oldPath,
  required BigInt oldDev,
  required BigInt oldIno,
  required BigInt newDev,
  required BigInt newIno,
}) =>
    '{"token":${jsonEncode(token)},"target":${jsonEncode(target)},'
    '"new":${jsonEncode(newPath)},"old":${jsonEncode(oldPath)},'
    '"old_id":[$oldDev,$oldIno],"new_id":[$newDev,$newIno],"conflict":false}';

class _GatedFileStore extends FileStore {
  _GatedFileStore({super.journalDirectory, super.onSaveOutcome});

  final writes = <Uint8List>[];
  Completer<void>? gate;

  @override
  Future<void> save() async {
    await super.save();
    writes.add(await File(path!).readAsBytes());
    final pending = gate;
    if (pending != null) {
      gate = null;
      await pending.future;
    }
  }
}

Future<void> _drawStylusStroke(WidgetTester tester, {bool waitForAutosave = true}) async {
  final gesture = await tester.startGesture(
    const Offset(180, 400),
    kind: PointerDeviceKind.stylus,
  );
  for (var step = 1; step <= 5; step++) {
    await gesture.moveTo(Offset(180.0 + step * 20.0, 400.0));
    await tester.pump();
  }
  await gesture.up();
  await tester.pump();
  if (waitForAutosave) await tester.pump(const Duration(seconds: 2));
}

Future<void> _chmod(String path, String mode) async {
  final result = await Process.run('chmod', [mode, path]);
  expect(result.exitCode, 0);
}

Future<BigInt> _inode(String path) async => (await core.canvasFileOpen(path: path)).handle!.stamp.ino;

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

  testWidgets('direct launch uses the device skill library', (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      final store = SettingsStore(directory: root.path);
      await tester.runAsync(() async {
        await store.save(const DeviceSettings(aiService: AiService.other, aiAddress: 'http://localhost/v1', aiModel: 'local', chatSkills: {'One': 'First'}, canvasFolder: '/unrelated'));
        final path = await makeCanvasFile('${folder.path}/work.cnvl', 200);
        await openCanvasAtPath(path, journalDirectory: journal.path, settingsStore: store);
      });
      await tester.pump();
      final canvas = tester.widget<CanvasScreen>(find.byType(CanvasScreen));
      expect(canvas.settings?.aiService, AiService.other);
      expect(canvas.settings?.aiAddress, 'http://localhost/v1');
      expect(canvas.settings?.aiModel, 'local');
      expect(canvas.settings?.canvasFolder, isNull);
      final skills = ChatSkills(canvas.skills!);
      expect(skills.items, {'One': 'First'});
      await tester.runAsync(() async {
        expect(await skills.save('Two', 'Next'), SkillWrite.saved);
        await canvas.onSaveAi!(canvas.settings!.copyWith(aiModel: 'next'));
        final saved = await SettingsStore(directory: root.path).load();
        expect(saved.chatSkills, skills.items);
        expect(saved.aiModel, 'next');
        expect(saved.canvasFolder, '/unrelated');
      });
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  for (final status in [core.SaveStatus.modified, core.SaveStatus.gone]) {
    testWidgets('Save a copy when the open file is ${status.name} and its folder remains', (tester) async {
      final file = File('${folder.path}/work.cnvl');
      final outcomes = <core.SaveStatus>[];
      late FileStore session;
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      try {
        await tester.runAsync(() async {
          await makeCanvasFile(file.path, 200);
          session = await openCanvasAtPath(file.path, journalDirectory: journal.path, onSaveOutcome: outcomes.add);
        });
        await tester.pump();
        _drawStroke(2, 300);
        final ink = _snapshot();
        session.autosave!.edited();
        if (status == core.SaveStatus.modified) {
          file.writeAsStringSync('changed in place');
        } else {
          file.deleteSync();
        }
        await tester.runAsync(session.flush);
        await tester.pump();
        expect(outcomes.last, status);
        expect(find.text('Save a copy'), findsOneWidget);
        await tester.runAsync(() async {
          tester.widget<CanvasToast>(find.byType(CanvasToast)).onAction!();
          await session.flush();
        });
        await tester.pump();
        await tester.pump();
        expect(session.path, '${folder.path}/work (copy).cnvl');
        expect(session.hasUnsavedChanges, isFalse);
        if (status == core.SaveStatus.modified) {
          expect(file.readAsStringSync(), 'changed in place');
        } else {
          expect(file.existsSync(), isFalse);
        }
        await tester.runAsync(() => core.openDocument(bytes: File(session.path!).readAsBytesSync()));
        expect(_snapshot(), ink);
      } finally {
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
      }
    });
  }

  testWidgets('Save a copy preserves ink after replacement, write failure and name collision', (tester) async {
    final path = '${folder.path}/work.cnvl';
    final taken = File('${folder.path}/work (copy).cnvl')..writeAsStringSync('taken');
    final copy = '${folder.path}/work (copy) 2.cnvl';
    late FileStore session;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        await makeCanvasFile(path, 200);
        session = await openCanvasAtPath(path, journalDirectory: journal.path);
      });
      await tester.pump();
      final id = session.canvasId;
      _drawStroke(2, 300);
      final ink = _snapshot();
      session.autosave!.edited();
      File(path).renameSync('${elsewhere.path}/old.cnvl');
      File(path).writeAsStringSync('replacement');
      await tester.runAsync(session.flush);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final action = find.text('Save a copy');
      expect(action, findsOneWidget);
      for (final mode in ['500', '700']) {
        await tester.runAsync(() async {
          await _chmod(folder.path, mode);
          tester.widget<CanvasToast>(find.byType(CanvasToast)).onAction!();
          await session.flush();
        });
        await tester.pump();
        expect(File(path).readAsStringSync(), 'replacement');
        expect(taken.readAsStringSync(), 'taken');
        if (mode == '500') {
          expect(session.path, path);
          expect(session.canvasId, id);
          expect(session.hasUnsavedChanges, isTrue);
          expect(_snapshot(), ink);
          expect(action, findsOneWidget);
        }
      }
      await tester.pump();
      expect(session.path, copy);
      expect(session.canvasId, isNot(id));
      expect(session.hasUnsavedChanges, isFalse);
      expect(action, findsNothing);
      expect(tester.widget<CanvasScreen>(find.byType(CanvasScreen)).canvasPath, copy);
      await tester.runAsync(() async {
        expect(await core.openDocument(bytes: File(copy).readAsBytesSync()), session.canvasId);
      });
      expect(_snapshot(), ink);
      _drawStroke(3, 350);
      final continued = _snapshot();
      session.autosave!.edited();
      await tester.runAsync(() async {
        await session.flush();
        expect(await core.openDocument(bytes: File(copy).readAsBytesSync()), session.canvasId);
      });
      expect(session.hasUnsavedChanges, isFalse);
      expect(_snapshot(), continued);
      expect(File(path).readAsStringSync(), 'replacement');
    } finally {
      await tester.pumpWidget(const SizedBox.shrink());
      debugDefaultTargetPlatformOverride = null;
    }
  });

  test('Gone, Replaced, Modified and ReadOnly fail closed and retry saves once restored', () async {
    final targetPath = '${folder.path}/work.cnvl';
    await makeCanvasFile(targetPath, 200);
    final movedPath = '${elsewhere.path}/work-moved.cnvl';

    final outcomes = <core.SaveStatus>[];
    final failures = <Object>[];
    final session = FileStore(
      journalDirectory: journal.path,
      onSaveOutcome: outcomes.add,
      onSaveFailure: (error, _) => failures.add(error),
    );

    expect(await session.openPath(targetPath), CanvasOpenResult.opened);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 260);
    final editedSnapshot = _snapshot();
    session.autosave!.edited();

    await File(targetPath).rename(movedPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.gone);
    expect(failures, isNotEmpty);
    expect(session.hasUnsavedChanges, isTrue);
    expect(File(targetPath).existsSync(), isFalse);
    expect(folder.listSync(), isEmpty);

    await File(movedPath).rename(targetPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.saved);
    expect(session.hasUnsavedChanges, isFalse);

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

    await File(targetPath).delete();
    await File(movedPath).rename(targetPath);
    await session.flush();
    expect(outcomes.last, core.SaveStatus.saved);
    expect(session.hasUnsavedChanges, isFalse);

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

    _drawStroke(5, 380);
    session.autosave!.edited();
    final currentBytes = await File(targetPath).readAsBytes();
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

    final session = FileStore(journalDirectory: journal.path);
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
    final session = FileStore(journalDirectory: journal.path, onSaveOutcome: outcomes.add);
    await session.createAt(path, createParentDirectory: true);
    expect(File(path).parent.existsSync(), isFalse);
    session.autosave!.edited();
    await session.flush();
    expect(session.path, path);
    final firstIno = await _inode(path);
    expect(await core.openDocument(bytes: await File(path).readAsBytes()), session.canvasId);

    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(1, 200);
    final edited = _snapshot();
    session.autosave!.edited();
    await session.flush();
    expect(outcomes, [core.SaveStatus.saved, core.SaveStatus.saved]);
    final secondIno = await _inode(path);
    expect(secondIno, isNot(firstIno));
    session.autosave!.edited();
    await session.flush();
    expect(outcomes, hasLength(3));
    expect(outcomes.last, core.SaveStatus.saved);
    expect(await _inode(path), isNot(secondIno));
    expect(journal.listSync(), isEmpty);
    expect(await core.openDocument(bytes: await File(path).readAsBytes()), session.canvasId);
    expect(_snapshot(), edited);
  });

  testWidgets('missing folder keeps the warning and retry action', (tester) async {
    final path = '${folder.path}/work.cnvl';
    late FileStore session;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        await makeCanvasFile(path, 200);
        session = await openCanvasAtPath(path, journalDirectory: journal.path);
      });
      await tester.pump();
      folder.renameSync('${elsewhere.path}/moved');
      session.autosave!.edited();
      await tester.runAsync(session.flush);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(session.hasUnsavedChanges, isTrue);
      expect(find.text("Couldn't save your ink. We'll try again on your next edit."), findsOneWidget);
      expect(find.text('Try again'), findsOneWidget);
      final warning = find.byType(CanvasToast);
      expect(warning, findsOneWidget);
      expect(find.descendant(of: warning, matching: find.byIcon(Icons.close)), findsOneWidget);
      expect(tester.getTopLeft(warning).dx, lessThan(150));
      expect(tester.getTopLeft(warning).dy, lessThan(150));
      await tester.pump(const Duration(seconds: 15));
      expect(warning, findsOneWidget);
      Directory('${elsewhere.path}/moved').renameSync(folder.path);
      await tester.runAsync(session.flush);
      await tester.pump();
      await tester.pump();
      expect(session.hasUnsavedChanges, isFalse);
      expect(warning, findsNothing);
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
    final session = FileStore(
      journalDirectory: journal.path,
      onSaveOutcome: outcomes.add,
      onSaveFailure: (error, _) => failures.add(error),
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

  test('FileStore.rename runs 10 renames and keeps ink, id, and save target', () async {
    final startPath = '${folder.path}/notes.cnvl';
    final takenPath = '${folder.path}/taken.cnvl';
    await makeCanvasFile(startPath, 200);
    await makeCanvasFile(takenPath, 400);
    final originalBytes = await File(startPath).readAsBytes();
    final originalId = originalBytes.sublist(6, 22);
    final takenBytes = await File(takenPath).readAsBytes();

    final session = FileStore(journalDirectory: journal.path);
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

    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(9, 320);
    session.autosave!.edited();
    await session.flush();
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

    final session = FileStore(journalDirectory: journal.path);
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

  test('a stroke still in progress is not captured half-drawn', () async {
    final path = await makeCanvasFile('${folder.path}/work.cnvl', 400);
    final session = FileStore(journalDirectory: journal.path);
    expect(await session.openPath(path), CanvasOpenResult.opened);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    final settled = _snapshot();
    final beforeIno = await _inode(path);

    _startStroke(2, 600, 300);
    session.autosave!.edited();
    await session.flush();
    expect(session.hasUnsavedChanges, isFalse);
    expect(await _inode(path), isNot(beforeIno));

    final reopened = FileStore(journalDirectory: journal.path);
    expect(await reopened.openPath(path), CanvasOpenResult.opened);
    expect(_snapshot(), settled);

    _drawStroke(3, 520);
    final withCompleted = _snapshot();
    expect(withCompleted, isNot(equals(settled)));
    reopened.autosave!.edited();
    await reopened.flush();
    expect(reopened.hasUnsavedChanges, isFalse);

    final verify = FileStore(journalDirectory: journal.path);
    expect(await verify.openPath(path), CanvasOpenResult.opened);
    expect(_snapshot(), withCompleted);
  });

  test('a save through FileStore during a held erase restores the committed ink', () async {
    final path = await makeCanvasFile('${folder.path}/work.cnvl', 400);
    final session = FileStore(journalDirectory: journal.path);
    expect(await session.openPath(path), CanvasOpenResult.opened);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    final settled = _snapshot();
    final beforeIno = await _inode(path);

    _startErase(2, [[250, 380], [250, 420], [290, 420]]);
    expect(_snapshot(), isNot(equals(settled)));
    session.autosave!.edited();
    await session.flush();
    expect(session.hasUnsavedChanges, isFalse);
    expect(await _inode(path), isNot(beforeIno));
    core.cancelStroke();
    expect(_snapshot(), settled);

    final reopened = FileStore(journalDirectory: journal.path);
    expect(await reopened.openPath(path), CanvasOpenResult.opened);
    expect(_snapshot(), settled);
  });

  test('openPath recovers interrupted saves and reopens a complete canvas', () async {
    final targetPath = await makeCanvasFile('${folder.path}/work.cnvl', 200);
    final openedOld = await core.canvasFileOpen(path: targetPath);
    final canonicalTarget = openedOld.handle!.path;
    final oldStamp = openedOld.handle!.stamp;
    final canonicalDir = File(canonicalTarget).parent.path;
    final id = await core.openDocument(bytes: openedOld.bytes);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    final olderState = _snapshot();

    _drawStroke(2, 500);
    final newerState = _snapshot();
    final newerBytes = await core.saveDocument(canvasId: id);
    expect(newerState, isNot(equals(olderState)));

    final newPath1 = '$canonicalDir/.work.cnvl.canvelis-partial1.new';
    final oldPath1 = '$canonicalDir/.work.cnvl.canvelis-partial1.old';
    await File(newPath1).writeAsBytes(newerBytes.sublist(0, newerBytes.length - 20), flush: true);
    final newStamp1 = (await core.canvasFileOpen(path: newPath1)).handle!.stamp;
    await File('${journal.path}/partial1.json').writeAsString(
      _journalJson(
        token: 'partial1',
        target: canonicalTarget,
        newPath: newPath1,
        oldPath: oldPath1,
        oldDev: oldStamp.dev,
        oldIno: oldStamp.ino,
        newDev: newStamp1.dev,
        newIno: newStamp1.ino,
      ),
      flush: true,
    );
    expect(await FileStore(journalDirectory: journal.path).openPath(targetPath), CanvasOpenResult.opened);
    expect(_snapshot(), olderState);
    expect(File(newPath1).existsSync(), isFalse);
    expect(journal.listSync(), isEmpty);
    expect(folder.listSync().length, 1);

    final newPath2 = '$canonicalDir/.work.cnvl.canvelis-complete2.new';
    final oldPath2 = '$canonicalDir/.work.cnvl.canvelis-complete2.old';
    await File(newPath2).writeAsBytes(newerBytes, flush: true);
    final newStamp2 = (await core.canvasFileOpen(path: newPath2)).handle!.stamp;
    await File('${journal.path}/complete2.json').writeAsString(
      _journalJson(
        token: 'complete2',
        target: canonicalTarget,
        newPath: newPath2,
        oldPath: oldPath2,
        oldDev: oldStamp.dev,
        oldIno: oldStamp.ino,
        newDev: newStamp2.dev,
        newIno: newStamp2.ino,
      ),
      flush: true,
    );
    expect(await FileStore(journalDirectory: journal.path).openPath(targetPath), CanvasOpenResult.opened);
    expect(_snapshot(), olderState);
    expect(File(newPath2).existsSync(), isFalse);
    expect(journal.listSync(), isEmpty);
    expect(folder.listSync().length, 1);

    final newPath3 = '$canonicalDir/.work.cnvl.canvelis-midswap3.new';
    final oldPath3 = '$canonicalDir/.work.cnvl.canvelis-midswap3.old';
    await File(newPath3).writeAsBytes(newerBytes, flush: true);
    final newStamp3 = (await core.canvasFileOpen(path: newPath3)).handle!.stamp;
    await File(canonicalTarget).rename(oldPath3);
    await File('${journal.path}/midswap3.json').writeAsString(
      _journalJson(
        token: 'midswap3',
        target: canonicalTarget,
        newPath: newPath3,
        oldPath: oldPath3,
        oldDev: oldStamp.dev,
        oldIno: oldStamp.ino,
        newDev: newStamp3.dev,
        newIno: newStamp3.ino,
      ),
      flush: true,
    );
    final recovered = FileStore(journalDirectory: journal.path);
    expect(await recovered.openPath(targetPath), CanvasOpenResult.opened);
    expect(recovered.canvasId, id);
    expect(recovered.path, canonicalTarget);
    expect(await core.saveDocument(canvasId: recovered.canvasId!), newerBytes);
    expect(_snapshot(), newerState);
    expect(File(newPath3).existsSync(), isFalse);
    expect(File(oldPath3).existsSync(), isFalse);
    expect(journal.listSync(), isEmpty);
    expect(folder.listSync().length, 1);
  });

  test('a truncated open keeps the active document and its save handle', () async {
    final active = await makeCanvasFile('${folder.path}/active.cnvl', 200);
    final other = await makeCanvasFile('${folder.path}/other.cnvl', 500);
    final bytes = await File(other).readAsBytes();
    final partial = bytes.sublist(0, bytes.length - 1);
    await File(other).writeAsBytes(partial, flush: true);
    final store = FileStore(journalDirectory: journal.path);
    expect(await store.openPath(active), CanvasOpenResult.opened);
    final id = store.canvasId!;
    final saved = await core.saveDocument(canvasId: id);
    final autosave = store.autosave!;
    expect(await store.openPath(other), CanvasOpenResult.unreadable);
    expect(store.canvasId, id);
    expect(store.autosave, same(autosave));
    expect(await core.saveDocument(canvasId: id), saved);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 350);
    final edited = await core.saveDocument(canvasId: id);
    expect(edited, isNot(equals(saved)));
    autosave.edited();
    await store.flush();
    expect(store.hasUnsavedChanges, isFalse);
    expect(await File(active).readAsBytes(), edited);
    expect(await File(other).readAsBytes(), partial);
  });

  test('a failed write to a read-only folder preserves the previously saved canvas', () async {
    final targetPath = await makeCanvasFile('${folder.path}/work.cnvl', 200);
    final savedBytes = await File(targetPath).readAsBytes();
    final outcomes = <core.SaveStatus>[];
    final failures = <Object>[];
    final session = FileStore(
      journalDirectory: journal.path,
      onSaveOutcome: outcomes.add,
      onSaveFailure: (error, _) => failures.add(error),
    );
    expect(await session.openPath(targetPath), CanvasOpenResult.opened);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 360);
    final editedSnapshot = _snapshot();
    session.autosave!.edited();

    await _chmod(folder.path, '500');
    try {
      await session.flush();
    } finally {
      await _chmod(folder.path, '700');
    }

    expect(failures, isNotEmpty);
    expect(outcomes.last, core.SaveStatus.failed);
    expect(session.hasUnsavedChanges, isTrue);
    expect(await File(targetPath).readAsBytes(), savedBytes);
    expect(folder.listSync().map((entity) => entity.path), [targetPath]);
    expect(journal.listSync(), isEmpty);

    await session.flush();
    expect(outcomes.last, core.SaveStatus.saved);
    expect(session.hasUnsavedChanges, isFalse);
    expect(await FileStore(journalDirectory: journal.path).openPath(targetPath), CanvasOpenResult.opened);
    expect(_snapshot(), editedSnapshot);
  });

  test('unreadable corrupt and future-version files are reported and kept byte for byte', () async {
    final corruptPath = '${folder.path}/corrupt.cnvl';
    final garbage = Uint8List.fromList(List.generate(500, (index) => index % 251));
    await File(corruptPath).writeAsBytes(garbage, flush: true);
    final corruptSession = FileStore(journalDirectory: journal.path);
    expect(await corruptSession.openPath(corruptPath), CanvasOpenResult.unreadable);
    expect(corruptSession.autosave, isNull);
    expect(corruptSession.path, isNull);
    expect(await File(corruptPath).readAsBytes(), garbage);

    final futurePath = '${folder.path}/future.cnvl';
    final futureBytes = Uint8List.fromList(List.generate(500, (index) => index % 251));
    futureBytes.setAll(0, 'CNVL'.codeUnits);
    futureBytes.setAll(4, [99, 0]);
    await File(futurePath).writeAsBytes(futureBytes, flush: true);
    expect(await FileStore.inspect(futureBytes), core.FileClass.newerVersion);
    final futureSession = FileStore(journalDirectory: journal.path);
    expect(await futureSession.openPath(futurePath), CanvasOpenResult.unreadable);
    expect(futureSession.autosave, isNull);
    expect(futureSession.path, isNull);
    expect(await File(futurePath).readAsBytes(), futureBytes);
  });

  test('a canvas may choose when a save starts, but not when the app closes', () async {
    final path = await makeCanvasFile('${folder.path}/work.cnvl', 200);
    final initialBytes = await File(path).readAsBytes();
    final outcomes = <core.SaveStatus>[];
    final session = FileStore(journalDirectory: journal.path, onSaveOutcome: outcomes.add);
    expect(await session.openPath(path), CanvasOpenResult.opened);
    var asked = 0;
    session.autosave!.saveLater = () => asked++;

    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 320);
    session.autosave!.edited();
    await Future<void>.delayed(Autosave.delay + const Duration(milliseconds: 200));
    expect((asked, outcomes.length, session.hasUnsavedChanges), (1, 0, true));
    expect(await File(path).readAsBytes(), initialBytes);

    await session.autosave!.saveNow();
    await session.autosave!.saveNow();
    expect(outcomes, [core.SaveStatus.saved]);
    expect(session.hasUnsavedChanges, isFalse);

    _drawStroke(3, 440);
    final finalSnap = _snapshot();
    session.autosave!.edited();
    await session.flush();
    expect((asked, outcomes.length, session.hasUnsavedChanges), (1, 2, false));
    expect(await FileStore(journalDirectory: journal.path).openPath(path), CanvasOpenResult.opened);
    expect(_snapshot(), finalSnap);
  });

  test('edits made while a save runs reach the next successful save', () async {
    final path = await makeCanvasFile('${folder.path}/work.cnvl', 200);
    final outcomes = <core.SaveStatus>[];
    final session = _GatedFileStore(journalDirectory: journal.path, onSaveOutcome: outcomes.add);
    expect(await session.openPath(path), CanvasOpenResult.opened);
    final firstWriteGate = Completer<void>();
    session.gate = firstWriteGate;

    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    _drawStroke(2, 340);
    session.autosave!.edited();
    while (session.writes.isEmpty) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
    }
    _drawStroke(3, 480);
    session.autosave!.edited();
    firstWriteGate.complete();
    await session.flush();

    expect(session.writes.length, 2);
    expect(outcomes, [core.SaveStatus.saved, core.SaveStatus.saved]);
    expect(session.hasUnsavedChanges, isFalse);

    await core.openDocument(bytes: session.writes[0]);
    final firstSave = _inkSize();
    expect(await FileStore(journalDirectory: journal.path).openPath(path), CanvasOpenResult.opened);
    expect(_inkSize(), greaterThan(firstSave));
  });

  test('an inaccessible save directory is a read failure', () async {
    final targetPath = await makeCanvasFile('${folder.path}/work.cnvl', 200);
    final originalBytes = await File(targetPath).readAsBytes();
    final session = FileStore(journalDirectory: journal.path);

    await _chmod(folder.path, '000');
    late CanvasOpenResult result;
    try {
      result = await session.openPath(targetPath);
    } finally {
      await _chmod(folder.path, '700');
    }

    expect(result, CanvasOpenResult.unreadable);
    expect(session.autosave, isNull);
    expect(session.path, isNull);
    expect(await File(targetPath).readAsBytes(), originalBytes);
    expect(await FileStore(journalDirectory: journal.path).openPath(targetPath), CanvasOpenResult.opened);
  });

  testWidgets('a rejected future-version file is never overwritten by the fallback session', (tester) async {
    final futurePath = '${folder.path}/future.cnvl';
    final futureBytes = Uint8List.fromList(List.generate(500, (index) => index % 251));
    futureBytes.setAll(0, 'CNVL'.codeUnits);
    futureBytes.setAll(4, [99, 0]);
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        await File(futurePath).writeAsBytes(futureBytes, flush: true);
        await openCanvasAtPath(futurePath, journalDirectory: journal.path);
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave, isNull);
      expect(find.textContaining("Couldn't open your saved ink"), findsOneWidget);
      await _drawStylusStroke(tester);
      await tester.runAsync(() async {
        expect(await File(futurePath).readAsBytes(), futureBytes);
      });
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  testWidgets('the app stays usable when the saved file cannot be read', (tester) async {
    final deniedPath = '${folder.path}/denied.cnvl';
    final garbage = Uint8List.fromList(List.generate(500, (index) => index % 251));
    late FileStore session;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        await File(deniedPath).writeAsBytes(garbage, flush: true);
        await _chmod(deniedPath, '000');
        try {
          session = await openCanvasAtPath(deniedPath, journalDirectory: journal.path);
        } finally {
          await _chmod(deniedPath, '600');
        }
      });
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(session.autosave, isNull);
      expect(tester.widget<CanvasScreen>(find.byType(CanvasScreen)).autosave, isNull);
      expect(find.textContaining("Couldn't open your saved ink"), findsOneWidget);
      await _drawStylusStroke(tester);
      expect(_inkSize(), greaterThan(0));
      await tester.runAsync(() async {
        expect(await File(deniedPath).readAsBytes(), garbage);
      });
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  for (final width in [375.0, 768.0, 1280.0]) {
    testWidgets('save errors fit and can be retried at ${width.toInt()} px', (tester) async {
      final path = '${folder.path}/work.cnvl';
      late Uint8List initialBytes;
      late FileStore session;
      debugDefaultTargetPlatformOverride = TargetPlatform.linux;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 812);
      try {
        await tester.runAsync(() async {
          await makeCanvasFile(path, 200);
          initialBytes = await File(path).readAsBytes();
          session = await openCanvasAtPath(path, journalDirectory: journal.path);
          await _chmod(folder.path, '500');
        });
        await tester.pump();
        await _drawStylusStroke(tester, waitForAutosave: false);
        await tester.runAsync(session.flush);
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        expect(tester.takeException(), isNull);
        expect(session.hasUnsavedChanges, isTrue);
        expect(File(path).readAsBytesSync(), initialBytes);
        final retry = find.text('Try again');
        expect(retry, findsOneWidget);
        expect(tester.getRect(retry).right, lessThanOrEqualTo(width));
        await tester.runAsync(() async {
          await _chmod(folder.path, '700');
          await tester.tap(retry);
          for (var attempt = 0;
              attempt < 800 && (session.hasUnsavedChanges || listEquals(File(path).readAsBytesSync(), initialBytes));
              attempt++) {
            await Future<void>.delayed(const Duration(milliseconds: 25));
          }
          expect(await File(path).readAsBytes(), isNot(equals(initialBytes)));
          expect(session.hasUnsavedChanges, isFalse);
        });
      } finally {
        await tester.runAsync(() => _chmod(folder.path, '700'));
        await tester.pumpWidget(const SizedBox.shrink());
        debugDefaultTargetPlatformOverride = null;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
      }
    });
  }

  testWidgets('queued edits persist at the quit boundary', (tester) async {
    final path = '${folder.path}/work.cnvl';
    late FileStore session;
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.runAsync(() async {
        core.loadScene(seed: BigInt.zero, strokes: 0);
        await File(path).writeAsBytes(
          await core.saveDocument(canvasId: LocalStore.newCanvasId()),
          flush: true,
        );
        session = await openCanvasAtPath(path, journalDirectory: journal.path);
      });
      await tester.pump();
      final gesture = await tester.startGesture(
        const Offset(300, 400),
        kind: PointerDeviceKind.stylus,
      );
      await gesture.moveTo(const Offset(340, 400));

      await tester.runAsync(() async {
        await tester.binding.handleRequestAppExit();
        expect(session.hasUnsavedChanges, isFalse);
        final reopened = FileStore(journalDirectory: journal.path);
        expect(await reopened.openPath(path), CanvasOpenResult.opened);
        expect(_inkSize(), greaterThan(0));
      });
      await gesture.up();
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });
}
