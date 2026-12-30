import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

class KeyboardShortcut {
  const KeyboardShortcut(this.id, this.label, this.keys);

  final String id;
  final String label;
  final List<SingleActivator> keys;
}

class StoredKey {
  const StoredKey({required this.keyId, this.control = false, this.meta = false, this.alt = false, this.shift = false});

  const StoredKey.none()
    : keyId = 0, control = false, meta = false, alt = false, shift = false;

  final int keyId;
  final bool control;
  final bool meta;
  final bool alt;
  final bool shift;

  SingleActivator? get activator {
    final trigger = LogicalKeyboardKey.findKeyByKeyId(keyId);
    return trigger == null ? null : SingleActivator(trigger, control: control, meta: meta, alt: alt, shift: shift);
  }

  factory StoredKey.fromActivator(SingleActivator key) => StoredKey(
    keyId: key.trigger.keyId, control: key.control, meta: key.meta, alt: key.alt, shift: key.shift);

  Object toJson() => [keyId, control, meta, alt, shift];

  static StoredKey? fromJson(Object? raw) {
    if (raw is! List || raw.length != 5 || raw[0] is! int) return null;
    return StoredKey(
      keyId: raw[0],
      control: raw[1] is bool && raw[1] as bool,
      meta: raw[2] is bool && raw[2] as bool,
      alt: raw[3] is bool && raw[3] as bool,
      shift: raw[4] is bool && raw[4] as bool,
    );
  }

  static Map<String, List<StoredKey>> overridesFromJson(Object? raw) {
    if (raw is! Map) return const {};
    final out = <String, List<StoredKey>>{};
    for (final entry in raw.entries) {
      if (entry.key is! String || entry.value is! List) continue;
      final keys = [for (final item in entry.value as List) StoredKey.fromJson(item)].nonNulls.toList();
      if (keys.isNotEmpty) out[entry.key as String] = List.unmodifiable(keys);
    }
    return Map.unmodifiable(out);
  }

  static Map<String, Object?> overridesToJson(Map<String, List<StoredKey>> overrides) => {
    for (final entry in overrides.entries)
      entry.key: [for (final key in entry.value) key.toJson()],
  };
}

abstract final class AppShortcuts {
  static const _left = LogicalKeyboardKey.arrowLeft;
  static const _right = LogicalKeyboardKey.arrowRight;
  static const _up = LogicalKeyboardKey.arrowUp;
  static const _down = LogicalKeyboardKey.arrowDown;

  static const commandBar = KeyboardShortcut('commandBar', 'Open the command bar', [
    SingleActivator(LogicalKeyboardKey.keyK, control: true),
    SingleActivator(LogicalKeyboardKey.keyK, meta: true),
  ]);
  static const search = KeyboardShortcut('search', 'Search canvases', [
    SingleActivator(LogicalKeyboardKey.keyF, control: true),
    SingleActivator(LogicalKeyboardKey.keyF, meta: true),
  ]);
  static const leaveSearch = KeyboardShortcut('leaveSearch', 'Leave search', [SingleActivator(LogicalKeyboardKey.escape)]);
  static const closeOrClear = KeyboardShortcut('closeOrClear', 'Close the open panel, or clear the selection',
    [SingleActivator(LogicalKeyboardKey.escape)]);
  static const searchPdf = KeyboardShortcut('searchPdf', 'Search this canvas or PDF', [
    SingleActivator(LogicalKeyboardKey.keyF, control: true),
    SingleActivator(LogicalKeyboardKey.keyF, meta: true),
  ]);
  static const previousView = KeyboardShortcut('previousView', 'Previous view', [SingleActivator(_left, alt: true)]);
  static const fitAll = KeyboardShortcut('fitAll', 'Fit everything on screen',
    [SingleActivator(LogicalKeyboardKey.digit0, control: true)]);
  static const previousPage = KeyboardShortcut('previousPage', 'Previous page', [SingleActivator(LogicalKeyboardKey.pageUp)]);
  static const nextPage = KeyboardShortcut('nextPage', 'Next page', [SingleActivator(LogicalKeyboardKey.pageDown)]);
  static const undo = KeyboardShortcut('undo', 'Undo', [
    SingleActivator(LogicalKeyboardKey.keyZ, control: true),
    SingleActivator(LogicalKeyboardKey.keyZ, meta: true),
  ]);
  static const redo = KeyboardShortcut('redo', 'Redo', [
    SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true),
    SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true),
  ]);
  static const pen = KeyboardShortcut('pen', 'Pen', [SingleActivator(LogicalKeyboardKey.keyP)]);
  static const shapes = KeyboardShortcut('shapes', 'Shapes', [SingleActivator(LogicalKeyboardKey.keyU)]);
  static const eraser = KeyboardShortcut('eraser', 'Eraser', [SingleActivator(LogicalKeyboardKey.keyE)]);
  static const select = KeyboardShortcut('select', 'Select', [SingleActivator(LogicalKeyboardKey.keyS)]);
  static const text = KeyboardShortcut('text', 'Text', [SingleActivator(LogicalKeyboardKey.keyT)]);
  static const hand = KeyboardShortcut('hand', 'Hand', [SingleActivator(LogicalKeyboardKey.keyH)]);
  static const performance = KeyboardShortcut('performance', 'Show or hide the performance overlay', [
    SingleActivator(LogicalKeyboardKey.f8, includeRepeats: false),
  ]);
  static const copyArea = KeyboardShortcut('copyArea', 'Screenshot', [
    SingleActivator(LogicalKeyboardKey.keyC, control: true, shift: true),
    SingleActivator(LogicalKeyboardKey.keyC, meta: true, shift: true),
  ]);
  static const copy = KeyboardShortcut('copy', 'Copy', [SingleActivator(LogicalKeyboardKey.keyC, control: true)]);
  static const cut = KeyboardShortcut('cut', 'Cut', [SingleActivator(LogicalKeyboardKey.keyX, control: true)]);
  static const paste = KeyboardShortcut('paste', 'Paste', [
    SingleActivator(LogicalKeyboardKey.keyV, control: true),
    SingleActivator(LogicalKeyboardKey.keyV, meta: true),
  ]);
  static const duplicate = KeyboardShortcut('duplicate', 'Duplicate', [SingleActivator(LogicalKeyboardKey.keyD, control: true)]);
  static const delete = KeyboardShortcut('delete', 'Delete', [
    SingleActivator(LogicalKeyboardKey.delete),
    SingleActivator(LogicalKeyboardKey.backspace),
  ]);
  static const nudge = KeyboardShortcut('nudge', 'Nudge', [
    SingleActivator(_left), SingleActivator(_right), SingleActivator(_up), SingleActivator(_down),
  ]);
  static const nudgeFar = KeyboardShortcut('nudgeFar', 'Nudge 10× further', [
    SingleActivator(_left, shift: true), SingleActivator(_right, shift: true),
    SingleActivator(_up, shift: true), SingleActivator(_down, shift: true),
  ]);
  static const resize = KeyboardShortcut('resize', 'Resize', [
    SingleActivator(LogicalKeyboardKey.bracketLeft), SingleActivator(LogicalKeyboardKey.bracketRight),
  ]);
  static const resizeFar = KeyboardShortcut('resizeFar', 'Resize 10× further', [
    SingleActivator(LogicalKeyboardKey.bracketLeft, shift: true),
    SingleActivator(LogicalKeyboardKey.bracketRight, shift: true),
  ]);
  static const layerUp = KeyboardShortcut('layerUp', 'Layer: move up', [
    SingleActivator(LogicalKeyboardKey.bracketRight, control: true),
  ]);
  static const layerDown = KeyboardShortcut('layerDown', 'Layer: move down', [
    SingleActivator(LogicalKeyboardKey.bracketLeft, control: true),
  ]);
  static const layerTop = KeyboardShortcut('layerTop', 'Layer: move to top', [
    SingleActivator(LogicalKeyboardKey.bracketRight, control: true, shift: true),
  ]);
  static const layerBottom = KeyboardShortcut('layerBottom', 'Layer: move to bottom', [
    SingleActivator(LogicalKeyboardKey.bracketLeft, control: true, shift: true),
  ]);

  static Offset stepFor(int slot) => switch (slot % 4) {
    0 => const Offset(-1, 0),
    1 => const Offset(1, 0),
    2 => const Offset(0, -1),
    _ => const Offset(0, 1),
  };

  static Iterable<KeyboardShortcut> overlapping(String id) sync* {
    final scope = groups.firstWhere((entry) => entry.$2.any((shortcut) => shortcut.id == id)).$1;
    for (final (group, shortcuts) in groups) {
      if (scope != 'Anywhere' && group != 'Anywhere' && (scope == 'Desk') != (group == 'Desk')) continue;
      for (final other in shortcuts) {
        if (other.id != id) yield other;
      }
    }
  }

  static KeyboardShortcut effective(KeyboardShortcut shortcut, Map<String, List<StoredKey>> overrides) {
    final stored = overrides[shortcut.id];
    if ((shortcut == hand || shortcut == performance) && stored == null && overrides.isNotEmpty) {
      for (final other in overlapping(shortcut.id)) {
        final keys = overrides[other.id];
        if (keys != null && keys.any((key) => key.keyId == shortcut.keys.single.trigger.keyId &&
            !key.control && !key.meta && !key.alt && !key.shift)) {
          return KeyboardShortcut(shortcut.id, shortcut.label, const []);
        }
      }
    }
    if (stored == null || stored.isEmpty) return shortcut;
    final keys = [for (final key in stored) key.activator].nonNulls.toList();
    if (keys.isEmpty) return shortcut;
    return KeyboardShortcut(shortcut.id, shortcut.label, List.unmodifiable(keys));
  }

  static List<(String, List<KeyboardShortcut>)> groupsFor(Map<String, List<StoredKey>> overrides) => [
    for (final (group, shortcuts) in groups)
      (group, [for (final shortcut in shortcuts) effective(shortcut, overrides)]),
  ];

  static const groups = <(String, List<KeyboardShortcut>)>[
    ('Anywhere', [commandBar]),
    ('Desk', [search, leaveSearch]),
    ('Canvas', [closeOrClear, searchPdf, previousView, fitAll, previousPage, nextPage, undo, redo, pen, shapes, eraser, select, text, hand, copyArea, performance]),
    ('Selection', [copy, cut, paste, duplicate, delete, nudge, nudgeFar, resize, resizeFar, layerUp, layerDown, layerTop, layerBottom]),
  ];

  static final _arrows = {_left, _right, _up, _down};

  static List<List<String>> display(KeyboardShortcut shortcut, {required bool apple}) {
    final shown = shortcut.keys.where((key) {
      final twin = shortcut.keys.any((other) => other.trigger == key.trigger && (other.meta != key.meta));
      return !twin || key.meta == apple;
    }).toList();
    List<String> modifiers(SingleActivator key) => [
      if (key.control) 'Ctrl',
      if (key.meta) '⌘',
      if (key.alt) apple ? '⌥' : 'Alt',
      if (key.shift) 'Shift',
    ];
    if (shown.length == 4 && shown.map((key) => key.trigger).toSet().containsAll(_arrows)) {
      return [[...modifiers(shown.first), 'Arrow keys']];
    }
    return [for (final key in shown) [...modifiers(key), _name(key.trigger)]];
  }

  static String _name(LogicalKeyboardKey key) => switch (key) {
    _left => '←',
    _right => '→',
    _up => '↑',
    _down => '↓',
    LogicalKeyboardKey.escape => 'Esc',
    LogicalKeyboardKey.pageUp => 'Page Up',
    LogicalKeyboardKey.pageDown => 'Page Down',
    _ => key.keyLabel,
  };

  static List<String> capNames(SingleActivator key) => [
    if (key.control) 'Ctrl',
    if (key.meta) '⌘',
    if (key.alt) 'Alt',
    if (key.shift) 'Shift',
    _name(key.trigger),
  ];
}
