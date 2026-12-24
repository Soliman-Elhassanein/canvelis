import 'package:flutter/widgets.dart';

import '../canvas/render/flutter_presenter.dart' show selectionRotateHandle;
import '../canvas/render/pinned_card.dart';
import '../embeds/embed_clipboard.dart';
import '../screens/canvas_controls.dart' show SelectionActionBar;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart' show selectionHandleLabels;
import '../src/rust/api.dart' show EmbedFrame, FrameOut;
import 'canvas_host.dart';

class CanvasSelection {
  CanvasSelection(this._host, {required this.systemClipboard, required this.pictureName});

  final CanvasHost _host;
  final bool Function() systemClipboard;
  final String? Function() pictureName;

  Rect? _box;
  bool _hasEmbed = false;
  bool _hasInk = false;
  bool _dragging = false;
  EmbedFrame? _onePicture;

  Rect? get box => _box;
  int get count => _host.controller.selectionCount;
  bool get hasInk => _hasInk && count > 0;
  bool get hasEmbed => _hasEmbed && count > 0;

  ({int id, Rect rect})? get onePicture => switch (_onePicture) {
    final picture? => (
        id: picture.id,
        rect: picture.pictureRect,
      ),
    null => null,
  };

  int? windowCornersOn;

  void follow(FrameOut frame) {
    final box = frame.selection?.bounds;
    _box = box != null && box.length == 4 ? Rect.fromLTRB(box[0], box[1], box[2], box[3]) : null;
    _hasEmbed = frame.selection?.hasEmbed ?? false;
    _hasInk = frame.selection?.hasInk ?? false;
    _dragging = frame.selection?.pivot.isNotEmpty ?? false;
    final pictures = [
      for (final e in frame.pinned)
        if (e.selected) e,
    ];
    _onePicture = count == 1 && pictures.length == 1 ? pictures.first : null;
    windowCornersOn = frame.selection?.windowCorners ?? false ? _onePicture?.id : null;
  }

  bool onHandle(Offset at) {
    final box = _box;
    if (box == null || _host.controller.handSelected) return false;
    return [
      box.center,
      if (windowCornersOn == null) ...[box.topLeft, box.topRight, box.bottomLeft, box.bottomRight],
      if (!_hasEmbed) box.topCenter.translate(0, -selectionRotateHandle),
    ].any((handle) => Rect.fromCenter(center: handle, width: 48, height: 48).contains(at));
  }

  void _changed(bool changed) {
    if (!changed) return;
    _host.refresh();
    _host.closePopovers();
  }

  void clear() {
    _host.controller.clearSelection();
    _host.feed.invalidatePresentation();
    _host.refresh();
  }

  void delete() {
    final name = pictureName();
    final before = _host.controller.deleteSelection();
    if (before > 0) _host.feed.invalidatePresentation();
    _changed(before > 0);
    if (_hasEmbed && count < before) {
      _host.announce(name == null ? 'Selection deleted.' : '$name deleted.');
    }
  }

  void duplicate() => _changed(_host.controller.cloneSelection());

  void _clone() {
    final before = _hasEmbed ? _host.engine.listEmbeds().length : null;
    duplicate();
    if (before != null && _host.engine.listEmbeds().length > before) _host.announce('Selection cloned.');
  }

  void copy() {
    if (!_host.controller.copySelection()) return;
    if (systemClipboard()) EmbedClipboard.system.copied();
    if (_hasEmbed) _host.announce('Selection copied.');
  }

  void cut() {
    final selected = _host.controller.cutSelection();
    if (selected > 0) _host.feed.invalidatePresentation();
    _changed(selected > 0);
    if (count < selected) {
      if (systemClipboard()) EmbedClipboard.system.copied();
      if (_hasEmbed) _host.announce('Selection cut.');
    }
  }

  void nudge(Offset step) => _changed(_host.controller.nudgeSelection(step.dx, step.dy));

  void resize(double step) => _changed(_host.controller.resizeSelection(step));

  List<Widget> handles() => [
    if (_box case final box? when !_dragging) ...selectionHandleLabels(box, image: _hasEmbed, corners: windowCornersOn == null, selected: count),
  ];

  Widget? actionBar(
    CanvasChromeLayout layout, {
    required void Function(int id) onFloat,
    required void Function(int id, Rect anchor) onLayer,
    required ValueChanged<int> onRename,
  }) {
    final box = _box;
    if (box == null || _dragging) return null;
    final picture = _onePicture;
    final title = picture?.bar(layout.viewport);
    final bar = layout.selectionBar(title?.expandToInclude(box) ?? box, image: _hasEmbed, oneImage: picture != null);
    return Positioned(
      left: bar.at.dx,
      top: bar.at.dy,
      child: SelectionActionBar(
        count: count,
        twoRows: bar.twoRows,
        onClone: _clone,
        onCut: cut,
        onCopy: copy,
        onDelete: delete,
        hasEmbed: _hasEmbed,
        onFloat: picture == null ? null : () => onFloat(picture.id),
        onLayer: picture == null ? null : () => onLayer(picture.id, SelectionActionBar.layerButton.shift(bar.at)),
        onRename: picture == null ? null : () => onRename(picture.id),
      ),
    );
  }
}
