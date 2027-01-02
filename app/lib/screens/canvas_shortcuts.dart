import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

import '../canvas/app/values.dart';
import '../keyboard_shortcuts.dart';
import '../src/rust/api.dart' show Tool;

class CanvasShortcuts extends CallbackShortcuts {
  CanvasShortcuts({
    super.key,
    required Widget child,
    Map<SingleActivator, VoidCallback> extensions = const {},
    required Map<ShortcutActivator, VoidCallback> bindings,
    required this.areaKeys,
    required VoidCallback onAreaKey,
  }) : super(child: Focus(
    canRequestFocus: false,
    includeSemantics: false,
    onKeyEvent: (_, event) {
      if (extensions.isEmpty || event is KeyUpEvent || _typing) return KeyEventResult.ignored;
      for (final entry in extensions.entries) {
        if (entry.key.accepts(event, HardwareKeyboard.instance)) {
          if (event is KeyDownEvent) entry.value();
          return KeyEventResult.handled;
        }
      }
      return KeyEventResult.ignored;
    },
    child: child,
  ), bindings: {
    ...bindings,
    for (final key in areaKeys) key: () {
      if (!_typing) onAreaKey();
    },
  });

  final Iterable<SingleActivator> areaKeys;
}

class CanvasKeyActions {
  const CanvasKeyActions({
    required this.performance,
    required this.delete,
    required this.closeOrClear,
    required this.searchPdf,
    required this.previousView,
    required this.fitAll,
    required this.stepPage,
    required this.undo,
    required this.redo,
    required this.tool,
    required this.commandBar,
    required this.copy,
    required this.cut,
    required this.duplicate,
    required this.paste,
    required this.layer,
    required this.nudge,
    required this.resize,
  });

  final VoidCallback performance;
  final VoidCallback delete;

  final VoidCallback closeOrClear;
  final VoidCallback searchPdf;
  final VoidCallback previousView;
  final VoidCallback fitAll;
  final void Function(int delta) stepPage;
  final VoidCallback undo;
  final VoidCallback redo;
  final void Function(Tool? tool) tool;
  final VoidCallback commandBar;
  final VoidCallback copy;
  final VoidCallback cut;
  final VoidCallback duplicate;
  final VoidCallback paste;
  final void Function(ImageLayerStep step) layer;
  final void Function(Offset step) nudge;
  final void Function(double step) resize;
}

bool get _typing => FocusManager.instance.primaryFocus?.context?.findAncestorStateOfType<EditableTextState>() != null;

KeyEventResult leaveTypingAlone(FocusNode node, KeyEvent event) {
  final first = event.character?.codeUnits.firstOrNull;
  final keyboard = HardwareKeyboard.instance;
  final types = first != null && first >= 0x20 && first != 0x7F && !keyboard.isControlPressed && !keyboard.isMetaPressed;
  return _typing && types ? KeyEventResult.skipRemainingHandlers : KeyEventResult.ignored;
}

Map<ShortcutActivator, VoidCallback> canvasShortcuts(
  Map<String, List<StoredKey>> overrides, {
  required Tool eraser,
  required CanvasKeyActions on,
}) {
  Iterable<SingleActivator> keysOf(KeyboardShortcut shortcut) => AppShortcuts.effective(shortcut, overrides).keys;
  return {
    for (final key in keysOf(AppShortcuts.performance)) key: on.performance,
    for (final key in keysOf(AppShortcuts.text)) key: () => on.tool(Tool.text),
    for (final key in keysOf(AppShortcuts.delete)) key: on.delete,
    for (final key in keysOf(AppShortcuts.closeOrClear)) key: on.closeOrClear,
    for (final key in keysOf(AppShortcuts.searchPdf)) key: on.searchPdf,
    for (final key in keysOf(AppShortcuts.previousView)) key: on.previousView,
    for (final key in keysOf(AppShortcuts.fitAll)) key: on.fitAll,
    for (final key in keysOf(AppShortcuts.previousPage)) key: () => on.stepPage(-1),
    for (final key in keysOf(AppShortcuts.nextPage)) key: () => on.stepPage(1),
    for (final key in keysOf(AppShortcuts.undo)) key: on.undo,
    for (final key in keysOf(AppShortcuts.redo)) key: on.redo,
    for (final key in keysOf(AppShortcuts.pen)) key: () => on.tool(Tool.draw),
    for (final key in keysOf(AppShortcuts.shapes)) key: () => on.tool(Tool.shape),
    for (final key in keysOf(AppShortcuts.eraser)) key: () => on.tool(eraser),
    for (final key in keysOf(AppShortcuts.select)) key: () => on.tool(Tool.select),
    for (final key in keysOf(AppShortcuts.hand)) key: () => on.tool(null),
    for (final key in keysOf(AppShortcuts.commandBar)) key: on.commandBar,
    for (final key in keysOf(AppShortcuts.copy)) key: on.copy,
    for (final key in keysOf(AppShortcuts.cut)) key: on.cut,
    for (final key in keysOf(AppShortcuts.duplicate)) key: on.duplicate,
    for (final key in keysOf(AppShortcuts.paste)) key: on.paste,
    for (final (shortcut, step) in [
      (AppShortcuts.layerUp, ImageLayerStep.up),
      (AppShortcuts.layerDown, ImageLayerStep.down),
      (AppShortcuts.layerTop, ImageLayerStep.top),
      (AppShortcuts.layerBottom, ImageLayerStep.bottom),
    ])
      for (final key in keysOf(shortcut)) key: () => on.layer(step),
    for (final (shortcut, scale) in [(AppShortcuts.nudge, 1.0), (AppShortcuts.nudgeFar, 10.0)])
      for (final (i, key) in keysOf(shortcut).indexed) key: () => on.nudge(AppShortcuts.stepFor(i) * scale),
    for (final (shortcut, scale) in [(AppShortcuts.resize, 1.0), (AppShortcuts.resizeFar, 10.0)])
      for (final (i, key) in keysOf(shortcut).indexed) key: () => on.resize(i.isEven ? -scale : scale),
  };
}
