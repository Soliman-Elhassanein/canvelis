import 'dart:convert';
import 'dart:io';

import 'package:canvelis/canvas/adapters/failure_log.dart';
import 'package:canvelis/canvas/adapters/file_store.dart';
import 'package:canvelis/canvas/adapters/local_store.dart';
import 'package:canvelis/canvas/adapters/local_store_io.dart' as platform;
import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/embeds/open_pdf.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/export/save_target.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/updates/update_state.dart';
import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/failure_log.dart';
import '../../support/memory_store.dart';
import '../../support/pdfium.dart';

const _names = ['Jane Doe رسم سري', r'C:\Users\Jane Doe\رسم سري'];
const _private = ['Jane', 'Doe', 'رسم', 'سري', 'cnvl', 'Users', 'example.com', '127.0.0.1', 'file:/', '/tmp', '/home', 'canvelis-log-'];

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory root;
  late String data;

  String log() => File('$data/failures.log').readAsStringSync();
  List<String> entries() => const LineSplitter().convert(log()).join('\n').split('\n\n').where((e) => e.isNotEmpty).toList();
  String sourceId(String path) => 'app:${sha256.convert(utf8.encode(path)).toString().substring(0, 12)}:';
  Matcher tells(String line, {String? from}) => contains(allOf(
      matches(RegExp('^\\d{4}-\\d\\d-\\d\\dT[\\d:.]+Z development ${Platform.operatingSystem} \\[redacted-v2\\]\n${RegExp.escape(line)}\n')),
      contains(from == null ? '#' : sourceId(from))));
  void expectPrivate() {
    for (final word in _private) {
      expect(log(), isNot(contains(word)));
    }
  }

  void start() => startTestLog(data);

  setUp(() {
    root = Directory.systemTemp.createTempSync('canvelis-log-');
    data = '${root.path}/${_names.first}/data';
  });
  tearDown(() {
    Process.runSync('chmod', ['-R', 'u+rwX', root.path]);
    root.deleteSync(recursive: true);
  });

  group('before the Rust library is loaded', () {
    setUp(start);

    test('a failure while updating is in the log', () async {
      expect(RustLib.instance.initialized, isFalse);
      File('$data/updates/state.json')
        ..createSync(recursive: true)
        ..writeAsStringSync('{"path": "/home/${_names.first}/app');
      UpdateStateStore('$data/updates').loadSync();
      await pendingFailureWrites;
      expect(entries(), tells('Reading the update state failed; starting fresh: FormatException',
          from: 'updates/update_state.dart'));
      expectPrivate();
    });

    test('an export in any format that cannot be written is in the log, and a cancelled one is not', () async {
      final folder = Directory('${root.path}/${_names.last}')..createSync(recursive: true);
      Process.runSync('chmod', ['500', folder.path]);
      final gone = '${folder.path}/gone ${_names.first}';
      for (final format in ExportFormat.values) {
        final job = ExportJob(format, _names.first, Future.value(Uint8List(8)));
        final unwritable = await writeExport(job, '${folder.path}/${_names.first}.${format.extension}');
        expect((unwritable as ExportFailed).reason, ExportFailReason.noPermission);
        final missing = await writeExport(job, '$gone/${_names.first}.${format.extension}');
        expect((missing as ExportFailed).reason, ExportFailReason.placeGone);
        expect(await writeExport(job, '${folder.path}/a.${format.extension}', cancel: Future.value()),
            isA<ExportCancelled>());
      }
      Process.runSync('chmod', ['700', folder.path]);
      await pendingFailureWrites;
      expect(loggedNow(data), [
        for (final _ in ExportFormat.values) ...[
          'Writing the export failed: PathAccessException 13',
          'Writing the export failed: PathNotFoundException 2',
        ],
      ]);
      expect(entries(), everyElement(contains(sourceId('export/save_target.dart'))));
      expectPrivate();
    });

    test('an Android document that cannot be written is in the log, and a cancelled one is not', () async {
      const document = 'content://com.example.com/Jane Doe.pdf';
      Object? answer;
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(androidExportChannel, (call) async {
        if (call.method != 'writeDocument') return null;
        if (answer case final PlatformException error) throw error;
        return answer;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(androidExportChannel, null));
      final job = ExportJob(ExportFormat.pdf, _names.first, Future.value(Uint8List(8)));
      answer = 'noSpace';
      expect((await writeExport(job, document) as ExportFailed).reason, ExportFailReason.noSpace);
      answer = PlatformException(code: _names.first, message: document);
      expect((await writeExport(job, document) as ExportFailed).reason, ExportFailReason.other);
      var asked = 0;
      expect(await saveExportCancellable(document, Uint8List(8), isCancelled: () => asked++ > 0),
          (cancelled: true, fail: null));
      expect(asked, 2, reason: 'cancelled while the document was being written');
      expect(await writeExport(job, document, cancel: Future.value()), isA<ExportCancelled>());
      answer = null;
      expect(await writeExport(job, document), isA<ExportSaved>());
      await pendingFailureWrites;
      expect(loggedNow(data), ['Writing the export failed: noSpace', 'Writing the export failed: other']);
      expectPrivate();
    });

    test('a full log drops its oldest entries', () async {
      Directory(data).createSync(recursive: true);
      final old = [for (var i = 0; i < 1000; i++) 'entry $i ${'x' * 1036}'];
      File('$data/failures.log').writeAsStringSync('${old.join('\n\n')}\n\n');
      expect(File('$data/failures.log').lengthSync(), inInclusiveRange(1047000, 1 << 20));
      for (var i = 0; i < 40; i++) {
        logFailure('Failure $i', StateError('x'), StackTrace.current);
        await pendingFailureWrites;
        expect(File('$data/failures.log').lengthSync(), lessThanOrEqualTo(1 << 20));
      }
      final kept = entries();
      expect(kept.length, inInclusiveRange(500, 600));
      expect(kept.sublist(0, kept.length - 40), old.sublist(1000 - (kept.length - 40)));
      expect(kept.last, contains('Failure 39: StateError'));
    });

    test('custom library names and stack labels do not disclose canvas paths', () async {
      FlutterError.onError!(FlutterErrorDetails(
        library: '/home/Jane/private.cnvl',
        exception: StateError('private'),
        stack: StackTrace.fromString('#0  /home/Jane/private.cnvl (package:canvelis/main.dart:1:2)'),
      ));
      await pendingFailureWrites;
      expect(log(), contains('StateError'));
      expectPrivate();
    });

    test('SDK patch frames keep line numbers without labels or package paths', () async {
      logFailure('Parsing failed', const FormatException(), StackTrace.fromString(
          '#0  Jane (dart:convert-patch/convert_patch.dart:12:3)\n'
          '#1  open (package:canvelis/home/Jane/private.cnvl.dart:1:2)'));
      await pendingFailureWrites;
      final preview = await previewFailureLog();
      expect(preview, contains('#0 (dart:12:3)'));
      expect(preview, contains(':1:2)'));
      expect(preview, isNot(contains('private')));
      expectPrivate();
    });

    test('a folder that cannot be written harms nothing', () async {
      File(data).createSync(recursive: true);
      logFailure('Nowhere to write', StateError('x'), StackTrace.current);
      await pendingFailureWrites;
      expect(File(data).lengthSync(), 0);
    });
  });

  group('with the Rust library', () {
    setUpAll(() async {
      pdfiumPath = testPdfium;
      await RustLib.init();
    });
    setUp(() => core.loadScene(seed: BigInt.zero, strokes: 0));

    testWidgets('a failure while opening, saving and exporting is in the log, without names or content', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(const MethodChannel('ink_layer'), (_) async => null);
      await tester.runAsync(() async {
        start();
        final journal = '${root.path}/journal';
        for (final name in _names) {
          final folder = Directory('${root.path}/$name')..createSync(recursive: true);
          final path = '${folder.path}/$name.cnvl';
          File(path).writeAsStringSync('not a canvas, but a letter to Jane');
          final store = FileStore(journalDirectory: journal);
          expect(await store.openPath(path), CanvasOpenResult.unreadable);
          await Process.run('chmod', ['000', path]);
          expect(await store.openPath(path), CanvasOpenResult.unreadable);
          await Process.run('chmod', ['600', path]);

          File(path).writeAsBytesSync(await core.saveDocument(canvasId: LocalStore.newCanvasId()));
          final session = await openCanvasAtPath(path, journalDirectory: journal);
          await Process.run('chmod', ['500', folder.path]);
          session.autosave!.edited();
          await session.flush();
          expect(session.hasUnsavedChanges, isTrue);
          await Process.run('chmod', ['700', folder.path]);
          await session.flush();

          final missing = File('${folder.path}/missing $name.png');
          expect(await ExportJob(ExportFormat.png, '$name.png', missing.readAsBytes()).bytes, isNull);

          File('${folder.path}/settings.json').writeAsStringSync('{"canvasFolder": "${folder.path}');
          await SettingsStore(directory: folder.path).load();

          final pdf = File('${folder.path}/$name.pdf')..writeAsStringSync('not a PDF');
          final shelf = PdfShelf(WorkOrder(), saveFailed: (_, _) {}, opened: (_) {});
          await shelf.take(pdf.path).ready;
          shelf.forget(pdf.path);
        }
        await pendingFailureWrites;
      });
      await tester.pumpWidget(const SizedBox.shrink());
      expect(entries(), tells('Parsing canvas failed; keeping file untouched: String', from: 'canvas/adapters/file_store.dart'));
      expect(entries(), tells('Reading canvas failed; keeping file untouched: denied', from: 'canvas/adapters/file_store.dart'));
      expect(entries(), tells('Saving the canvas failed: CanvasSaveException failed', from: 'canvas/adapters/file_store.dart'));
      expect(entries(), tells('Making the export failed: PathNotFoundException 2'));
      expect(entries(), tells('Parsing settings failed; using defaults and keeping file: FormatException', from: 'settings.dart'));
      const pdfFailure = 'Opening a PDF failed: PdfSaveFailed cannotOpen, 3';
      expect(entries(), tells(pdfFailure, from: 'canvas/adapters/pdf_engine.dart'));
      expect(entries().where((entry) => entry.contains(pdfFailure)), everyElement(allOf(
        contains(sourceId('canvas/adapters/pdf_marks_file.dart')),
        contains(sourceId('canvas/adapters/pdf_reader.dart')),
      )));
      expectPrivate();
    });

    test('an error keeps its kind and place but not its message', () async {
      start();
      Future<void> fail(String what, Object? Function() work) async {
        try {
          await Future.value(work());
        } catch (error, stack) {
          return logFailure(what, error, stack);
        }
        throw TestFailure('$what did not fail');
      }

      for (final (i, name) in _names.indexed) {
        final folder = '${root.path}/$name';
        Directory('$folder/a').createSync(recursive: true);
        Directory('$folder/رسم سري b').createSync(recursive: true);
        await fail('$i rename', () => CanvasFolder.renameFolder(folder, '$folder/a', 'رسم سري b'));
        await fail('$i list', () => Directory('$folder/$name/gone').list().toList());
        await fail('$i lock', () => File('$folder/a').readAsBytes());
        await fail('$i run', () => Process.run('$folder/$name', [name]));
        await fail('$i parse', () => jsonDecode('{"title": "$name'));
        await fail('$i address', () => Uri.parse('https://example.com:$name/'));
        await fail('$i value', () => throw ArgumentError.value(name, 'title'));
        await fail('$i state', () => throw StateError('no canvas called $name'));
        await fail('$i method', () => (name as dynamic).gone());
        await fail('$i cast', () => (name as dynamic) as int);
        await fail('$i channel', () => throw PlatformException(code: name, message: folder, details: name));
        await fail('$i text', () => throw 'cannot open $folder');
        logFailure('$i stack', StateError(name), StackTrace.fromString('#0  open ($folder/$name.dart:1:2)\n$name\n'));
      }
      await fail('site', () => Socket.connect('127.0.0.1', 1));
      await pendingFailureWrites;
      for (var i = 0; i < _names.length; i++) {
        expect(log(), contains('$i lock: FileSystemException 21\n'));
        expect(log(), contains('$i list: PathNotFoundException 2\n'));
        expect(log(), contains('$i run: ProcessException\n'));
        expect(log(), contains('$i parse: FormatException\n#0'));
        expect(log(), contains("$i cast: type 'String' is not a subtype of type 'int' in type cast\n"));
        expect(log(), contains('$i channel: PlatformException\n'));
        expect(log(), contains('$i text: String\n'));
        expect(log(), contains('$i stack: StateError\n\n'));
      }
      expect(log(), contains('site: SocketException 111\n'));
      expect(entries(), hasLength(_names.length * 13 + 1));
      expectPrivate();
    });

    testWidgets('uncaught Flutter and Dart errors are in the log', (tester) async {
      final reported = <FlutterErrorDetails>[];
      final present = FlutterError.onError;
      FlutterError.onError = reported.add;
      await tester.pumpWidget(Builder(builder: (_) => throw StateError('no canvas called ${_names.first}')));
      await tester.runAsync(() async {
        final details = reported.single;
        reported.clear();
        start();
        FlutterError.reportError(details);
        try {
          jsonDecode(_names.first);
        } catch (error, stack) {
          expect(PlatformDispatcher.instance.onError!(error, stack), isFalse, reason: 'the engine still prints it');
        }
        await pendingFailureWrites;
      });
      FlutterError.onError = present;
      expect(reported, hasLength(1), reason: 'Flutter still hears of it');
      expect(entries(), tells('Uncaught error in widgets library: StateError'));
      expect(entries(), tells('Uncaught error: FormatException'));
      expectPrivate();
    });

    test('failures at the same time stay whole and in order, and a flood is cut short', () async {
      start();
      for (var i = 0; i < 500; i++) {
        logFailure('Together $i', StateError('x'), StackTrace.current);
      }
      await pendingFailureWrites;
      final kept = entries();
      expect(kept, hasLength(100));
      for (final (i, entry) in kept.indexed) {
        expect(entry, contains('\nTogether $i: StateError\n#'));
      }
    });

    test('a read-only folder or a file in its place harms nothing', () async {
      Directory(data).createSync(recursive: true);
      Process.runSync('chmod', ['500', data]);
      start();
      logFailure('Read-only folder', StateError('x'), StackTrace.current);
      await pendingFailureWrites;
      expect(Directory(data).listSync(), isEmpty);
      Process.runSync('chmod', ['700', data]);
      Directory('$data/failures.log').createSync();
      logFailure('Folder in the way', StateError('x'), StackTrace.current);
      await pendingFailureWrites;
      expect(Directory('$data/failures.log').listSync(), isEmpty);
      Directory('$data/failures.log').deleteSync();
      logFailure('Read-only folder', StateError('x'), StackTrace.current);
      await pendingFailureWrites;
      expect(entries(), hasLength(1), reason: 'the log works again once the folder does');
    });

    testWidgets('a save that fails on quit is in the log before the app closes', (tester) async {
      final present = FlutterError.onError;
      final autosave = Autosave(MemoryStore()..failure = StateError(_names.first),
          onFailure: (error, stack) => logFailure('Saving the canvas failed', error, stack));
      await tester.pumpWidget(MaterialApp(home: CanvasScreen(inkLayer: false, autosave: autosave)));
      autosave.edited();
      await tester.runAsync(() async {
        platform.useAppDirectories(data: data, cache: null);
        startFailureLog();
        await tester.binding.handleRequestAppExit();
        expect(entries(), tells('Saving the canvas failed: StateError'));
      });
      FlutterError.onError = present;
      PlatformDispatcher.instance.onError = null;
      platform.useAppDirectories(data: null, cache: null);
      await tester.pumpWidget(const SizedBox.shrink());
      expectPrivate();
    });
  });
}
