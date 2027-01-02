import '../keyboard_shortcuts.dart';
import 'chords.dart';
import 'contract.dart';

const _mostCommands = 64;
const _mostPanels = 16;
const _mostControls = 64;
const _mostLabel = 256;
const _mostOptions = 16;

final _localId = RegExp(r'^[a-z0-9]+([._-][a-z0-9]+)*$');

String? contributionProblem(ExtensionContributions all, StoredKey? Function(ExtensionCommand) keyOf) {
  bool label(String text) => text.trim().isNotEmpty && text.length <= _mostLabel;
  bool unique(Iterable<String> ids) {
    final seen = <String>{};
    return ids.every((id) => id.length <= 64 && _localId.hasMatch(id) && seen.add(id));
  }

  if (all.commands.length > _mostCommands || all.panels.length > _mostPanels) return 'The package adds too many items.';
  if (!unique(all.commands.map((command) => command.id)) || !all.commands.every((command) => label(command.title))) {
    return 'The package has a command that is not valid.';
  }
  final keys = <String>{};
  for (final command in all.commands) {
    if (command.shortcut case final text? when parseChord(text) == null) {
      return 'The package has an invalid shortcut.';
    }
    final key = keyOf(command);
    if (key != null && (protectedChord(key) || !keys.add(chordSlot(key)))) {
      return 'The package has a reserved or repeated shortcut.';
    }
  }
  final commands = {for (final command in all.commands) command.id};
  bool control(ExtensionControl control) => switch (control) {
    ExtensionText(:final text) => label(text),
    ExtensionButton(label: final text, :final command) => label(text) && commands.contains(command),
    ExtensionChoice(label: final text, :final preference, :final options, :final initial) =>
      label(text) &&
          preference.isNotEmpty &&
          preference.length <= 64 &&
          options.length <= _mostOptions &&
          options.values.every(label) &&
          options.containsKey(initial),
    ExtensionSelection() => true,
  };
  final panels = unique(all.panels.map((panel) => panel.id)) &&
      all.panels.every((panel) =>
          label(panel.title) && panel.controls.length <= _mostControls && panel.controls.every(control));
  if (!panels) return 'The package has a panel that is not valid.';
  final defaults = all.defaults.entries.every((entry) => entry.key.options.contains(entry.value));
  return defaults ? null : 'The package has a default that is not valid.';
}
