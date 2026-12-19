import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

/// Exports PNG, PDF and a Canvelis file from a real window. The files stay in
/// CANVELIS_EXPORT_OUT when it is set, so they can be opened by hand afterwards.
void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  testWidgets('exports what is on screen and a Canvelis copy from the running app', (tester) async {
    final out = Platform.environment['CANVELIS_EXPORT_OUT'] ??
        (await Directory.systemTemp.createTemp('canvelis-export-')).path;
    core.loadScene(seed: BigInt.zero, strokes: 0);
    final canvasPath = '$out/Notes.cnvl';
    final original = await core.saveDocument(canvasId: LocalStore.newCanvasId());
    File(canvasPath).writeAsBytesSync(original);
    String? next;
    Future<void> settle() async {
      for (var i = 0; i < 6; i++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: CanvasScreen(
        inkLayer: false,
        title: 'Notes',
        canvasPath: canvasPath,
        settings: const DeviceSettings(penPopupShown: true, seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'}),
        pickExportLocation: (suggested, format, {initialDirectory}) async => next,
      ),
    ));
    await settle();
    final viewport = tester.getSize(find.byType(Scaffold).first);

    final c = viewport.center(Offset.zero);
    for (final dy in [-60.0, 0.0, 60.0]) {
      final gesture = await tester.startGesture(c.translate(-120, dy), kind: PointerDeviceKind.mouse);
      for (var i = 1; i <= 8; i++) {
        await gesture.moveTo(c.translate(-120 + i * 30, dy + (i.isEven ? 8 : -8)));
        await tester.pump();
      }
      await gesture.up();
      await tester.pump();
    }

    Future<void> pick(String row, String label) async {
      await tester.tap(find.byKey(ValueKey('export-$row')));
      await settle();
      await tester.tap(find.text(label).last);
      await settle();
    }

    Future<void> export(String path, String said, {bool canvelis = false, String? format, String? range}) async {
      next = path;
      if (find.byKey(const ValueKey('inspector-section-view')).evaluate().isEmpty) {
        await tester.tap(find.byTooltip('More'));
        await settle();
      }
      await tester.tap(find.byKey(const ValueKey('inspector-section-view')));
      await settle();
      final button = find.widgetWithText(OutlinedButton, 'Export');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await settle();
      if (canvelis) await pick('format', 'Canvelis file');
      if (format != null) await pick('format', format);
      if (range != null) await pick('range', range);
      await tester.tap(find.byKey(const ValueKey('export-button')));
      for (var i = 0; i < 100 && find.text(said).evaluate().isEmpty; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
    }

    await export('$out/Notes.png', 'Exported Notes.png');
    expect(find.text('Exported Notes.png'), findsOneWidget);
    final png = File('$out/Notes.png').readAsBytesSync();
    final image = (await (await ui.instantiateImageCodec(png)).getNextFrame()).image;
    expect((image.width, image.height), ((viewport.width * 2).ceil(), (viewport.height * 2).ceil()));

    await export('$out/Notes.pdf', 'Exported Notes.pdf', format: 'PDF', range: 'Whole canvas');
    expect(find.text('Exported Notes.pdf'), findsOneWidget);
    final pdf = String.fromCharCodes(File('$out/Notes.pdf').readAsBytesSync());
    expect(pdf, startsWith('%PDF-1.4'));
    expect(pdf, contains('/Count 1'));

    await export('$out/Notes whole.png', 'Exported Notes whole.png', format: 'Image (PNG)');
    final whole = File('$out/Notes whole.png').readAsBytesSync();
    final wholeImage = (await (await ui.instantiateImageCodec(whole)).getNextFrame()).image;
    expect(wholeImage.width, greaterThanOrEqualTo(viewport.longestSide.floor()));

    const refused = 'Notes.cnvl was not saved. Choose a different file name.';
    await export(canvasPath, refused, canvelis: true);
    expect(find.text(refused), findsOneWidget);

    await export('$out/Notes copy.cnvl', 'Exported Notes copy.cnvl', canvelis: true);
    expect(find.text('Exported Notes copy.cnvl'), findsOneWidget);
    expect(File(canvasPath).readAsBytesSync(), original, reason: 'the open canvas file is untouched');
    final copy = File('$out/Notes copy.cnvl').readAsBytesSync();
    expect(await core.openDocument(bytes: copy), isNot(await core.openDocument(bytes: Uint8List.fromList(original))));
    await core.openDocument(bytes: copy);
    expect(core.minimapSnapshot(aspect: 1).strokes.length, 3);
  });
}
