const extensionApi = 1;

enum ExtensionPermission {
  readMap('map.read'),
  editMap('map.edit'),
  createMap('map.create');

  const ExtensionPermission(this.id);

  final String id;

  static ExtensionPermission? of(String id) => values.where((permission) => permission.id == id).firstOrNull;
}

enum ExtensionEvent {
  canvasOpened('canvas.opened'),
  selectionChanged('selection.changed'),
  mapChanged('map.changed');

  const ExtensionEvent(this.id);

  final String id;

  static ExtensionEvent? of(String id) => values.where((event) => event.id == id).firstOrNull;
}

enum ExtensionDefault {
  newMapLayout('map.new.layout', {'twoSided', 'horizontal', 'vertical'});

  const ExtensionDefault(this.id, this.options);

  final String id;
  final Set<String> options;
}

enum ExtensionMenu { more, pdf }

enum PreferenceScope { package, canvas }

final class ExtensionManifest {
  const ExtensionManifest({
    required this.id,
    required this.name,
    required this.version,
    required this.api,
    required this.entry,
    required this.permissions,
    required this.digest,
  });

  final String id;
  final String name;
  final String version;
  final int api;
  final String entry;
  final Set<ExtensionPermission> permissions;
  final String digest;
}

final class ExtensionCommand {
  const ExtensionCommand({required this.id, required this.title, this.menus = const {}, this.shortcut});

  final String id;
  final String title;
  final Set<ExtensionMenu> menus;
  final String? shortcut;
}

sealed class ExtensionControl {
  const ExtensionControl();
}

final class ExtensionText extends ExtensionControl {
  const ExtensionText(this.text);

  final String text;
}

final class ExtensionButton extends ExtensionControl {
  const ExtensionButton({required this.label, required this.command});

  final String label;
  final String command;
}

final class ExtensionChoice extends ExtensionControl {
  const ExtensionChoice({
    required this.label,
    required this.preference,
    required this.options,
    required this.initial,
    this.scope = PreferenceScope.package,
  });

  final String label;
  final String preference;
  final Map<String, String> options;
  final String initial;
  final PreferenceScope scope;
}

final class ExtensionSelection extends ExtensionControl {
  const ExtensionSelection();
}

final class ExtensionPanel {
  const ExtensionPanel({required this.id, required this.title, required this.controls});

  final String id;
  final String title;
  final List<ExtensionControl> controls;
}

final class ExtensionContributions {
  const ExtensionContributions({
    this.commands = const [],
    this.panels = const [],
    this.events = const {},
    this.defaults = const {},
  });

  final List<ExtensionCommand> commands;
  final List<ExtensionPanel> panels;
  final Set<ExtensionEvent> events;
  final Map<ExtensionDefault, String> defaults;
}

enum ExtensionProblem { missing, manifest, api, changed, script, time, memory, cancelled, closed }

final class ExtensionFault implements Exception {
  const ExtensionFault(this.problem, this.message);

  final ExtensionProblem problem;
  final String message;

  @override
  String toString() => message;
}

sealed class ExtensionCall {
  const ExtensionCall();
}

final class CommandCall extends ExtensionCall {
  const CommandCall(this.command);

  final String command;
}

final class EventCall extends ExtensionCall {
  const EventCall(this.event);

  final ExtensionEvent event;
}

final class ExtensionRequest {
  const ExtensionRequest({required this.id, required this.operation, required this.version, required this.input});

  final int id;
  final String operation;
  final int version;
  final Map<String, Object?> input;
}

final class ExtensionReply {
  const ExtensionReply(this.status, {this.value, this.problem});

  final String status;
  final Object? value;
  final String? problem;
}

abstract interface class ExtensionInstance {
  ExtensionContributions get contributions;

  Future<ExtensionRequest?> start(ExtensionCall call);

  Future<ExtensionRequest?> answer(int request, ExtensionReply reply);

  void cancel();

  void close();
}

abstract interface class ExtensionRuntime {
  Future<ExtensionManifest> inspect(String folder);

  Future<ExtensionInstance> load(String folder, ExtensionManifest manifest);
}
