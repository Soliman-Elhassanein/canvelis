import 'dart:async';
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

/// Thrown by a host request handler to resolve a request as a failure.
///
/// A handler normally returns a JSON-encodable value (usually a `Map`) and the
/// request is resolved with `ok = true` and that value as its result. Throwing
/// [HostRequestError] resolves it with `ok = false` and `{"error": message}` as
/// its result. Any other thrown error is handled the same way using the
/// error's string form.
class HostRequestError implements Exception {
  const HostRequestError(this.message);

  final String message;

  @override
  String toString() => message;
}

/// Handles one host request kind sent by a Lua package.
///
/// Returns a JSON-encodable value (usually a `Map<String, Object?>`), or throws
/// [HostRequestError] (or any other error) to resolve the request as failed.
typedef HostRequestHandler = FutureOr<Object?> Function(Map<String, dynamic> payload);

class _RequestHandlerEntry {
  const _RequestHandlerEntry(this.handler, this.owner);

  final HostRequestHandler handler;
  final Object? owner;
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
  final Map<String, List<_RequestHandlerEntry>> _requestHandlers = {};
  bool _drainingRequests = false;
  bool _drainAgain = false;
  Completer<void>? _drainDone;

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
    unawaited(drainRequests());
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
    unawaited(drainRequests());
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
      if (consumed) {
        refreshPanels();
      } else {
        unawaited(drainRequests());
      }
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
    refreshPanels();
  }

  /// Clears the active document only if [owner] still owns it.
  void clearDocument(Object owner) {
    if (!identical(_documentOwner, owner)) return;
    setDocument(null);
  }

  /// Publishes the current selection on a named surface (for example `pdf`).
  ///
  /// A null or empty map clears the selection. This is synchronous because the
  /// native host keeps the latest selection per surface as plain JSON state.
  void setSurfaceSelection(String kind, Map<String, dynamic>? selection) {
    if (!_ready) return;
    final json = selection == null || selection.isEmpty ? '' : jsonEncode(selection);
    try {
      core.pluginSetSurfaceSelection(kind: kind, json: json);
    } catch (error) {
      _lastError = '$error';
    }
  }

  /// Returns whether a package mutated the canvas (clip paste) since the last
  /// call, and clears the flag.
  ///
  /// Dart-side canvas mutations go through [CanvasController], which marks
  /// autosave dirty; plugin-side mutations happen inside Rust and need this
  /// signal so the active screen can mark the document edited and refresh.
  bool takeCanvasEdited() {
    if (!_ready) return false;
    try {
      return core.pluginTakeCanvasEdited();
    } catch (error) {
      _lastError = '$error';
      return false;
    }
  }

  /// Registers [handler] for requests of [kind].
  ///
  /// When [owner] is supplied, a registration by the same owner replaces any
  /// previous handler for that kind, and [unregisterRequestHandler] can remove
  /// only that owner's handler.
  void registerRequestHandler(String kind, HostRequestHandler handler, {Object? owner}) {
    final entries = _requestHandlers.putIfAbsent(kind, () => []);
    if (owner != null) entries.removeWhere((entry) => identical(entry.owner, owner));
    entries.add(_RequestHandlerEntry(handler, owner));
  }

  /// Removes request handlers for [kind].
  ///
  /// With [owner], only handlers registered by that owner are removed. Without
  /// it, every handler for [kind] is removed.
  void unregisterRequestHandler(String kind, [Object? owner]) {
    if (owner == null) {
      _requestHandlers.remove(kind);
      return;
    }
    final entries = _requestHandlers[kind];
    if (entries == null) return;
    entries.removeWhere((entry) => identical(entry.owner, owner));
    if (entries.isEmpty) _requestHandlers.remove(kind);
  }

  /// Drains and dispatches host requests until the queue is empty.
  ///
  /// Only one drain loop runs at a time. Calls made while a loop is active ask
  /// it to make another pass instead of starting a second loop.
  Future<void> drainRequests() {
    if (!_ready) return Future.value();
    if (_drainingRequests) {
      _drainAgain = true;
      return _drainDone?.future ?? Future.value();
    }
    _drainingRequests = true;
    _drainAgain = false;
    final done = Completer<void>();
    _drainDone = done;
    unawaited(_runDrain(done));
    return done.future;
  }

  Future<void> _runDrain(Completer<void> done) async {
    try {
      do {
        _drainAgain = false;
        await _handlePendingRequests();
        _drainNotifications();
      } while (_drainAgain && _ready);
      _reloadPanels();
      _drainNotifications();
      notifyListeners();
    } catch (error) {
      _lastError = '$error';
      _drainNotifications();
    } finally {
      _drainingRequests = false;
      if (identical(_drainDone, done)) _drainDone = null;
      if (!done.isCompleted) done.complete();
    }
  }

  Future<void> _handlePendingRequests() async {
    while (_ready) {
      final List<dynamic> batch;
      try {
        final decoded = jsonDecode(core.pluginTakeRequests());
        if (decoded is! List) return;
        batch = decoded;
      } catch (error) {
        _lastError = '$error';
        return;
      }
      if (batch.isEmpty) return;
      for (final raw in batch) {
        if (!_ready) return;
        await _dispatchRequest(raw);
        _drainNotifications();
      }
    }
  }

  Future<void> _dispatchRequest(Object? raw) async {
    if (raw is! Map) return;
    final rawId = raw['id'];
    final id = switch (rawId) {
      int value => value,
      num value => value.toInt(),
      _ => null,
    };
    if (id == null) return;
    final rawKind = raw['kind'];
    final kind = rawKind is String ? rawKind : '';
    final payload = _payloadMap(raw['payload']);
    final entries = _requestHandlers[kind];
    final handler = entries == null || entries.isEmpty ? null : entries.last.handler;
    if (handler == null) {
      _resolveRequest(id, false, jsonEncode({'error': 'unknown request kind: $kind'}));
      return;
    }
    bool ok;
    Object? result;
    try {
      result = await handler(payload);
      ok = true;
    } on HostRequestError catch (error) {
      ok = false;
      result = {'error': error.message};
    } catch (error) {
      ok = false;
      result = {'error': '$error'};
    }
    String resultJson;
    try {
      resultJson = jsonEncode(result);
    } catch (error) {
      ok = false;
      resultJson = jsonEncode({'error': 'result is not JSON-encodable: $error'});
    }
    _resolveRequest(id, ok, resultJson);
  }

  void _resolveRequest(int id, bool ok, String resultJson) {
    try {
      core.pluginResolveRequest(requestId: id, ok: ok, resultJson: resultJson);
    } catch (error) {
      _lastError = '$error';
    }
  }

  static Map<String, dynamic> _payloadMap(Object? raw) {
    if (raw is Map) {
      try {
        return Map<String, dynamic>.from(raw);
      } catch (_) {
        return {for (final entry in raw.entries) '${entry.key}': entry.value};
      }
    }
    if (raw is String && raw.isNotEmpty) {
      try {
        final decoded = jsonDecode(raw);
        if (decoded is Map) return _payloadMap(decoded);
      } catch (_) {}
    }
    return const {};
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
    unawaited(drainRequests());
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
    _reloadPanels();
    notifyListeners();
    await drainRequests();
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
