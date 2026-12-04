import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'src/rust/api.dart' as core;
import 'src/rust/canvas_file.dart';

enum ToolPosition { left, right, top, bottom }

String canvasIdToHex(List<int> bytes) {
  final out = StringBuffer();
  for (final byte in bytes) {
    out.write(byte.toRadixString(16).padLeft(2, '0'));
  }
  return out.toString();
}

class DeviceSettings {
  const DeviceSettings({
    this.canvasFolder,
    this.defaultToolPosition,
    this.palmRejection = true,
    this.fingerToPan = true,
    this.penPopupShown = false,
    this.perCanvasPositions = const {},
  });

  final String? canvasFolder;
  final ToolPosition? defaultToolPosition;
  final bool palmRejection;
  final bool fingerToPan;
  final bool penPopupShown;
  final Map<String, ToolPosition> perCanvasPositions;

  static ToolPosition defaultPositionForWidth(double width) =>
      width < 600.0 ? ToolPosition.bottom : ToolPosition.left;

  ToolPosition effectiveDefaultPosition(double width) =>
      defaultToolPosition ?? defaultPositionForWidth(width);

  ToolPosition effectivePosition({required String? canvasIdHex, required double width}) {
    if (canvasIdHex != null) {
      final override = perCanvasPositions[canvasIdHex];
      if (override != null) return override;
    }
    return effectiveDefaultPosition(width);
  }

  DeviceSettings copyWith({
    String? canvasFolder,
    bool clearCanvasFolder = false,
    ToolPosition? defaultToolPosition,
    bool clearDefaultToolPosition = false,
    bool? palmRejection,
    bool? fingerToPan,
    bool? penPopupShown,
    Map<String, ToolPosition>? perCanvasPositions,
  }) => DeviceSettings(
    canvasFolder: clearCanvasFolder ? null : (canvasFolder ?? this.canvasFolder),
    defaultToolPosition: clearDefaultToolPosition
        ? null
        : (defaultToolPosition ?? this.defaultToolPosition),
    palmRejection: palmRejection ?? this.palmRejection,
    fingerToPan: fingerToPan ?? this.fingerToPan,
    penPopupShown: penPopupShown ?? this.penPopupShown,
    perCanvasPositions: perCanvasPositions ?? this.perCanvasPositions,
  );

  Map<String, Object?> toJson() => {
    'canvasFolder': canvasFolder,
    'defaultToolPosition': defaultToolPosition?.name,
    'palmRejection': palmRejection,
    'fingerToPan': fingerToPan,
    'penPopupShown': penPopupShown,
    'perCanvasPositions': {
      for (final entry in perCanvasPositions.entries) entry.key: entry.value.name,
    },
  };

  static ToolPosition? _parsePosition(Object? raw) {
    if (raw is! String) return null;
    for (final pos in ToolPosition.values) {
      if (pos.name == raw) return pos;
    }
    return null;
  }

  factory DeviceSettings.fromJson(Map<String, Object?> json) {
    final rawPositions = json['perCanvasPositions'];
    final positions = <String, ToolPosition>{};
    if (rawPositions is Map) {
      for (final entry in rawPositions.entries) {
        final key = entry.key;
        final pos = _parsePosition(entry.value);
        if (key is String && pos != null) {
          positions[key] = pos;
        }
      }
    }
    return DeviceSettings(
      canvasFolder: json['canvasFolder'] is String ? json['canvasFolder'] as String : null,
      defaultToolPosition: _parsePosition(json['defaultToolPosition']),
      palmRejection: json['palmRejection'] is bool ? json['palmRejection'] as bool : true,
      fingerToPan: json['fingerToPan'] is bool ? json['fingerToPan'] as bool : true,
      penPopupShown: json['penPopupShown'] is bool ? json['penPopupShown'] as bool : false,
      perCanvasPositions: Map.unmodifiable(positions),
    );
  }
}

class SettingsStore {
  SettingsStore({String? directory}) : directory = directory ?? platform.dataDirectory();

  final String? directory;
  CanvasHandle? _handle;

  String? get path => directory == null ? null : '$directory/settings.json';
  String? get _journalDirectory => directory == null ? null : '$directory/journal';

  Future<DeviceSettings> load() async {
    final filePath = path;
    if (filePath == null) return const DeviceSettings();
    Uint8List? raw;
    if (platform.isLinuxCanvasFileSupported) {
      final journalDir = _journalDirectory;
      if (journalDir != null) {
        await core.canvasFileRecover(journalDir: journalDir);
      }
      final opened = await core.canvasFileOpen(path: filePath);
      switch (opened.status) {
        case core.OpenStatus.notFound:
          _handle = null;
          return const DeviceSettings();
        case core.OpenStatus.denied:
        case core.OpenStatus.other:
          developer.log('Reading settings failed; using defaults and keeping file', error: opened.message);
          _handle = null;
          return const DeviceSettings();
        case core.OpenStatus.ok:
          _handle = opened.handle;
          raw = opened.bytes;
      }
    } else {
      try {
        raw = await platform.readFile(filePath);
      } catch (error, stack) {
        developer.log('Reading settings failed; using defaults', error: error, stackTrace: stack);
        return const DeviceSettings();
      }
      if (raw == null) return const DeviceSettings();
    }

    try {
      final decoded = jsonDecode(utf8.decode(raw));
      if (decoded is Map<String, Object?>) {
        return DeviceSettings.fromJson(decoded);
      }
      if (decoded is Map) {
        return DeviceSettings.fromJson(decoded.map((k, v) => MapEntry(k.toString(), v)));
      }
    } catch (error, stack) {
      developer.log('Parsing settings failed; using defaults and keeping file', error: error, stackTrace: stack);
      _handle = null;
      return const DeviceSettings();
    }
    _handle = null;
    return const DeviceSettings();
  }

  Future<void> save(DeviceSettings settings) async {
    final filePath = path;
    if (filePath == null) return;
    final bytes = Uint8List.fromList(utf8.encode('${jsonEncode(settings.toJson())}\n'));
    if (!platform.isLinuxCanvasFileSupported) {
      await platform.writeFile(filePath, bytes);
      return;
    }
    final journalDir = _journalDirectory!;
    await platform.ensureParentDirectory(filePath);
    final handle = _handle;
    if (handle == null) {
      final created = await core.canvasFileCreate(path: filePath, bytes: bytes, journalDir: journalDir);
      if (created.status == core.CreateStatus.ok) {
        _handle = created.handle;
        return;
      }
      if (created.status != core.CreateStatus.exists) {
        throw SettingsSaveException(created.message ?? 'could not create settings file');
      }
      final existing = await core.canvasFileOpen(path: filePath);
      if (existing.status != core.OpenStatus.ok || existing.handle == null) {
        throw SettingsSaveException(existing.message ?? 'could not open existing settings file');
      }
      _handle = existing.handle;
    }
    final saved = await core.canvasFileSave(handle: _handle!, bytes: bytes, journalDir: journalDir);
    if (saved.status != core.SaveStatus.saved) {
      throw SettingsSaveException(saved.message ?? 'could not save settings (${saved.status.name})');
    }
    _handle = saved.handle;
  }
}

class SettingsSaveException implements Exception {
  const SettingsSaveException(this.message);

  final String message;

  @override
  String toString() => 'SettingsSaveException($message)';
}
