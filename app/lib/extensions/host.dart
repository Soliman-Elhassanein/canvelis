import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/widgets.dart' show SingleActivator;

import '../canvas/adapters/failure_log.dart';
import '../canvas/app/canvas_session.dart' show MapPreview;
import '../canvas/app/map_registry.dart' show MapClient;
import '../canvas/app/map_requests.dart';
import '../keyboard_shortcuts.dart';
import 'chords.dart';
import 'contract.dart';
import 'contributions.dart';
import 'requests.dart';
import 'store.dart';

abstract interface class ExtensionCanvas {
  String? get id;
  MapSelection? get selection;

  MapClient? open(Set<MapGrant> grants, {required bool settle});

  Future<MapResult<MapTopicRef>> review(String extension, MapPreview preview, Future<void> stopped);

  void notice(String text);
}

enum ExtensionPhase { off, starting, on, changed, failed }

const _builtIn = '';
const _full = ExtensionFault(ExtensionProblem.memory, 'Extension settings are full. Remove a package to free space.');

final class ExtensionClaim {
  const ExtensionClaim._({
    required this.slot,
    required this.title,
    required this.owner,
    required this.owners,
    required this.settled,
  });

  final String slot;
  final String title;
  final String owner;
  final Map<String, String> owners;
  final bool settled;
}

final class _Run {
  _Run(this.instance, this.client, {required this.event});

  final ExtensionInstance instance;
  final MapClient client;
  final bool event;
  final _stopped = Completer<void>();
  final _ended = Completer<void>();

  Future<void> get stopped => _stopped.future;
  Future<void> get ended => _ended.future;
  bool get over => _stopped.isCompleted;

  void end() => _ended.complete();

  void stop() {
    if (over) return;
    _stopped.complete();
    client.close();
    instance.cancel();
  }
}

final class ExtensionPackage {
  ExtensionPackage._(this._record);

  final ExtensionRecord _record;
  ExtensionInstance? _instance;
  ExtensionContributions _added = const ExtensionContributions();
  ExtensionPhase _phase = ExtensionPhase.off;
  String? _problem;
  int _turn = 0;
  _Run? _run;
  final _waiting = <ExtensionEvent>{};

  String get id => _record.id;
  String get name => _record.name;
  String get version => _record.version;
  bool get enabled => _record.enabled;
  ExtensionPhase get phase => _phase;
  String? get problem => _problem;
  bool get busy => _run?.event == false;
  Set<ExtensionPermission> get requested => Set.unmodifiable(_record.requested);
  Set<ExtensionPermission> get granted => Set.unmodifiable(_record.granted);
  Set<ExtensionPermission> get undecided => _record.requested.difference(_record.granted).difference(_record.denied);
  List<ExtensionCommand> get commands => _added.commands;
  List<ExtensionPanel> get panels => _added.panels;

  StoredKey? keyOf(ExtensionCommand command) => _record.shortcuts.containsKey(command.id)
      ? _record.shortcuts[command.id]
      : switch (command.shortcut) {
          final text? => parseChord(text),
          null => null,
        };
}

class ExtensionHost extends ChangeNotifier {
  ExtensionHost({required this._runtime, required this._store});

  final ExtensionRuntime? _runtime;
  final ExtensionStore _store;
  ExtensionState _state = ExtensionState();
  final _packages = <ExtensionPackage>[];
  ExtensionCanvas? _canvas;
  Future<void>? _opening;
  bool _closed = false;
  bool _unsaved = false;

  bool get supported => _runtime != null;
  bool get unsaved => _unsaved;
  bool get watchesMaps => _packages.any((package) =>
      package._record.granted.contains(ExtensionPermission.readMap) &&
      package._added.events.any((event) => event != ExtensionEvent.canvasOpened));
  List<ExtensionPackage> get packages => List.unmodifiable(_packages);

  Future<void> open() => _opening ??= _open();

  Future<void> _open() async {
    if (_runtime == null) return;
    final state = await _store.load();
    if (_closed) return;
    _state = state;
    _unsaved = !_store.writable;
    _packages.addAll(state.records.map(ExtensionPackage._));
    _changed();
    for (final package in [..._packages]) {
      if (_closed) return;
      if (package.enabled && package._turn == 0) await start(package);
    }
  }

  void _changed() {
    if (!_closed) notifyListeners();
  }

  void _save() {
    unawaited(_store.save(_state).then((saved) {
      if (_unsaved == !saved) return;
      _unsaved = !saved;
      _changed();
    }));
  }

  bool _holds(ExtensionPackage package) => !_closed && _packages.contains(package);

  Future<ExtensionPackage> add(String folder) async {
    await open();
    final runtime = _runtime;
    if (runtime == null) throw const ExtensionFault(ExtensionProblem.closed, 'Extensions are not available here.');
    final manifest = await _inspect(runtime, folder);
    if (_closed) throw const ExtensionFault(ExtensionProblem.closed, 'Canvelis is closing.');
    if (_packages.any((package) => package.id == manifest.id)) {
      throw ExtensionFault(ExtensionProblem.manifest, '${manifest.name} is already added. Remove it first.');
    }
    final record = ExtensionRecord(
      id: manifest.id,
      folder: folder,
      name: manifest.name,
      version: manifest.version,
      digest: manifest.digest,
      requested: manifest.permissions,
    );
    final package = ExtensionPackage._(record);
    _state.records.add(record);
    if (!_state.fits(0)) {
      _state.records.removeLast();
      throw _full;
    }
    _packages.add(package);
    _save();
    _changed();
    return package;
  }

  static Future<ExtensionManifest> _inspect(ExtensionRuntime runtime, String folder) async {
    final manifest = await runtime.inspect(folder);
    if (manifest.api != extensionApi) {
      throw const ExtensionFault(ExtensionProblem.api, 'This package needs a different version of Canvelis.');
    }
    return manifest;
  }

  bool decidePermissions(ExtensionPackage package, Set<ExtensionPermission> asked, {required bool allow}) {
    if (!_holds(package)) return false;
    final record = package._record;
    final known = asked.intersection(record.requested);
    final downgrade = !allow && known.any(record.granted.contains);
    final rejected = (allow || known.any(package.undecided.contains)) && !_state.fits(0);
    if (rejected) {
      package._problem = _full.message;
      _changed();
      if (!downgrade) return false;
      known.retainAll(record.granted);
    }
    (allow ? record.granted : record.denied).addAll(known);
    (allow ? record.denied : record.granted).removeAll(known);
    _save();
    if (downgrade && package.enabled) {
      unawaited(start(package));
    } else {
      package._run?.stop();
      _changed();
    }
    return !rejected;
  }

  Future<void> enable(ExtensionPackage package) async {
    if (!_holds(package) || package.enabled) return;
    if (!_state.fits(0)) {
      package._problem = _full.message;
      _changed();
      return;
    }
    package._record.enabled = true;
    _save();
    await start(package);
  }

  void disable(ExtensionPackage package) {
    if (!_holds(package) || !package.enabled) return;
    package._record.enabled = false;
    _unload(package, ExtensionPhase.off);
    _save();
    _changed();
  }

  void remove(ExtensionPackage package) {
    if (!_holds(package)) return;
    _unload(package, ExtensionPhase.off);
    _packages.remove(package);
    _state.forget(package.id);
    _save();
    _changed();
  }

  Future<bool> refresh(ExtensionPackage package) async {
    final runtime = _runtime;
    if (runtime == null || !_holds(package)) return false;
    final turn = _unload(package, package.enabled ? ExtensionPhase.starting : ExtensionPhase.off);
    _changed();
    bool current() => _holds(package) && package._turn == turn;
    try {
      final manifest = await _inspect(runtime, package._record.folder);
      if (!current()) return false;
      _sameId(package, manifest);
      if (!package._record.adopt(manifest, _state.fits)) throw _full;
      _save();
      _changed();
      return true;
    } catch (error, stack) {
      if (current()) _failed(package, error, stack);
      return false;
    }
  }

  static void _sameId(ExtensionPackage package, ExtensionManifest manifest) {
    if (manifest.id != package.id) {
      throw const ExtensionFault(ExtensionProblem.manifest, 'The folder now holds a different package.');
    }
  }

  Future<void> start(ExtensionPackage package) async {
    final runtime = _runtime;
    if (runtime == null || !_holds(package) || !package.enabled) return;
    final turn = _unload(package, ExtensionPhase.starting);
    _changed();
    bool current() => _holds(package) && package._turn == turn;
    try {
      final manifest = await _inspect(runtime, package._record.folder);
      if (!current()) return;
      _sameId(package, manifest);
      if (manifest.digest != package._record.digest) {
        package
          .._phase = ExtensionPhase.changed
          .._problem = 'The package files changed. Reload to use them.';
        _changed();
        return;
      }
      final record = package._record;
      if (!setEquals(record.requested, manifest.permissions) || record.granted.any(record.denied.contains)) {
        if (!record.adopt(manifest, _state.fits)) throw _full;
        _save();
      }
      final instance = await runtime.load(record.folder, manifest);
      if (!current()) return instance.close();
      if (contributionProblem(instance.contributions, package.keyOf) case final problem?) {
        instance.close();
        throw ExtensionFault(ExtensionProblem.script, problem);
      }
      package
        .._instance = instance
        .._added = instance.contributions
        .._phase = ExtensionPhase.on;
      _changed();
      if (_canvas != null) _tell(package, ExtensionEvent.canvasOpened);
    } catch (error, stack) {
      if (current()) _failed(package, error, stack);
    }
  }

  int _unload(ExtensionPackage package, ExtensionPhase phase) {
    package._run?.stop();
    package._instance?.close();
    package
      .._instance = null
      .._added = const ExtensionContributions()
      .._run = null
      .._phase = phase
      .._problem = null
      .._waiting.clear();
    return ++package._turn;
  }

  void _failed(ExtensionPackage package, Object error, StackTrace stack) {
    _unload(package, ExtensionPhase.failed);
    package._problem = error is ExtensionFault ? error.message : 'This package could not run.';
    if (error is! ExtensionFault) logFailure('Running an extension failed', error, stack);
    _changed();
  }

  void attach(ExtensionCanvas canvas) {
    _stopAll();
    _canvas = canvas;
    tell(ExtensionEvent.canvasOpened);
  }

  void detach(ExtensionCanvas canvas) {
    if (!identical(_canvas, canvas)) return;
    _canvas = null;
    _stopAll();
  }

  void _stopAll() {
    for (final package in _packages) {
      package
        .._waiting.clear()
        .._run?.stop();
    }
  }

  void tell(ExtensionEvent event) {
    if (_canvas == null) return;
    for (final package in [..._packages]) {
      _tell(package, event);
    }
  }

  void _tell(ExtensionPackage package, ExtensionEvent event) {
    if (!package._added.events.contains(event) ||
        event != ExtensionEvent.canvasOpened && !package._record.granted.contains(ExtensionPermission.readMap)) {
      return;
    }
    if (package._run != null) {
      package._waiting.add(event);
    } else {
      unawaited(_call(package, EventCall(event)));
    }
  }

  Future<void> run(ExtensionPackage package, String command) async {
    if (!package.commands.any((item) => item.id == command)) return;
    if (package.busy) return _canvas?.notice('${package.name} is still working.');
    if (package._run case final event?) {
      final canvas = _canvas;
      final turn = package._turn;
      package._waiting.clear();
      event.stop();
      await event.ended;
      if (canvas != _canvas || turn != package._turn) return;
      if (package._run != null || !package.commands.any((item) => item.id == command)) return;
    }
    await _call(package, CommandCall(command));
  }

  static MapGrant _grant(ExtensionPermission permission) => switch (permission) {
    ExtensionPermission.readMap => MapGrant.read,
    ExtensionPermission.editMap => MapGrant.edit,
    ExtensionPermission.createMap => MapGrant.create,
  };

  Future<void> _call(ExtensionPackage package, ExtensionCall call) async {
    final instance = package._instance;
    final canvas = _canvas;
    if (instance == null || canvas == null) return;
    final event = call is EventCall;
    final client = canvas.open({
      for (final permission in package._record.granted)
        if (!event || permission == ExtensionPermission.readMap) _grant(permission),
    }, settle: !event);
    if (client == null) {
      if (!event) canvas.notice('Finish the current edit and try again.');
      return;
    }
    final run = package._run = _Run(instance, client, event: event);
    if (!event) _changed();
    final branch = package._record.granted.contains(ExtensionPermission.readMap) ? canvas.selection : null;
    final requests = ExtensionRequests(
      client,
      selected: () => branch == null || canvas.selection == branch,
      review: (preview) => canvas.review(package.name, preview, run.stopped),
      preferences: package._record.preferences,
      fits: _state.fits,
      initials: {
        for (final panel in package.panels)
          for (final control in panel.controls)
            if (control is ExtensionChoice) (control.preference, control.scope): control.initial,
      },
      saved: event ? null : () {
        _save();
        _changed();
      },
      canvas: canvas.id,
      notice: event ? null : (text) => canvas.notice('${package.name}: $text'),
    );
    try {
      var request = await instance.start(call);
      while (request != null && !run.over) {
        final reply = await requests.answer(request);
        if (run.over) break;
        request = await instance.answer(request.id, reply);
      }
      if (!run.over) package._problem = null;
    } catch (error, stack) {
      if (!run.over) {
        _faulted(package, canvas, error, stack, event: event);
      } else if (identical(package._instance, instance) &&
          error is ExtensionFault &&
          error.problem != ExtensionProblem.script &&
          error.problem != ExtensionProblem.cancelled) {
        _failed(package, error, stack);
      }
    } finally {
      client.close();
      run.end();
      if (identical(package._run, run)) {
        package._run = null;
        _changed();
        if (package._waiting.firstOrNull case final next?) {
          package._waiting.remove(next);
          _tell(package, next);
        }
      }
    }
  }

  void _faulted(ExtensionPackage package, ExtensionCanvas canvas, Object error, StackTrace stack, {required bool event}) {
    if (error case ExtensionFault(problem: ExtensionProblem.script, :final message)) {
      package._problem = message;
    } else {
      _failed(package, error, stack);
    }
    if (!event) canvas.notice('${package.name} stopped. ${package.problem}');
  }

  Map<String, ({String title, StoredKey? key})> _slots(ExtensionPackage package) {
    final slots = <String, ({String title, StoredKey? key})>{};
    for (final command in package.commands) {
      if (package.keyOf(command) case final key?) {
        slots.putIfAbsent(chordSlot(key), () => (title: '${chordLabel(key)} (${command.title})', key: key));
      }
    }
    for (final item in package._added.defaults.keys) {
      slots[_defaultSlot(item)] = (
        title: switch (item) {
          ExtensionDefault.newMapLayout => 'Layout for new maps',
        },
        key: null,
      );
    }
    return slots;
  }

  static String _defaultSlot(ExtensionDefault item) => 'default:${item.id}';

  List<String> _owners(String slot, {required bool builtIn}) => [
    if (builtIn) _builtIn,
    for (final package in _packages)
      if (package._phase == ExtensionPhase.on && _slots(package).containsKey(slot)) package.id,
  ];

  String? _ownerOf(String slot, List<String> owners) {
    final made = _state.choices[slot];
    return owners.length > 1 &&
            made != null &&
            owners.contains(made.owner) &&
            (!owners.contains(_builtIn) || made.asked.contains(_builtIn))
        ? made.owner
        : owners.firstOrNull;
  }

  List<ExtensionClaim> claims(ExtensionPackage package, Map<String, List<StoredKey>> overrides) {
    final claims = <ExtensionClaim>[];
    for (final MapEntry(key: slot, value: (:title, :key)) in _slots(package).entries) {
      final used = key == null ? null : builtInOn(key, overrides);
      final owners = _owners(slot, builtIn: key == null || used != null);
      if (owners.length < 2) continue;
      claims.add(ExtensionClaim._(
        slot: slot,
        title: title,
        owner: _ownerOf(slot, owners)!,
        owners: {
          for (final owner in owners)
            owner: owner == _builtIn
                ? used?.label ?? 'Canvelis'
                : _packages.firstWhere((package) => package.id == owner).name,
        },
        settled: _state.choices[slot]?.asked.containsAll(owners) ?? false,
      ));
    }
    return claims;
  }

  void decide(ExtensionClaim claim, String owner) {
    if (_closed || !claim.owners.containsKey(owner)) return;
    final previous = _state.choices[claim.slot];
    _state.choices[claim.slot] = (
      owner: owner,
      asked: {...?previous?.asked, ...claim.owners.keys},
    );
    if (!_state.fits(0)) {
      if (previous == null) {
        _state.choices.remove(claim.slot);
      } else {
        _state.choices[claim.slot] = previous;
      }
      throw _full;
    }
    _save();
    _changed();
  }

  Map<SingleActivator, VoidCallback> shortcuts(Map<String, List<StoredKey>> overrides) {
    final bound = <SingleActivator, VoidCallback>{};
    for (final package in _packages) {
      final taken = <String>{};
      for (final command in package.commands) {
        final key = package.keyOf(command);
        final activator = key?.activator;
        if (key == null || activator == null || protectedChord(key)) continue;
        final slot = chordSlot(key);
        final owners = _owners(slot, builtIn: builtInOn(key, overrides) != null);
        if (taken.add(slot) && _ownerOf(slot, owners) == package.id) {
          final invoke = callback(package, command.id);
          bound[activator] = () {
            final current = package.keyOf(command);
            if (current == null || chordSlot(current) != slot) return;
            final now = _owners(slot, builtIn: builtInOn(key, overrides) != null);
            if (_ownerOf(slot, now) == package.id) invoke();
          };
        }
      }
    }
    return bound;
  }

  VoidCallback callback(ExtensionPackage package, String command) {
    final turn = package._turn;
    final canvas = _canvas;
    return () {
      if (package._turn == turn && _canvas == canvas) unawaited(run(package, command));
    };
  }

  void setShortcut(ExtensionPackage package, ExtensionCommand command, StoredKey? key) {
    if (!_holds(package)) return;
    final shortcuts = package._record.shortcuts;
    final hadKey = shortcuts.containsKey(command.id);
    final previous = shortcuts[command.id];
    shortcuts[command.id] = key;
    if (!_state.fits(0)) {
      if (hadKey) {
        shortcuts[command.id] = previous;
      } else {
        shortcuts.remove(command.id);
      }
      package._problem = _full.message;
      _changed();
      return;
    }
    _save();
    _changed();
  }

  NewMapLayout get newMapLayout {
    const item = ExtensionDefault.newMapLayout;
    final slot = _defaultSlot(item);
    final owner = _ownerOf(slot, _owners(slot, builtIn: true));
    final package = _packages.where((package) => package.id == owner).firstOrNull;
    return NewMapLayout.values.asNameMap()[package?._added.defaults[item]] ?? NewMapLayout.twoSided;
  }

  String? _scopeOf(ExtensionChoice choice) => choice.scope == PreferenceScope.canvas ? _canvas?.id : null;

  bool canChoose(ExtensionChoice choice) => choice.scope == PreferenceScope.package || _canvas?.id != null;

  String chosen(ExtensionPackage package, ExtensionChoice choice) {
    final held = canChoose(choice)
        ? package._record.preferences.read(choice.preference, canvas: _scopeOf(choice))
        : null;
    return held is String && choice.options.containsKey(held) ? held : choice.initial;
  }

  void choose(ExtensionPackage package, ExtensionChoice choice, String value) {
    if (!_holds(package) || !canChoose(choice) || !choice.options.containsKey(value)) return;
    if (!package._record.preferences.write(choice.preference, value, canvas: _scopeOf(choice), fits: _state.fits)) {
      _canvas?.notice('There is no space for this package preference.');
      return;
    }
    _save();
    _changed();
  }

  @override
  void dispose() {
    _closed = true;
    _canvas = null;
    for (final package in _packages) {
      _unload(package, ExtensionPhase.off);
    }
    super.dispose();
  }
}
