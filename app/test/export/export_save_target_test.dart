import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/canvas/adapters/file_store.dart';
import 'package:canvelis/export/save_target.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/failure_log.dart';

void _drawStroke(int id, double y) {
  core.setTool(tool: core.Tool.draw);
  core.pointerDown(id: BigInt.from(id), x: 200, y: y, pressure: 0.5, tUs: BigInt.from(0));
  core.pointerMove(id: BigInt.from(id), x: 320, y: y + 10, pressure: 0.5, tUs: BigInt.from(10));
  core.pointerUp(id: BigInt.from(id), tUs: BigInt.from(20));
}

FileSystemException _osError(int code) =>
    FileSystemException('write failed', '/x', OSError('error', code));

Future<ExportFailReason?> _save(String target, Uint8List bytes, {String? openCanvasPath}) async =>
    (await saveExportCancellable(target, bytes, openCanvasPath: openCanvasPath)).fail;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Directory root;

  setUp(() async {
    root = await Directory.systemTemp.createTemp('canvelis-export-');
    addTearDown(() async {
      await Process.run('chmod', ['-R', 'u+w', root.path]);
      await root.delete(recursive: true);
    });
  });

  late Directory logs;
  void startLog() {
    logs = Directory.systemTemp.createTempSync('canvelis-log-');
    addTearDown(() => logs.deleteSync(recursive: true));
    startTestLog(logs.path);
  }

  List<String> names(Directory dir) =>
      dir.listSync().map((e) => e.uri.pathSegments.lastWhere((s) => s.isNotEmpty)).toList()..sort();

  test('saves the bytes and leaves no temporary file', () async {
    final target = '${root.path}/Diagram.png';
    expect(await _save(target, Uint8List.fromList([1, 2, 3])), isNull);
    expect(File(target).readAsBytesSync(), [1, 2, 3]);
    expect(names(root), ['Diagram.png']);
  });

  test('replaces an existing file only with the complete new bytes', () async {
    final target = '${root.path}/Diagram.png';
    File(target).writeAsBytesSync([9, 9]);
    expect(await _save(target, Uint8List.fromList([4, 5, 6, 7])), isNull);
    expect(File(target).readAsBytesSync(), [4, 5, 6, 7]);
    expect(names(root), ['Diagram.png']);
  });

  test('a read-only folder fails as no permission and leaves the folder as it was', () async {
    final folder = Directory('${root.path}/locked')..createSync();
    final target = '${folder.path}/Diagram.png';
    File(target).writeAsBytesSync([9, 9]);
    expect((await Process.run('chmod', ['a-w', folder.path])).exitCode, 0);

    expect(await _save(target, Uint8List.fromList([1, 2, 3])), ExportFailReason.noPermission);
    expect(File(target).readAsBytesSync(), [9, 9]);
    expect(names(folder), ['Diagram.png']);
  }, skip: Platform.isLinux ? false : 'uses chmod');

  test('a folder that went away fails as place gone', () async {
    final target = '${root.path}/gone/Diagram.png';
    expect(await _save(target, Uint8List.fromList([1])), ExportFailReason.placeGone);
    expect(names(root), isEmpty);
  });

  test('a failed final move removes the temporary file and is logged', () async {
    startLog();
    final target = '${root.path}/Diagram.png';
    Directory(target).createSync();
    File('$target/inside').writeAsBytesSync([1]);

    expect(await _save(target, Uint8List.fromList([1, 2])), ExportFailReason.other);
    expect(names(root), ['Diagram.png']);
    expect(FileSystemEntity.isDirectorySync(target), isTrue);
    expect(await logged(logs.path), ['Writing the export failed: FileSystemException 21']);
  });

  test('plain reasons follow the error number', () {
    expect(exportFailReason(_osError(28)), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(122)), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(13)), ExportFailReason.noPermission);
    expect(exportFailReason(_osError(30)), ExportFailReason.noPermission);
    expect(exportFailReason(_osError(2)), ExportFailReason.placeGone);
    expect(exportFailReason(_osError(5)), ExportFailReason.placeGone);
    expect(exportFailReason(_osError(27)), ExportFailReason.tooLarge);
    expect(exportFailReason(_osError(17)), ExportFailReason.other);
    expect(exportFailReason(const FileSystemException('no os error')), ExportFailReason.other);

    expect(exportFailReason(_osError(39), isWindows: true), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(112), isWindows: true), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(1295), isWindows: true), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(5), isWindows: true), ExportFailReason.noPermission);
    expect(exportFailReason(_osError(32), isWindows: true), ExportFailReason.noPermission);
    expect(exportFailReason(_osError(3), isWindows: true), ExportFailReason.placeGone);
    expect(exportFailReason(_osError(1117), isWindows: true), ExportFailReason.placeGone);
    expect(exportFailReason(_osError(223), isWindows: true), ExportFailReason.tooLarge);

    expect(exportFailReason(_osError(28), isMacOS: true), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(69), isMacOS: true), ExportFailReason.noSpace);
    expect(exportFailReason(_osError(13), isMacOS: true), ExportFailReason.noPermission);
    expect(exportFailReason(_osError(20), isMacOS: true), ExportFailReason.placeGone);
    expect(exportFailReason(_osError(27), isMacOS: true), ExportFailReason.tooLarge);
  });

  test('cancelling saveExportCancellable before commit deletes any temporary file', () async {
    final target = '${root.path}/Big.bin';
    final payload = Uint8List(600 * 1024);
    startLog();

    final immediate = await saveExportCancellable(target, payload, isCancelled: () => true);
    expect(immediate.cancelled, isTrue);
    expect(immediate.fail, isNull);
    expect(names(root), isEmpty);

    var checks = 0;
    final midWrite = await saveExportCancellable(
      target,
      payload,
      isCancelled: () => ++checks >= 3,
    );
    expect(midWrite.cancelled, isTrue);
    expect(midWrite.fail, isNull);
    expect(names(root), isEmpty);
    expect(await logged(logs.path), isEmpty);
  });

  group('the open canvas', () {
    late Directory folder;
    late Directory journal;
    late FileStore session;
    late String canvasPath;
    late Uint8List original;

    setUp(() async {
      folder = Directory('${root.path}/canvases')..createSync();
      journal = Directory('${root.path}/journal')..createSync();
      canvasPath = '${folder.path}/Notes.cnvl';
      core.loadScene(seed: BigInt.zero, strokes: 0);
      core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.from(16_667));
      _drawStroke(1, 200);
      File(canvasPath).writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
      session = FileStore(journalDirectory: journal.path);
      expect(await session.openPath(canvasPath), CanvasOpenResult.opened);
      original = File(canvasPath).readAsBytesSync();
    });

    test('is never overwritten by its own path, however it is spelled', () async {
      for (final target in [canvasPath, '${folder.path}/../canvases/Notes.cnvl']) {
        expect(await _save(target, Uint8List.fromList([1]), openCanvasPath: session.path),
            ExportFailReason.isOpenCanvas, reason: target);
      }
      expect(File(canvasPath).readAsBytesSync(), original);
      expect(names(folder), ['Notes.cnvl']);
    });

    test('a link to it is replaced as a link and the canvas stays', () async {
      final link = Link('${root.path}/alias.cnvl')..createSync(canvasPath);
      expect(await _save(link.path, Uint8List.fromList([1]), openCanvasPath: session.path), isNull);
      expect(FileSystemEntity.isLinkSync(link.path), isFalse);
      expect(File(link.path).readAsBytesSync(), [1]);
      expect(File(canvasPath).readAsBytesSync(), original);
    });

    test('a Canvelis file export is a separate copy and keeps saving the original', () async {
      final copyPath = '${root.path}/Notes copy.cnvl';
      final bytes = await core.saveDocument(canvasId: LocalStore.newCanvasId());
      expect(await _save(copyPath, bytes, openCanvasPath: session.path), isNull);
      expect(File(canvasPath).readAsBytesSync(), original);

      _drawStroke(2, 300);
      session.autosave!.edited();
      await session.flush();
      expect(session.hasUnsavedChanges, isFalse);
      expect(File(copyPath).readAsBytesSync(), bytes);

      final originalId = await core.openDocument(bytes: File(canvasPath).readAsBytesSync());
      final copyId = await core.openDocument(bytes: bytes);
      expect(copyId, isNot(originalId));
      expect(session.path, canvasPath);
    });
  });
}
