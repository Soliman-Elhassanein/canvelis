import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

class _StubPreviewCache extends PreviewCache {
  _StubPreviewCache({required super.cacheDirectory, this.onRequest});

  final Future<PreviewResult> Function(String path)? onRequest;

  @override
  Future<PreviewResult> getPreview(
    String canvasPath, {
    HighlighterOverlap overlap = HighlighterOverlap.blend,
    String? title,
  }) => onRequest?.call(canvasPath) ?? Future.value(const PreviewResult(status: PreviewStatus.blank));
}

Future<Uint8List> _sampleCanvasBytes() async {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.frame(width: 1000, height: 1292, frameIntervalUs: BigInt.from(16_667));
  core.pointerDown(id: BigInt.one, x: 180, y: 240, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 600, y: 520, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  return core.saveDocument(canvasId: LocalStore.newCanvasId());
}

FolderEntry _entry(
  String name,
  DateTime modified, {
  String? path,
  FolderEntryKind kind = FolderEntryKind.canvas,
  String? reason,
}) => FolderEntry(name: name, path: path ?? '/lib/$name.cnvl', kind: kind, modified: modified, reason: reason);

List<FolderEntry> _thousandEntries(DateTime base) {
  final out = <FolderEntry>[
    for (var i = 0; i < 4; i++) _entry('Folder $i', base.add(Duration(minutes: i)), path: '/lib/Folder $i', kind: FolderEntryKind.folder),
    _entry('tie_same', base, path: '/lib/b/tie_same.cnvl'),
    _entry('tie_same', base, path: '/lib/a/tie_same.cnvl'),
    _entry('Tie_eq', base),
    _entry('tie_eq', base),
    _entry('State_corrupt', base, kind: FolderEntryKind.corrupt),
    _entry('State_locked', base, kind: FolderEntryKind.cantAccess, reason: 'no permission'),
    _entry('State_newer', base, kind: FolderEntryKind.newerVersion, reason: "Can't open: made by a newer version"),
  ];
  for (var i = 0; out.length < 1000; i++) {
    final p = i.toString().padLeft(3, '0');
    out.add(_entry('Item_$p', base.add(Duration(seconds: i * 2))));
    if (out.length < 1000) out.add(_entry('item_$p', base.add(Duration(seconds: i * 2 + 1))));
  }
  return out;
}

Future<void> _switchSort(WidgetTester tester, String from, String to) async {
  await tester.tap(find.text(from));
  await tester.pump(const Duration(milliseconds: 400));
  await tester.tap(find.text(to).last);
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 400));
}

String _formatModified(DateTime dt) {
  final l = dt.toLocal();
  String p(int n) => n.toString().padLeft(2, '0');
  return '${l.year.toString().padLeft(4, '0')}-${p(l.month)}-${p(l.day)} ${p(l.hour)}:${p(l.minute)}';
}

Future<VoidCallback> _mountDesk(
  WidgetTester tester, {
  required String rootPath,
  required DeviceSettings settings,
  required PreviewCache previews,
  Size size = const Size(1440, 1500),
}) async {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.reset);
  var refreshToken = 0;
  late StateSetter rebuild;
  await tester.pumpWidget(StatefulBuilder(builder: (context, setState) {
    rebuild = setState;
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: CanvelisTheme.light(),
      home: CanvasesScreen(
        rootPath: rootPath,
        settings: settings,
        previewCache: previews,
        refreshToken: refreshToken,
        onOpenCanvas: (_, {origin}) async {},
        onNewCanvas: (_) async {},
        onOpenFile: () async {},
        onSettingsChanged: (s) async => s,
        onPickFolder: () async => null,
        onRootMissing: () {},
      ),
    );
  }));
  return () => rebuild(() => refreshToken++);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;
  late Directory folder;
  late Directory cacheDir;
  late Uint8List validBytes;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-desk-listing-');
    folder = Directory('${root.path}/Canvases')..createSync();
    cacheDir = Directory('${root.path}/cache')..createSync();
    validBytes = await _sampleCanvasBytes();
    addTearDown(() async {
      if (Platform.isLinux && root.existsSync()) {
        for (final entity in root.listSync(recursive: true, followLinks: false)) {
          if (entity is Directory) await Process.run('chmod', ['700', entity.path]);
        }
      }
      if (root.existsSync()) await root.delete(recursive: true);
    });
  });

  test('DeskListing reuses 1000-item order by identity, preserves deterministic ties, and invalidates via table', () {
    final base = DateTime.utc(2026, 6, 1, 12, 0);
    final entries = _thousandEntries(base);
    final recentEntries = [entries.last, entries[4]];
    final listing = DeskListing();
    ({List<FolderEntry> folders, List<FolderEntry> canvases}) run(
      List<FolderEntry> input, {
      bool loading = false,
      bool recent = false,
      bool trash = false,
      bool byName = true,
    }) => listing.resolve(
      entries: input,
      recentEntries: recentEntries,
      loading: loading,
      recent: recent,
      trash: trash,
      byName: byName,
    );

    final first = run(entries);
    var avoidedSorts = 0;
    for (var i = 1; i < 1000; i++) {
      final next = run(entries);
      expect(identical(next.canvases, first.canvases), isTrue);
      expect(identical(next.folders, first.folders), isTrue);
      avoidedSorts++;
    }
    expect(first.folders, hasLength(4));
    expect(first.canvases, hasLength(996));

    int compare(FolderEntry a, FolderEntry b) {
      final ci = a.name.toLowerCase().compareTo(b.name.toLowerCase());
      if (ci != 0) return ci;
      final t = b.modified.compareTo(a.modified);
      if (t != 0) return t;
      final exact = a.name.compareTo(b.name);
      return exact != 0 ? exact : a.path.compareTo(b.path);
    }

    for (var i = 1; i < first.canvases.length; i++) {
      expect(compare(first.canvases[i - 1], first.canvases[i]), lessThan(0));
    }
    final reversed = DeskListing().resolve(
      entries: entries.reversed.toList(),
      recentEntries: recentEntries,
      loading: false,
      recent: false,
      trash: false,
      byName: true,
    );
    expect(reversed.canvases.map((e) => e.path).toList(), first.canvases.map((e) => e.path).toList());

    final recentRes = run(entries, recent: true);
    expect(recentRes.folders, isEmpty);
    expect(identical(recentRes.canvases, recentEntries), isTrue);
    expect(identical(run(entries, loading: true, recent: true).canvases, recentEntries), isTrue);
    expect(run(entries, loading: true).canvases, isEmpty);
    expect(run(entries, trash: true).canvases, isEmpty);

    run(entries, byName: false);
    expect(identical(run(entries).canvases, first.canvases), isTrue);
    avoidedSorts++;

    final cloned = [for (final e in entries) _entry(e.name, e.modified, path: e.path, kind: e.kind, reason: e.reason)];
    expect(identical(run(cloned).canvases, first.canvases), isTrue);
    expect(identical(run(cloned).canvases, first.canvases), isTrue);
    avoidedSorts += 2;

    var current = List<FolderEntry>.of(cloned);
    var target = current[4];
    var prev = first;
    List<FolderEntry> replace(FolderEntry next) => List<FolderEntry>.of(current)..[4] = target = next;
    final cases = <(String, List<FolderEntry>)>[
      ('modified', replace(_entry(target.name, target.modified.add(const Duration(seconds: 10)), path: target.path, kind: target.kind, reason: target.reason))),
      ('name', replace(_entry('${target.name}_renamed', target.modified, path: target.path, kind: target.kind, reason: target.reason))),
      ('path', replace(_entry(target.name, target.modified, path: '/lib/moved/tie_same.cnvl', kind: target.kind, reason: target.reason))),
      ('kind', replace(_entry(target.name, target.modified, path: target.path, kind: FolderEntryKind.corrupt, reason: target.reason))),
      ('reason', replace(_entry(target.name, target.modified, path: target.path, kind: target.kind, reason: 'changed'))),
      ('added', [...current, _entry('Extra', base)]),
      ('removed', current.sublist(0, current.length - 1)),
    ];
    for (final (label, next) in cases) {
      final res = run(next);
      expect(identical(res.canvases, prev.canvases), isFalse, reason: label);
      expect(identical(run(next).canvases, res.canvases), isTrue, reason: '$label reuse');
      current = next;
      prev = res;
    }

    final emptied = run(const []);
    expect(emptied.canvases, isEmpty);
    final recovered = run(entries);
    expect(identical(recovered.canvases, prev.canvases), isFalse);
    expect(recovered.canvases, hasLength(996));

    final small = DeskListing();
    final empty0 = small.resolve(entries: const [], recentEntries: const [], loading: false, recent: false, trash: false, byName: true);
    final single = [entries[4]];
    final one = small.resolve(entries: single, recentEntries: const [], loading: false, recent: false, trash: false, byName: true);
    expect(empty0.canvases, isEmpty);
    expect(identical(small.resolve(entries: single, recentEntries: const [], loading: false, recent: false, trash: false, byName: true).canvases, one.canvases), isTrue);

    debugPrint('DESK_LISTING_UNIT items=1000 avoidedSorts=$avoidedSorts');
  });

  testWidgets('1000-canvas Name A-Z listing preserves deterministic ties on Linux', (tester) async {
    final base = DateTime.utc(2026, 6, 1, 12, 0);
    await tester.runAsync(() async {
      for (var i = 0; i < 500; i++) {
        final p = i.toString().padLeft(3, '0');
        File('${folder.path}/Item_$p.cnvl')
          ..writeAsBytesSync(validBytes)
          ..setLastModifiedSync(base.add(Duration(seconds: i * 2)));
        File('${folder.path}/item_$p.cnvl')
          ..writeAsBytesSync(validBytes)
          ..setLastModifiedSync(base.add(Duration(seconds: i * 2 + 1)));
      }
    });

    await _mountDesk(
      tester,
      rootPath: folder.path,
      settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
      previews: _StubPreviewCache(cacheDirectory: cacheDir.path),
    );
    await pumpUntilFound(tester, find.text('item_499'));
    await tester.tap(find.byTooltip('List view'));
    await tester.pump();
    await _switchSort(tester, 'Last edited', 'Name A–Z');
    await pumpUntilFound(tester, find.text('item_000'));
    await tester.tap(find.byTooltip('Grid view'));
    await tester.pump();
    await tester.tap(find.byTooltip('List view'));
    await tester.pump();

    for (var i = 0; i < 6; i++) {
      final p = i.toString().padLeft(3, '0');
      expect(tester.getTopLeft(find.text('item_$p')).dy, lessThan(tester.getTopLeft(find.text('Item_$p')).dy), reason: 'pair $p');
    }
    await tester.pumpWidget(const SizedBox.shrink());
  }, skip: !Platform.isLinux);

  testWidgets('1000-canvas Desk stays ordered across preview rebuilds, view/tab/sort toggles, resizes, reloads and external edits', (tester) async {
    final base = DateTime.utc(2026, 6, 1, 12, 0);
    await tester.runAsync(() async {
      for (var i = 0; i < 1000; i++) {
        File('${folder.path}/Canvas ${i.toString().padLeft(4, '0')}.cnvl')
          ..writeAsBytesSync(validBytes)
          ..setLastModifiedSync(base.add(Duration(seconds: i)));
      }
    });

    final pending = <Completer<PreviewResult>>[];
    String? lastPath;
    var closing = false;
    final previews = _StubPreviewCache(
      cacheDirectory: cacheDir.path,
      onRequest: (path) {
        lastPath = path;
        if (closing) return Future.value(const PreviewResult(status: PreviewStatus.blank));
        final gate = Completer<PreviewResult>();
        pending.add(gate);
        return gate.future;
      },
    );
    void drain() {
      while (pending.isNotEmpty) {
        pending.removeAt(0).complete(const PreviewResult(status: PreviewStatus.blank));
      }
    }
    addTearDown(() {
      closing = true;
      drain();
    });

    final refresh = await _mountDesk(
      tester,
      rootPath: folder.path,
      settings: DeviceSettings(canvasFolder: folder.path, penPopupShown: true),
      previews: previews,
      size: const Size(1440, 900),
    );
    await pumpUntilFound(tester, find.text('Canvas 0999'));
    await _switchSort(tester, 'Last edited', 'Name A–Z');
    await pumpUntilFound(tester, find.text('Canvas 0000'));

    for (var i = 0; i < 50; i++) {
      await pumpUntil(tester, () => pending.isNotEmpty, waitingFor: 'preview $i');
      pending.removeAt(0).complete(const PreviewResult(status: PreviewStatus.blank));
      await tester.pump();
    }
    await tester.tap(find.byTooltip('List view'));
    await tester.pump();
    await tester.tap(find.byTooltip('Grid view'));
    await tester.pump();
    tester.view.physicalSize = const Size(820, 900);
    await tester.pump();
    tester.view.physicalSize = const Size(1440, 900);
    await tester.pump();
    await tester.tap(find.text('Recent'));
    await tester.pump();
    await tester.tap(find.text('All canvases'));
    await tester.pump();
    await _switchSort(tester, 'Name A–Z', 'Last edited');
    await _switchSort(tester, 'Last edited', 'Name A–Z');

    lastPath = null;
    refresh();
    drain();
    await pumpUntil(tester, () => lastPath == '${folder.path}/Canvas 0000.cnvl', waitingFor: 'no-op reload');
    expect(find.text('Canvas 0000'), findsOneWidget);
    expect(tester.takeException(), isNull);

    final editedTime = DateTime(2027, 1, 1, 12, 0);
    final edited = File('${folder.path}/Canvas 0500.cnvl');
    await tester.runAsync(() async => edited.setLastModifiedSync(editedTime));
    lastPath = null;
    refresh();
    drain();
    await pumpUntil(tester, () => lastPath == '${folder.path}/Canvas 0000.cnvl', waitingFor: 'external edit reload');
    await _switchSort(tester, 'Name A–Z', 'Last edited');
    final card500 = find.byKey(ValueKey('desk-sheet-${edited.path}'));
    expect(find.descendant(of: card500, matching: find.text(_formatModified(editedTime))), findsOneWidget);
    expect(find.text('Canvas 0500'), findsOneWidget);

    closing = true;
    drain();
    await tester.pumpWidget(const SizedBox.shrink());
  });

  testWidgets('empty library, tabs, filters, recent order, external edits and recovery', (tester) async {
    final refresh = await _mountDesk(
      tester,
      rootPath: folder.path,
      settings: DeviceSettings(
        canvasFolder: folder.path,
        penPopupShown: true,
        recent: const [RecentCanvas(id: 'b', path: 'Beta.cnvl'), RecentCanvas(id: 'a', path: 'Alpha.cnvl')],
      ),
      previews: _StubPreviewCache(cacheDirectory: cacheDir.path),
    );
    await pumpUntilFound(tester, find.text('No canvases here yet'));

    final alpha = File('${folder.path}/Alpha.cnvl');
    final beta = File('${folder.path}/Beta.cnvl');
    final broken = File('${folder.path}/Broken.cnvl');
    final sub = Directory('${folder.path}/Sub');
    final alphaOld = DateTime(2026, 6, 15, 10, 0);
    final betaTime = DateTime(2026, 6, 15, 10, 10);
    final alphaNew = DateTime(2026, 6, 15, 10, 20);
    await tester.runAsync(() async {
      sub.createSync();
      File('${sub.path}/Nested.cnvl').writeAsBytesSync(validBytes, flush: true);
      alpha..writeAsBytesSync(validBytes, flush: true)..setLastModifiedSync(alphaOld);
      beta..writeAsBytesSync(validBytes, flush: true)..setLastModifiedSync(betaTime);
      broken..writeAsBytesSync(utf8.encode('bad'), flush: true)..setLastModifiedSync(DateTime(2026, 6, 15, 10, 5));
    });

    double dyOf(String text) => tester.getTopLeft(find.text(text)).dy;
    refresh();
    await pumpUntilFound(tester, find.text('Alpha'));
    await tester.tap(find.byTooltip('List view'));
    await tester.pump();
    expect(find.text('Folders'), findsOneWidget);
    expect(dyOf('Beta'), lessThan(dyOf('Broken')));
    expect(dyOf('Broken'), lessThan(dyOf('Alpha')));

    await _switchSort(tester, 'Last edited', 'Name A–Z');
    expect(dyOf('Alpha'), lessThan(dyOf('Beta')));
    expect(dyOf('Beta'), lessThan(dyOf('Broken')));

    await tester.tap(find.text('Recent'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('desk-recent-row')));
    expect(find.text('Folders'), findsNothing);
    expect(dyOf('Beta'), lessThan(dyOf('Alpha')));

    await tester.tap(find.byTooltip('Trash'));
    await pumpUntilFound(tester, find.text('Trash is empty'));
    await tester.tap(find.text('All canvases'));
    await pumpUntilFound(tester, find.text('Alpha'));
    expect(dyOf('Alpha'), lessThan(dyOf('Beta')));
    expect(dyOf('Beta'), lessThan(dyOf('Broken')));

    await tester.runAsync(() async {
      alpha..writeAsBytesSync(validBytes, flush: true)..setLastModifiedSync(alphaNew);
      beta..writeAsBytesSync(utf8.encode('bad'), flush: true)..setLastModifiedSync(betaTime);
    });
    refresh();
    final betaCard = find.byKey(ValueKey('desk-sheet-${beta.path}'));
    await pumpUntilFound(tester, find.descendant(of: betaCard, matching: find.text('Corrupt')));
    expect(dyOf('Alpha'), lessThan(dyOf('Beta')));
    expect(dyOf('Beta'), lessThan(dyOf('Broken')));

    await _switchSort(tester, 'Name A–Z', 'Last edited');
    expect(dyOf('Alpha'), lessThan(dyOf('Beta')));
    expect(find.descendant(of: find.byKey(ValueKey('desk-sheet-${alpha.path}')), matching: find.text(_formatModified(alphaNew))), findsOneWidget);

    await tester.runAsync(() async => beta..writeAsBytesSync(validBytes, flush: true)..setLastModifiedSync(betaTime));
    refresh();
    await pumpUntilGone(tester, find.descendant(of: betaCard, matching: find.text('Corrupt')));

    await tester.tap(find.text('Sub'));
    await pumpUntilFound(tester, find.text('Nested'));
    await tester.runAsync(() async => sub.deleteSync(recursive: true));
    refresh();
    await pumpUntilFound(tester, find.text('Alpha'));
    expect(find.text('Beta'), findsOneWidget);

    if (Platform.isLinux) {
      final locked = Directory('${folder.path}/LockedSub');
      await tester.runAsync(() async {
        locked.createSync();
        File('${locked.path}/Inside.cnvl').writeAsBytesSync(validBytes, flush: true);
      });
      refresh();
      await pumpUntilFound(tester, find.text('LockedSub'));
      await tester.tap(find.text('LockedSub'));
      await pumpUntilFound(tester, find.text('Inside'));
      expect((await tester.runAsync(() => Process.run('chmod', ['000', locked.path])))!.exitCode, 0);
      refresh();
      await pumpUntilFound(tester, find.text('No canvases here yet'));
      expect((await tester.runAsync(() => Process.run('chmod', ['700', locked.path])))!.exitCode, 0);
      refresh();
      await pumpUntilFound(tester, find.text('Inside'));
    }

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
