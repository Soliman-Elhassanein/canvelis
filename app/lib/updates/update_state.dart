import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:io';

/// A downloaded and checked update waiting for the app to close.
class ReadyUpdate {
  const ReadyUpdate({required this.version, required this.package, required this.path, required this.sha256});

  final String version;

  /// `PackageKey.wireName` of the download.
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

/// An installed update that has not yet shown its first screen.
class PendingUpdate {
  const PendingUpdate({required this.version, required this.previousVersion, required this.previousPath});

  final String version;
  final String previousVersion;

  /// The kept previous copy: an AppImage or folder renamed to `.prev`, or the previous installer.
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

/// What this device remembers about updates, in `updates/state.json` in the app's data folder.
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

  /// When the last automatic check ran (successful or not), by the app's own clock.
  final DateTime? lastCheck;
  final int checkCount;
  final ReadyUpdate? ready;
  final PendingUpdate? pending;

  /// Starts of [pending] that ended without a first frame and without a clean exit.
  final int launchAttempts;

  /// Versions that failed to start; never installed again automatically.
  final List<String> rolledBack;

  /// Shows "Updated to x.y.z" once, then cleared.
  final String? justUpdatedTo;

  /// Shows the rollback message once, then cleared.
  final String? rolledBackFrom;

  /// The version whose "Update available" note was already shown (ask-first mode).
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

/// Reads and writes [UpdateState]. A missing or unreadable file reads as an empty state and never
/// stops the app from starting.
class UpdateStateStore {
  UpdateStateStore(this.folder);

  /// The `updates` folder inside the app's data folder.
  final String folder;

  File get _file => File('$folder/state.json');

  UpdateState loadSync() {
    try {
      final decoded = jsonDecode(_file.readAsStringSync());
      if (decoded is Map<String, Object?>) return UpdateState.fromJson(decoded);
    } on PathNotFoundException {
      return const UpdateState();
    } catch (error) {
      developer.log('Reading the update state failed; starting fresh', error: error);
    }
    return const UpdateState();
  }

  /// Writes to a temporary file and renames it over the old one, so a failed write keeps the old state.
  void saveSync(UpdateState state) {
    Directory(folder).createSync(recursive: true);
    final temp = File('$folder/state.json.tmp');
    temp.writeAsStringSync(jsonEncode(state.toJson()), flush: true);
    temp.renameSync(_file.path);
  }
}
