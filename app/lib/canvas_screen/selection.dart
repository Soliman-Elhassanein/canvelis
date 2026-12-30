import 'package:flutter/gestures.dart';
import 'package:flutter/widgets.dart';

import '../canvas/app/values.dart';
import '../canvas/render/flutter_presenter.dart' show FlutterPresenter, moveHandle, rotateHandle;
import '../canvas/render/frame_owner.dart';
import '../canvas/render/pinned_card.dart';
import '../embeds/embed_clipboard.dart';
import '../embeds/embed_corner.dart';
import '../screens/canvas_controls.dart' show SelectionActionBar;
import '../screens/canvas_layout.dart';
import '../screens/canvas_overlays.dart' show selectionHandleLabels;
import '../screens/canvas_pointers.dart' show PenPointer;
import '../src/rust/api.dart' show EmbedFrame, FrameOut, SelectionOut;
import 'canvas_host.dart';

class CanvasSelection {
  CanvasSelection(this._host, {required this.systemClipboard, required this.pictureName, required this.accepts});

  final CanvasHost _host;
  final bool Function() systemClipboard;
  final String? Function() pictureName;
  final bool Function(PointerDownEvent event) accepts;

  SelectionOut? _shown;
  Rect? _box;
  bool _hasEmbed = false;
  bool _hasInk = false;
  bool _dragging = false;
  EmbedFrame? _onePicture;

  Rect? get box => _box;
  int get count => _host.controller.selectionCount;
  bool get hasInk => _hasInk && count > 0;
  bool get hasEmbed => _hasEmbed && count > 0;

  EmbedFrame? get onePicture => _onePicture;


  void follow(FrameOut frame) {
    _shown = (_host.feed.visibleFrame ?? frame).selection;
    _box = _boxOf(frame.selection);
    _hasEmbed = frame.selection?.hasEmbed ?? false;
    _hasInk = frame.selection?.hasInk ?? false;
    _dragging = frame.selection?.pivot.isNotEmpty ?? false;
    final pictures = [
      for (final e in frame.pinned)
        if (e.selected) e,
    ];
    _onePicture = count == 1 && pictures.length == 1 ? pictures.first : null;
  }

  static Rect? _boxOf(SelectionOut? selection) => switch (selection?.bounds) {
    [final left, final top, final right, final bottom] when !selection!.bounds.any((side) => side.isNaN) =>
      Rect.fromLTRB(left, top, right, bottom),
    _ => null,
  };

  List<Widget> chrome(Size window, Widget Function(List<Rect> areas) handles) {
    final (shown, box) = (_shown, _boxOf(_shown));
    if (_onePicture != null) return const [];
    if (shown == null || (box == null && shown.outline.length < 4) || box?.isFinite == false) return const [];
    return [
      Positioned.fill(child: IgnorePointer(child: CustomPaint(
        key: const ValueKey('selection-chrome'),
        painter: _Chrome(_host.pictures, box, shown),
      ))),
      if (box != null) handles([
        for (final area in [moveHandle(box), if (!shown.hasEmbed) rotateHandle(box)])
          if (inWindow(area, window)) area,
      ]),
    ];
  }

  List<Widget> marks(Size window) {
    final (shown, box) = (_shown, _boxOf(_shown));
    if (shown == null || box == null || _onePicture != null) return const [];
    return [
      for (final corner in [if (!shown.hasEmbed) EmbedCorner.lowerRight, EmbedCorner.lowerLeft])
        if (_turned(EmbedCornerMark.areaOf(corner, box), box.center, shown.angle) case final area when inWindow(area, window))
          Positioned.fromRect(
            key: ValueKey('selection-${corner.name}'),
            rect: area,
            child: Transform.rotate(
              angle: shown.angle,
              child: EmbedCornerMark(
                corner,
                name: 'selection',
                flips: true,
                onDown: (event) => _pullDown(event, corner == EmbedCorner.lowerLeft ? SelectionCorner.size : SelectionCorner.shape),
                onMove: _pullMove,
                onEnd: _pullEnd,
                onStep: resize,
              ),
            ),
          ),
    ];
  }

  static Rect _turned(Rect area, Offset center, double angle) {
    final away = area.center - center;
    return area.shift(Offset.fromDirection(away.direction + angle, away.distance) - away);
  }

  int? _pulling;
  bool get pulling => _pulling != null;
  void releasePull() => _pulling = null;

  void finishPull(int timeUs) {
    final pointer = _pulling;
    if (pointer == null) return;
    releasePull();
    _host.controller.endPull(pointer, timeUs);
  }

  PointerSample _sample(PointerEvent event) => PointerSample(
    pointer: event.pointer,
    x: event.localPosition.dx,
    y: event.localPosition.dy,
    timeUs: event.timeStamp.inMicroseconds,
  );

  void _pullDown(PointerDownEvent event, SelectionCorner corner) {
    if (_pulling != null || event.penSideButton || !accepts(event)) return;
    if (event.kind == PointerDeviceKind.mouse && event.buttons != kPrimaryMouseButton) return;
    _pulling = event.pointer;
    _host.controller.startPull(_sample(event), corner);
    _host.frames.changed(FrameReason.selection);
  }

  void _pullMove(PointerMoveEvent event) {
    if (_pulling != event.pointer) return;
    _host.controller.pointerMove(_sample(event));
    _host.frames.changed(FrameReason.selection);
  }

  void _pullEnd(PointerEvent event) {
    if (_pulling != event.pointer) return;
    if (event is PointerUpEvent) {
      finishPull(event.timeStamp.inMicroseconds);
    } else {
      releasePull();
      _host.controller.cancelStroke();
    }
    _host.frames.changed(FrameReason.selection);
  }

  bool onHandle(Offset at) {
    final box = _box;
    if (_onePicture != null || box == null || _host.controller.handSelected) return false;
    return [moveHandle(box), if (!_hasEmbed) rotateHandle(box)].any((handle) => handle.contains(at));
  }

  void _changed(bool changed) {
    if (!changed) return;
    _host.frames.changed(FrameReason.selection);
    _host.closePopovers();
  }

  void clear() {
    releasePull();
    _host.controller.clearSelection();
    _host.feed.invalidatePresentation();
    _host.frames.changed(FrameReason.selection);
  }

  void delete() {
    final name = pictureName();
    final before = _host.controller.deleteSelection();
    if (before > 0) _host.feed.invalidatePresentation(inkRemoved: true);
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
    if (selected > 0) _host.feed.invalidatePresentation(inkRemoved: true);
    _changed(selected > 0);
    if (count < selected) {
      if (systemClipboard()) EmbedClipboard.system.copied();
      if (_hasEmbed) _host.announce('Selection cut.');
    }
  }

  void nudge(Offset step) => _changed(_host.controller.nudgeSelection(step.dx, step.dy));

  void resize(double step) => _changed(_host.controller.resizeSelection(step));

  List<Widget> handles(Size window) => [
    if (_box case final box? when !_dragging && _onePicture == null) ...selectionHandleLabels(box, window: window, image: _hasEmbed, selected: count),
  ];

  static double _near(double side) => side.clamp(-1e9, 1e9);

  Widget? actionBar(
    CanvasChromeLayout layout, {
    required void Function(int? id, Rect anchor) onLayer,
  }) {
    final box = _box;
    if (box == null || _dragging) return null;
    final picture = _onePicture;
    if (picture != null) return null;
    final near = Rect.fromLTRB(_near(box.left), _near(box.top), _near(box.right), _near(box.bottom));
    final around = EmbedCorner.values.fold(near,
        (around, corner) => around.expandToInclude(EmbedCornerMark.areaOf(corner, near)));
    final bar = layout.selectionBar(around, image: _hasEmbed, oneImage: false, floats: false);
    final actions = SelectionActionBar(
      compact: layout.compact,
      count: count,
      twoRows: bar.twoRows,
      onClone: _clone,
      onCut: cut,
      onCopy: copy,
      onDelete: delete,
      hasEmbed: _hasEmbed,
      onLayer: (anchor) {
        final button = layout.compact ? _host.rectInStack(anchor) : null;
        onLayer(null, button ?? SelectionActionBar.layerButton(floats: false).shift(bar.at));
      },
    );
    return Positioned(
      left: bar.at.dx,
      top: bar.at.dy,
      width: layout.compact ? layout.actionWidth(false) : null,
      child: !layout.compact ? actions : FittedBox(child: SizedBox(
        width: layout.actionWidth(false) / layout.actionScale,
        height: 56,
        child: actions,
      )),
    );
  }
}

class _Chrome extends CustomPainter {
  const _Chrome(this.pictures, this.box, this.selection);

  final FlutterPresenter? pictures;
  final Rect? box;
  final SelectionOut selection;

  @override
  void paint(Canvas canvas, Size size) {
    canvas.clipRect(Offset.zero & size);
    if (selection.outline.length >= 4) pictures?.paintSelectionOutline(canvas, selection.outline);
    if (box case final box?) pictures?.paintSelectionBox(canvas, box, selection.angle, turns: !selection.hasEmbed);
  }

  @override
  bool shouldRepaint(_Chrome old) =>
      pictures != old.pictures || box != old.box || selection.angle != old.selection.angle ||
      selection.hasEmbed != old.selection.hasEmbed || selection.outline != old.selection.outline;
}
