import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../keyboard_shortcuts.dart';
import '../theme/brand.dart';

final _functionKeys = [
  LogicalKeyboardKey.f1,
  LogicalKeyboardKey.f2,
  LogicalKeyboardKey.f3,
  LogicalKeyboardKey.f4,
  LogicalKeyboardKey.f5,
  LogicalKeyboardKey.f6,
  LogicalKeyboardKey.f7,
  LogicalKeyboardKey.f8,
  LogicalKeyboardKey.f9,
  LogicalKeyboardKey.f10,
  LogicalKeyboardKey.f11,
  LogicalKeyboardKey.f12,
];

final _plainKey = RegExp(r'^[a-z0-9]$');
final _functionKey = RegExp(r'^f([1-9]|1[0-2])$');

bool extensionKeyAllowed(LogicalKeyboardKey key) =>
    _functionKeys.contains(key) || key.keyId < 128 && _plainKey.hasMatch(String.fromCharCode(key.keyId));

StoredKey? parseChord(String text) {
  final parts = text.split('+');
  final name = parts.removeLast();
  final modifiers = parts.toSet();
  if (modifiers.length != parts.length || !const {'ctrl', 'alt', 'shift', 'meta'}.containsAll(modifiers)) return null;
  final keyId = _plainKey.hasMatch(name)
      ? name.codeUnitAt(0)
      : _functionKey.hasMatch(name)
      ? _functionKeys[int.parse(name.substring(1)) - 1].keyId
      : null;
  return keyId == null
      ? null
      : StoredKey(
          keyId: keyId,
          control: modifiers.contains('ctrl'),
          meta: modifiers.contains('meta'),
          alt: modifiers.contains('alt'),
          shift: modifiers.contains('shift'),
        );
}

String chordSlot(StoredKey key) =>
    'key:${key.keyId}:${[
      if (key.control) 'c',
      if (key.meta) 'm',
      if (key.alt) 'a',
      if (key.shift) 's',
    ].join()}';

bool protectedChord(StoredKey key) => CanvelisTheme.recovery(() {}).keys.whereType<SingleActivator>().any(
  (used) => chordSlot(StoredKey.fromActivator(used)) == chordSlot(key),
);

String chordLabel(StoredKey key) => switch (key.activator) {
  final SingleActivator activator => AppShortcuts.capNames(activator).join('+'),
  null => '',
};

KeyboardShortcut? builtInOn(StoredKey key, Map<String, List<StoredKey>> overrides) {
  final slot = chordSlot(key);
  for (final (group, shortcuts) in AppShortcuts.groupsFor(overrides)) {
    if (group == 'Desk') continue;
    for (final shortcut in shortcuts) {
      if (shortcut.keys.any((used) => chordSlot(StoredKey.fromActivator(used)) == slot)) return shortcut;
    }
  }
  return null;
}
