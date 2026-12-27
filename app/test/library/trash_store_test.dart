import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory canvasRoot;
  late Directory outside;
  late DateTime clock;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-trash-');
    canvasRoot = Directory('${root.path}/Canvases')..createSync();
    outside = Directory('${root.path}/Outside')..createSync();
    clock = DateTime.utc(2026, 12, 1, 12, 0, 0);
    addTearDown(() => root.delete(recursive: true));
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });

  TrashStore makeStore() => TrashStore(now: () => clock);

  Future<Uint8List> sampleBytes() async {
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.from(16_667));
    core.pointerDown(id: BigInt.one, x: 100, y: 100, tUs: BigInt.zero);
    core.pointerUp(id: BigInt.one, tUs: BigInt.from(100));
    return core.saveDocument(canvasId: LocalStore.newCanvasId());
  }

  test('an unused recording moves to Trash and restores to Sounds', () async {
    final store = makeStore();
    clock = DateTime.now();
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.from(16_667));
    final id = core.addRecorder()!;
    final (key, name) = core.newSoundName();
    final sound = File('${CanvasFolder.soundFolder(canvasRoot.path)}/$name')..createSync(recursive: true);
    sound.setLastModifiedSync(clock.subtract(const Duration(days: 2)));
    expect(core.setRecorderSound(id: id, key: key, samples: BigInt.from(48000)), isTrue);
    expect(core.recorderSound(id: id), (name, BigInt.from(48000)));
    final canvas = File('${canvasRoot.path}/Notes.cnvl')..writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
    final trashed = await store.moveToTrash(canvasRoot.path, canvas.path);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(sound.existsSync(), isTrue);
    await store.deletePermanently(canvasRoot.path, trashed.id);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(sound.existsSync(), isFalse);
    final item = (await store.list(canvasRoot.path)).single;
    expect((item.kind, item.originalParentRel), (TrashItemKind.sound, 'Sounds'));
    await store.restore(canvasRoot.path, item.id);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(sound.existsSync(), isTrue);
  });

  test('a copied PDF stays while a canvas in the library or the Trash uses it, then goes to the Trash', () async {
    final store = makeStore();
    final pdf = File('${canvasRoot.path}/PDFs/Physics 0123abcd.pdf')..createSync(recursive: true);
    void age() => pdf.setLastModifiedSync(DateTime.now().subtract(const Duration(days: 2)));
    age();
    core.loadScene(seed: BigInt.zero, strokes: 0);
    core.frame(width: 800, height: 600, frameIntervalUs: BigInt.from(16_667));
    core.addPdf(name: 'Physics', original: false, link: 'Physics 0123abcd.pdf', pages: [(0, 1)], rect: [0, 0, 400, 400]);
    final canvas = File('${canvasRoot.path}/Notes.cnvl')..writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
    Directory('${canvasRoot.path}/Lessons').createSync();
    final copy = await CanvasFolder.copyEntry(canvasRoot.path, canvas.path, '${canvasRoot.path}/Lessons');

    await store.deletePermanently(canvasRoot.path, (await store.moveToTrash(canvasRoot.path, canvas.path)).id);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(pdf.existsSync(), isTrue);
    final trashed = await store.moveToTrash(canvasRoot.path, copy.path);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(pdf.existsSync(), isTrue);
    await store.deletePermanently(canvasRoot.path, trashed.id);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(pdf.existsSync(), isFalse);

    final item = (await store.list(canvasRoot.path)).single;
    expect((item.kind, item.displayName, item.originalParentRel), (TrashItemKind.pdf, 'Physics', 'PDFs'));
    clock = DateTime.now();
    await store.restore(canvasRoot.path, item.id);
    await store.trashUnusedMedia(canvasRoot.path);
    expect(pdf.existsSync(), isTrue);
    age();
    await store.trashUnusedMedia(canvasRoot.path);
    expect(pdf.existsSync(), isFalse);
  });

  test('deletes canvas and folder into Trash, excludes from listing/search, and restores collisions', () async {
    final store = makeStore();
    final physics = Directory('${canvasRoot.path}/Physics')..createSync();
    final nested = Directory('${physics.path}/Drafts')..createSync();
    final bytes = await sampleBytes();
    final note = File('${nested.path}/Waves.cnvl')..writeAsBytesSync(bytes);
    final rootNote = File('${canvasRoot.path}/Notes.cnvl')..writeAsBytesSync(bytes);

    final deletedRoot = await store.moveToTrash(canvasRoot.path, rootNote.path);
    clock = clock.add(const Duration(minutes: 1));
    await store.moveToTrash(canvasRoot.path, physics.path);

    final secondNote = File('${canvasRoot.path}/Notes.cnvl')..writeAsBytesSync(bytes);
    clock = clock.add(const Duration(minutes: 1));
    final deletedSecond = await store.moveToTrash(canvasRoot.path, secondNote.path);

    expect(await CanvasFolder.list(canvasRoot.path, canvasRoot.path), isEmpty);
    expect(await CanvasFolder.search(canvasRoot.path, canvasRoot.path, 'notes', searchAll: true), isEmpty);

    final items = await store.list(canvasRoot.path);
    expect(items.length, 3);
    expect(items.first.id, deletedSecond.id);
    expect(items[1].kind, TrashItemKind.folder);
    expect(items[1].originalLocationLabel, 'Canvases');
    expect(items.first.expiryLabel, '30 days left');

    final r1 = await store.restore(canvasRoot.path, deletedRoot.id);
    final r2 = await store.restore(canvasRoot.path, deletedSecond.id);
    expect(r1.finalName, 'Notes.cnvl');
    expect(r2.finalName, 'Notes 2.cnvl');
    expect(r2.renamedOnCollision, isTrue);

    final rFolder = await store.restore(canvasRoot.path, items[1].id);
    expect(rFolder.finalName, 'Physics');
    expect(File('${physics.path}/Drafts/Waves.cnvl').readAsBytesSync(), bytes);
    expect(note.existsSync(), isTrue);
  });

  test('recreates deleted parent folders on restore even if parent was renamed', () async {
    final store = makeStore();
    final math = Directory('${canvasRoot.path}/Math')..createSync();
    final algebra = File('${math.path}/Algebra.cnvl')..writeAsBytesSync(await sampleBytes());

    final trashed = await store.moveToTrash(canvasRoot.path, algebra.path);
    expect(trashed.originalLocationLabel, 'Canvases / Math');

    await CanvasFolder.renameFolder(canvasRoot.path, math.path, 'Calculus');
    expect(Directory('${canvasRoot.path}/Math').existsSync(), isFalse);

    await store.restore(canvasRoot.path, trashed.id);
    expect(File('${canvasRoot.path}/Math/Algebra.cnvl').existsSync(), isTrue);
    expect(Directory('${canvasRoot.path}/Calculus').existsSync(), isTrue);
  });

  test('enforces exact 30-day expiry boundaries and handles clock skew backward', () async {
    final store = makeStore();
    final a = File('${canvasRoot.path}/Day0.cnvl')..writeAsBytesSync(await sampleBytes());
    final t0 = await store.moveToTrash(canvasRoot.path, a.path);

    var items = await store.list(canvasRoot.path);
    expect(items.single.daysLeft, 30);
    expect(items.single.expiryLabel, '30 days left');

    clock = clock.subtract(const Duration(days: 5));
    items = await store.list(canvasRoot.path);
    expect(items.single.id, t0.id);
    expect(items.single.daysLeft, 30);

    clock = t0.deletedAtUtc.add(const Duration(days: 29, hours: 23));
    items = await store.list(canvasRoot.path);
    expect(items.single.daysLeft, 1);
    expect(items.single.expiryLabel, '1 day left');

    clock = t0.deletedAtUtc.add(const Duration(days: 30));
    items = await store.list(canvasRoot.path);
    expect(items.length, 1);
    expect(items.single.daysLeft, 0);
    expect(items.single.expiryLabel, 'Expires today');

    final newer = File('${canvasRoot.path}/Recent.cnvl')..writeAsBytesSync(await sampleBytes());
    await store.moveToTrash(canvasRoot.path, newer.path);
    clock = t0.deletedAtUtc.add(const Duration(days: 30, seconds: 1));
    items = await store.list(canvasRoot.path);
    expect(items.map((i) => i.displayName).toList(), ['Recent']);
  });

  test('recovers orphaned container without metadata and cleans dangling metadata', () async {
    final store = makeStore();
    final orphanDir = Directory('${canvasRoot.path}/.canvelis-trash/items/1700000000000-abcd1234')
      ..createSync(recursive: true);
    File('${orphanDir.path}/Orphan.cnvl').writeAsBytesSync(await sampleBytes());

    File('${canvasRoot.path}/.canvelis-trash/1700000000000-deadbeef.meta.json').writeAsStringSync(
      '{"version":1,"id":"1700000000000-deadbeef","kind":"canvas","storedName":"Ghost.cnvl","displayName":"Ghost","originalParentRel":"","deletedAtUtc":"${clock.toIso8601String()}"}',
    );

    final items = await store.list(canvasRoot.path);
    expect(items.map((i) => i.displayName).toList(), ['Orphan']);
    expect(
      File('${canvasRoot.path}/.canvelis-trash/1700000000000-deadbeef.meta.json').existsSync(),
      isFalse,
    );

    await store.restore(canvasRoot.path, '1700000000000-abcd1234');
    expect(File('${canvasRoot.path}/Orphan.cnvl').existsSync(), isTrue);
  });

  test('permanent delete and Empty Trash unlink symlinks without touching external targets', () async {
    final store = makeStore();
    final keepOutside = File('${outside.path}/Important.cnvl')..writeAsBytesSync(await sampleBytes());

    final folder = Directory('${canvasRoot.path}/ToDelete')..createSync();
    File('${folder.path}/Local.cnvl').writeAsBytesSync(await sampleBytes());
    Link('${folder.path}/ExternalLink').createSync(outside.path);

    final extra = File('${canvasRoot.path}/Single.cnvl')..writeAsBytesSync(await sampleBytes());

    final trashedFolder = await store.moveToTrash(canvasRoot.path, folder.path);
    await store.moveToTrash(canvasRoot.path, extra.path);
    expect(await store.count(canvasRoot.path), 2);

    await store.deletePermanently(canvasRoot.path, trashedFolder.id);
    expect(await store.count(canvasRoot.path), 1);
    expect(keepOutside.existsSync(), isTrue);

    expect(await store.emptyTrash(canvasRoot.path), 1);
    expect(await store.count(canvasRoot.path), 0);
    expect(keepOutside.existsSync(), isTrue);
  });
}
