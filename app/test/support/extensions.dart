import 'dart:async';

import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/store.dart';

typedef Ask = Future<ExtensionReply> Function(String operation, [Map<String, Object?> input]);
typedef Script = Future<void> Function(Ask ask);

const studyId = 'canvelis.study-tools';

class FakePackage {
  FakePackage({
    this.id = studyId,
    this.name = 'Study Tools',
    this.permissions = const {ExtensionPermission.createMap},
    this.contributions = const ExtensionContributions(),
    this.commands = const {},
    this.events = const {},
  });

  String id;
  String name;
  String digest = 'one';
  int api = extensionApi;
  Set<ExtensionPermission> permissions;
  ExtensionContributions contributions;
  Map<String, Script> commands;
  Map<ExtensionEvent, Script> events;
  ExtensionFault? broken;
  Completer<void>? loading;

  ExtensionManifest get manifest => ExtensionManifest(
    id: id,
    name: name,
    version: '1.0.0',
    api: api,
    entry: 'main.lua',
    permissions: permissions,
    digest: digest,
  );
}

class FakeRuntime implements ExtensionRuntime {
  FakeRuntime(this.folders);

  final Map<String, FakePackage> folders;
  final instances = <FakeInstance>[];

  FakePackage _package(String folder) =>
      folders[folder] ?? (throw const ExtensionFault(ExtensionProblem.missing, 'The package folder is missing.'));

  @override
  Future<ExtensionManifest> inspect(String folder) async => _package(folder).manifest;

  @override
  Future<ExtensionInstance> load(String folder, ExtensionManifest manifest) async {
    final package = _package(folder);
    await package.loading?.future;
    if (package.broken case final fault?) throw fault;
    if (package.digest != manifest.digest) throw const ExtensionFault(ExtensionProblem.changed, 'The files changed.');
    final instance = FakeInstance(package);
    instances.add(instance);
    return instance;
  }
}

class FakeInstance implements ExtensionInstance {
  FakeInstance(this.package) : contributions = package.contributions;

  final FakePackage package;
  final calls = <String>[];
  final replies = <ExtensionReply>[];
  bool closed = false;
  ExtensionFault? pendingFault;
  int _ids = 0;
  Completer<ExtensionRequest?>? _step;
  Completer<ExtensionReply>? _reply;

  @override
  final ExtensionContributions contributions;

  @override
  Future<ExtensionRequest?> start(ExtensionCall call) {
    if (closed) throw const ExtensionFault(ExtensionProblem.closed, 'The package is closed.');
    if (_step != null || _reply != null) throw StateError('a call is already running');
    final (name, script) = switch (call) {
      CommandCall(:final command) => (command, package.commands[command]),
      EventCall(:final event) => (event.id, package.events[event]),
    };
    calls.add(name);
    final step = _step = Completer();
    Future<void> body() async {
      try {
        await script?.call((operation, [input = const {}]) {
          final reply = _reply = Completer();
          final step = _step!;
          _step = null;
          step.complete(ExtensionRequest(id: ++_ids, operation: operation, version: 1, input: input));
          return reply.future;
        });
        _finish((step) => step.complete(null));
      } catch (error) {
        _finish((step) => step.completeError(error));
      }
    }

    unawaited(body());
    return step.future;
  }

  void _finish(void Function(Completer<ExtensionRequest?>) end) {
    final step = _step;
    _step = null;
    if (step != null && !step.isCompleted) end(step);
  }

  @override
  Future<ExtensionRequest?> answer(int request, ExtensionReply reply) {
    final waiting = _reply;
    if (closed || waiting == null || request != _ids) throw const ExtensionFault(ExtensionProblem.cancelled, 'Cancelled.');
    replies.add(reply);
    _reply = null;
    final step = _step = Completer();
    waiting.complete(reply);
    return step.future;
  }

  @override
  void cancel() {
    _reply = null;
    final fault = pendingFault ?? const ExtensionFault(ExtensionProblem.cancelled, 'Cancelled.');
    _finish((step) => step.completeError(fault));
  }

  @override
  void close() {
    cancel();
    closed = true;
  }
}

class FakeCanvas implements ExtensionCanvas {
  FakeCanvas(this.maps, {this.id = 'aa'});

  final MapRegistry maps;
  @override
  String? id;
  MapSelection? branch;
  @override
  MapSelection? get selection => branch;
  bool editing = false;
  final notices = <String>[];
  final shown = <MapPreview>[];
  Future<bool> Function(MapPreview preview) decide = (_) async => true;

  @override
  MapClient? open(Set<MapGrant> grants, {required bool settle}) =>
      settle && editing ? null : maps.open(grants, branch: branch);

  @override
  Future<MapResult<MapTopicRef>> review(String extension, MapPreview preview, Future<void> stopped) async {
    shown.add(preview);
    final apply = await Future.any([decide(preview), stopped.then((_) => false)]);
    if (!apply) preview.cancel();
    return maps.session.accept(preview);
  }

  @override
  void notice(String text) => notices.add(text);
}

class MemoryExtensionStore extends ExtensionStore {
  MemoryExtensionStore([this.saved = const {}]) : super(directory: null);

  Map<String, Object?> saved;
  bool full = false;

  @override
  Future<ExtensionState> load() async => saved.isEmpty ? ExtensionState() : ExtensionState.fromJson(saved);

  @override
  Future<bool> save(ExtensionState state) async {
    if (!full) saved = state.toJson();
    return !full;
  }
}
