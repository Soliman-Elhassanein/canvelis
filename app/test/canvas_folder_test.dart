import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/local_store.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _chmod(String path, String mode) async {
  final res = await Process.run('chmod', [mode, path]);
  expect(res.exitCode, 0);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory canvasRoot;
  late Directory outside;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-folder-');
    canvasRoot = Directory('${root.path}/Canvases')..createSync();
    outside = Directory('${root.path}/Outside')..createSync();
    addTearDown(() async {
      for (final entity in canvasRoot.listSync(recursive: true, followLinks: false)) {
        if (entity is File) await _chmod(entity.path, '600');
      }
      await root.delete(recursive: true);
    });
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  Future<Uint8List> validBytes() async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
    core.pointerDown(id: BigInt.one, x: 100, y: 100, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 200, y: 100, tUs: BigInt.from(100));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(200));
    return core.saveDocument(canvasId: LocalStore.newCanvasId());
  }

  test('lists folders first, classifies corrupt/locked/newer without modifying bytes', () async {
    Directory('${canvasRoot.path}/Zeta').createSync();
    Directory('${canvasRoot.path}/alpha').createSync();
    Directory('${canvasRoot.path}/.hidden_dir').createSync();
    File('${canvasRoot.path}/.note.cnvl.canvelis-1234567890abcdef.new').writeAsBytesSync([1, 2, 3]);

    final older = File('${canvasRoot.path}/Older.cnvl')..writeAsBytesSync(await validBytes());
    older.setLastModifiedSync(DateTime.utc(2026, 1, 1));
    final newer = File('${canvasRoot.path}/Newer.cnvl')..writeAsBytesSync(await validBytes());
    newer.setLastModifiedSync(DateTime.utc(2026, 1, 2));

    final corruptBytes = Uint8List.fromList([0, 1, 2, 3, 4, 5, 6, 7]);
    final corrupt = File('${canvasRoot.path}/Broken.cnvl')..writeAsBytesSync(corruptBytes);
    corrupt.setLastModifiedSync(DateTime.utc(2026, 1, 3));

    final futureBytes = Uint8List.fromList(await validBytes());
    futureBytes[4] = 3;
    futureBytes[5] = 0;
    final future = File('${canvasRoot.path}/Future.cnvl')..writeAsBytesSync(futureBytes);
    future.setLastModifiedSync(DateTime.utc(2026, 1, 4));

    final lockedBytes = await validBytes();
    final locked = File('${canvasRoot.path}/Locked.cnvl')..writeAsBytesSync(lockedBytes);
    locked.setLastModifiedSync(DateTime.utc(2026, 1, 5));
    await _chmod(locked.path, '000');

    final entries = await CanvasFolder.list(canvasRoot.path, canvasRoot.path);
    expect(entries.map((e) => (e.name, e.kind)).toList(), [
      ('alpha', FolderEntryKind.folder),
      ('Zeta', FolderEntryKind.folder),
      ('Locked', FolderEntryKind.cantAccess),
      ('Future', FolderEntryKind.newerVersion),
      ('Broken', FolderEntryKind.corrupt),
      ('Newer', FolderEntryKind.canvas),
      ('Older', FolderEntryKind.canvas),
    ]);
    expect(corrupt.readAsBytesSync(), corruptBytes);
    expect(future.readAsBytesSync(), futureBytes);
    await _chmod(locked.path, '600');
    expect(locked.readAsBytesSync(), lockedBytes);
  });

  test('nested folders, breadcrumbs, per-folder numbering, hidden and loop links skipped', () async {
    final lectures = Directory('${canvasRoot.path}/Lectures')..createSync();
    final week3 = Directory('${lectures.path}/Week 3')..createSync();
    Directory('${canvasRoot.path}/Other').createSync();
    Directory('${lectures.path}/.secret').createSync();
    Link('${lectures.path}/loop').createSync(canvasRoot.path);
    Link('${lectures.path}/escape').createSync(outside.path);

    // Same name in another folder does not increment numbering in Week 3.
    File('${canvasRoot.path}/Untitled canvas.cnvl').writeAsBytesSync(await validBytes());
    File('${lectures.path}/Untitled canvas.cnvl').writeAsBytesSync(await validBytes());

    expect(CanvasFolder.parentPath(canvasRoot.path, canvasRoot.path), isNull);
    expect(CanvasFolder.parentPath(canvasRoot.path, lectures.path), canvasRoot.path);
    expect(CanvasFolder.parentPath(canvasRoot.path, week3.path), lectures.path);
    expect(
      CanvasFolder.breadcrumbs(canvasRoot.path, week3.path).map((b) => b.label).toList(),
      ['Canvases', 'Lectures', 'Week 3'],
    );

    final lecturesEntries = await CanvasFolder.list(canvasRoot.path, lectures.path);
    expect(lecturesEntries.where((e) => e.kind == FolderEntryKind.folder).map((e) => e.name), ['Week 3']);

    final firstPath = await CanvasFolder.nextCanvasPath(week3.path);
    expect(firstPath, '${week3.path}/Untitled canvas.cnvl');
    File(firstPath).writeAsBytesSync(await validBytes());
    final secondPath = await CanvasFolder.nextCanvasPath(week3.path);
    expect(secondPath, '${week3.path}/Untitled canvas 2.cnvl');

    await expectLater(CanvasFolder.list(canvasRoot.path, outside.path), throwsStateError);
    final created = await CanvasFolder.createFolder(canvasRoot.path, week3.path, 'Notes');
    expect(Directory(created).existsSync(), isTrue);
    await expectLater(CanvasFolder.createFolder(canvasRoot.path, week3.path, '.dot'), throwsFormatException);
    await expectLater(CanvasFolder.createFolder(canvasRoot.path, week3.path, 'Notes'), throwsA(isA<FileSystemException>()));
  });

  test('breadcrumbs and parentPath work when the canvas root is a symlink', () async {
    final realRoot = Directory('${root.path}/RealNotes')..createSync();
    final math = Directory('${realRoot.path}/Math')..createSync();
    Directory('${math.path}/Algebra').createSync();
    final linkRoot = Link('${root.path}/NotesLink')..createSync(realRoot.path);

    final rootEntries = await CanvasFolder.list(linkRoot.path, linkRoot.path);
    final mathEntry = rootEntries.singleWhere((e) => e.name == 'Math');
    expect(
      CanvasFolder.breadcrumbs(linkRoot.path, mathEntry.path).map((b) => b.label).toList(),
      ['Canvases', 'Math'],
    );
    expect(CanvasFolder.parentPath(linkRoot.path, mathEntry.path), realRoot.path);

    final mathEntries = await CanvasFolder.list(linkRoot.path, mathEntry.path);
    final algebraEntry = mathEntries.singleWhere((e) => e.name == 'Algebra');
    expect(
      CanvasFolder.breadcrumbs(linkRoot.path, algebraEntry.path).map((b) => b.label).toList(),
      ['Canvases', 'Math', 'Algebra'],
    );
    expect(CanvasFolder.parentPath(linkRoot.path, algebraEntry.path), math.path);
    expect(CanvasFolder.isInsideRoot(linkRoot.path, mathEntry.path), isTrue);
    expect(CanvasFolder.isInsideRoot(linkRoot.path, outside.path), isFalse);
  });
}
