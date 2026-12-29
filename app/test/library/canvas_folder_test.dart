import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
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
        if (entity is Directory) await _chmod(entity.path, '700');
      }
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
    futureBytes[4] = 99;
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

  test('folder rename validates names and rejects duplicates and escapes', () async {
    final physics = Directory('${canvasRoot.path}/Physics')..createSync();
    Directory('${canvasRoot.path}/Archive').createSync();
    final wavesBytes = await validBytes();
    final waves = File('${physics.path}/Waves.cnvl')..writeAsBytesSync(wavesBytes);

    for (final bad in ['', '   ', '.', '..', '.hidden', ' .hidden', 'a/b', r'a\b']) {
      await expectLater(
        CanvasFolder.renameFolder(canvasRoot.path, physics.path, bad),
        throwsFormatException,
      );
    }
    await expectLater(
      CanvasFolder.renameFolder(canvasRoot.path, physics.path, 'Archive'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      CanvasFolder.renameFolder(canvasRoot.path, canvasRoot.path, 'RenamedRoot'),
      throwsStateError,
    );

    final escaped = Link('${canvasRoot.path}/escape')..createSync(outside.path);
    await expectLater(
      CanvasFolder.renameFolder(canvasRoot.path, escaped.path, 'ShouldFail'),
      throwsStateError,
    );

    final renamed = await CanvasFolder.renameFolder(canvasRoot.path, physics.path, 'Science');
    expect(Directory(renamed).existsSync(), isTrue);
    expect(Directory(physics.path).existsSync(), isFalse);
    expect(waves.existsSync(), isFalse);
    expect(File('$renamed/Waves.cnvl').readAsBytesSync(), wavesBytes);
  });

  test('move blocks self/descendants, treats same-parent as no-op, and numbers collisions', () async {
    final physics = Directory('${canvasRoot.path}/Physics')..createSync();
    final labs = Directory('${physics.path}/Labs')..createSync();
    final archive = Directory('${canvasRoot.path}/Archive')..createSync();
    final waves = File('${physics.path}/Waves.cnvl')..writeAsBytesSync(await validBytes());
    File('${archive.path}/Waves.cnvl').writeAsBytesSync(await validBytes());
    File('${archive.path}/Waves 2.cnvl').writeAsBytesSync(await validBytes());

    await expectLater(
      CanvasFolder.moveEntry(canvasRoot.path, physics.path, physics.path),
      throwsFormatException,
    );
    await expectLater(
      CanvasFolder.moveEntry(canvasRoot.path, physics.path, labs.path),
      throwsFormatException,
    );

    final noOp = await CanvasFolder.moveEntry(canvasRoot.path, waves.path, physics.path);
    expect(noOp.noOp, isTrue);
    expect(waves.existsSync(), isTrue);

    final movedCanvas = await CanvasFolder.moveEntry(canvasRoot.path, waves.path, archive.path);
    expect(movedCanvas.noOp, isFalse);
    expect(movedCanvas.finalName, 'Waves 3.cnvl');
    expect(movedCanvas.renamedOnCollision, isTrue);
    expect(File('${archive.path}/Waves 3.cnvl').existsSync(), isTrue);
    expect(waves.existsSync(), isFalse);

    Directory('${archive.path}/drafts').createSync();
    final draftsUpper = Directory('${canvasRoot.path}/Drafts')..createSync();
    File('${draftsUpper.path}/Note.cnvl').writeAsBytesSync(await validBytes());
    final movedFolder = await CanvasFolder.moveEntry(canvasRoot.path, draftsUpper.path, archive.path);
    expect(movedFolder.finalName, 'Drafts 2');
    expect(Directory('${archive.path}/drafts').existsSync(), isTrue);
    expect(File('${archive.path}/Drafts 2/Note.cnvl').existsSync(), isTrue);

    final movedUp = await CanvasFolder.moveEntry(canvasRoot.path, movedCanvas.path, canvasRoot.path);
    expect(movedUp.finalName, 'Waves 3.cnvl');
    expect(File('${canvasRoot.path}/Waves 3.cnvl').existsSync(), isTrue);
  });

  test('copy creates independent canvas ids, preserves corrupt/newer bytes, handles self-copy and rollback', () async {
    final srcDir = Directory('${canvasRoot.path}/Physics')..createSync();
    final waves = File('${srcDir.path}/Waves.cnvl')..writeAsBytesSync(await validBytes());
    final corruptBytes = Uint8List.fromList([9, 8, 7, 6]);
    File('${srcDir.path}/Corrupt.cnvl').writeAsBytesSync(corruptBytes);
    final futureBytes = Uint8List.fromList(await validBytes());
    futureBytes[4] = 99;
    futureBytes[5] = 0;
    File('${srcDir.path}/Future.cnvl').writeAsBytesSync(futureBytes);

    final origId = await core.openDocument(bytes: waves.readAsBytesSync());

    final copiedFile = await CanvasFolder.copyEntry(canvasRoot.path, waves.path, srcDir.path);
    expect(copiedFile.finalName, 'Waves 2.cnvl');
    final copyId = await core.openDocument(bytes: File(copiedFile.path).readAsBytesSync());
    expect(copyId, isNot(equals(origId)));

    core.pointerDown(id: BigInt.one, x: 300, y: 300, tUs: BigInt.zero);
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(100));
    File(copiedFile.path).writeAsBytesSync(await core.saveDocument(canvasId: copyId), flush: true);
    expect(await core.openDocument(bytes: waves.readAsBytesSync()), origId);

    final selfCopiedFolder = await CanvasFolder.copyEntry(canvasRoot.path, srcDir.path, srcDir.path);
    expect(selfCopiedFolder.finalName, 'Physics');
    expect(File('${selfCopiedFolder.path}/Corrupt.cnvl').readAsBytesSync(), corruptBytes);
    expect(File('${selfCopiedFolder.path}/Future.cnvl').readAsBytesSync(), futureBytes);
    final nestedId = await core.openDocument(
      bytes: File('${selfCopiedFolder.path}/Waves.cnvl').readAsBytesSync(),
    );
    expect(nestedId, isNot(equals(origId)));

    final lockedDir = Directory('${canvasRoot.path}/LockedDir')..createSync();
    File('${lockedDir.path}/Ok.cnvl').writeAsBytesSync(await validBytes());
    final secret = File('${lockedDir.path}/Secret.cnvl')..writeAsBytesSync(await validBytes());
    await _chmod(secret.path, '000');
    final destDir = Directory('${canvasRoot.path}/CopyTarget')..createSync();
    await expectLater(
      CanvasFolder.copyEntry(canvasRoot.path, lockedDir.path, destDir.path),
      throwsA(isA<FileSystemException>()),
    );
    expect(destDir.listSync(followLinks: false), isEmpty);
  });

  test('filename order follows kind, prefix, folded name and parent after external changes', () async {
    final path = canvasRoot.resolveSymbolicLinksSync();
    Directory('$path/My Lab').createSync();
    Directory('$path/alpha').createSync();
    Directory('$path/Beta').createSync();
    final first = File('$path/alpha/LAB.cnvl')..createSync();
    final second = File('$path/Beta/lab.CNVL')..createSync();
    final middle = File('$path/Lab Book.cnvl')..createSync();
    final last = File('$path/A Lab.cnvl')..createSync();
    File('$path/.Lab.cnvl').createSync();

    Future<List<String>> paths() async => [
      for (final entry in await CanvasFolder.search(path, path, 'LaB')) entry.path,
    ];

    expect(await paths(), ['$path/My Lab', first.path, second.path, middle.path, last.path]);
    final moved = first.renameSync('$path/alpha/Other Lab.cnvl');
    second.deleteSync();
    expect(await paths(), ['$path/My Lab', middle.path, last.path, moved.path]);
  });

  test('search supports subfolder scope vs searchAll, excludes Trash/symlinks, and handles 500 items under 200ms', () async {
    final year1 = Directory('${canvasRoot.path}/Year 1')..createSync();
    final physics = Directory('${year1.path}/Physics')..createSync();
    final chemistry = Directory('${canvasRoot.path}/Chemistry')..createSync();
    final trashHidden = Directory('${canvasRoot.path}/.canvelis-trash/items/1')..createSync(recursive: true);

    File('${physics.path}/Wave Lab.cnvl').writeAsBytesSync(await validBytes());
    File('${chemistry.path}/Organic Lab.cnvl').writeAsBytesSync(await validBytes());
    File('${trashHidden.path}/Deleted Lab.cnvl').writeAsBytesSync(await validBytes());
    File('${outside.path}/Outside Lab.cnvl').writeAsBytesSync(await validBytes());
    Link('${physics.path}/OutsideLink').createSync(outside.path);

    final scoped = await CanvasFolder.search(canvasRoot.path, physics.path, 'lab');
    expect(scoped.map((m) => m.name).toList(), ['Wave Lab']);
    expect(scoped.single.locationLabel, 'Canvases / Year 1 / Physics');

    final all = await CanvasFolder.search(canvasRoot.path, physics.path, 'lab', searchAll: true);
    expect(all.map((m) => m.name).toList(), ['Organic Lab', 'Wave Lab']);

    final bulkBytes = await validBytes();
    for (var f = 0; f < 10; f++) {
      final dir = Directory('${canvasRoot.path}/Subject_$f')..createSync();
      for (var c = 0; c < 49; c++) {
        final name = c == 25 ? 'TargetNote_${f}_$c.cnvl' : 'Item_${f}_$c.cnvl';
        File('${dir.path}/$name').writeAsBytesSync(bulkBytes);
      }
    }

    final sw = Stopwatch()..start();
    final perfMatches = await CanvasFolder.search(
      canvasRoot.path,
      canvasRoot.path,
      'targetnote',
      searchAll: true,
    );
    sw.stop();

    expect(perfMatches.length, 10);
    expect(sw.elapsedMilliseconds, lessThan(200));
  });

  test('the folder of PDF copies stays out of the library, but a folder with canvases in it does not', () async {
    final pdfs = Directory(CanvasFolder.pdfFolder(canvasRoot.path));
    Future<List<bool>> shown() async => [
      (await CanvasFolder.list(canvasRoot.path, canvasRoot.path)).isNotEmpty,
      (await CanvasFolder.listSubfolders(canvasRoot.path, canvasRoot.path)).isNotEmpty,
      (await CanvasFolder.search(canvasRoot.path, canvasRoot.path, 'pdf')).isNotEmpty,
    ];
    pdfs.createSync();
    expect(await shown(), [true, true, true]);
    File('${pdfs.path}/Physics 0badcafe.pdf').writeAsBytesSync([1]);
    File('${pdfs.path}/.canvelis-1-1.tmp').writeAsBytesSync([1]);
    expect(await shown(), [false, false, false]);
    File('${pdfs.path}/Mine.cnvl').writeAsBytesSync(await validBytes());
    expect(await shown(), [true, true, true]);
  });
}
