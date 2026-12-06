import 'dart:convert';
import 'dart:developer' as developer;
import 'dart:typed_data';

import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;
import 'src/rust/api.dart' as core;
import 'src/rust/canvas_file.dart';

enum ToolPosition { left, right, top, bottom }

/// What happens where highlighter strokes overlap: they blend into one even tint, or each
/// stroke adds its own tint, like real markers. One stroke never darkens itself.
enum HighlighterOverlap {
  blend('Blend together'),
  darken('Get darker');

  const HighlighterOverlap(this.label);

  final String label;
}

/// The colors and sizes offered for one drawing tool.
class BrushPresets {
  const BrushPresets({
    required this.name,
    required this.isHighlighter,
    required this.colors,
    required this.sizes,
    required this.minWidth,
    required this.maxWidth,
    required this.defaultColor,
    required this.defaultWidth,
  });

  final String name;
  final bool isHighlighter;
  final List<(String, int)> colors;
  final List<double> sizes;
  final double minWidth;
  final double maxWidth;
  final int defaultColor;
  final double defaultWidth;

  String colorName(int color) {
    for (final (name, value) in colors) {
      if (value == color) return name;
    }
    return 'Custom';
  }

  int readColor(Object? raw) =>
      raw is int && colors.any((entry) => entry.$2 == raw) ? raw : defaultColor;

  double readWidth(Object? raw) =>
      raw is num && raw.isFinite ? raw.toDouble().clamp(minWidth, maxWidth) : defaultWidth;
}

abstract final class DrawingPresets {
  static const darkInk = 0xFF202020;
  static const penWidth = 3.0;
  static const yellow = 0xFFF5C518;
  static const highlighterWidth = 20.0;

  static const pen = BrushPresets(
    name: 'Pen',
    isHighlighter: false,
    colors: [
      ('Dark ink', darkInk),
      ('Blue', 0xFF1E64E8),
      ('Red', 0xFFD93025),
      ('Green', 0xFF188038),
      ('Purple', 0xFF7E3AF2),
      ('Orange', 0xFFE65100),
    ],
    sizes: [1.5, 3.0, 5.0, 8.0],
    minWidth: 1.0,
    maxWidth: 16.0,
    defaultColor: darkInk,
    defaultWidth: penWidth,
  );

  static const highlighter = BrushPresets(
    name: 'Highlighter',
    isHighlighter: true,
    colors: [
      ('Yellow', yellow),
      ('Green', 0xFF34C759),
      ('Blue', 0xFF38BDF8),
      ('Pink', 0xFFF472B6),
      ('Orange', 0xFFFB923C),
    ],
    sizes: [12.0, 20.0, 28.0, 40.0],
    minWidth: 8.0,
    maxWidth: 48.0,
    defaultColor: yellow,
    defaultWidth: highlighterWidth,
  );
}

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
    this.penColor = DrawingPresets.darkInk,
    this.penWidth = DrawingPresets.penWidth,
    this.highlighterColor = DrawingPresets.yellow,
    this.highlighterWidth = DrawingPresets.highlighterWidth,
    this.highlighterOverlap = HighlighterOverlap.blend,
    this.selectMode = core.SelectMode.lasso,
    this.minimapVisible = true,
  });

  final String? canvasFolder;
  final ToolPosition? defaultToolPosition;
  final bool palmRejection;
  final bool fingerToPan;
  final bool penPopupShown;
  final Map<String, ToolPosition> perCanvasPositions;
  final int penColor;
  final double penWidth;
  final int highlighterColor;
  final double highlighterWidth;
  final HighlighterOverlap highlighterOverlap;
  final core.SelectMode selectMode;
  final bool minimapVisible;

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
    int? penColor,
    double? penWidth,
    int? highlighterColor,
    double? highlighterWidth,
    HighlighterOverlap? highlighterOverlap,
    core.SelectMode? selectMode,
    bool? minimapVisible,
  }) => DeviceSettings(
    canvasFolder: clearCanvasFolder ? null : (canvasFolder ?? this.canvasFolder),
    defaultToolPosition: clearDefaultToolPosition
        ? null
        : (defaultToolPosition ?? this.defaultToolPosition),
    palmRejection: palmRejection ?? this.palmRejection,
    fingerToPan: fingerToPan ?? this.fingerToPan,
    penPopupShown: penPopupShown ?? this.penPopupShown,
    perCanvasPositions: perCanvasPositions ?? this.perCanvasPositions,
    penColor: penColor ?? this.penColor,
    penWidth: penWidth ?? this.penWidth,
    highlighterColor: highlighterColor ?? this.highlighterColor,
    highlighterWidth: highlighterWidth ?? this.highlighterWidth,
    highlighterOverlap: highlighterOverlap ?? this.highlighterOverlap,
    selectMode: selectMode ?? this.selectMode,
    minimapVisible: minimapVisible ?? this.minimapVisible,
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
    'penColor': penColor,
    'penWidth': penWidth,
    'highlighterColor': highlighterColor,
    'highlighterWidth': highlighterWidth,
    'highlighterOverlap': highlighterOverlap.name,
    'selectMode': selectMode.name,
    'minimapVisible': minimapVisible,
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
      penColor: DrawingPresets.pen.readColor(json['penColor']),
      penWidth: DrawingPresets.pen.readWidth(json['penWidth']),
      highlighterColor: DrawingPresets.highlighter.readColor(json['highlighterColor']),
      highlighterWidth: DrawingPresets.highlighter.readWidth(json['highlighterWidth']),
      highlighterOverlap: HighlighterOverlap.values.asNameMap()[json['highlighterOverlap']] ??
        HighlighterOverlap.blend,
      selectMode: core.SelectMode.values.asNameMap()[json['selectMode']] ?? core.SelectMode.lasso,
      minimapVisible: json['minimapVisible'] is bool ? json['minimapVisible'] as bool : true,
    );
  }
}

class SettingsStore {
  SettingsStore({String? directory}) : directory = directory ?? platform.dataDirectory();

  final String? directory;
  CanvasHandle? _handle;
  bool _corruptOnLoad = false;
  Future<void> _saveChain = Future.value();

  String? get path => directory == null ? null : '$directory/settings.json';
  String? get _journalDirectory => directory == null ? null : '$directory/journal';

  Future<DeviceSettings> load() {
    final run = _saveChain.then((_) => _load());
    _saveChain = run.then((_) {}, onError: (Object _, StackTrace _) {});
    return run;
  }

  Future<DeviceSettings> _load() async {
    _corruptOnLoad = false;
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
      _corruptOnLoad = true;
      return const DeviceSettings();
    }
    _handle = null;
    _corruptOnLoad = true;
    return const DeviceSettings();
  }

  Future<void> _moveCorruptFileAside(String filePath) async {
    if (!platform.isLinuxCanvasFileSupported) {
      await platform.moveCorruptAside(filePath);
      _corruptOnLoad = false;
      _handle = null;
      return;
    }
    for (var n = 1; ; n++) {
      final backupName = n == 1 ? 'settings.json.corrupt' : 'settings.json.corrupt.$n';
      final out = await core.canvasFileRenamePath(path: filePath, newName: backupName);
      switch (out.status) {
        case core.RenameStatus.ok:
          _corruptOnLoad = false;
          _handle = null;
          return;
        case core.RenameStatus.taken:
          continue;
        case core.RenameStatus.invalid:
        case core.RenameStatus.unsupported:
        case core.RenameStatus.failed:
          final probe = await core.canvasFileOpen(path: filePath);
          if (probe.status == core.OpenStatus.notFound) {
            _corruptOnLoad = false;
            _handle = null;
            return;
          }
          throw SettingsSaveException(out.message ?? 'could not move corrupt settings file aside');
      }
    }
  }

  Future<void> save(DeviceSettings settings) {
    final run = _saveChain.then((_) => _write(settings));
    _saveChain = run.catchError((Object _, StackTrace _) {});
    return run;
  }

  Future<void> _write(DeviceSettings settings) async {
    final filePath = path;
    if (filePath == null) return;
    if (_corruptOnLoad) {
      await _moveCorruptFileAside(filePath);
    }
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
