import 'dart:io';

import 'package:canvelis/main.dart';
import 'package:canvelis/previews.dart';
import 'package:canvelis/screens/canvases.dart';
import 'package:canvelis/screens/folder_picker.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

import '../test/support/app_folders.dart';
import '../test/support/pump.dart';

Future<void> _tapMenu(WidgetTester tester, String tooltip, String item) async {
  await settle(tester);
  await tester.tap(find.byTooltip(tooltip));
  await pumpUntilFound(tester, find.text(item));
  await settle(tester);
  await tester.tap(find.text(item));
  await settle(tester);
}

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());

  final folders = useAppFolders();

  testWidgets('folder organization, copy independence, Trash restore, and Search work in Linux app',
      (tester) async {
    final canvasRoot = folders.canvases;
    final outsideDir = Directory('${folders.root.path}/Outside')..createSync();
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1180, 820);
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    final store = SettingsStore(directory: folders.settings.path);
    final trashStore = TrashStore();
    final settings = DeviceSettings(canvasFolder: canvasRoot.path, penPopupShown: true);
    await store.save(settings);

    File('${outsideDir.path}/External.cnvl').writeAsBytesSync(const [1, 2, 3, 4], flush: true);

    await tester.pumpWidget(CanvelisApp(
      initialSettings: settings,
      settingsStore: store,
      previewCache: PreviewCache(cacheDirectory: folders.cache.path),
      journalDirectory: folders.journal.path,
      trashStore: trashStore,
      inkLayer: false,
    ));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));

    await tester.tap(find.byTooltip('New folder'));
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Physics');
    await tester.tap(find.text('Create'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Physics'));

    await tester.tap(find.byTooltip('New folder'));
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Archive');
    await tester.tap(find.text('Create'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Archive'));

    await tester.tap(find.text('Physics'));
    await pumpUntilFound(tester, find.text('No canvases here yet'));
    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await drawStroke(tester, const Offset(480, 300), const Offset(620, 360));
    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.byType(CanvasesScreen));
    await pumpUntilFound(tester, find.text('Untitled canvas'));

    await _tapMenu(tester, 'More actions for Untitled canvas', 'Rename canvas');
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Waves');
    await tester.tap(find.text('Rename'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Waves'));

    await _tapMenu(tester, 'More actions for Waves', 'Copy');
    await pumpUntilFound(tester, find.byType(FolderPickerDialog));
    await tester.tap(find.widgetWithText(FilledButton, 'Copy here'));
    await pumpUntilGone(tester, find.byType(FolderPickerDialog));
    await pumpUntilFound(tester, find.text('Waves 2'));

    final wavesFile = File('${canvasRoot.path}/Physics/Waves.cnvl');
    final wavesCopyFile = File('${canvasRoot.path}/Physics/Waves 2.cnvl');
    final wavesOriginalBytes = wavesFile.readAsBytesSync();
    final idOrig = await core.openDocument(bytes: wavesOriginalBytes);
    final idCopy = await core.openDocument(bytes: wavesCopyFile.readAsBytesSync());
    expect(idCopy, isNot(equals(idOrig)));

    await tester.tap(find.text('Waves 2'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await drawStroke(tester, const Offset(350, 420), const Offset(520, 460));
    await tester.tap(find.byTooltip('Back'));
    await pumpUntilGone(tester, find.byType(CanvasScreen));
    expect(wavesFile.readAsBytesSync(), wavesOriginalBytes);

    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Physics'));
    await _tapMenu(tester, 'More actions for Physics', 'Rename folder');
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Science');
    await tester.tap(find.text('Rename'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Science'));

    await _tapMenu(tester, 'More actions for Science', 'Move');
    await pumpUntilFound(tester, find.byType(FolderPickerDialog));
    expect(find.text("Can't move into itself"), findsWidgets);
    await tester.tap(find.descendant(
      of: find.byType(FolderPickerDialog),
      matching: find.text('Archive'),
    ));
    await settle(tester);
    await tester.tap(find.widgetWithText(FilledButton, 'Move here'));
    await pumpUntilGone(tester, find.byType(FolderPickerDialog));
    await pumpUntilGone(tester, find.text('Science'));
    expect(File('${canvasRoot.path}/Archive/Science/Waves.cnvl').readAsBytesSync(), wavesOriginalBytes);

    await tester.tap(find.byTooltip('New folder'));
    await pumpUntilFound(tester, find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'Temp');
    await tester.tap(find.text('Create'));
    await pumpUntilGone(tester, find.byType(AlertDialog));
    await pumpUntilFound(tester, find.text('Temp'));

    await tester.tap(find.text('Temp'));
    await pumpUntilFound(tester, find.text('No canvases here yet'));
    await tester.tap(find.text('New canvas'));
    await pumpUntilFound(tester, find.byType(CanvasScreen));
    await drawStroke(tester, const Offset(450, 280), const Offset(580, 320));
    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Untitled canvas'));

    await _tapMenu(tester, 'More actions for Untitled canvas', 'Delete');
    await pumpUntilFound(tester, find.text('Undo'));
    await settle(tester);
    await tester.tap(find.text('Undo'));
    await pumpUntilFound(tester, find.text('Untitled canvas'));

    await _tapMenu(tester, 'More actions for Untitled canvas', 'Delete');
    await pumpUntilGone(tester, find.text('Untitled canvas'));
    await tester.tap(find.byTooltip('Back'));
    await pumpUntilFound(tester, find.text('Temp'));
    await _tapMenu(tester, 'More actions for Temp', 'Delete');
    await pumpUntilGone(tester, find.text('Temp'));

    await tester.tap(find.byTooltip('Trash'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('desk-trash')));
    await pumpUntilFound(tester, find.text('Temp'));
    await pumpUntilFound(tester, find.text('Untitled canvas'));

    await tester.tap(find.byTooltip('Delete Temp permanently'));
    await pumpUntilFound(tester, find.text('Delete permanently?'));
    await tester.tap(find.widgetWithText(FilledButton, 'Delete permanently'));
    await pumpUntilGone(tester, find.text('Temp'));

    await tester.tap(find.byTooltip('Restore Untitled canvas'));
    await pumpUntilGone(tester, find.text('Untitled canvas'));
    await tester.tap(find.text('All canvases'));
    await pumpUntilFound(tester, find.text('Temp'));
    expect(File('${canvasRoot.path}/Temp/Untitled canvas.cnvl').existsSync(), isTrue);

    await _tapMenu(tester, 'More actions for Archive', 'Open');
    await pumpUntilFound(tester, find.text('Science'));
    await tester.tap(find.text('Science'));
    await pumpUntilFound(tester, find.text('Waves'));

    await tester.tap(find.byTooltip('Search'));
    await pumpUntilFound(tester, find.text('Search all'));
    await tester.enterText(find.byType(TextField), 'untitled');
    await pumpUntilFound(tester, find.text('Untitled canvas'));
    await tester.tap(find.text('Search all'));
    await pumpUntilFound(tester, find.text('Searching in Science'));
    await pumpUntilFound(tester, find.text('No matches in Science'));
    expect(find.text('No matches in Science'), findsOneWidget);

    await tester.tap(find.text('Search all folders'));
    await pumpUntilFound(tester, find.text('Untitled canvas'));
    await tester.tap(find.byTooltip('Close search'));
    await pumpUntilGone(tester, find.text('Search all'));
    expect(find.text('Waves'), findsOneWidget);
    expect(tester.takeException(), isNull);
    expect(File('${outsideDir.path}/External.cnvl').readAsBytesSync(), const [1, 2, 3, 4]);

    for (final size in const [
      Size(375, 740),
      Size(820, 1180),
      Size(1180, 820),
      Size(1440, 900),
    ]) {
      tester.view.physicalSize = size;
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'Canvases at $size');

      await tester.tap(find.byTooltip('Search'));
      await pumpUntilFound(tester, find.text('Search all'));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'Search at $size');
      await tester.tap(find.byTooltip('Close search'));
      await pumpUntilGone(tester, find.text('Search all'));

      await tester.tap(find.byTooltip('Trash'));
      await pumpUntilFound(tester, find.byKey(const ValueKey('desk-trash')));
      await settle(tester);
      expect(tester.takeException(), isNull, reason: 'Trash at $size');
      await tester.tap(find.text('All canvases'));
      await pumpUntilFound(tester, find.byType(CanvasesScreen));
    }

    await tester.pumpWidget(const SizedBox.shrink());
  });
}
