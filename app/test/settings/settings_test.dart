import 'dart:convert';
import 'dart:io';

import 'package:canvelis/app_directories.dart';
import 'package:canvelis/canvas/adapters/local_store_io.dart' as platform;
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show SelectMode, ShapeKind;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-settings-');
    addTearDown(() => root.delete(recursive: true));
  });

  test('saved themes reopen with the selected mode and leave drawing colours alone', () async {
    const initial = DeviceSettings(themeChoice: ThemeChoice.dark, penColor: 0xff012345);
    final library = initial.themes.select('Arctic').customize(initial.themes.select('Arctic').current);
    await SettingsStore(directory: root.path).save(initial.copyWith(themes: library));
    final loaded = await SettingsStore(directory: root.path).load();
    expect(loaded.themes.toJson(), library.toJson());
    expect(loaded.themeChoice, ThemeChoice.dark);
    expect(loaded.penColor, initial.penColor);
  });

  test('compact restores the legacy header choice across restarts', () async {
    expect(DeviceSettings.fromJson({}).layout, CanvasLayout.full);
    for (final hidden in [true, false]) {
      final legacy = DeviceSettings.fromJson({'keepHeaderHidden': hidden});
      expect(legacy.layout, hidden ? CanvasLayout.hideHeader : CanvasLayout.full);
      await SettingsStore(directory: root.path).save(legacy.withLayout(CanvasLayout.compact));
      final restarted = await SettingsStore(directory: root.path).load();
      expect(restarted.layout, CanvasLayout.compact);
      expect(restarted.withLayout(restarted.fullLayout).layout, legacy.layout);
    }
  });

  test('picked colors survive restart without changing saved colors or legacy reads', () async {
    for (final palette in <List<int>?>[null, [], [0xFF123456]]) {
      final next = DeviceSettings(penPalette: palette, highlighterPalette: palette,
          penColor: 0xFF010203, ballpointColor: 0xFF040506, dashedColor: 0xFF070809, highlighterColor: 0xFFAABBCC);
      await SettingsStore(directory: root.path).save(next);
      final read = await SettingsStore(directory: root.path).load();
      expect(read.penPalette, palette);
      expect(read.highlighterPalette, palette);
      for (final pen in PenKind.values) {
        expect(read.colorFor(pen), next.colorFor(pen));
      }
      expect(read.highlighterColor, next.highlighterColor);
    }
    final old = DeviceSettings.fromJson({'paletteVersion': 2, 'penColor': 0xFF010203});
    expect(old.penColor, DrawingPresets.darkInk);
    expect(DeviceSettings.fromJson({'paletteVersion': 2, 'penPalette': [], 'penColor': 0xFF010203}).penColor, 0xFF010203);
  });

  test('old pen settings seed all pens and switching survives a restart', () async {
    final old = DeviceSettings.fromJson({'penColor': 0xFFD93025, 'penWidth': 5.0});
    expect((old.penKind, old.penColor, old.penWidth), (PenKind.fountain, 0xFFD93025, 5.0));
    final ball = old.copyWith(penKind: PenKind.ballpoint);
    expect((ball.penColor, ball.penWidth), (0xFFD93025, 5.0));
    await SettingsStore(directory: root.path).save(ball.copyWith(ballpointColor: 0xFF1E64E8, ballpointWidth: 8));
    final saved = await SettingsStore(directory: root.path).load();
    expect((saved.penKind, saved.penColor, saved.penWidth), (PenKind.ballpoint, 0xFF1E64E8, 8.0));
    expect((saved.dashedColor, saved.dashedWidth, saved.shapeDashed), (0xFFD93025, 5.0, false));
    await SettingsStore(directory: root.path).save(saved.copyWith(
      penKind: PenKind.dashed, dashedColor: 0xFF202020, dashedWidth: 3, shapeDashed: true,
    ));
    final dashed = await SettingsStore(directory: root.path).load();
    expect((dashed.penKind, dashed.penColor, dashed.penWidth), (PenKind.dashed, 0xFF202020, 3.0));
    expect(dashed.copyWith(penKind: PenKind.ballpoint).shapeDashed, isTrue);
    expect(dashed.copyWith(shapeDashed: false).penKind, PenKind.dashed);
    expect((dashed.ballpointColor, dashed.ballpointWidth), (0xFF1E64E8, 8.0));
    final fountain = dashed.copyWith(penKind: PenKind.fountain);
    expect((fountain.penColor, fountain.penWidth), (0xFFD93025, 5.0));
  });

  test('old settings retain the effective finger mode and new choices survive before pen setup', () {
    for (final shown in [false, true]) {
      for (final pan in [false, true]) {
        final old = DeviceSettings.fromJson({'penPopupShown': shown, 'fingerToPan': pan});
        expect(old.fingerToPan, shown && pan);
        final saved = old.copyWith(fingerToPan: pan).toJson();
        expect(saved['fingerToPan'], pan);
        expect(DeviceSettings.fromJson(saved).fingerToPan, pan);
        expect(DeviceSettings.fromJson(saved).penPopupShown, shown);
      }
    }
  });

  test('defaults match clarify-questions and restart keeps defaults and per-canvas overrides', () async {
    final store = SettingsStore(directory: root.path);
    final initial = await store.load();
    expect(initial.canvasFolder, isNull);
    expect(initial.defaultToolPosition, isNull);
    expect(initial.palmRejection, isTrue);
    expect(initial.fingerToPan, isFalse);
    expect(initial.penPopupShown, isFalse);
    expect(initial.effectiveDefaultPosition, ToolPosition.bottom);
    expect(initial.themeChoice, ThemeChoice.system);
    expect(initial.recent, isEmpty);
    expect(initial.seenHints, isEmpty);

    const idHex = '00112233445566778899aabbccddeeff';
    final updated = initial.copyWith(
      canvasFolder: '/tmp/Canvases',
      defaultToolPosition: ToolPosition.top,
      palmRejection: false,
      fingerToPan: true,
      penPopupShown: true,
      perCanvasPositions: const {idHex: ToolPosition.right},
    );
    await store.save(updated);

    final reopened = await SettingsStore(directory: root.path).load();
    expect(reopened.canvasFolder, '/tmp/Canvases');
    expect(reopened.defaultToolPosition, ToolPosition.top);
    expect(reopened.palmRejection, isFalse);
    expect(reopened.fingerToPan, isTrue);
    expect(reopened.penPopupShown, isTrue);
    expect(reopened.effectivePosition(canvasIdHex: idHex), ToolPosition.right);
    expect(reopened.effectivePosition(canvasIdHex: 'other'), ToolPosition.top);
  });

  test('settings are kept in the app folder the system reports', () async {
    final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      appDirectoriesChannel,
      (call) async => call.method == 'directories' ? {'data': '${root.path}/data', 'cache': '${root.path}/cache'} : null,
    );
    addTearDown(() {
      messenger.setMockMethodCallHandler(appDirectoriesChannel, null);
      platform.useAppDirectories(data: null, cache: null);
    });

    await locateAppDirectories();
    expect(platform.dataDirectory(), '${root.path}/data');
    await SettingsStore().save(const DeviceSettings(canvasFolder: '/tmp/Canvases', palmRejection: false));

    expect(File('${root.path}/data/settings.json').existsSync(), isTrue);
    expect(platform.cacheDirectory(), '${root.path}/cache');
    final reopened = await SettingsStore().load();
    expect(reopened.canvasFolder, '/tmp/Canvases');
    expect(reopened.palmRejection, isFalse);
  });

  test('app folders keep their usual place when the system reports none', () async {
    final data = platform.dataDirectory();
    final cache = platform.cacheDirectory();
    await locateAppDirectories();
    expect(platform.dataDirectory(), data);
    expect(platform.cacheDirectory(), cache);
  });

  test('corrupt settings file falls back to defaults and stays byte-identical', () async {
    final store = SettingsStore(directory: root.path);
    final corrupt = '{not valid json';
    File(store.path!).writeAsStringSync(corrupt, flush: true);

    final loaded = await store.load();
    expect(loaded.canvasFolder, isNull);
    expect(loaded.palmRejection, isTrue);
    expect(loaded.fingerToPan, isFalse);
    expect(File(store.path!).readAsStringSync(), corrupt);
  });

  test('shape fill and highlighter hold survive restart independently of pen hold and dashes', () async {
    for (final json in [
      <String, Object?>{},
      {'shapeFill': 'yes', 'highlighterHoldToStraighten': 1, 'shapeFillOpacity': -1},
      {'shapeFillOpacity': 101},
      {'shapeFillOpacity': '50'},
    ]) {
      final defaults = DeviceSettings.fromJson(json);
      expect(defaults.shapeFill, isFalse);
      expect(defaults.shapeFillOpacity, 25);
      expect(defaults.highlighterHoldToStraighten, isFalse);
    }
    final enabled = DeviceSettings.fromJson({'shapeFill': true, 'highlighterHoldToStraighten': true});
    await SettingsStore(directory: root.path).save(enabled.copyWith(
      shapeKind: ShapeKind.arrow, shapeDashed: true, holdToStraighten: false, shapeFillOpacity: 50,
    ));
    final restored = await SettingsStore(directory: root.path).load();
    expect(restored.shapeKind, ShapeKind.arrow);
    expect(restored.shapeDashed, isTrue);
    expect(restored.holdToStraighten, isFalse);
    expect(restored.shapeFill, isTrue);
    expect(restored.shapeFillOpacity, 50);
    expect(restored.highlighterHoldToStraighten, isTrue);
  });

  test('pen and highlighter choices survive a restart; bad saved values fall back', () async {
    final store = SettingsStore(directory: root.path);
    final initial = await store.load();
    expect((initial.penColor, initial.penWidth), (0xFF202020, 3.0));
    expect((initial.highlighterColor, initial.highlighterWidth), (0xFFF5C518, 20.0));
    expect(initial.highlighterOverlap, HighlighterOverlap.blend);
    expect(initial.selectMode, SelectMode.lasso);
    expect(initial.holdToErase, isTrue);
    expect((initial.shapeKind, initial.holdToStraighten), (ShapeKind.rectangle, true));
    await store.save(initial.copyWith(penColor: 0xFFD93025, penWidth: 1.5, highlighterColor: 0xFF38BDF8,
      highlighterWidth: 40, highlighterOverlap: HighlighterOverlap.darken, selectMode: SelectMode.rectangle, eraserMode: EraserMode.stroke,
      shapeKind: ShapeKind.arrow, holdToStraighten: false, holdToErase: false));
    final restarted = await SettingsStore(directory: root.path).load();
    expect(restarted.highlighterOverlap, HighlighterOverlap.darken);
    expect(restarted.selectMode, SelectMode.rectangle);
    expect((restarted.shapeKind, restarted.holdToStraighten), (ShapeKind.arrow, false));
    expect(restarted.holdToErase, isFalse);
    expect(restarted.eraserMode, EraserMode.stroke);
    expect((restarted.penColor, restarted.penWidth), (0xFFD93025, 1.5));
    expect((restarted.highlighterColor, restarted.highlighterWidth), (0xFF38BDF8, 40.0));

    DeviceSettings parse(Map<String, Object?> json) => DeviceSettings.fromJson(json);
    final bad = parse({
      'penColor': 0xFF123456, 'penWidth': 'thick',
      'highlighterColor': 'yellow', 'highlighterWidth': 500, 'highlighterOverlap': 'sometimes',
      'selectMode': 'magic',
      'shapeKind': 'magic',
      'holdToStraighten': 'maybe',
      'eraserMode': 'magic',
    });
    expect(bad.highlighterOverlap, HighlighterOverlap.blend);
    expect(bad.selectMode, SelectMode.lasso);
    expect((bad.shapeKind, bad.holdToStraighten), (ShapeKind.rectangle, true));
    expect(bad.holdToErase, isTrue);
    expect(bad.eraserMode, EraserMode.part);
    expect((bad.penColor, bad.penWidth), (0xFF202020, 3.0));
    expect((bad.highlighterColor, bad.highlighterWidth), (0xFFF5C518, 48.0));
    final thin = parse(jsonDecode('{"penWidth": 0.2, "highlighterWidth": 2}') as Map<String, Object?>);
    expect((thin.penWidth, thin.highlighterWidth), (1.0, 8.0));
  });

  test('the last export choice survives a restart; older and unknown values read as missing', () async {
    final store = SettingsStore(directory: root.path);
    final initial = await store.load();
    expect((initial.exportFormat, initial.exportRange), (null, null));
    await store.save(initial.copyWith(exportFormat: ExportFormat.canvelis, exportRange: ExportRange.screen));
    final restarted = await SettingsStore(directory: root.path).load();
    expect((restarted.exportFormat, restarted.exportRange), (ExportFormat.canvelis, ExportRange.screen));

    final older = DeviceSettings.fromJson({'penWidth': 2.0});
    expect((older.exportFormat, older.exportRange, older.exportDirectory), (null, null, null));
    final unknown = DeviceSettings.fromJson({
      'exportFormat': 'gif',
      'exportRange': 7,
      'exportDirectory': 42,
    });
    expect((unknown.exportFormat, unknown.exportRange, unknown.exportDirectory), (null, null, null));
    expect(DeviceSettings.fromJson({'exportDirectory': ''}).exportDirectory, isNull);

    await store.save(restarted.copyWith(exportDirectory: '/tmp/Exports'));
    final withDir = await SettingsStore(directory: root.path).load();
    expect(withDir.exportDirectory, '/tmp/Exports');
  });

  test('overlapping saves serialize without Modified failures and survive a failed save', () async {
    final store = SettingsStore(directory: root.path);
    final base = await store.load();
    await store.save(base);

    final updates = [
      base.copyWith(palmRejection: false),
      base.copyWith(palmRejection: false, fingerToPan: false),
      base.copyWith(palmRejection: false, fingerToPan: false, penColor: 0xFFD93025),
      base.copyWith(palmRejection: false, fingerToPan: false, penColor: 0xFFD93025,
        defaultToolPosition: ToolPosition.right),
      base.copyWith(palmRejection: false, fingerToPan: false, penColor: 0xFFD93025,
        defaultToolPosition: ToolPosition.right, penPopupShown: true),
    ];
    await Future.wait(updates.map(store.save));

    final reloaded = await SettingsStore(directory: root.path).load();
    expect(reloaded.palmRejection, isFalse);
    expect(reloaded.fingerToPan, isFalse);
    expect(reloaded.penColor, 0xFFD93025);
    expect(reloaded.defaultToolPosition, ToolPosition.right);
    expect(reloaded.penPopupShown, isTrue);

    await Process.run('chmod', ['444', store.path!]);
    await expectLater(
      store.save(reloaded.copyWith(palmRejection: true)),
      throwsA(isA<SettingsSaveException>()),
    );
    await expectLater(store.pendingSaves, completes);
    await Process.run('chmod', ['600', store.path!]);
    await store.save(reloaded.copyWith(palmRejection: true));
    expect((await SettingsStore(directory: root.path).load()).palmRejection, isTrue);
  });

  test('stale corrupt recovery leaves newer preferences and skills untouched', () async {
    final stale = SettingsStore(directory: root.path);
    final fresh = SettingsStore(directory: root.path);
    await File(stale.path!).writeAsString('{broken');
    await stale.load();
    final settings = await fresh.load();
    await fresh.save(settings.copyWith(aiModel: 'new', chatSkills: {'A': 'first'}));
    final write = stale.save(const DeviceSettings(chatSkills: {'B': 'second'}));
    await expectLater(write, throwsA(isA<SettingsSaveException>()));
    final disk = await SettingsStore(directory: root.path).load();
    expect(disk.aiModel, 'new');
    expect(disk.chatSkills, {'A': 'first'});
    expect(await File('${fresh.path}.corrupt').readAsString(), '{broken');
    expect(await File('${fresh.path}.corrupt.2').exists(), isFalse);
  });

  if (!platform.isLinuxCanvasFileSupported) {
    test('direct retry after backup expects a missing settings file', () async {
      final store = SettingsStore(directory: root.path);
      await File(store.path!).writeAsString('{broken');
      await store.load();
      final block = await Directory('${store.path}.tmp').create();
      const next = DeviceSettings(aiModel: 'saved');
      await expectLater(store.save(next), throwsA(isA<FileSystemException>()));
      await block.delete();
      await store.save(next);
      expect((await SettingsStore(directory: root.path).load()).aiModel, 'saved');
      expect(await File('${store.path}.corrupt').readAsString(), '{broken');
    });
  }

  test('saving after loading a corrupt settings file moves the corrupt file aside before writing', () async {
    final store = SettingsStore(directory: root.path);
    const firstCorrupt = '{not valid json';
    File(store.path!).writeAsStringSync(firstCorrupt, flush: true);

    final loaded = await store.load();
    expect(loaded.palmRejection, isTrue);
    expect(File(store.path!).readAsStringSync(), firstCorrupt);

    await store.save(loaded.copyWith(palmRejection: false));
    final backup1 = File('${root.path}/settings.json.corrupt');
    expect(backup1.existsSync(), isTrue);
    expect(backup1.readAsStringSync(), firstCorrupt);
    expect((await SettingsStore(directory: root.path).load()).palmRejection, isFalse);

    const secondCorrupt = '[1, 2, 3]';
    File(store.path!).writeAsStringSync(secondCorrupt, flush: true);
    final store2 = SettingsStore(directory: root.path);
    await store2.load();
    await store2.save(const DeviceSettings(fingerToPan: false));

    final backup2 = File('${root.path}/settings.json.corrupt.2');
    expect(backup1.readAsStringSync(), firstCorrupt);
    expect(backup2.existsSync(), isTrue);
    expect(backup2.readAsStringSync(), secondCorrupt);
    expect((await SettingsStore(directory: root.path).load()).fingerToPan, isFalse);
  });

  test('load waits for queued saves instead of reading stale settings', () async {
    final store = SettingsStore(directory: root.path);
    await store.save(const DeviceSettings(palmRejection: true, fingerToPan: true));

    final first = store.save(const DeviceSettings(
      defaultToolPosition: ToolPosition.right,
      palmRejection: true,
      fingerToPan: true,
    ));
    final second = store.save(const DeviceSettings(
      defaultToolPosition: ToolPosition.right,
      palmRejection: false,
      fingerToPan: true,
    ));
    final third = store.save(const DeviceSettings(
      defaultToolPosition: ToolPosition.right,
      palmRejection: false,
      fingerToPan: false,
    ));

    final loaded = await store.load();
    await Future.wait([first, second, third]);

    expect(loaded.defaultToolPosition, ToolPosition.right);
    expect(loaded.palmRejection, isFalse);
    expect(loaded.fingerToPan, isFalse);
  });

  test('settings files without theme, recent or hints load unchanged', () async {
    File('${root.path}/settings.json').writeAsStringSync(jsonEncode({
      'canvasFolder': '/tmp/Canvases',
      'palmRejection': false,
    }));
    final loaded = await SettingsStore(directory: root.path).load();
    expect(loaded.canvasFolder, '/tmp/Canvases');
    expect(loaded.palmRejection, isFalse);
    expect(loaded.themeChoice, ThemeChoice.system);
    expect(loaded.recent, isEmpty);
    expect(loaded.seenHints, isEmpty);
    expect(loaded.autoUpdate, isTrue, reason: 'files from before the update switch turn updates on');
  });

  test('the update switch survives a restart; a bad value means on', () async {
    final store = SettingsStore(directory: root.path);
    await store.save((await store.load()).copyWith(autoUpdate: false));
    expect((await SettingsStore(directory: root.path).load()).autoUpdate, isFalse);
    File('${root.path}/settings.json').writeAsStringSync(jsonEncode({'autoUpdate': 'no'}));
    expect((await SettingsStore(directory: root.path).load()).autoUpdate, isTrue);
  });

  test('theme, recent and hints survive a restart; bad values fall back', () async {
    final store = SettingsStore(directory: root.path);
    var settings = (await store.load()).copyWith(
      themeChoice: ThemeChoice.dark,
      seenHints: const {'penMenuHint'},
      microphoneSites: const {'https://a.example'},
    );
    for (var i = 0; i < 10; i++) {
      settings = settings.withRecent(RecentCanvas(id: 'id$i', path: 'c$i.cnvl'));
    }
    settings = settings.withRecent(const RecentCanvas(id: 'id5', path: 'moved/c5.cnvl'));
    expect(settings.recent.length, RecentCanvas.maxEntries);
    expect(settings.recent.first, const RecentCanvas(id: 'id5', path: 'moved/c5.cnvl'));
    expect(settings.recent.map((r) => r.id).toSet().length, RecentCanvas.maxEntries);
    expect(settings.recent.map((r) => r.id), isNot(contains('id0')));
    await store.save(settings);

    final reopened = await SettingsStore(directory: root.path).load();
    expect(reopened.themeChoice, ThemeChoice.dark);
    expect(reopened.seenHints, {'penMenuHint'});
    expect(reopened.microphoneSites, {'https://a.example'});
    expect(reopened.recent, settings.recent);

    File('${root.path}/settings.json').writeAsStringSync(jsonEncode({
      'themeMode': 'sepia',
      'recent': [
        {'id': 'a', 'path': 'a.cnvl'},
        {'id': 'a', 'path': 'dup.cnvl'},
        {'id': '', 'path': 'x.cnvl'},
        'junk',
        for (var i = 0; i < 12; i++) {'id': 'n$i', 'path': 'n$i.cnvl'},
      ],
      'seenHints': ['pinchExit', 3],
      'microphoneSites': 'all',
    }));
    final bad = await SettingsStore(directory: root.path).load();
    expect(bad.themeChoice, ThemeChoice.system);
    expect(bad.recent.first, const RecentCanvas(id: 'a', path: 'a.cnvl'));
    expect(bad.recent.length, RecentCanvas.maxEntries);
    expect(bad.seenHints, {'pinchExit'});
    expect(bad.microphoneSites, isEmpty);
  });

  test('choosing another canvas folder clears Recent, whose paths belong to the old folder', () {
    const settings = DeviceSettings(canvasFolder: '/a', recent: [RecentCanvas(id: 'x', path: 'Untitled canvas.cnvl')]);
    expect(settings.copyWith(penPopupShown: true).recent, hasLength(1));
    expect(settings.copyWith(canvasFolder: '/a').recent, hasLength(1));
    expect(settings.copyWith(canvasFolder: '/b').recent, isEmpty);
    expect(settings.copyWith(clearCanvasFolder: true).recent, isEmpty);
  });

  test('pen and highlighter smoothing and prediction default, persist independently, and sanitize invalid JSON',
      () async {
    const defaults = DeviceSettings();
    expect(defaults.penSmoothing, 0.5);
    expect(defaults.penPrediction, isFalse);
    expect(defaults.highlighterSmoothing, 0.5);
    expect(defaults.highlighterPrediction, isFalse);

    final store = SettingsStore(directory: root.path);
    await store.save((await store.load()).copyWith(
      penSmoothing: 0.25,
      penPrediction: true,
      highlighterSmoothing: 0.85,
      highlighterPrediction: false,
    ));

    final reopened = await SettingsStore(directory: root.path).load();
    expect(reopened.penSmoothing, 0.25);
    expect(reopened.penPrediction, isTrue);
    expect(reopened.highlighterSmoothing, 0.85);
    expect(reopened.highlighterPrediction, isFalse);

    File('${root.path}/settings.json').writeAsStringSync(jsonEncode({
      'penSmoothing': -0.5,
      'penPrediction': 'yes',
      'highlighterSmoothing': 2.5,
      'highlighterPrediction': 1,
    }));
    final clamped = await SettingsStore(directory: root.path).load();
    expect(clamped.penSmoothing, 0.0);
    expect(clamped.penPrediction, isFalse);
    expect(clamped.highlighterSmoothing, 1.0);
    expect(clamped.highlighterPrediction, isFalse);

    final nanFallback = DeviceSettings.fromJson({
      'penSmoothing': double.nan,
      'highlighterSmoothing': 'bad',
    });
    expect(nanFallback.penSmoothing, 0.5);
    expect(nanFallback.highlighterSmoothing, 0.5);
  });

  test('floating embeds stay clear of tools until overlap is enabled', () {
    expect(DeviceSettings.fromJson(const {}).embedsOverTools, isFalse);
    final settings = const DeviceSettings().copyWith(embedsOverTools: true);
    expect(DeviceSettings.fromJson(settings.toJson()).embedsOverTools, isTrue);
  });

  test('floatingPaletteVisible defaults to true and persists across saves', () async {
    const defaults = DeviceSettings();
    expect(defaults.floatingPaletteVisible, isTrue);
    expect(DeviceSettings.fromJson(const {}).floatingPaletteVisible, isTrue);
    expect(DeviceSettings.fromJson({'floatingPaletteVisible': 'nope'}).floatingPaletteVisible, isTrue);

    final store = SettingsStore(directory: root.path);
    await store.save((await store.load()).copyWith(floatingPaletteVisible: false));
    final hidden = await SettingsStore(directory: root.path).load();
    expect(hidden.floatingPaletteVisible, isFalse);

    await store.save(hidden.copyWith(floatingPaletteVisible: true));
    final shown = await SettingsStore(directory: root.path).load();
    expect(shown.floatingPaletteVisible, isTrue);
  });
}
