import 'dart:async';
import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';
import 'dart:typed_data' show BytesBuilder;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';

import '../../performance.dart';
import '../../src/rust/api.dart' as core;
import '../../src/rust/frb_generated.dart' show RustLib;
import '../../updates/update_source.dart' show appVersion;
import '../app/pdf_pages.dart' show PdfSaveFailed, PdfSaveProblem;
import 'canvas_save_exception.dart';
import 'performance_history.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

const failureLogLimit = 1 << 20;
const _mostWaiting = 100;
const _mostFrames = 100;
final _frame = RegExp(r'^(#\d+) +.+ \((dart|package):([\w./-]+)(:\d+(?::\d+)?)\)$');
final _appSource = RegExp(r'^canvelis/((?:\w+/)*\w+\.dart)$');
final _storedFrame = RegExp(r'^#\d+ \((?:dart|package|app:[0-9a-f]{12}):\d+(?::\d+)?\)$');
const _logFormat = '[redacted-v2]';
final _about = '${appVersion.isEmpty ? 'development' : appVersion} ${Platform.operatingSystem} $_logFormat';

String? _path;
int _waiting = 0;
Future<void> _written = Future.value();

final _recent = <String>[];
void Function()? flushPerformance;

String benchmarkReport(Map<Workload, InkSummary> results) => [
  'Benchmark ${DateTime.now().toUtc().toIso8601String()} $_about',
  for (final workload in Workload.values) ...[workload.label, results[workload]!.description],
].join('\n');

void logPerformance(InkSummary summary) {
  final path = _path;
  if (path == null || _waiting >= _mostWaiting) return;
  final date = DateTime.now().toUtc().toIso8601String();
  final body = 'Live $date\n${summary.description}';
  if (!validLive(body.split('\n'), 0)) return;
  if (_recent.length == 3) _recent.removeAt(0);
  _recent.add(body);
  _enqueue(path, '$date $_about', body);
}

void startFailureLog() {
  _recent.clear();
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
  flushPerformance?.call();
  final head = '${DateTime.now().toUtc().toIso8601String()} $_about';
  final body = [
    error == null ? what : '$what: ${_safeCause(error)}',
    for (final line in LineSplitter.split('${stack ?? StackTrace.current}').take(_mostFrames))
      if (line.length <= 512)
        if (_frame.firstMatch(line) case final match?) _safeFrame(match),
    ..._recent,
  ].join('\n');
  _enqueue(path, head, body);
}

void _enqueue(String path, String head, String body) {
  _waiting++;
  _written = _written.then((_) => _write(path, head, body)).whenComplete(() => _waiting--);
}

@visibleForTesting
Future<void> get pendingFailureWrites => _written;

Future<void> failuresWritten() {
  flushPerformance?.call();
  return _written.timeout(const Duration(seconds: 1), onTimeout: () {});
}

const _contexts = {
  'Bringing back the version before an update failed',
  'Bringing back the version before an update failed; it is gone',
  'Changing canvas status bar visibility failed',
  'Checking for updates failed',
  'Clearing the delivered feedback draft failed',
  'Copying an area failed',
  'Deleting old update files failed',
  'Downloading an update failed',
  'Finding a PDF failed',
  'Finishing a confirmed exit failed',
  'Installing an update failed',
  'Installing an update failed; the download is gone',
  'Making the export failed',
  'Marking a PDF failed',
  'No frame rendered for the close dialog. Saving the canvas and exiting.',
  'Opening a PDF failed',
  'Opening a downloaded update failed',
  'Opening the PDF picker failed',
  'Opening the export picker failed',
  'Parsing canvas failed; keeping file untouched',
  'Parsing failed',
  'Parsing settings failed; using defaults and keeping file',
  'Persisting canvas settings failed',
  'Reading canvas failed; keeping file untouched',
  'Reading settings failed; using defaults',
  'Reading settings failed; using defaults and keeping file',
  'Reading the PDF failed',
  'Reading the links of a PDF failed',
  'Reading the marks of a PDF failed',
  'Reading the update list failed',
  'Reading the update state failed; starting fresh',
  'Removing the feedback staging folder failed',
  'Restoring the theme failed',
  'Retrying save before leaving canvas failed',
  'Rust panic',
  'Saving before leaving canvas failed',
  'Saving failed',
  'Saving marks into a PDF failed',
  'Saving settings on quit timed out',
  'Saving setup defaults failed',
  'Saving the canvas failed',
  'Saving the canvas on quit failed; closing anyway',
  'Saving the recent list failed',
  'Saving the update state failed',
  'Starting updates failed',
  'Surveying the export failed',
  'Uncaught error',
  'Uncaught error in Flutter',
  'Uncaught error in gestures library',
  'Uncaught error in rendering library',
  'Uncaught error in scheduler library',
  'Uncaught error in widgets library',
  'Unpacking an update failed',
  'Verifying a downloaded update failed',
  'Verifying the signature of the update list failed',
  'Writing Markdown pictures failed',
  'Writing the export failed',
};

const _errors = {
  'Null', 'PdfMissing', 'PdfNeedsPassword', 'Error', 'ArgumentError', 'AssertionError', 'ConcurrentModificationError', 'Exception', 'FlutterError',
  'FormatException', 'HttpException', 'LateInitializationError', 'MissingPluginException', 'NoSuchMethodError',
  'OutOfMemoryError', 'PlatformException', 'ProcessException', 'RangeError', 'SettingsSaveException',
  'StackOverflowError', 'StateError', 'String', 'TimeoutException', 'TypeError', 'UnsupportedError',
  'noSpace', 'noPermission', 'placeGone', 'tooLarge', 'isOpenCanvas', 'other',
  'windowsUser', 'windowsMachine', 'windowsPortable', 'linuxAppImage', 'linuxFolder', 'linuxDeb',
  'linuxReadOnly', 'macosBundle', 'macosReadOnly', 'androidGithub', 'store', 'development',
};

final _code = RegExp(r'^-?\d{1,10}$');
final _systemError = RegExp(r'^(FileSystem|PathAccess|PathExists|PathNotFound|Socket)Exception (null|-?\d{1,10})$');
const _type = r'(?:String|int|double|bool|num|Null|Object|List|Map|dynamic)\??';
final _safeCast = RegExp("^type '$_type' is not a subtype of type '$_type' in type cast\$");

bool _validError(String value) {
  if (_errors.contains(value) || _code.hasMatch(value) || _systemError.hasMatch(value) || _safeCast.hasMatch(value)) {
    return true;
  }
  return core.OpenStatus.values.any((e) => value == e.name) ||
      core.SaveStatus.values.any((e) => value == 'CanvasSaveException ${e.name}');
}

bool _validCause(String text) {
  if (_validError(text)) return true;
  final parts = text.split(', ');
  return parts.length == 2 && PdfSaveProblem.values.any((e) => parts.first == 'PdfSaveFailed ${e.name}') &&
      _validError(parts.last);
}

bool _validEntry(String entry) {
  if (entry.startsWith('Benchmark ')) return completeBenchmark(entry);
  final lines = entry.split('\n');
  if (lines.length < 2 || !validLogHeader(lines.first)) return false;
  if (lines[1].startsWith('Live ')) {
    return lines.length == 6 && lines[1] == 'Live ${lines.first.split(" ").first}' && validLive(lines, 1);
  }
  final split = lines[1].indexOf(': ');
  final context = split < 0 ? lines[1] : lines[1].substring(0, split);
  if (!_contexts.contains(context) || (split >= 0 && !_validCause(lines[1].substring(split + 2)))) return false;
  var i = 2;
  while (i < lines.length && lines[i].startsWith('#')) {
    if (i >= 2 + _mostFrames || lines[i].length > 512 || !_storedFrame.hasMatch(lines[i])) return false;
    i++;
  }
  return i == lines.length || validLive(lines, i);
}

bool hasLegacyFailures(String log) {
  if (log.isEmpty) return false;
  if (log.length > failureLogLimit || utf8.encode(log).length > failureLogLimit) return true;
  final entries = log.split('\n\n');
  final count = entries.length - (entries.last.isEmpty ? 1 : 0);
  return entries.take(count).any((entry) => !_validEntry(entry));
}

Future<String> previewFailureLog() async {
  await failuresWritten();
  final folder = platform.dataDirectory();
  if (folder == null) return '';
  final benchmark = await lastBenchmark();
  final entries = <String>[if (benchmark != null) '$benchmark\n\n'];
  var remaining = failureLogLimit - (entries.isEmpty ? 0 : utf8.encode(entries.first).length);
  try {
    final bytes = await platform.readFile('$folder/failures.log');
    if (bytes == null) return entries.join();
    for (final entry in utf8.decode(bytes, allowMalformed: true).split('\n\n').reversed) {
      if (!_validEntry(entry)) continue;
      remaining -= utf8.encode(entry).length + 2;
      if (remaining < 0) break;
      entries.add('$entry\n\n');
    }
  } catch (_) {
    return entries.join();
  }
  return entries.reversed.join();
}

String _safeCause(Object error) {
  final cause = _known(error);
  return _validCause(cause) ? cause : 'Error';
}

String _known(Object? error) => switch (error) {
  TypeError() => _safeCast.hasMatch('$error') ? '$error' : 'TypeError',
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
