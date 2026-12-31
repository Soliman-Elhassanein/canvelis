import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import '../canvas/adapters/local_store_web.dart'
    if (dart.library.io) '../canvas/adapters/local_store_io.dart'
    as platform;
import '../src/rust/api.dart' as core;

/// A panel descriptor returned by the extension host.
///
/// The schema is deliberately generic: [body] is rendered by
/// `ExtensionPanelOverlay` and interpreted as a small widget tree.
@immutable
class PanelDescriptor {
  const PanelDescriptor({
    required this.id,
    required this.title,
    required this.package,
    required this.body,
  });

  final String id;
  final String title;
  final String package;
  final Map<String, dynamic> body;

  static PanelDescriptor? tryParse(Object? value) {
    if (value is! Map) return null;
    try {
      final map = Map<String, dynamic>.from(value);
      final id = map['id'];
      if (id is! String || id.isEmpty) return null;
      final title = map['title'];
      final package = map['package'];
      final body = map['body'];
      return PanelDescriptor(
        id: id,
        title: title is String ? title : id,
        package: package is String ? package : '',
        body: body is Map ? Map<String, dynamic>.from(body) : const {},
      );
    } catch (_) {
      return null;
    }
  }
}

/// Process-wide bridge to the Rust extension host.
///
/// All FRB calls are synchronous, so this service is synchronous after
/// [ensureStarted]. It never throws into the UI: failures are recorded in
/// [lastError] and callers get safe defaults instead.
class ExtensionHost extends ChangeNotifier {
  ExtensionHost._();

  static final ExtensionHost instance = ExtensionHost._();

  static const _maxPendingNotifications = 32;

  bool _started = false;
  bool _ready = false;
  String? _lastError;
  Map<String, Object?> _summary = const {};
  List<PanelDescriptor> _panels = const [];
  final List<String> _pendingNotifications = [];
  void Function(String message)? _onNotification;
  Object? _documentOwner;

  /// Whether the native extension host completed initialization.
  bool get isReady => _ready;

  /// The last failure seen by the host, or null if none.
  String? get lastError => _lastError;

  /// The parsed JSON summary returned by `pluginInit`.
  Map<String, Object?> get summary => _summary;

  /// Panel descriptors most recently reported by the native host.
  List<PanelDescriptor> get panels => _panels;

  /// Called for every notification drained from the native host.
  ///
  /// Notifications that arrive before a listener is attached are buffered and
  /// delivered when one is set.
  void Function(String message)? get onNotification => _onNotification;

  set onNotification(void Function(String message)? listener) {
    _onNotification = listener;
    if (listener == null || _pendingNotifications.isEmpty) return;
    final pending = List<String>.of(_pendingNotifications);
    _pendingNotifications.clear();
    for (final message in pending) {
      try {
        listener(message);
      } catch (error) {
        _lastError = '$error';
      }
    }
  }

  /// Initializes the native extension host once. Safe to call repeatedly.
  void ensureStarted() {
    if (_started) return;
    _started = true;
    try {
      final directory = platform.dataDirectory();
      if (directory == null) {
        _lastError = 'No app data directory available for extensions';
        return;
      }
      final raw = core.pluginInit(dataDir: directory);
      _lastError = null;
      _summary = _parseSummary(raw);
      _ready = true;
    } catch (error) {
      _lastError = '$error';
      return;
    }
    _reloadPanels();
    _drainNotifications();
    notifyListeners();
  }

  /// Re-reads panel descriptors from the native host.
  void refreshPanels() {
    final wasStarted = _started;
    ensureStarted();
    if (!_ready) return;
    if (!wasStarted) return;
    _reloadPanels();
    _drainNotifications();
    notifyListeners();
  }

  /// Routes a normalized key name such as `a`, `1`, `space`, or `escape`.
  ///
  /// Returns true when the extension host consumed the key.
  bool handleKey(String key) {
    ensureStarted();
    if (!_ready) return false;
    try {
      final consumed = core.pluginKeyEvent(key: key);
      _drainNotifications();
      if (consumed) refreshPanels();
      return consumed;
    } catch (error) {
      _lastError = '$error';
      return false;
    }
  }

  /// Drops any partially matched key sequence without firing a binding.
  void cancelKeySequence() {
    if (!_ready) return;
    try {
      core.pluginKeyEvent(key: 'escape');
    } catch (error) {
      _lastError = '$error';
    }
  }

  /// Tells the native host which canvas/document is active.
  ///
  /// When [owner] is supplied, [clearDocument] can later clear the document
  /// only if this call is still the active one, avoiding an outgoing screen's
  /// dispose from clobbering a newly opened canvas.
  void setDocument(String? id, {Object? owner}) {
    ensureStarted();
    if (!_ready) return;
    _documentOwner = id == null ? null : owner;
    try {
      core.pluginSetDocument(documentId: id);
    } catch (error) {
      _lastError = '$error';
    }
  }

  /// Clears the active document only if [owner] still owns it.
  void clearDocument(Object owner) {
    if (!identical(_documentOwner, owner)) return;
    setDocument(null);
  }

  /// Sends a JSON panel event and applies the updated descriptor, if any.
  void sendPanelEvent(String panelId, String eventJson) {
    ensureStarted();
    if (!_ready) return;
    try {
      final raw = core.pluginPanelEvent(panelId: panelId, eventJson: eventJson);
      _applyPanelResult(raw);
    } catch (error) {
      _lastError = '$error';
    }
    _drainNotifications();
    notifyListeners();
  }

  /// Runs a host-registered command and picks up any resulting UI changes.
  Future<void> runCommand(String commandId) async {
    ensureStarted();
    if (!_ready) return;
    try {
      core.pluginRunCommand(commandId: commandId);
    } catch (error) {
      _lastError = '$error';
    }
    _drainNotifications();
    refreshPanels();
  }

  void _reloadPanels() {
    try {
      _panels = _parsePanels(core.pluginPanels());
    } catch (error) {
      _lastError = '$error';
    }
  }

  void _applyPanelResult(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty || trimmed == 'null') return;
    try {
      final updated = PanelDescriptor.tryParse(jsonDecode(trimmed));
      if (updated == null) return;
      final index = _panels.indexWhere((panel) => panel.id == updated.id);
      if (index < 0) {
        _panels = [..._panels, updated];
        return;
      }
      final next = List<PanelDescriptor>.of(_panels);
      next[index] = updated;
      _panels = next;
    } catch (error) {
      _lastError = '$error';
    }
  }

  void _drainNotifications() {
    try {
      final decoded = jsonDecode(core.pluginTakeNotifications());
      if (decoded is! List) return;
      for (final item in decoded) {
        if (item is! String || item.isEmpty) continue;
        final listener = _onNotification;
        if (listener != null) {
          try {
            listener(item);
          } catch (error) {
            _lastError = '$error';
          }
        } else {
          if (_pendingNotifications.length >= _maxPendingNotifications) {
            _pendingNotifications.removeAt(0);
          }
          _pendingNotifications.add(item);
        }
      }
    } catch (error) {
      _lastError = '$error';
    }
  }

  static List<PanelDescriptor> _parsePanels(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final panels = <PanelDescriptor>[];
      for (final item in decoded) {
        final panel = PanelDescriptor.tryParse(item);
        if (panel != null) panels.add(panel);
      }
      return panels;
    } catch (_) {
      return const [];
    }
  }

  Map<String, Object?> _parseSummary(String raw) {
    try {
      final decoded = jsonDecode(raw);
      if (decoded is Map<String, dynamic>) return Map.unmodifiable(decoded);
      if (decoded is Map) {
        return Map.unmodifiable({
          for (final entry in decoded.entries) '${entry.key}': entry.value,
        });
      }
    } catch (error) {
      _lastError = '$error';
    }
    return const {};
  }
}

/// Normalizes a Flutter key event to the key name understood by extensions.
///
/// Only printable single characters (lower-cased) and a small set of named
/// keys are forwarded. Ctrl/Meta/Alt-modified keys are ignored so canvas
/// shortcuts keep working; non-key-down events return null.
String? extensionKeyName(KeyEvent event) {
  if (event is! KeyDownEvent) return null;
  final keyboard = HardwareKeyboard.instance;
  if (keyboard.isControlPressed || keyboard.isMetaPressed || keyboard.isAltPressed) {
    return null;
  }
  final logical = event.logicalKey;
  if (logical == LogicalKeyboardKey.escape) return 'escape';
  if (logical == LogicalKeyboardKey.space) return 'space';
  if (logical == LogicalKeyboardKey.enter || logical == LogicalKeyboardKey.numpadEnter) {
    return 'enter';
  }
  if (logical == LogicalKeyboardKey.tab) return 'tab';
  final character = event.character;
  if (character != null && character.isNotEmpty) {
    final lower = character.toLowerCase();
    if (_printableKey(lower)) return lower;
  }
  final label = logical.keyLabel.toLowerCase();
  if (_printableKey(label)) return label;
  return null;
}

bool _printableKey(String value) =>
    value.length == 1 &&
    value.codeUnitAt(0) >= 0x21 &&
    value.codeUnitAt(0) != 0x7f;
