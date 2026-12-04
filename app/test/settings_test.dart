import 'dart:io';

import 'package:canvelis/settings.dart';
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

  test('defaults match clarify-questions and restart keeps defaults and per-canvas overrides', () async {
    final store = SettingsStore(directory: root.path);
    final initial = await store.load();
    expect(initial.canvasFolder, isNull);
    expect(initial.defaultToolPosition, isNull);
    expect(initial.palmRejection, isTrue);
    expect(initial.fingerToPan, isTrue);
    expect(initial.penPopupShown, isFalse);
    expect(initial.effectiveDefaultPosition(375), ToolPosition.bottom);
    expect(initial.effectiveDefaultPosition(820), ToolPosition.left);
    expect(initial.effectiveDefaultPosition(1440), ToolPosition.left);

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
    expect(reopened.effectivePosition(canvasIdHex: idHex, width: 375), ToolPosition.right);
    expect(reopened.effectivePosition(canvasIdHex: 'other', width: 375), ToolPosition.top);
  });

  test('corrupt settings file falls back to defaults and stays byte-identical', () async {
    final store = SettingsStore(directory: root.path);
    final corrupt = '{not valid json';
    File(store.path!).writeAsStringSync(corrupt, flush: true);

    final loaded = await store.load();
    expect(loaded.canvasFolder, isNull);
    expect(loaded.palmRejection, isTrue);
    expect(loaded.fingerToPan, isTrue);
    expect(File(store.path!).readAsStringSync(), corrupt);
  });
}
