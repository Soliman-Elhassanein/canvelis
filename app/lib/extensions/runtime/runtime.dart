import 'dart:convert';

import 'package:flutter/foundation.dart' show kIsWeb;

import '../../src/rust/api.dart' as core
    show LuaControl, LuaFailure, LuaOffer, LuaRequest, luaAnswer, luaCancel, luaClose, luaInspect, luaLoad, luaStart;
import '../contract.dart';

ExtensionRuntime? platformExtensionRuntime() => kIsWeb ? null : _Runtime();

const _closed = ExtensionFault(ExtensionProblem.closed, 'The package is not running.');
const _cancelled = ExtensionFault(ExtensionProblem.cancelled, 'The package was stopped.');
const _invalid = ExtensionFault(ExtensionProblem.script, 'The package added an unsupported control or action.');

Future<T> _native<T>(Future<T> Function() run) async {
  try {
    return await run();
  } on core.LuaFailure catch (fault) {
    throw ExtensionFault(ExtensionProblem.values.byName(fault.problem), fault.message);
  } catch (_) {
    throw const ExtensionFault(ExtensionProblem.closed, 'Canvelis could not run this package.');
  }
}

final class _Runtime implements ExtensionRuntime {
  @override
  Future<ExtensionManifest> inspect(String folder) async {
    final manifest = await _native(() => core.luaInspect(folder: folder));
    return ExtensionManifest(
      id: manifest.id,
      name: manifest.name,
      version: manifest.version,
      api: manifest.api,
      entry: manifest.entry,
      digest: manifest.digest,
      permissions: Set.unmodifiable({
        for (final name in manifest.permissions)
          ExtensionPermission.of(name) ??
              (throw const ExtensionFault(ExtensionProblem.manifest, 'The package asks for an unknown permission.')),
      }),
    );
  }

  @override
  Future<ExtensionInstance> load(String folder, ExtensionManifest manifest) async {
    final offer = await _native(() => core.luaLoad(folder: folder, digest: manifest.digest));
    try {
      return _Instance(offer.handle, _contributions(offer));
    } catch (_) {
      core.luaClose(handle: offer.handle);
      throw _invalid;
    }
  }
}

ExtensionControl _control(core.LuaControl item) => switch (item.kind) {
  'text' => ExtensionText(item.label),
  'selection' => const ExtensionSelection(),
  'button' => ExtensionButton(label: item.label, command: item.command!),
  'choice' => ExtensionChoice(
    label: item.label,
    preference: item.preference!,
    options: Map.unmodifiable({for (final (key, label) in item.options) key: label}),
    initial: item.initial!,
    scope: PreferenceScope.values.byName(item.scope ?? 'package'),
  ),
  _ => throw _invalid,
};

ExtensionContributions _contributions(core.LuaOffer offer) {
  final defaults = <ExtensionDefault, String>{};
  for (final (id, value) in offer.defaults) {
    final key = ExtensionDefault.values.firstWhere((key) => key.id == id);
    if (!key.options.contains(value)) throw _invalid;
    defaults[key] = value;
  }
  return ExtensionContributions(
    commands: List.unmodifiable([
      for (final command in offer.commands)
        ExtensionCommand(
          id: command.id,
          title: command.title,
          shortcut: command.shortcut,
          menus: Set.unmodifiable(command.menus.map(ExtensionMenu.values.byName)),
        ),
    ]),
    panels: List.unmodifiable([
      for (final panel in offer.panels)
        ExtensionPanel(id: panel.id, title: panel.title, controls: List.unmodifiable(panel.controls.map(_control))),
    ]),
    events: Set.unmodifiable(offer.events.map((name) => ExtensionEvent.of(name) ?? (throw _invalid))),
    defaults: Map.unmodifiable(defaults),
  );
}

final class _Instance implements ExtensionInstance {
  _Instance(this._handle, this.contributions);

  final int _handle;
  @override
  final ExtensionContributions contributions;

  int _call = 1;
  int? _pending;
  bool _executing = false;
  bool _stopped = false;
  bool _disposed = false;

  @override
  Future<ExtensionRequest?> start(ExtensionCall call) async {
    if (_disposed) throw _closed;
    if (_executing || _pending != null) {
      throw const ExtensionFault(ExtensionProblem.script, 'Another command is still running.');
    }
    _stopped = false;
    _call++;
    final name = switch (call) {
      CommandCall(:final command) => command,
      EventCall(:final event) => event.id,
    };
    return _step(() => core.luaStart(handle: _handle, call: _call, name: name, event: call is EventCall));
  }

  @override
  Future<ExtensionRequest?> answer(int request, ExtensionReply reply) async {
    if (_disposed) throw _closed;
    if (_pending != request) throw _cancelled;
    String? value;
    try {
      if (reply.value != null) value = jsonEncode(reply.value);
    } catch (_) {
      cancel();
      throw const ExtensionFault(ExtensionProblem.script, 'The reply could not be sent to the package.');
    }
    _pending = null;
    return _step(() => core.luaAnswer(
      handle: _handle,
      request: request,
      status: reply.status,
      value: value,
      problem: reply.problem,
    ));
  }

  Future<ExtensionRequest?> _step(Future<core.LuaRequest?> Function() run) async {
    _executing = true;
    try {
      final request = await _native(run);
      if (_disposed) throw _closed;
      if (_stopped) throw _cancelled;
      if (request == null) return null;
      _pending = request.id;
      return ExtensionRequest(
        id: request.id,
        operation: request.operation,
        version: extensionApi,
        input: jsonDecode(request.input) as Map<String, Object?>,
      );
    } on ExtensionFault catch (fault) {
      if (_disposed) throw _closed;
      if (fault.problem != ExtensionProblem.script && fault.problem != ExtensionProblem.cancelled) close();
      rethrow;
    } finally {
      _executing = false;
    }
  }

  @override
  void cancel() {
    if (_disposed || _stopped || (!_executing && _pending == null)) return;
    _stopped = true;
    _pending = null;
    core.luaCancel(handle: _handle, call: _call);
  }

  @override
  void close() {
    if (_disposed) return;
    _disposed = true;
    _pending = null;
    core.luaClose(handle: _handle);
  }
}
