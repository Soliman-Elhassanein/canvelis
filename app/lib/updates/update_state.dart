import 'dart:convert';
import 'dart:io';

import '../canvas/adapters/failure_log.dart';

class ReadyUpdate {
  const ReadyUpdate({required this.version, required this.package, required this.path, required this.sha256});

  final String version;

  final String package;
  final String path;
  final String sha256;

  Map<String, Object?> toJson() => {'version': version, 'package': package, 'path': path, 'sha256': sha256};

  static ReadyUpdate? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final (version, package, path, sha) = (raw['version'], raw['package'], raw['path'], raw['sha256']);
    if (version is! String || package is! String || path is! String || sha is! String) return null;
    return ReadyUpdate(version: version, package: package, path: path, sha256: sha);
  }
}

class PendingUpdate {
  const PendingUpdate({required this.version, required this.previousVersion, required this.previousPath});

  final String version;
  final String previousVersion;

  final String previousPath;

  Map<String, Object?> toJson() =>
      {'version': version, 'previousVersion': previousVersion, 'previousPath': previousPath};

  static PendingUpdate? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final (version, previous, path) = (raw['version'], raw['previousVersion'], raw['previousPath']);
    if (version is! String || previous is! String || path is! String) return null;
    return PendingUpdate(version: version, previousVersion: previous, previousPath: path);
  }
}

class UpdateState {
  const UpdateState({
    this.lastCheck,
    this.checkCount = 0,
    this.ready,
    this.pending,
    this.launchAttempts = 0,
    this.rolledBack = const [],
    this.justUpdatedTo,
    this.rolledBackFrom,
    this.noticeShownFor,
  });

  final DateTime? lastCheck;
  final int checkCount;
  final ReadyUpdate? ready;
  final PendingUpdate? pending;

  final int launchAttempts;

  final List<String> rolledBack;

  final String? justUpdatedTo;

  final String? rolledBackFrom;

  final String? noticeShownFor;

  UpdateState copyWith({
    DateTime? lastCheck,
    int? checkCount,
    ReadyUpdate? ready,
    bool clearReady = false,
    PendingUpdate? pending,
    bool clearPending = false,
    int? launchAttempts,
    List<String>? rolledBack,
    String? justUpdatedTo,
    bool clearJustUpdatedTo = false,
    String? rolledBackFrom,
    bool clearRolledBackFrom = false,
    String? noticeShownFor,
  }) =>
      UpdateState(
        lastCheck: lastCheck ?? this.lastCheck,
        checkCount: checkCount ?? this.checkCount,
        ready: clearReady ? null : ready ?? this.ready,
        pending: clearPending ? null : pending ?? this.pending,
        launchAttempts: launchAttempts ?? this.launchAttempts,
        rolledBack: rolledBack ?? this.rolledBack,
        justUpdatedTo: clearJustUpdatedTo ? null : justUpdatedTo ?? this.justUpdatedTo,
        rolledBackFrom: clearRolledBackFrom ? null : rolledBackFrom ?? this.rolledBackFrom,
        noticeShownFor: noticeShownFor ?? this.noticeShownFor,
      );

  Map<String, Object?> toJson() => {
        'lastCheck': lastCheck?.millisecondsSinceEpoch,
        'checkCount': checkCount,
        'ready': ready?.toJson(),
        'pending': pending?.toJson(),
        'launchAttempts': launchAttempts,
        'rolledBack': rolledBack,
        'justUpdatedTo': justUpdatedTo,
        'rolledBackFrom': rolledBackFrom,
        'noticeShownFor': noticeShownFor,
      };

  static UpdateState fromJson(Map<String, Object?> json) {
    final last = json['lastCheck'];
    final rolled = json['rolledBack'];
    String? text(String key) => json[key] is String ? json[key] as String : null;
    int count(String key) => json[key] is int && (json[key] as int) >= 0 ? json[key] as int : 0;
    return UpdateState(
      lastCheck: last is int ? DateTime.fromMillisecondsSinceEpoch(last) : null,
      checkCount: count('checkCount'),
      ready: ReadyUpdate.fromJson(json['ready']),
      pending: PendingUpdate.fromJson(json['pending']),
      launchAttempts: count('launchAttempts'),
      rolledBack: rolled is List ? List.unmodifiable(rolled.whereType<String>()) : const [],
      justUpdatedTo: text('justUpdatedTo'),
      rolledBackFrom: text('rolledBackFrom'),
      noticeShownFor: text('noticeShownFor'),
    );
  }
}

class UpdateStateStore {
  UpdateStateStore(this.folder);

  final String folder;

  File get _file => File('$folder/state.json');

  UpdateState loadSync() {
    try {
      final decoded = jsonDecode(_file.readAsStringSync());
      if (decoded is Map<String, Object?>) return UpdateState.fromJson(decoded);
    } on PathNotFoundException {
      return const UpdateState();
    } catch (error, stack) {
      logFailure('Reading the update state failed; starting fresh', error, stack);
    }
    return const UpdateState();
  }

  bool saveSync(UpdateState state) {
    try {
      Directory(folder).createSync(recursive: true);
      final temp = File('$folder/state.json.tmp');
      temp.writeAsStringSync(jsonEncode(state.toJson()), flush: true);
      temp.renameSync(_file.path);
      return true;
    } on FileSystemException catch (error, stack) {
      logFailure('Saving the update state failed', error, stack);
      return false;
    }
  }
}
