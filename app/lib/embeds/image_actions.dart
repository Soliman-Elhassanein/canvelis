import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../canvas/app/canvas_controller.dart';
import '../canvas/app/values.dart';
import '../keyboard_shortcuts.dart';
import '../screens/canvas_controls.dart' show layerPlace;
import '../screens/command_bar.dart';
import '../src/rust/api.dart' show EmbedListItem, FloatingEmbedOut, FloatingState;
import 'embed_clipboard.dart';
import 'floating_layer.dart';

/// The canvas screen's image commands as the user sees them: which floating image has focus and
/// shows its actions, the Layer menu, and what each command announces. The edits go through
/// [CanvasController]; listeners rebuild the screen when what shows changed.
class CanvasImageActions extends ChangeNotifier {
  CanvasImageActions({
    required this.controller,
    required this.list,
    required this.announce,
    required this.toast,
    required this.navigate,
    required this.selectTool,
    required this.focusCanvas,
    required this.closeInspector,
    required this.closeStyle,
    required this.keyText,
    required this.viewport,
  });

  final CanvasController controller;

  /// Every image on the canvas, as the engine lists it now.
  final List<EmbedListItem> Function() list;
  final void Function(String text) announce;
  final void Function(String message, {String? actionLabel, VoidCallback? onAction}) toast;

  /// Ends the gesture in progress and runs a view change, rebuilding when it returns true.
  final void Function(bool Function() change) navigate;

  /// Switches to the Select tool.
  final VoidCallback selectTool;
  final VoidCallback focusCanvas;
  final VoidCallback closeInspector;
  final VoidCallback closeStyle;

  /// The keys of a shortcut as the user set them, spelled for a menu.
  final String Function(KeyboardShortcut shortcut) keyText;

  /// The canvas area's size, null before the first frame.
  final Size? Function() viewport;

  final layerKey = GlobalKey<FloatingLayerState>();
  final layerMenuFocus = FocusScopeNode(debugLabel: 'Embed layer menu');
  FocusNode? _layerMenuAnchor;

  /// The floating image whose actions show, the one last pressed, and the open Layer menu.
  int? actionsFor;
  int? focused;
  ({int id, Rect anchor})? layerMenu;

  /// From the last frame: the one pinned image selected alone and where it shows, where floating
  /// images may lie with and without the inspector, the floating images, and whether the screen is
  /// a phone's, which shows one floating image at a time.
  int? selected;
  Rect? selectedRect;
  Rect area = Rect.zero;
  Rect areaWithoutInspector = Rect.zero;
  List<FloatingEmbedOut> floating = const [];
  bool phone = false;

  bool _disposed = false;

  void _changed() => notifyListeners();

  EmbedListItem? item(int id) => list().where((e) => e.id == id).firstOrNull;

  /// Takes what the frame shows. Undo, redo or a pin can take a picture off the screen; its actions
  /// and focus go with it.
  void showFrame(List<FloatingEmbedOut> embeds, {required Rect area, required Rect withoutInspector,
      required int? selected, required Rect? selectedRect}) {
    floating = embeds;
    this.area = area;
    areaWithoutInspector = withoutInspector;
    this.selected = selected;
    this.selectedRect = selectedRect;
    final open = {for (final e in embeds) if (e.state == FloatingState.open) e.id};
    if (!open.contains(actionsFor)) actionsFor = null;
    if (!open.contains(focused)) focused = null;
  }

  /// A phone shows one floating image at a time. Of the images [open] in a new frame, the one that
  /// stays: the one opened last. Null when no image has to close.
  int? keptOnPhone(List<FloatingEmbedOut> open) {
    if (!phone || open.length <= 1) return null;
    final openBefore = {for (final embed in floating) if (embed.state == FloatingState.open) embed.id};
    return open.lastWhere((embed) => !openBefore.contains(embed.id), orElse: () => open.last).id;
  }

  /// The image whose Layer menu is open; a menu whose image is gone closes.
  EmbedListItem? get layerMenuItem {
    final menu = layerMenu;
    final item = menu == null ? null : this.item(menu.id);
    if (item == null) layerMenu = null;
    return item;
  }

  /// The floating image the keyboard acts on: the focused one, while it or its Layer menu holds focus.
  int? get keyboardTarget {
    final id = focused;
    if (layerKey.currentState?.hasKeyboardFocus == true || (layerMenuFocus.hasFocus && layerMenu?.id == id)) {
      return id;
    }
    return null;
  }

  /// Runs [action] on the floating image the keyboard acts on; false when there is none.
  bool onKeyboardTarget(void Function(int id) action) {
    final id = keyboardTarget;
    if (id != null) action(id);
    return id != null;
  }

  /// The focused floating image while it is open, else the one pinned image selected alone.
  int? get layerTarget {
    final focus = focused;
    if (focus != null && item(focus)?.state == FloatingState.open) return focus;
    return selected;
  }

  /// Drops focus, actions and the Layer menu, as when a paste brings new images.
  void clearFocus() {
    focused = null;
    actionsFor = null;
    layerMenu = null;
    _changed();
  }

  /// Drops the focus of the floating image pressed last, as when the canvas is pressed.
  bool unfocus() {
    if (focused == null) return false;
    focused = null;
    _changed();
    return true;
  }

  void focus(int? id) {
    if (focused == id) return;
    focused = id;
    _changed();
  }

  /// Shows or hides the actions of a floating image; the Layer menu of another one closes.
  void showActions(int? id) {
    actionsFor = id;
    if (id == null || layerMenu?.id != id) layerMenu = null;
    if (id != null) focused = id;
    _changed();
  }

  /// Hides the actions of [id] and gives the picture back its keyboard focus when it had it.
  void hideActions(int id) {
    final keyboard = keyboardTarget == id;
    actionsFor = null;
    _changed();
    if (keyboard) layerKey.currentState?.focusPicture(id);
    announce('Actions hidden.');
  }

  void _focusPicture(int id) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && focused == id) layerKey.currentState?.focusPicture(id);
    });
  }

  /// Shows [image]: opens a floating one, or goes to a pinned one in the free part of the screen.
  void goTo(EmbedListItem image) {
    final viewport = this.viewport();
    if (image.floating) {
      if (image.state != FloatingState.open) {
        setFloating(image.id, FloatingImageState.open);
      } else {
        focused = image.id;
        _changed();
        _focusPicture(image.id);
        announce('Showing ${image.name}.');
      }
      if (viewport != null && viewport.width < 720) closeInspector();
      return;
    }
    if (viewport == null) return;
    final wide = viewport.width >= 720;
    final target = wide ? area : areaWithoutInspector;
    navigate(() {
      selectTool();
      final shift = target.center - viewport.center(Offset.zero);
      if (!controller.goToImage(image.id, target.width, target.height, shift.dx, shift.dy)) {
        final error = "Canvelis couldn't go to ${image.name}.";
        toast(error);
        if (defaultTargetPlatform == TargetPlatform.linux) announce(error);
        return false;
      }
      focused = null;
      actionsFor = null;
      layerMenu = null;
      focusCanvas();
      if (!wide) closeInspector();
      toast('Showing ${image.name}.', actionLabel: 'Previous view', onAction: () => navigate(controller.viewBack));
      return true;
    });
  }

  /// Opens, minimizes or closes floating image [id]. On a phone, opening one minimizes the others.
  void setFloating(int id, FloatingImageState state) {
    final image = item(id);
    final othersOpen = phone
        ? floating.where((embed) => embed.state == FloatingState.open).map((embed) => embed.id)
        : const <int>[];
    if (image == null || !controller.setFloatingState(id, state, othersOpen: othersOpen)) return;
    final opening = state == FloatingImageState.open;
    if (opening) {
      focused = id;
    } else if (focused == id) {
      focused = null;
    }
    actionsFor = null;
    layerMenu = null;
    _changed();
    if (opening) _focusPicture(id);
    if (state == FloatingImageState.closed) {
      toast("Closed ${image.name}. It's still in Embeds.", actionLabel: 'Open',
          onAction: () => setFloating(id, FloatingImageState.open));
    }
    final change = switch (state) {
      FloatingImageState.open => image.state == FloatingState.minimized ? 'restored' : 'opened',
      FloatingImageState.minimized => 'minimized',
      FloatingImageState.closed => 'closed',
    };
    announce('${image.name} $change.');
  }

  /// Floats pinned image [id] on screen, fitted to the free area when it would not fit.
  void float(int id) {
    final image = item(id);
    if (image == null || !controller.floatImage(id)) return;
    focused = id;
    actionsFor = null;
    layerMenu = null;
    _changed();
    closeStyle();
    _focusPicture(id);
    final shown = selectedRect;
    final fitted = shown != null && selected == id ? fitFloating(shown, area, phone: phone).rect : shown;
    final moved = shown != null && fitted != null &&
        [fitted.left - shown.left, fitted.top - shown.top, fitted.width - shown.width].any((d) => d.abs() > 0.5);
    announce('${image.name} is floating on screen.${moved ? ' It was fitted to the screen.' : ''}');
  }

  /// Pins floating image [id] where it shows on screen, [shown].
  void pin(int id, Rect shown) {
    final image = item(id);
    if (image == null || !controller.pinImage(id, [shown.left, shown.top, shown.width, shown.height])) return;
    if (focused == id) focused = null;
    actionsFor = null;
    layerMenu = null;
    _changed();
    final page = item(id)?.pageIndex;
    announce('${image.name} is pinned to the canvas${page == null ? '' : ', page ${page + 1}'}.');
  }

  /// Pins floating [image] where it shows, or floats pinned [image].
  void switchPlace(EmbedListItem image) {
    if (!image.floating) {
      float(image.id);
    } else if (shownRect(image.id) case final shown?) {
      pin(image.id, shown);
    }
  }

  void clone(int id) {
    final copy = controller.cloneImage(id);
    if (copy == null) return;
    focused = copy;
    actionsFor = null;
    layerMenu = null;
    _changed();
    _focusPicture(copy);
    final image = item(copy);
    if (image != null) announce('Cloned ${image.name}. The copy is floating.');
  }

  void delete(int id) {
    final image = item(id);
    if (image == null || !controller.deleteImage(id)) return;
    if (focused == id) focused = null;
    if (actionsFor == id) actionsFor = null;
    if (layerMenu?.id == id) layerMenu = null;
    _changed();
    announce('${image.name} deleted.');
  }

  /// Copies floating image [id], to the system clipboard too when [toSystem]; a cut also removes it.
  void copy(int id, {required bool cut, required bool toSystem}) {
    final image = item(id);
    if (image == null || !controller.copyImage(id, cut: cut)) return;
    if (toSystem) unawaited(EmbedClipboard.system.copied());
    if (cut) {
      focused = null;
      actionsFor = null;
      layerMenu = null;
      _changed();
      focusCanvas();
    }
    announce('${image.name} ${cut ? 'cut' : 'copied'}.');
  }

  void move(int id, Rect rect, bool commit) {
    controller.moveImage(id, [rect.left, rect.top, rect.width, rect.height], commit: commit);
    _changed();
  }

  void reorder(int id, ImageLayerStep step) {
    if (!controller.reorderImage(id, step)) return;
    _changed();
    final image = item(id);
    if (image == null) return;
    final moved = switch (step) {
      ImageLayerStep.up => 'moved up',
      ImageLayerStep.down => 'moved down',
      ImageLayerStep.top => 'moved to top',
      ImageLayerStep.bottom => 'moved to bottom',
    };
    announce('${image.name} $moved: ${layerPlace(image.layerIndex, image.layerCount)}.');
  }

  /// Why [image] has nothing to order against, or null when it has. [pages] is a canvas of pages.
  String? layerNote(EmbedListItem image, {required bool pages}) {
    if (!image.floating) {
      if (image.layerCount > 1) return null;
      return 'Add or clone another image on this ${pages ? 'page' : 'canvas'} to change the order.';
    }
    if (phone) return 'Only one floating image can be open on a phone.';
    if (image.state != FloatingState.open) return 'Open this image to change its layer.';
    return image.layerCount > 1 ? null : 'Float or clone another image to change the order.';
  }

  void toggleLayerMenu(int id, Rect anchor) {
    if (layerMenu?.id == id) {
      dismissLayerMenu();
      return;
    }
    _layerMenuAnchor = FocusManager.instance.primaryFocus;
    layerMenu = (id: id, anchor: anchor);
    _changed();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && layerMenu?.id == id) layerMenuFocus.requestFocus();
    });
  }

  void dismissLayerMenu() {
    layerMenu = null;
    _changed();
    final anchor = _layerMenuAnchor;
    _layerMenuAnchor = null;
    if (layerMenuFocus.hasFocus && anchor?.context != null) anchor!.requestFocus();
  }

  /// The rectangle floating image [id] shows now, fitted to the area of the last frame.
  Rect? shownRect(int id) {
    final embed = floating.where((e) => e.id == id).firstOrNull;
    return embed == null ? null : fitFloating(floatingRectOf(embed), area, phone: phone).rect;
  }

  /// Float on screen for the one selected image, Pin to canvas for the focused floating one, and the
  /// layer steps that can move the image the Layer keys act on.
  List<CommandItem> commands({required bool pages}) {
    final selected = this.selected;
    final focus = focused;
    final floatingImage = focus == null ? null : item(focus);
    final target = layerTarget;
    final image = target == null ? null : item(target);
    final shown = floatingImage == null || floatingImage.state != FloatingState.open
        ? null
        : shownRect(floatingImage.id);
    return [
      if (selected != null)
        CommandItem(kind: CommandKind.command, label: 'Float on screen', detail: 'selected picture',
          keywords: const ['image', 'picture', 'embed'], run: () => float(selected)),
      if (floatingImage != null && shown != null)
        CommandItem(kind: CommandKind.command, label: 'Pin to canvas', detail: floatingImage.name,
          keywords: const ['image', 'picture', 'embed'], run: () => pin(floatingImage.id, shown)),
      if (image != null && layerNote(image, pages: pages) == null)
        for (final (step, label, shortcut, enabled) in [
          (ImageLayerStep.top, 'Move to top', AppShortcuts.layerTop, image.layerIndex > 0),
          (ImageLayerStep.up, 'Move up', AppShortcuts.layerUp, image.layerIndex > 0),
          (ImageLayerStep.down, 'Move down', AppShortcuts.layerDown, image.layerIndex < image.layerCount - 1),
          (ImageLayerStep.bottom, 'Move to bottom', AppShortcuts.layerBottom, image.layerIndex < image.layerCount - 1),
        ])
          if (enabled)
            CommandItem(kind: CommandKind.command, label: label, detail: '${image.name} · ${keyText(shortcut)}',
              keywords: const ['layer', 'order', 'image'], run: () => reorder(image.id, step)),
    ];
  }

  @override
  void dispose() {
    _disposed = true;
    layerMenuFocus.dispose();
    super.dispose();
  }
}
