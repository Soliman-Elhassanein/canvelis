import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../src/rust/api.dart' as core;
import '../../src/rust/frb_generated.dart' show RustLib;
import '../../updates/update_source.dart' show appVersion;
import '../app/pdf_pages.dart' show PdfSaveFailed;
import 'canvas_save_exception.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

const failureLogLimit = 1 << 20;
const _mostWaiting = 100;
const _mostFrames = 100;
final _frame = RegExp(r'^(#\d+) +.+ \((dart|package):([\w./-]+)(:\d+(?::\d+)?)\)$');
final _appSource = RegExp(r'^canvelis/((?:\w+/)*\w+\.dart)$');
final _storedFrame = RegExp(r'^#\d+ \((?:dart|package|app:[0-9a-f]{12}):\d+(?::\d+)?\)$');
final _cast = RegExp(r"^type '[\w?]+' is not a subtype of type '[\w?]+' in type cast$");
const _logFormat = '[redacted-v2]';
final _about = '${appVersion.isEmpty ? 'development' : appVersion} ${Platform.operatingSystem} $_logFormat';

String? _path;
int _waiting = 0;
Future<void> _written = Future.value();

void startFailureLog() {
  final folder = platform.dataDirectory();
  if (folder == null) return;
  _path = '$folder/failures.log';
  final present = FlutterError.onError;
  FlutterError.onError = (details) {
    final area = switch (details.library) {
      'widgets library' || 'rendering library' || 'gestures library' || 'scheduler library' => details.library,
      _ => 'Flutter',
    };
    logFailure('Uncaught error in $area', details.exception, details.stack);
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

String _safeFrame(RegExpMatch frame) {
  final app = frame[2] == 'package' ? _appSource.firstMatch(frame[3]!) : null;
  final source = app == null ? frame[2] : 'app:${sha256.convert(utf8.encode(app[1]!)).toString().substring(0, 12)}';
  return '${frame[1]} ($source${frame[4]})';
}

void logFailure(String what, [Object? error, StackTrace? stack]) {
  developer.log(what, error: error, stackTrace: stack);
  final path = _path;
  if (path == null || _waiting >= _mostWaiting) return;
  final head = '${DateTime.now().toUtc().toIso8601String()} $_about';
  final body = [
    error == null ? what : '$what: ${_known(error)}',
    for (final line in LineSplitter.split('${stack ?? StackTrace.current}').take(_mostFrames))
      if (line.length <= 512)
        if (_frame.firstMatch(line) case final match?) _safeFrame(match),
  ].join('\n');
  _waiting++;
  _written = _written.then((_) => _write(path, head, body)).whenComplete(() => _waiting--);
}

@visibleForTesting
Future<void> get pendingFailureWrites => _written;

Future<void> failuresWritten() => _written.timeout(const Duration(seconds: 1), onTimeout: () {});

bool hasLegacyFailures(String log) {
  final timestamp = RegExp(r'^\d{4}-\d\d-\d\dT[\d:.]+Z ');
  for (final line in LineSplitter.split(log)) {
    if (timestamp.hasMatch(line) && !line.endsWith(' $_logFormat')) return true;
    if (line.startsWith('#') && (line.length > 512 || !_storedFrame.hasMatch(line))) return true;
  }
  return false;
}

Future<String> previewFailureLog() async {
  await failuresWritten();
  final folder = platform.dataDirectory();
  if (folder == null) return '';
  final bytes = await platform.readFile('$folder/failures.log');
  if (bytes == null) return '';
  final preview = StringBuffer();
  for (final entry in utf8.decode(bytes, allowMalformed: true).split('\n\n')) {
    final end = entry.indexOf('\n');
    if (end > 0 && entry.substring(0, end).endsWith(' $_logFormat') && !hasLegacyFailures(entry)) {
      preview.write('$entry\n\n');
    }
  }
  return preview.toString();
}

String _known(Object? error) => switch (error) {
  TypeError() => _cast.hasMatch('$error') ? '$error' : 'TypeError',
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
    if (entry.length > failureLogLimit) return;
    if (log.length + entry.length > failureLogLimit) {
      final keep = (failureLogLimit - entry.length).clamp(0, failureLogLimit ~/ 2);
      final recent = utf8.decode(Uint8List.sublistView(log, log.length - keep), allowMalformed: true);
      final cut = recent.indexOf('\n\n');
      log = utf8.encode(cut < 0 ? '' : recent.substring(cut + 2));
    }
    await platform.writeFile(path, (BytesBuilder(copy: false)..add(log)..add(entry)).takeBytes());
  } catch (_) {
    return;
  }
}
