import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// One action and the keys that do it. The Desk and the canvas bind these same activators, and Settings
/// lists them, so the Keyboard page shows exactly what the app handles.
class KeyboardShortcut {
  const KeyboardShortcut(this.label, this.keys);

  final String label;
  final List<SingleActivator> keys;
}

abstract final class AppShortcuts {
  static const _left = LogicalKeyboardKey.arrowLeft;
  static const _right = LogicalKeyboardKey.arrowRight;
  static const _up = LogicalKeyboardKey.arrowUp;
  static const _down = LogicalKeyboardKey.arrowDown;

  static const commandBar = KeyboardShortcut('Open the command bar', [
    SingleActivator(LogicalKeyboardKey.keyK, control: true),
    SingleActivator(LogicalKeyboardKey.keyK, meta: true),
  ]);
  static const search = KeyboardShortcut('Search canvases', [
    SingleActivator(LogicalKeyboardKey.keyF, control: true),
    SingleActivator(LogicalKeyboardKey.keyF, meta: true),
  ]);
  static const leaveSearch = KeyboardShortcut('Leave search', [SingleActivator(LogicalKeyboardKey.escape)]);
  static const closeOrClear = KeyboardShortcut('Close the open panel, or clear the selection',
    [SingleActivator(LogicalKeyboardKey.escape)]);
  static const previousView = KeyboardShortcut('Previous view', [SingleActivator(_left, alt: true)]);
  static const fitAll = KeyboardShortcut('Fit everything on screen',
    [SingleActivator(LogicalKeyboardKey.digit0, control: true)]);
  static const previousPage = KeyboardShortcut('Previous page', [SingleActivator(LogicalKeyboardKey.pageUp)]);
  static const nextPage = KeyboardShortcut('Next page', [SingleActivator(LogicalKeyboardKey.pageDown)]);
  static const undo = KeyboardShortcut('Undo', [
    SingleActivator(LogicalKeyboardKey.keyZ, control: true),
    SingleActivator(LogicalKeyboardKey.keyZ, meta: true),
  ]);
  static const redo = KeyboardShortcut('Redo', [
    SingleActivator(LogicalKeyboardKey.keyZ, control: true, shift: true),
    SingleActivator(LogicalKeyboardKey.keyZ, meta: true, shift: true),
  ]);
  static const pen = KeyboardShortcut('Pen', [SingleActivator(LogicalKeyboardKey.keyP)]);
  static const eraser = KeyboardShortcut('Eraser', [SingleActivator(LogicalKeyboardKey.keyE)]);
  static const select = KeyboardShortcut('Select', [SingleActivator(LogicalKeyboardKey.keyS)]);
  static const copy = KeyboardShortcut('Copy', [SingleActivator(LogicalKeyboardKey.keyC, control: true)]);
  static const cut = KeyboardShortcut('Cut', [SingleActivator(LogicalKeyboardKey.keyX, control: true)]);
  static const paste = KeyboardShortcut('Paste', [SingleActivator(LogicalKeyboardKey.keyV, control: true)]);
  static const duplicate = KeyboardShortcut('Duplicate', [SingleActivator(LogicalKeyboardKey.keyD, control: true)]);
  static const delete = KeyboardShortcut('Delete', [
    SingleActivator(LogicalKeyboardKey.delete),
    SingleActivator(LogicalKeyboardKey.backspace),
  ]);
  static const nudge = KeyboardShortcut('Nudge', [
    SingleActivator(_left), SingleActivator(_right), SingleActivator(_up), SingleActivator(_down),
  ]);
  static const nudgeFar = KeyboardShortcut('Nudge 10× further', [
    SingleActivator(_left, shift: true), SingleActivator(_right, shift: true),
    SingleActivator(_up, shift: true), SingleActivator(_down, shift: true),
  ]);

  /// How far one arrow press moves the selection, before Shift's ×10.
  static Offset step(LogicalKeyboardKey key) => switch (key) {
    _left => const Offset(-1, 0),
    _right => const Offset(1, 0),
    _up => const Offset(0, -1),
    _ => const Offset(0, 1),
  };

  /// What Settings lists, grouped by where the keys work.
  static const groups = <(String, List<KeyboardShortcut>)>[
    ('Anywhere', [commandBar]),
    ('Desk', [search, leaveSearch]),
    ('Canvas', [closeOrClear, previousView, fitAll, previousPage, nextPage, undo, redo, pen, eraser, select]),
    ('Selection', [copy, cut, paste, duplicate, delete, nudge, nudgeFar]),
  ];

  static final _arrows = {_left, _right, _up, _down};

  /// The key combinations to show, each as a list of key names. On Apple platforms ⌘ replaces Ctrl
  /// where both are bound; the four arrows collapse into one "Arrow keys".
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
}
