import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/material.dart';

import '../canvas/app/canvas_controller.dart';
import '../canvas/render/embed_images.dart';
import '../canvas/render/pinned_card.dart';
import '../canvas/app/values.dart';
import '../keyboard_shortcuts.dart';
import '../screens/canvas_controls.dart' show layerPlace, selectionLabel;
import '../screens/command_bar.dart';
import '../src/rust/api.dart' show EmbedFrame, EmbedKind, EmbedListItem, FloatingEmbedOut, FloatingState, LayerRoom;
import 'embed_clipboard.dart';
import 'floating_layer.dart';

class CanvasImageActions extends ChangeNotifier {
  CanvasImageActions({
    required this.controller,
    required this.list,
    required this.layerRoom,
    required this.announce,
    required this.toast,
    required this.navigate,
    required this.selectTool,
    required this.focusCanvas,
    required this.closeInspector,
    required this.closeStyle,
    required this.keyText,
    required this.viewport,
    required this.openWebsite,
    required this.websitePicture,
    this.finishTyping,
  });

  final CanvasController controller;

  final List<EmbedListItem> Function() list;
  final LayerRoom Function(int? id) layerRoom;
  final void Function(String text) announce;
  final void Function(String message, {String? actionLabel, VoidCallback? onAction}) toast;

  final void Function(bool Function() change) navigate;

  final VoidCallback selectTool;
  final VoidCallback focusCanvas;
  final VoidCallback closeInspector;
  final VoidCallback closeStyle;

  final String Function(KeyboardShortcut shortcut) keyText;

  final Size? Function() viewport;

  final void Function(int id) openWebsite;
  final Future<Uint8List?> Function(int id, double zoom) websitePicture;
  final bool Function(int id)? finishTyping;

  final layerKey = GlobalKey<FloatingLayerState>();
  final layerMenuFocus = FocusScopeNode(debugLabel: 'Embed layer menu');
  FocusNode? _layerMenuAnchor;

  int? actionsFor;
  int? focused;
  ({int? id, Rect anchor, double scale, LayerRoom room})? layerMenu;

  EmbedFrame? _selected;
  bool _hasEmbed = false;
  Rect area = Rect.zero;
  Rect areaWithoutInspector = Rect.zero;
  List<FloatingEmbedOut> floating = const [];
  bool phone = false;
  bool cancelWindowDrag() => layerKey.currentState?.cancelWindowDrag() ?? false;

  bool _disposed = false;

  int? get selected => _selected?.id;

  void _changed() => notifyListeners();

  EmbedListItem? item(int id) => list().where((e) => e.id == id).firstOrNull;

  void showFrame(List<FloatingEmbedOut> embeds, {required Rect area, required Rect withoutInspector,
      required EmbedFrame? selected, bool hasEmbed = false, Iterable<EmbedFrame> pinned = const []}) {
    floating = embeds;
    this.area = area;
    areaWithoutInspector = withoutInspector;
    if (selected != null && selected.id != this.selected) actionsFor = selected.id;
    if (selected == null && hasEmbed && actionsFor == this.selected) actionsFor = null;
    _selected = selected;
    _hasEmbed = hasEmbed;
    final open = {for (final e in embeds) if (e.state == FloatingState.open) e.id};
    if (!open.contains(actionsFor) && !pinned.any((e) => e.id == actionsFor)) actionsFor = null;
    if (!open.contains(focused)) focused = null;
  }

  int? keptOnPhone(List<FloatingEmbedOut> open) {
    if (!phone || open.length <= 1) return null;
    final openBefore = {for (final embed in floating) if (embed.state == FloatingState.open) embed.id};
    return open.lastWhere((embed) => !openBefore.contains(embed.id), orElse: () => open.last).id;
  }

  EmbedListItem? get layerMenuItem {
    final id = layerMenu?.id;
    if (id == null) {
      if (layerMenu != null && controller.selectionCount == 0) layerMenu = null;
      return null;
    }
    final item = this.item(id);
    if (item == null) layerMenu = null;
    return item;
  }

  int? get keyboardTarget {
    final id = focused;
    if (layerKey.currentState?.hasKeyboardFocus == true ||
        (layerMenuFocus.hasFocus && layerMenu?.id == id)) {
      return id;
    }
    return null;
  }

  bool onKeyboardTarget(void Function(int id) action) {
    final id = keyboardTarget;
    if (id != null) action(id);
    return id != null;
  }

  int? get layerTarget {
    final focus = focused;
    if (focus != null && item(focus)?.state == FloatingState.open) return focus;
    return selected;
  }

  void _clearMenus() {
    actionsFor = null;
    layerMenu = null;
  }

  void clearFocus() {
    focused = null;
    _clearMenus();
    _changed();
  }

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

  void showActions(int? id) {
    actionsFor = id;
    if (id == null || layerMenu?.id != id) layerMenu = null;
    if (id != null) focused = id;
    _changed();
  }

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
      _clearMenus();
      focusCanvas();
      if (!wide) closeInspector();
      toast('Showing ${image.name}.', actionLabel: 'Previous view', onAction: () => navigate(controller.viewBack));
      return true;
    });
  }

  void _leave() {
    focused = null;
    focusCanvas();
  }

  void setFloating(int id, FloatingImageState state) {
    if (state != FloatingImageState.open && finishTyping?.call(id) == false) return;
    final image = item(id);
    final othersOpen = phone
        ? floating.where((embed) => embed.state == FloatingState.open).map((embed) => embed.id)
        : const <int>[];
    if (image == null) return;
    if (image.kind == EmbedKind.sound) {
      final visible = state == FloatingImageState.open;
      if (!controller.setRecorderVisible(id, visible)) return;
      _clearMenus();
      _changed();
      announce('${image.name} ${visible ? 'shown' : 'hidden'}.');
      return;
    }
    if (!image.floating && state == FloatingImageState.minimized && !controller.floatImage(id)) return;
    if (!controller.setFloatingState(id, state, othersOpen: othersOpen)) return;
    final opening = state == FloatingImageState.open;
    if (opening) {
      focused = id;
    } else if (focused == id) {
      _leave();
    }
    _clearMenus();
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

  void float(int id) {
    if (finishTyping?.call(id) == false) return;
    final image = item(id);
    if (image == null || !controller.floatImage(id)) return;
    if (image.kind == EmbedKind.web) openWebsite(id);
    focused = id;
    _clearMenus();
    _changed();
    closeStyle();
    _focusPicture(id);
    final shown = _selected?.pictureRect;
    final fitted = shown != null && selected == id && !image.kind.windowed
        ? fitFloating(shown, area, phone: phone, kind: image.kind, pageWidth: _selected!.pageWidth).rect : shown;
    final moved = shown != null && fitted != null &&
        [fitted.left - shown.left, fitted.top - shown.top, fitted.width - shown.width].any((d) => d.abs() > 0.5);
    announce('${image.name} is floating on screen.${moved ? ' It was fitted to the screen.' : ''}');
  }

  void pin(int id, FloatingFit shown) {
    if (finishTyping?.call(id) == false) return;
    final image = item(id);
    if (image == null) return;
    if (image.kind == EmbedKind.web) {
      unawaited(_pinWebsite(image, shown));
    } else if (controller.pinImage(id, _sides(shown.rect), width: shown.width)) {
      _pinned(image);
    }
  }

  static List<double> _sides(Rect rect) => [rect.left, rect.top, rect.width, rect.height];

  Future<void> _pinWebsite(EmbedListItem website, FloatingFit shown) async {
    final picture = await websitePicture(website.id, shown.zoom);
    if (_disposed) return;
    if (picture == null) {
      toast('Open ${website.name} first, then pin it.');
    } else if (controller.pinWeb(website.id, _sides(shown.rect), picture, width: shown.width)) {
      _pinned(website);
    } else {
      toast("Canvelis couldn't pin ${website.name}.");
    }
  }

  void _pinned(EmbedListItem image) {
    final id = image.id;
    if (focused == id) _leave();
    _clearMenus();
    _changed();
    final page = item(id)?.pageIndex;
    announce('${image.name} is pinned to the canvas${page == null ? '' : ', page ${page + 1}'}.');
  }

  void switchPlace(EmbedListItem image) {
    if (!image.floating) {
      float(image.id);
    } else if (shownFit(image.id) case final shown?) {
      pin(image.id, shown);
    }
  }

  void clone(int id) {
    final copy = controller.cloneImage(id);
    if (copy == null) return;
    focused = copy;
    _clearMenus();
    _changed();
    _focusPicture(copy);
    final image = item(copy);
    if (image != null) announce('Cloned ${image.name}. The copy is floating.');
  }

  void rename(int id, String name) {
    if (!controller.renameImage(id, name)) return;
    _changed();
    announce('Renamed to ${item(id)!.name}.');
  }

  void delete(int id) {
    if (finishTyping?.call(id) == false) return;
    final image = item(id);
    if (image == null || !controller.deleteImage(id)) return;
    if (focused == id) focused = null;
    if (actionsFor == id) actionsFor = null;
    if (layerMenu?.id == id) layerMenu = null;
    _changed();
    announce('${image.name} deleted.');
  }

  void copy(int id, {required bool cut, required bool toSystem}) {
    final image = item(id);
    if (image == null || !controller.copyImage(id, cut: cut)) return;
    if (toSystem) unawaited(EmbedClipboard.system.copied());
    if (cut) {
      focused = null;
      _clearMenus();
      _changed();
      focusCanvas();
    }
    announce('${image.name} ${cut ? 'cut' : 'copied'}.');
  }

  void move(int id, Rect rect, double width, bool commit) {
    controller.moveImage(id, _sides(rect), width: width, commit: commit);
    _changed();
  }

  String layerName(EmbedListItem? image) => image?.name ?? selectionLabel(controller.selectionCount, _hasEmbed);

  Set<ImageLayerStep> layerSteps(EmbedListItem? image, LayerRoom room) {
    final floating = image != null && image.floating;
    return {
      if (room.above) ImageLayerStep.top,
      if (floating ? image.layerIndex > 0 : room.above) ImageLayerStep.up,
      if (floating ? image.layerIndex < image.layerCount - 1 : room.below) ImageLayerStep.down,
      if (room.below) ImageLayerStep.bottom,
    };
  }

  void reorder(int? id, ImageLayerStep step) {
    final changed = id == null ? controller.reorderSelection(step) : controller.reorderImage(id, step);
    if (!changed) return;
    final room = layerRoom(id);
    final menu = layerMenu;
    if (menu != null && menu.id == id) layerMenu = (id: id, anchor: menu.anchor, scale: menu.scale, room: room);
    _changed();
    final image = id == null ? null : item(id);
    if (id != null && image == null) return;
    final moved = switch (step) {
      ImageLayerStep.up => 'moved up',
      ImageLayerStep.down => 'moved down',
      ImageLayerStep.top => 'moved to top',
      ImageLayerStep.bottom => 'moved to bottom',
    };
    final place = layerPlace(image, room);
    announce('${layerName(image)} $moved${place == null ? '' : ': $place'}.');
  }

  String? layerNote(EmbedListItem? image, LayerRoom room) {
    if (image == null || !image.floating) {
      return room.above || room.below ? null : 'Nothing touches this, so there is no order to change.';
    }
    final kind = image.kind.noun;
    if (phone) return 'Only one floating $kind can be open on a phone.';
    if (image.state != FloatingState.open) return 'Open this $kind to change its layer.';
    return image.layerCount > 1 ? null : 'Float or clone another $kind to change the order.';
  }

  void toggleLayerMenu(int? id, Rect anchor, {double scale = 1}) {
    if (layerMenu != null && layerMenu?.id == id) {
      dismissLayerMenu();
      return;
    }
    _layerMenuAnchor = FocusManager.instance.primaryFocus;
    layerMenu = (id: id, anchor: anchor, scale: scale, room: layerRoom(id));
    _changed();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!_disposed && layerMenu != null && layerMenu?.id == id) layerMenuFocus.requestFocus();
    });
  }

  void dismissLayerMenu() {
    layerMenu = null;
    _changed();
    final anchor = _layerMenuAnchor;
    _layerMenuAnchor = null;
    if (layerMenuFocus.hasFocus && anchor?.context != null) anchor!.requestFocus();
  }

  FloatingFit? shownFit(int id) {
    final embed = floating.where((e) => e.id == id).firstOrNull;
    return embed == null ? null : fitFloating(floatingRectOf(embed), area, phone: phone, kind: embed.kind, pageWidth: embed.pageWidth);
  }

  CommandItem _layerCommand(ImageLayerStep step, EmbedListItem? image) {
    final (label, shortcut) = switch (step) {
      ImageLayerStep.top => ('Move to top', AppShortcuts.layerTop),
      ImageLayerStep.up => ('Move up', AppShortcuts.layerUp),
      ImageLayerStep.down => ('Move down', AppShortcuts.layerDown),
      ImageLayerStep.bottom => ('Move to bottom', AppShortcuts.layerBottom),
    };
    return CommandItem(kind: CommandKind.command, label: label, detail: '${layerName(image)} · ${keyText(shortcut)}',
      keywords: const ['layer', 'order', 'image'], run: () => reorder(image?.id, step));
  }

  List<CommandItem> commands() {
    final selected = this.selected;
    final focus = focused;
    final floatingImage = focus == null ? null : item(focus);
    final target = layerTarget;
    final image = target == null ? null : item(target);
    final room = image == null && controller.selectionCount == 0 ? null : layerRoom(target);
    final shown = floatingImage == null || floatingImage.state != FloatingState.open
        ? null
        : shownFit(floatingImage.id);
    return [
      if (selected != null)
        CommandItem(kind: CommandKind.command, label: 'Float on screen', detail: 'selected ${_selected!.kind.noun}',
          keywords: const ['image', 'picture', 'text', 'pdf', 'website', 'embed'], run: () => float(selected)),
      if (floatingImage != null && shown != null)
        CommandItem(kind: CommandKind.command, label: 'Pin to canvas', detail: floatingImage.name,
          keywords: const ['image', 'picture', 'text', 'embed'], run: () => pin(floatingImage.id, shown)),
      if (room != null && layerNote(image, room) == null)
        for (final step in layerSteps(image, room))
          _layerCommand(step, image),
    ];
  }

  @override
  void dispose() {
    _disposed = true;
    layerMenuFocus.dispose();
    super.dispose();
  }
}
