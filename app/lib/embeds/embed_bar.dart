import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';

import '../canvas/render/pinned_card.dart' show pageZoomOf;

const pinnedEmbedGroup = #pinnedEmbed;

class EmbedMenus extends ChangeNotifier {
  final controls = EmbedControls();

  @override
  void dispose() {
    controls.dispose();
    super.dispose();
  }

  void close() => notifyListeners();
}

class EmbedControls extends ChangeNotifier {
  final _boxes = <RenderBox>{};

  bool overlaps(RenderBox label) {
    if (_boxes.isEmpty) return false;
    Rect bounds(RenderBox box) => MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size);
    final rect = bounds(label);
    return _boxes.any((box) => box.hasSize && rect.overlaps(bounds(box)));
  }

  void _update(RenderBox box, bool visible) {
    if (visible) {
      _boxes.add(box);
    } else {
      _boxes.remove(box);
    }
    notifyListeners();
  }
}

class EmbedControl extends SingleChildRenderObjectWidget {
  const EmbedControl({required super.child, super.key});

  @override
  RenderEmbedControl createRenderObject(BuildContext context) => RenderEmbedControl(EmbedMenuScope.of(context)?.controls);

  @override
  void updateRenderObject(BuildContext context, RenderEmbedControl renderObject) =>
      renderObject.update(EmbedMenuScope.of(context)?.controls);
}

class RenderEmbedControl extends RenderProxyBox {
  RenderEmbedControl(this._controls);

  EmbedControls? _controls;

  void update(EmbedControls? controls) {
    if (attached && _controls != controls) _controls?._update(this, false);
    _controls = controls;
    if (attached) _controls?._update(this, true);
  }

  @override
  void attach(PipelineOwner owner) {
    super.attach(owner);
    _controls?._update(this, true);
  }

  @override
  void detach() {
    _controls?._update(this, false);
    super.detach();
  }
}

class EmbedMenuScope extends InheritedWidget {
  const EmbedMenuScope({super.key, required this.menus, required super.child});

  final EmbedMenus menus;

  static EmbedMenus? of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<EmbedMenuScope>()?.menus;

  @override
  bool updateShouldNotify(EmbedMenuScope old) => menus != old.menus;
}

mixin EmbedMenu<T extends StatefulWidget> on State<T> {
  final menu = MenuController();
  Listenable? _menus;

  void _closeMenu() {
    if (menu.isOpen) menu.close();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final next = EmbedMenuScope.of(context);
    if (next == _menus) return;
    _menus?.removeListener(_closeMenu);
    _menus = next;
    _menus?.addListener(_closeMenu);
  }

  @override
  void dispose() {
    _menus?.removeListener(_closeMenu);
    super.dispose();
  }
}

class PinnedUse {
  const PinnedUse({required this.on, required this.start, required this.leave, this.grow});

  final bool on;
  final VoidCallback start;
  final VoidCallback leave;
  final VoidCallback? grow;
}

Widget embedMenu(BuildContext context, RawMenuOverlayInfo info, SingleChildLayoutDelegate Function(Rect) place, Widget child) =>
    CustomSingleChildLayout(delegate: place(info.anchorRect), child: child);

Widget scaledWindow(BuildContext context, {
  required Size shown,
  required double width,
  required double pixelRatio,
  required bool pdf,
  required Widget child,
}) {
  final zoom = pageZoomOf(shown.width, width);
  final height = shown.height / zoom;
  return FittedBox(
    fit: BoxFit.fill,
    child: SizedBox(
      width: width,
      height: zoom == 1 ? height : (height * 100).roundToDouble() / 100,
      child: pdf
          ? MediaQuery(data: MediaQuery.of(context).copyWith(devicePixelRatio: pixelRatio * zoom), child: child)
          : child,
    ),
  );
}
