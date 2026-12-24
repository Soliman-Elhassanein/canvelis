import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../../src/rust/api.dart' as core;
import '../../src/rust/frb_generated.dart' show RustLib;
import '../../updates/update_source.dart' show appVersion;
import '../app/pdf_pages.dart' show PdfSaveFailed;
import 'file_store.dart' show CanvasSaveException;
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

const _limit = 1000000;
const _mostWaiting = 100;
const _mostFrames = 100;
final _frame = RegExp(r'^#\d+ +.+ \((package|dart):[\w./-]+(:\d+)*\)$');
final _about = '${appVersion.isEmpty ? 'development' : appVersion} ${Platform.operatingSystem}';

String? _path;
int _waiting = 0;
Future<void> _written = Future.value();

void startFailureLog() {
  final folder = platform.dataDirectory();
  if (folder == null) return;
  _path = '$folder/failures.log';
  final present = FlutterError.onError;
  FlutterError.onError = (details) {
    logFailure('Uncaught error in ${details.library}', details.exception, details.stack);
    present?.call(details);
  };
  final unhandled = PlatformDispatcher.instance.onError;
  PlatformDispatcher.instance.onError = (error, stack) {
    logFailure('Uncaught error', error, stack);
    return unhandled?.call(error, stack) ?? false;
  };
}

void logRustPanics() {
  if (_path case final path?) core.logPanics(path: path, about: _about);
}

void logFailure(String what, [Object? error, StackTrace? stack]) {
  developer.log(what, error: error, stackTrace: stack);
  final path = _path;
  if (path == null || _waiting >= _mostWaiting) return;
  final head = '${DateTime.now().toUtc().toIso8601String()} $_about';
  final body = [
    error == null ? what : '$what: ${_known(error)}',
    ...'${stack ?? StackTrace.current}'.split('\n').where(_frame.hasMatch).take(_mostFrames),
  ].join('\n');
  _waiting++;
  _written = _written.then((_) => _write(path, head, body)).whenComplete(() => _waiting--);
}

Future<void> failuresWritten() => _written.timeout(const Duration(seconds: 1), onTimeout: () {});

String _known(Object? error) => switch (error) {
  TypeError() => '$error'.replaceAll('\n', ' '),
  int() => '$error',
  Enum(:final name) || (Enum(:final name), _) => name,
  FileSystemException(:final osError) || SocketException(:final osError) =>
    '${error.runtimeType} ${osError?.errorCode}',
  CanvasSaveException(:final status) => 'CanvasSaveException ${status.name}',
  PdfSaveFailed(:final problem, :final cause) => 'PdfSaveFailed ${problem.name}, ${_known(cause)}',
  _ => '${error.runtimeType}',
};

Future<void> _write(String path, String head, String body) async {
  try {
    if (RustLib.instance.initialized) {
      await core.writeFailure(path: path, head: head, body: body);
      return;
    }
    final entry = utf8.encode('$head\n$body\n\n');
    var log = await platform.readFile(path) ?? Uint8List(0);
    if (log.length + entry.length > _limit) {
      final recent = utf8.decode(log.sublist(log.length ~/ 2), allowMalformed: true);
      final cut = recent.indexOf('\n\n');
      log = utf8.encode(cut < 0 ? '' : recent.substring(cut + 2));
    }
    await platform.writeFile(path, Uint8List.fromList([...log, ...entry]));
  } catch (_) {
    return;
  }
}
