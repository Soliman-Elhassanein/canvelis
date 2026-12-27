import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/library_paths.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

import '../support/windows_fs.dart';

void _withPaths(p.Context context, void Function() body) {
  final previous = LibraryPaths.context;
  LibraryPaths.context = context;
  try {
    body();
  } finally {
    LibraryPaths.context = previous;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late WindowsTestFs winFs;
  late DateTime clock;

  setUp(() async {
    winFs = await WindowsTestFs.create();
    clock = DateTime.utc(2026, 12, 1, 12, 0, 0);
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  tearDown(() => winFs.dispose());

  Future<Uint8List> validBytes() async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.from(16_667));
    core.pointerDown(id: BigInt.one, x: 100, y: 100, tUs: BigInt.zero);
    core.pointerMove(id: BigInt.one, x: 200, y: 100, tUs: BigInt.from(100));
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(200));
    return core.saveDocument(canvasId: LocalStore.newCanvasId());
  }

  TrashStore makeTrash() => TrashStore(now: () => clock);

  test('lists C:\\Notes\\a.cnvl with row name a', () => winFs.run(() async {
    Directory(r'C:\Notes').createSync(recursive: true);
    File(r'C:\Notes\a.cnvl').writeAsBytesSync(await validBytes());

    final entries = await CanvasFolder.list(r'C:\Notes', r'C:\Notes');
    expect(entries.map((e) => (e.name, e.kind)).toList(), [('a', FolderEntryKind.canvas)]);
  }));

  test('hides .canvelis-trash from listing and lists trashed items via TrashStore', () => winFs.run(() async {
    Directory(r'C:\Notes').createSync(recursive: true);
    final trashDir = Directory(r'C:\Notes\.canvelis-trash\items\1700000000000-abcd1234')
      ..createSync(recursive: true);
    File('${trashDir.path}\\Gone.cnvl').writeAsBytesSync(await validBytes());
    File(r'C:\Notes\.canvelis-trash\1700000000000-abcd1234.meta.json').writeAsStringSync(
      '{"version":1,"id":"1700000000000-abcd1234","kind":"canvas","storedName":"Gone.cnvl","displayName":"Gone","originalParentRel":"","deletedAtUtc":"${clock.toIso8601String()}"}',
    );
    File(r'C:\Notes\Keep.cnvl').writeAsBytesSync(await validBytes());

    final entries = await CanvasFolder.list(r'C:\Notes', r'C:\Notes');
    expect(entries.map((e) => e.name).toList(), ['Keep']);

    final trashed = await makeTrash().list(r'C:\Notes');
    expect(trashed.map((t) => t.displayName).toList(), ['Gone']);
  }));

  test('opens subfolder C:\\Notes\\Sub with breadcrumbs, parentPath, and search', () => winFs.run(() async {
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    File(r'C:\Notes\Sub\b.cnvl').writeAsBytesSync(await validBytes());

    final entries = await CanvasFolder.list(r'C:\Notes', r'C:\Notes\Sub');
    expect(entries.map((e) => (e.name, e.kind)).toList(), [('b', FolderEntryKind.canvas)]);

    final subfolders = await CanvasFolder.listSubfolders(r'C:\Notes', r'C:\Notes');
    expect(subfolders.map((e) => e.name).toList(), ['Sub']);

    expect(
      CanvasFolder.breadcrumbs(r'C:\Notes', r'C:\Notes\Sub').map((b) => (b.label, b.path)).toList(),
      [('Canvases', r'C:\Notes'), ('Sub', r'C:\Notes\Sub')],
    );
    expect(CanvasFolder.parentPath(r'C:\Notes', r'C:\Notes\Sub'), r'C:\Notes');

    final matches = await CanvasFolder.search(r'C:\Notes', r'C:\Notes', 'b', searchAll: true);
    expect(matches.map((m) => (m.name, m.locationLabel)).toList(), [
      ('Sub', 'Canvases'),
      ('b', 'Canvases / Sub'),
    ]);
  }));

  test('renames folder inside C:\\Notes', () => winFs.run(() async {
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    final bytes = await validBytes();
    File(r'C:\Notes\Sub\b.cnvl').writeAsBytesSync(bytes);

    final renamed = await CanvasFolder.renameFolder(r'C:\Notes', r'C:\Notes\Sub', 'Renamed');
    expect(renamed, r'C:\Notes\Renamed');
    expect(Directory(r'C:\Notes\Sub').existsSync(), isFalse);
    expect(File(r'C:\Notes\Renamed\b.cnvl').readAsBytesSync(), bytes);
  }));

  test('moves canvas and folder inside C:\\Notes and blocks moving folder into itself', () => winFs.run(() async {
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    Directory(r'C:\Notes\Other').createSync(recursive: true);
    final bytes = await validBytes();
    File(r'C:\Notes\a.cnvl').writeAsBytesSync(bytes);

    final moved = await CanvasFolder.moveEntry(r'C:\Notes', r'C:\Notes\a.cnvl', r'C:\Notes\Sub');
    expect(moved.path, r'C:\Notes\Sub\a.cnvl');
    expect(moved.finalName, 'a.cnvl');
    expect(File(r'C:\Notes\a.cnvl').existsSync(), isFalse);
    expect(File(r'C:\Notes\Sub\a.cnvl').readAsBytesSync(), bytes);

    await expectLater(
      CanvasFolder.moveEntry(r'C:\Notes', r'C:\Notes\Sub', r'C:\Notes\Sub'),
      throwsFormatException,
    );

    final movedDir = await CanvasFolder.moveEntry(r'C:\Notes', r'C:\Notes\Sub', r'C:\Notes\Other');
    expect(movedDir.path, r'C:\Notes\Other\Sub');
    expect(File(r'C:\Notes\Other\Sub\a.cnvl').readAsBytesSync(), bytes);
  }));

  test('copies canvas and folder inside C:\\Notes with new canvas IDs', () => winFs.run(() async {
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    final bytes = await validBytes();
    File(r'C:\Notes\a.cnvl').writeAsBytesSync(bytes);
    final origId = await core.openDocument(bytes: bytes);

    final copied = await CanvasFolder.copyEntry(r'C:\Notes', r'C:\Notes\a.cnvl', r'C:\Notes\Sub');
    expect(copied.path, r'C:\Notes\Sub\a.cnvl');
    final copyId = await core.openDocument(bytes: File(copied.path).readAsBytesSync());
    expect(copyId, isNot(equals(origId)));

    final copiedDir = await CanvasFolder.copyEntry(r'C:\Notes', r'C:\Notes\Sub', r'C:\Notes');
    expect(copiedDir.path, r'C:\Notes\Sub 2');
    final nestedId = await core.openDocument(bytes: File(r'C:\Notes\Sub 2\a.cnvl').readAsBytesSync());
    expect(nestedId, isNot(equals(copyId)));
  }));

  test('deletes to Trash, lists, restores, deletes permanently, and empties Trash on Windows paths',
      () => winFs.run(() async {
    final store = makeTrash();
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    final bytes = await validBytes();
    File(r'C:\Notes\a.cnvl').writeAsBytesSync(bytes);
    File(r'C:\Notes\Sub\b.cnvl').writeAsBytesSync(bytes);

    final trashedA = await store.moveToTrash(r'C:\Notes', r'C:\Notes\a.cnvl');
    expect(trashedA.displayName, 'a');
    expect(trashedA.originalParentRel, '');
    expect(File(r'C:\Notes\a.cnvl').existsSync(), isFalse);

    clock = clock.add(const Duration(minutes: 1));
    final trashedB = await store.moveToTrash(r'C:\Notes', r'C:\Notes\Sub\b.cnvl');
    expect(trashedB.displayName, 'b');
    expect(trashedB.originalParentRel, 'Sub');
    expect(trashedB.originalLocationLabel, 'Canvases / Sub');

    final items = await store.list(r'C:\Notes');
    expect(items.map((i) => i.displayName).toList(), ['b', 'a']);

    final restoredB = await store.restore(r'C:\Notes', trashedB.id);
    expect(restoredB.finalName, 'b.cnvl');
    expect(File(r'C:\Notes\Sub\b.cnvl').readAsBytesSync(), bytes);

    await store.deletePermanently(r'C:\Notes', trashedA.id);
    expect(await store.count(r'C:\Notes'), 0);

    final trashedAgain = await store.moveToTrash(r'C:\Notes', r'C:\Notes\Sub\b.cnvl');
    expect(trashedAgain.displayName, 'b');
    expect(await store.emptyTrash(r'C:\Notes'), 1);
    expect(await store.count(r'C:\Notes'), 0);
  }));

  test('creates canvas path and folders using Windows separators', () => winFs.run(() async {
    Directory(r'C:\Notes\Sub').createSync(recursive: true);

    final nextPath = await CanvasFolder.nextCanvasPath(r'C:\Notes');
    expect(nextPath, r'C:\Notes\Untitled canvas.cnvl');
    expect(CanvasFolder.stripCanvasExtension(nextPath.split(r'\').last), 'Untitled canvas');

    final fresh = await CanvasFolder.createFolder(r'C:\Notes', r'C:\Notes', 'Fresh');
    expect(fresh, r'C:\Notes\Fresh');
    expect(Directory(r'C:\Notes\Fresh').existsSync(), isTrue);

    final nested = await CanvasFolder.createFolder(r'C:\Notes', r'C:\Notes\Sub', 'Nested');
    expect(nested, r'C:\Notes\Sub\Nested');
    expect(Directory(r'C:\Notes\Sub\Nested').existsSync(), isTrue);
  }));

  group('LibraryPaths pure rules', () {
    test('handles Windows roots, casing, mixed slashes, trailing slashes, and traversal', () {
      _withPaths(p.windows, () {
        final ctx = LibraryPaths.context;
        expect(ctx.normalize(r'C:\Notes\'), r'C:\Notes');
        expect(ctx.normalize(r'C:\Notes\\\'), r'C:\Notes');
        expect(ctx.normalize('C:/Notes/Sub/'), r'C:\Notes\Sub');
        expect(ctx.normalize(r'C:\'), r'C:\');
        expect(ctx.normalize(r'\\server\share\'), r'\\server\share');
        expect(ctx.normalize(r'\\?\C:\Notes\'), r'\\?\C:\Notes');
        expect(ctx.normalize(r'\\?\UNC\server\share\Notes\'), r'\\?\UNC\server\share\Notes');

        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:\Notes\a.cnvl'), isTrue);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'c:\notes\SUB\a.cnvl'), isTrue);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:/Notes/Sub\a.cnvl'), isTrue);
        expect(LibraryPaths.isInsideOrSame(r'C:\', r'C:\Notes\a.cnvl'), isTrue);
        expect(LibraryPaths.isInsideOrSame(r'\\server\share', r'\\SERVER\SHARE\Notes'), isTrue);
        expect(LibraryPaths.isInsideOrSame(r'\\?\C:\Notes', r'\\?\C:\notes\a.cnvl'), isTrue);
        expect(LibraryPaths.isInsideOrSame(r'\\?\C:\Notes', r'\\?\C:\Notes2'), isFalse);
        expect(
          LibraryPaths.isInsideOrSame(r'\\?\UNC\server\share\Notes', r'\\?\UNC\server\share\notes\Sub'),
          isTrue,
        );

        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'\\?\C:\notes\a.cnvl'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'\\?\UNC\server\share\Notes', r'\\server\share\notes\Sub'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'\\server\share', '//server/share/Notes'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\É', r'C:\é\a.cnvl'), isFalse);

        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:\Notes2'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:\Notes2\a.cnvl'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:\Notes\..\Secret'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:\Notes\Sub\..\..\Secret'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:\Notes\..'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\', r'D:\Notes'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'C:Notes'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'\Notes'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'\\server\share', r'\\server\share2\a.cnvl'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'\\server\share', r'\\server'), isFalse);
        expect(LibraryPaths.isInsideOrSame(r'C:\Notes', r'\\.\C:\Notes'), isFalse);

        expect(LibraryPaths.basename(r'C:\'), '');
        expect(LibraryPaths.basename(r'\\server\share'), '');
        expect(LibraryPaths.basename(r'\\server'), '');
        expect(LibraryPaths.basename(r'C:\Notes\Sub\'), 'Sub');
        expect(LibraryPaths.rawParent(r'C:\'), isNull);
        expect(LibraryPaths.rawParent(r'C:\Notes'), r'C:\');
        expect(LibraryPaths.rawParent(r'\\server\share'), isNull);
        expect(LibraryPaths.rawParent(r'\\server'), isNull);
        expect(LibraryPaths.rawParent(r'\\server\share\Notes'), r'\\server\share');
        expect(LibraryPaths.rawParent(r'C:\Notes\..\Secret'), r'C:\Notes\..');
        expect(LibraryPaths.hasParentTraversal(r'C:\Notes\..\Secret'), isTrue);
        expect(LibraryPaths.isSafeSegment(r'a\b'), isFalse);
        expect(LibraryPaths.isSafeSegment('a/b'), isFalse);
        expect(LibraryPaths.isSafeSegment('.hidden'), isFalse);
        expect(LibraryPaths.isSafeSegment('..'), isFalse);
        expect(LibraryPaths.relativePathFrom(r'C:\Notes', r'c:/notes/Sub\a.cnvl'), 'Sub/a.cnvl');
        expect(LibraryPaths.joinRelative(r'C:\Notes', 'Sub/a.cnvl'), r'C:\Notes\Sub\a.cnvl');
        expect(LibraryPaths.joinRelative(r'C:\Notes', r'D:\Secret.cnvl'), '');
        expect(LibraryPaths.joinRelative(r'C:\Notes', r'\Secret.cnvl'), '');
        expect(ctx.canonicalize(r'C:\Notes/Sub\'), ctx.canonicalize(r'c:\notes\sub'));
      });
    });

    test('preserves backslashes as legal filename characters on POSIX and stays case-sensitive', () {
      _withPaths(p.posix, () {
        final ctx = LibraryPaths.context;
        expect(ctx.normalize('/Notes/'), '/Notes');
        expect(LibraryPaths.basename(r'/Notes/a\b.cnvl'), r'a\b.cnvl');
        expect(LibraryPaths.rawParent(r'/Notes/dir\sub/a\b.cnvl'), r'/Notes/dir\sub');
        expect(ctx.join(r'/Notes/dir\sub', r'a\b.cnvl'), r'/Notes/dir\sub/a\b.cnvl');
        expect(LibraryPaths.isSafeSegment(r'a\b.cnvl'), isTrue);
        expect(LibraryPaths.isSafeSegment('a/b.cnvl'), isFalse);
        expect(LibraryPaths.isInsideOrSame('/Notes', '/Notes2'), isFalse);
        expect(LibraryPaths.isInsideOrSame('/Notes', '/Notes/../Secret'), isFalse);
        expect(LibraryPaths.isInsideOrSame('/Notes', '/notes/a.cnvl'), isFalse);
        expect(LibraryPaths.rawParent('a.cnvl'), isNull);
      });
    });

    test('refuses relative and root-relative paths even when context current is inside the canvas root', () {
      _withPaths(p.Context(style: p.Style.windows, current: r'C:\Notes'), () {
        for (final rel in ['a.cnvl', 'Sub', '.', r'\Notes', r'\Notes\a.cnvl', 'C:', 'C:Notes']) {
          expect(LibraryPaths.isInsideOrSame(r'C:\Notes', rel), isFalse, reason: rel);
          expect(LibraryPaths.equals(r'C:\Notes', rel), isFalse, reason: rel);
          expect(LibraryPaths.rawParent(rel), isNull, reason: rel);
          expect(LibraryPaths.relativePathFrom(r'C:\Notes', rel), '', reason: rel);
          expect(CanvasFolder.isInsideRoot(r'C:\Notes', rel), isFalse, reason: rel);
          expect(CanvasFolder.parentPath(r'C:\Notes', rel), isNull, reason: rel);
          expect(CanvasFolder.breadcrumbs(r'C:\Notes', rel).map((b) => b.label).toList(), ['Canvases'], reason: rel);
        }
      });

      _withPaths(p.Context(style: p.Style.posix, current: '/Notes'), () {
        for (final rel in ['a.cnvl', 'Sub', '.', '']) {
          expect(LibraryPaths.isInsideOrSame('/Notes', rel), isFalse, reason: rel);
          expect(LibraryPaths.equals('/Notes', rel), isFalse, reason: rel);
          expect(LibraryPaths.rawParent(rel), isNull, reason: rel);
          expect(LibraryPaths.relativePathFrom('/Notes', rel), '', reason: rel);
          expect(CanvasFolder.isInsideRoot('/Notes', rel), isFalse, reason: rel);
          expect(CanvasFolder.parentPath('/Notes', rel), isNull, reason: rel);
          expect(CanvasFolder.breadcrumbs('/Notes', rel).map((b) => b.label).toList(), ['Canvases'], reason: rel);
        }
      });
    });
  });

  test('refuses relative and root-relative paths in CanvasFolder and TrashStore operations',
      () => winFs.run(() async {
    final previous = LibraryPaths.context;
    LibraryPaths.context = p.Context(style: p.Style.windows, current: r'C:\Notes');
    try {
      final store = makeTrash();
      Directory(r'C:\Notes\Sub').createSync(recursive: true);
      File(r'C:\Notes\a.cnvl').writeAsBytesSync(await validBytes());

      for (final rel in ['a.cnvl', 'Sub', '.', r'\Notes', r'\Notes\a.cnvl', 'C:', 'C:Notes']) {
        await expectLater(CanvasFolder.list(r'C:\Notes', rel), throwsStateError, reason: 'list $rel');
        await expectLater(CanvasFolder.renameFolder(r'C:\Notes', rel, 'Nope'), throwsStateError, reason: 'rename $rel');
        await expectLater(
          CanvasFolder.moveEntry(r'C:\Notes', rel, r'C:\Notes\Sub'),
          throwsStateError,
          reason: 'move $rel',
        );
        await expectLater(
          CanvasFolder.copyEntry(r'C:\Notes', rel, r'C:\Notes\Sub'),
          throwsStateError,
          reason: 'copy $rel',
        );
        await expectLater(store.moveToTrash(r'C:\Notes', rel), throwsStateError, reason: 'trash $rel');
        await expectLater(CanvasFolder.safeDeleteInside(r'C:\Notes', rel), throwsStateError, reason: 'delete $rel');
      }
      expect(File(r'C:\Notes\a.cnvl').existsSync(), isTrue);
    } finally {
      LibraryPaths.context = previous;
    }
  }));

  test('refuses paths outside C:\\Notes for .., sibling prefix, other drive, invalid roots, and escaping links',
      () => winFs.run(() async {
    final store = makeTrash();
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    Directory(r'C:\Notes2').createSync(recursive: true);
    Directory(r'C:\Secret').createSync(recursive: true);
    Directory(r'D:\Notes').createSync(recursive: true);
    final bytes = await validBytes();
    final keep = File(r'C:\Notes\a.cnvl')..writeAsBytesSync(bytes);
    final sibling = File(r'C:\Notes2\a.cnvl')..writeAsBytesSync(bytes);
    final secret = File(r'C:\Secret\x.cnvl')..writeAsBytesSync(bytes);
    final otherDrive = File(r'D:\Notes\x.cnvl')..writeAsBytesSync(bytes);
    final outsideDir = Directory(r'D:\Outside')..createSync(recursive: true);
    final outsideFile = File(r'D:\Outside\Keep.cnvl')..writeAsBytesSync(bytes);
    Link(r'C:\Notes\escapeDir').createSync(r'D:\Outside');

    for (final badDir in [
      r'C:\Notes2',
      r'C:\Notes\..\Secret',
      r'C:\Notes\Sub\..\..\Secret',
      r'C:\Notes\..',
      r'D:\Notes',
      'C:',
      r'C:Notes',
      r'\Notes2',
    ]) {
      await expectLater(CanvasFolder.list(r'C:\Notes', badDir), throwsStateError, reason: badDir);
      await expectLater(CanvasFolder.createFolder(r'C:\Notes', badDir, 'X'), throwsStateError, reason: badDir);
      await expectLater(CanvasFolder.search(r'C:\Notes', badDir, 'a'), throwsStateError, reason: badDir);
    }
    await expectLater(
      CanvasFolder.list(r'C:\Notes', r'\\.\C:\Notes'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      CanvasFolder.createFolder(r'C:\Notes', r'\\.\C:\Notes', 'X'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      CanvasFolder.search(r'C:\Notes', r'\\.\C:\Notes', 'a'),
      throwsA(isA<FileSystemException>()),
    );

    for (final badEntry in [
      r'C:\Notes2\a.cnvl',
      r'C:\Notes\..\Secret\x.cnvl',
      r'C:\Notes\Sub\..\..\Secret\x.cnvl',
      r'D:\Notes\x.cnvl',
      r'C:\Notes\escapeDir',
      'C:',
      r'C:Notes\a.cnvl',
    ]) {
      await expectLater(
        CanvasFolder.renameFolder(r'C:\Notes', badEntry, 'Nope'),
        throwsStateError,
        reason: 'rename $badEntry',
      );
      await expectLater(
        CanvasFolder.moveEntry(r'C:\Notes', badEntry, r'C:\Notes\Sub'),
        throwsStateError,
        reason: 'move $badEntry',
      );
      await expectLater(
        CanvasFolder.copyEntry(r'C:\Notes', badEntry, r'C:\Notes\Sub'),
        throwsStateError,
        reason: 'copy $badEntry',
      );
      await expectLater(
        store.moveToTrash(r'C:\Notes', badEntry),
        throwsStateError,
        reason: 'trash $badEntry',
      );
    }

    await expectLater(
      CanvasFolder.safeDeleteInside(r'C:\Notes', r'C:\Notes\..\Secret\x.cnvl'),
      throwsStateError,
    );
    await expectLater(
      CanvasFolder.safeDeleteInside(r'C:\Notes', r'C:\Notes2\a.cnvl'),
      throwsStateError,
    );
    await expectLater(
      CanvasFolder.safeDeleteInside(r'C:\Notes', r'C:\Notes\Missing\..\a.cnvl'),
      throwsStateError,
    );
    await CanvasFolder.safeDeleteInside(r'C:\Notes', r'C:\Notes\escapeDir');
    await CanvasFolder.safeDeleteInside(r'C:\Notes', r'C:\Notes\Missing\Gone.cnvl');

    expect(keep.existsSync(), isTrue);
    expect(sibling.existsSync(), isTrue);
    expect(secret.existsSync(), isTrue);
    expect(otherDrive.existsSync(), isTrue);
    expect(outsideDir.existsSync(), isTrue);
    expect(outsideFile.existsSync(), isTrue);
  }));

  test('supports different letter case, mixed slashes, trailing separators, and dot paths inside C:\\Notes',
      () => winFs.run(() async {
    final store = makeTrash();
    Directory(r'C:\Notes\Sub').createSync(recursive: true);
    final bytes = await validBytes();
    File(r'C:\Notes\Sub\a.cnvl').writeAsBytesSync(bytes);

    final listed = await CanvasFolder.list(r'c:\notes\', 'C:/Notes/Sub/');
    expect(listed.map((e) => e.name).toList(), ['a']);
    expect(CanvasFolder.breadcrumbs(r'C:\Notes\\\', 'c:/notes/sub/').map((b) => b.label).toList(), [
      'Canvases',
      'Sub',
    ]);
    expect(CanvasFolder.titleFromPath('C:/Notes/Sub\\a.cnvl'), 'a');
    expect(CanvasFolder.relativePathInRoot(r'C:\Notes\', 'c:/notes/Sub\\a.cnvl'), 'Sub/a.cnvl');

    final preview = await PreviewCache(cacheDirectory: r'C:\Cache').getPreview(r'c:\notes\Sub\a.cnvl');
    expect(preview.status, PreviewStatus.ready);

    final trashed = await store.moveToTrash(r'C:\Notes\', 'c:/notes/sub/a.cnvl');
    expect(trashed.displayName, 'a');
    await store.restore(r'c:\notes', trashed.id);
    expect(File(r'C:\Notes\Sub\a.cnvl').readAsBytesSync(), bytes);

    final dotListed = await CanvasFolder.list(r'C:\Notes', r'C:\Notes\.');
    expect(dotListed.map((e) => e.name).toList(), ['Sub']);

    Directory(r'C:\Café\Sub').createSync(recursive: true);
    File(r'C:\Café\Sub\latte.cnvl').writeAsBytesSync(bytes);
    final accentListed = await CanvasFolder.list(r'C:\Café', r'C:\CAFÉ\Sub');
    expect(accentListed.map((e) => e.name).toList(), ['latte']);
  }));

  test('supports drive root C:\\ as the canvas folder', () => winFs.run(() async {
    final store = makeTrash();
    final bytes = await validBytes();
    File(r'C:\Root.cnvl').writeAsBytesSync(bytes);

    final listed = await CanvasFolder.list(r'C:\', r'C:\');
    expect(listed.map((e) => e.name).toList(), ['Root']);

    final sub = await CanvasFolder.createFolder(r'C:\', r'C:\', 'Sub');
    expect(sub, r'C:\Sub');
    expect(CanvasFolder.parentPath(r'C:\', sub), r'C:\');
    expect(CanvasFolder.breadcrumbs(r'C:\', sub).map((b) => b.label).toList(), ['Canvases', 'Sub']);

    final moved = await CanvasFolder.moveEntry(r'C:\', r'C:\Root.cnvl', sub);
    expect(moved.path, r'C:\Sub\Root.cnvl');

    final copied = await CanvasFolder.copyEntry(r'C:\', moved.path, r'C:\');
    expect(copied.path, r'C:\Root.cnvl');

    final renamed = await CanvasFolder.renameFolder(r'C:\', sub, 'Folder');
    expect(renamed, r'C:\Folder');

    final trashed = await store.moveToTrash(r'C:\', r'C:\Root.cnvl');
    expect(trashed.originalParentRel, '');
    final restored = await store.restore(r'C:\', trashed.id);
    expect(restored.finalName, 'Root.cnvl');
    expect(File(r'C:\Root.cnvl').existsSync(), isTrue);

    Directory(r'D:\Other').createSync(recursive: true);
    await expectLater(CanvasFolder.list(r'C:\', r'D:\Other'), throwsStateError);
  }));

  test('supports UNC network shares and refuses sibling share or incomplete UNC roots',
      () => winFs.run(() async {
    final store = makeTrash();
    const share = r'\\server\share';
    const root = r'\\server\share\Notes';
    Directory(r'\\server\share\Notes\Sub').createSync(recursive: true);
    Directory(r'\\server\share2\Notes').createSync(recursive: true);
    final bytes = await validBytes();
    File(r'\\server\share\Notes\a.cnvl').writeAsBytesSync(bytes);

    final listed = await CanvasFolder.list(root, root);
    expect(listed.map((e) => e.name).toList(), ['Sub', 'a']);

    final fresh = await CanvasFolder.createFolder(root, root, 'Fresh');
    expect(fresh, r'\\server\share\Notes\Fresh');
    expect(CanvasFolder.parentPath(root, fresh), root);
    expect(CanvasFolder.breadcrumbs(root, r'\\SERVER\SHARE\notes\Sub').map((b) => b.label).toList(), [
      'Canvases',
      'Sub',
    ]);

    final moved = await CanvasFolder.moveEntry(root, r'\\server\share\Notes\a.cnvl', fresh);
    expect(moved.path, r'\\server\share\Notes\Fresh\a.cnvl');
    final copied = await CanvasFolder.copyEntry(root, moved.path, root);
    expect(copied.path, r'\\server\share\Notes\a.cnvl');
    final renamed = await CanvasFolder.renameFolder(root, fresh, 'Done');
    expect(renamed, r'\\server\share\Notes\Done');
    final trashed = await store.moveToTrash(root, r'\\server\share\Notes\a.cnvl');
    final restored = await store.restore(root, trashed.id);
    expect(restored.finalName, 'a.cnvl');
    expect(File(r'\\server\share\Notes\a.cnvl').existsSync(), isTrue);

    final shareListed = await CanvasFolder.list(share, share);
    expect(shareListed.map((e) => e.name).toList(), ['Notes']);
    expect(CanvasFolder.parentPath(share, root), share);

    for (final bad in [r'\\server\share2', r'\\server\share2\Notes']) {
      await expectLater(CanvasFolder.list(share, bad), throwsStateError, reason: bad);
    }
    for (final missing in [r'\\server', r'\\.\C:\Notes']) {
      await expectLater(
        CanvasFolder.list(share, missing),
        throwsA(isA<FileSystemException>()),
        reason: missing,
      );
    }

    await expectLater(
      CanvasFolder.list(r'\\?\UNC\server\share\Notes', root),
      throwsStateError,
    );
    final verbatimUncListed = await CanvasFolder.list(
      r'\\?\UNC\server\share\Notes',
      r'\\?\UNC\server\share\Notes',
    );
    expect(verbatimUncListed.map((e) => e.name).toList(), contains('a'));

    Directory(r'C:\Notes').createSync(recursive: true);
    File(r'C:\Notes\v.cnvl').writeAsBytesSync(bytes);
    await expectLater(CanvasFolder.list(r'\\?\C:\Notes', r'C:\Notes'), throwsStateError);
    final verbatimDriveListed = await CanvasFolder.list(r'\\?\C:\Notes', r'\\?\C:\Notes');
    expect(verbatimDriveListed.map((e) => e.name).toList(), ['v']);
  }));

  test('supports Linux filenames and folders that hold a backslash', () async {
    if (Platform.isWindows) return;
    final temp = await Directory.systemTemp.createTemp('canvelis-posix-bs-');
    final notes = Directory('${temp.path}/notes')..createSync();
    final cache = Directory('${temp.path}/cache')..createSync();
    addTearDown(() => temp.delete(recursive: true));

    final bsFolder = Directory('${notes.path}/dir\\sub')..createSync();
    final bytes = await validBytes();
    final bsFile = File('${notes.path}/a\\b.cnvl')..writeAsBytesSync(bytes);
    File('${bsFolder.path}/note.cnvl').writeAsBytesSync(bytes);

    final rootEntries = await CanvasFolder.list(notes.path, notes.path);
    expect(rootEntries.map((e) => (e.name, e.kind)).toList(), [
      (r'dir\sub', FolderEntryKind.folder),
      (r'a\b', FolderEntryKind.canvas),
    ]);
    expect(CanvasFolder.titleFromPath(bsFile.path), r'a\b');
    expect(CanvasFolder.relativePathInRoot(notes.path, '${bsFolder.path}/note.cnvl'), r'dir\sub/note.cnvl');
    expect(
      LibraryPaths.joinRelative(notes.path, r'dir\sub/note.cnvl'),
      '${bsFolder.path}/note.cnvl',
    );

    final preview = await PreviewCache(cacheDirectory: cache.path).getPreview(bsFile.path);
    expect(preview.status, PreviewStatus.ready);

    final moved = await CanvasFolder.moveEntry(notes.path, bsFile.path, bsFolder.path);
    expect(moved.finalName, r'a\b.cnvl');
    final copied = await CanvasFolder.copyEntry(notes.path, moved.path, notes.path);
    expect(copied.finalName, r'a\b.cnvl');

    final store = makeTrash();
    final trashed = await store.moveToTrash(notes.path, moved.path);
    expect(trashed.storedName, r'a\b.cnvl');
    expect(trashed.originalParentRel, r'dir\sub');
    final items = await store.list(notes.path);
    expect(items.single.displayName, r'a\b');
    final restored = await store.restore(notes.path, trashed.id);
    expect(restored.finalName, r'a\b.cnvl');
    expect(File('${bsFolder.path}/a\\b.cnvl').existsSync(), isTrue);

    final renamed = await CanvasFolder.renameFolder(notes.path, bsFolder.path, 'Plain');
    expect(renamed, '${notes.path}/Plain');
    final matches = await CanvasFolder.search(notes.path, notes.path, r'a\b', searchAll: true);
    expect(matches.map((m) => m.name).toList(), [r'a\b', r'a\b']);
  });

  test('throws FileSystemException for missing paths under a linked canvas root', () async {
    if (Platform.isWindows) return;
    final temp = await Directory.systemTemp.createTemp('canvelis-ln-missing-');
    addTearDown(() => temp.delete(recursive: true));

    final real = Directory('${temp.path}/real')..createSync();
    Directory('${real.path}/Sub').createSync();
    final link = Link('${temp.path}/ln')..createSync(real.path);

    await expectLater(
      CanvasFolder.list(link.path, '${link.path}/Gone'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      TrashStore().moveToTrash(link.path, '${link.path}/Gone/a.cnvl'),
      throwsA(isA<FileSystemException>()),
    );
    await expectLater(
      CanvasFolder.moveEntry(link.path, '${link.path}/Sub', '${link.path}/Gone'),
      throwsA(isA<FileSystemException>()),
    );
  });
}
