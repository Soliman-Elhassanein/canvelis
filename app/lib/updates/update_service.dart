import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

import '../canvas/adapters/failure_log.dart';
import '../src/rust/api.dart' as core;
import 'install_kind.dart';
import 'release_list.dart';
import 'update_source.dart' as source;
import 'update_state.dart';

sealed class UpdateStatus {
  const UpdateStatus();
}

class UpdateIdle extends UpdateStatus {
  const UpdateIdle();
}

class UpdateChecking extends UpdateStatus {
  const UpdateChecking();
}

class UpdateUpToDate extends UpdateStatus {
  const UpdateUpToDate();
}

class UpdateAvailable extends UpdateStatus {
  const UpdateAvailable(this.version, this.notesUrl, {this.skippedAfterFailure = false});

  final String version;
  final Uri notesUrl;

  final bool skippedAfterFailure;
}

class UpdateDownloading extends UpdateStatus {
  const UpdateDownloading(this.version, this.fraction);

  final String version;

  final double fraction;
}

class UpdateReady extends UpdateStatus {
  const UpdateReady(this.version, this.notesUrl, this.path);

  final String version;
  final Uri notesUrl;
  final String path;
}

enum UpdateProblem { offline, unavailable, unverified, noSpace }

class UpdateFailed extends UpdateStatus {
  const UpdateFailed(this.problem, {this.neededBytes});

  final UpdateProblem problem;
  final int? neededBytes;
}

class UpdateNotAvailableHere extends UpdateStatus {
  const UpdateNotAvailableHere();
}

class UpdateService {
  UpdateService({
    required this.kind,
    required this.stateStore,
    required this.downloadFolder,
    this.runningVersion = source.appVersion,
    HttpClient Function()? httpClient,
    DateTime Function()? clock,
    Uri? releaseListUrl,
    Uri? releaseSignatureUrl,
    bool Function(List<int> data, String signature)? verifySignature,
    Future<bool> Function(String path, int size, String sha256)? verifyFile,
    String? testDownloadBase,
    this.checkBudget = const Duration(seconds: 10),
  })  : _httpClient = httpClient ?? HttpClient.new,
        _clock = clock ?? DateTime.now,
        _listUrl = releaseListUrl ?? source.releaseListUrl,
        _signatureUrl = releaseSignatureUrl ?? source.releaseSignatureUrl,
        _verifySignature = verifySignature ?? source.verifyReleaseSignature,
        _verifyFile = verifyFile ?? _coreVerifyFile,
        _testDownloadBase = testDownloadBase ?? source.testDownloadBase;

  final InstallKind kind;
  final UpdateStateStore stateStore;

  final String downloadFolder;
  final String runningVersion;
  final HttpClient Function() _httpClient;
  final DateTime Function() _clock;
  final Uri _listUrl;
  final Uri _signatureUrl;
  final bool Function(List<int> data, String signature) _verifySignature;
  final Future<bool> Function(String path, int size, String sha256) _verifyFile;
  final String? _testDownloadBase;

  final Duration checkBudget;
  static const checkEvery = Duration(hours: 24);

  final status = ValueNotifier<UpdateStatus>(const UpdateIdle());
  ReleaseList? _latest;
  bool _busy = false;

  static Future<bool> _coreVerifyFile(String path, int size, String sha256) =>
      core.updateVerifyFile(path: path, size: BigInt.from(size), sha256: sha256);

  bool autoCheckDue() {
    final last = stateStore.loadSync().lastCheck;
    final now = _clock();
    return last == null || now.isBefore(last) || now.difference(last) >= checkEvery;
  }

  Future<UpdateStatus> check({bool manual = false}) async {
    if (kind == InstallKind.development) return _set(const UpdateNotAvailableHere());
    if (_busy) return status.value;
    _busy = true;
    final previous = status.value;
    _set(const UpdateChecking());
    try {
      final result = await _fetchLatest().timeout(checkBudget);
      if (!manual) {
        final state = stateStore.loadSync();
        stateStore.saveSync(state.copyWith(lastCheck: _clock(), checkCount: state.checkCount + 1));
      }
      if (!manual && result is UpdateAvailable && result.skippedAfterFailure) {
        _set(previous);
        return result;
      }
      return _set(result);
    } catch (error, stack) {
      if (_isConnectionProblem(error)) return _set(const UpdateFailed(UpdateProblem.offline));
      if (error is! HttpException && error is! _HttpStatus) {
        logFailure('Checking for updates failed', error, stack);
      }
      return _set(const UpdateFailed(UpdateProblem.unavailable));
    } finally {
      _busy = false;
    }
  }

  static bool _isConnectionProblem(Object error) =>
      error is SocketException || error is TlsException || error is TimeoutException;

  Future<UpdateStatus> _fetchLatest() async {
    final client = _httpClient()..connectionTimeout = checkBudget;
    try {
      final (listBytes, signature) = await (_get(client, _listUrl), _get(client, _signatureUrl)).wait;
      if (!_verifySignature(listBytes, utf8.decode(signature, allowMalformed: true))) {
        logFailure('Verifying the signature of the update list failed');
        return const UpdateFailed(UpdateProblem.unverified);
      }
      final list = parseReleaseList(listBytes, testDownloadBase: _testDownloadBase);
      if (list == null) {
        logFailure('Reading the update list failed');
        return const UpdateFailed(UpdateProblem.unverified);
      }
      _latest = list;
      if (compareVersions(list.version, runningVersion) <= 0) return const UpdateUpToDate();
      final ready = stateStore.loadSync().ready;
      if (ready != null && ready.package == kind.package?.wireName &&
          ready.version == list.version && File(ready.path).existsSync()) {
        return UpdateReady(list.version, list.notesUrl, ready.path);
      }
      final skipped = stateStore.loadSync().rolledBack.contains(list.version);
      return UpdateAvailable(list.version, list.notesUrl, skippedAfterFailure: skipped);
    } on ParallelWaitError<(List<int>?, List<int>?), (AsyncError?, AsyncError?)> catch (error) {
      final first = error.errors.$1 ?? error.errors.$2!;
      Error.throwWithStackTrace(first.error, first.stackTrace);
    } finally {
      client.close(force: true);
    }
  }

  static Future<List<int>> _get(HttpClient client, Uri url) async {
    final request = await client.getUrl(url);
    final response = await request.close();
    if (response.statusCode != HttpStatus.ok) {
      await response.drain<void>();
      throw _HttpStatus(response.statusCode);
    }
    final bytes = <int>[];
    await for (final chunk in response) {
      bytes.addAll(chunk);
      if (bytes.length > 1 << 20) throw const HttpException('Release list too large');
    }
    return bytes;
  }

  ReleaseDownload? get latestDownload {
    final package = kind.package;
    return package == null ? null : _latest?.files[package];
  }

  bool shouldInstallAutomatically(UpdateStatus result) =>
      result is UpdateAvailable && !result.skippedAfterFailure && kind.selfUpdating;

  Future<UpdateStatus> download() async {
    final latest = _latest;
    final file = latestDownload;
    if (latest == null || file == null) return status.value;
    if (_busy) return status.value;
    final name = file.url.pathSegments.last;
    if (!RegExp(r'^[A-Za-z0-9][A-Za-z0-9._-]*$').hasMatch(name)) {
      logFailure('Reading the update list failed');
      return _set(const UpdateFailed(UpdateProblem.unverified));
    }
    final finalPath = '$downloadFolder/$name${kind.selfUpdating ? '.download' : ''}';
    final part = File('$finalPath.part');
    _busy = true;
    try {
      Directory(downloadFolder).createSync(recursive: true);
      _set(UpdateDownloading(latest.version, 0));
      await _fetchTo(part, file, latest.version);
      if (!await _verifyFile(part.path, file.size, file.sha256)) {
        logFailure('Verifying a downloaded update failed');
        part.deleteSync();
        return _set(const UpdateFailed(UpdateProblem.unverified));
      }
      part.renameSync(finalPath);
      final state = stateStore.loadSync();
      final recorded = stateStore.saveSync(state.copyWith(
        ready: ReadyUpdate(
          version: latest.version,
          package: kind.package!.wireName,
          path: finalPath,
          sha256: file.sha256,
        ),
      ));
      if (!recorded) return _set(const UpdateFailed(UpdateProblem.unavailable));
      return _set(UpdateReady(latest.version, latest.notesUrl, finalPath));
    } catch (error, stack) {
      if (_isConnectionProblem(error)) return _set(const UpdateFailed(UpdateProblem.offline));
      logFailure('Downloading an update failed', error is _HttpStatus ? error.code : error, stack);
      if (error is! FileSystemException) return _set(const UpdateFailed(UpdateProblem.unavailable));
      final written = _discard(part);
      if (error.osError?.errorCode == 28 || error.osError?.errorCode == 112) {
        return _set(UpdateFailed(UpdateProblem.noSpace, neededBytes: file.size - written));
      }
      return _set(const UpdateFailed(UpdateProblem.unavailable));
    } finally {
      _busy = false;
    }
  }

  static int _discard(File part) {
    try {
      final written = part.lengthSync();
      part.deleteSync();
      return written;
    } on FileSystemException {
      return 0;
    }
  }

  Future<void> _fetchTo(File part, ReleaseDownload file, String version) async {
    final client = _httpClient()..connectionTimeout = checkBudget;
    try {
      var have = part.existsSync() ? part.lengthSync() : 0;
      if (have >= file.size) {
        part.deleteSync();
        have = 0;
      }
      final request = await client.getUrl(file.url);
      if (have > 0) request.headers.set(HttpHeaders.rangeHeader, 'bytes=$have-');
      final response = await request.close().timeout(checkBudget);
      final resumed = response.statusCode == HttpStatus.partialContent && have > 0;
      if (!resumed && response.statusCode != HttpStatus.ok) {
        throw _HttpStatus(response.statusCode);
      }
      if (!resumed) have = 0;
      final sink = part.openWrite(mode: resumed ? FileMode.append : FileMode.write);
      try {
        var received = have;
        var lastShown = -1;
        await for (final chunk in response.timeout(const Duration(seconds: 30))) {
          sink.add(chunk);
          received += chunk.length;
          if (received > file.size) throw const HttpException('Download larger than listed');
          final percent = received * 100 ~/ file.size;
          if (percent != lastShown) {
            lastShown = percent;
            _set(UpdateDownloading(version, received / file.size));
          }
        }
        await sink.flush();
      } finally {
        await sink.close();
      }
    } finally {
      client.close(force: true);
    }
  }

  UpdateStatus _set(UpdateStatus next) {
    status.value = next;
    return next;
  }

  void dispose() => status.dispose();
}

class _HttpStatus implements Exception {
  const _HttpStatus(this.code);

  final int code;
}
