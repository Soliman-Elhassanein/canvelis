import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'embed_bar.dart' show pinnedEmbedGroup;

class PdfRowMenu extends StatefulWidget {
  const PdfRowMenu({super.key, this.beside, required this.button, required this.choices});

  final Rect Function(RenderBox overlay)? beside;
  final Widget Function(VoidCallback toggle, {required bool open}) button;
  final List<Widget> Function(VoidCallback close) choices;

  @override
  State<PdfRowMenu> createState() => _PdfRowMenuState();
}

class _PdfRowMenuState extends State<PdfRowMenu> {
  final _menu = MenuController();
  final _focus = FocusNode(debugLabel: 'PDF row menu', skipTraversal: true);
  FocusNode? _focusBefore;
  Rect? _beside;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _toggle() {
    if (_menu.isOpen) return _menu.close();
    _beside = widget.beside?.call(Overlay.of(context).context.findRenderObject()! as RenderBox);
    _focusBefore = FocusManager.instance.primaryFocus;
    _focus.requestFocus();
    _menu.open();
  }

  void _closed() => scheduleMicrotask(() {
    if (mounted && _focus.hasFocus && _focusBefore?.context != null) _focusBefore!.requestFocus();
  });

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (!_menu.isOpen || event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
    _menu.close();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focus,
    onKeyEvent: _key,
    child: RawMenuAnchor(
      controller: _menu,
      onClose: _closed,
      builder: (context, menu, _) => widget.button(_toggle, open: menu.isOpen),
      overlayBuilder: (context, info) {
        final t = BrandTokens.of(context);
        return CustomSingleChildLayout(
          delegate: _RowPlace(info.anchorRect, _beside),
          child: TapRegion(
            groupId: info.tapRegionGroupId,
            onTapOutside: (_) => _menu.close(),
            child: TapRegion(
              groupId: pinnedEmbedGroup,
              child: Material(
                key: const ValueKey('pdf-row-menu'),
                color: t.surface,
                surfaceTintColor: Colors.transparent,
                elevation: 6,
                shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12), side: BorderSide(color: t.line)),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, children: widget.choices(_menu.close)),
                ),
              ),
            ),
          ),
        );
      },
    ),
  );
}

class _RowPlace extends SingleChildLayoutDelegate {
  const _RowPlace(this.anchor, this.beside);

  final Rect anchor;
  final Rect? beside;

  static const _edge = 8.0;
  static const _gap = 4.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.all(_edge));

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    double fit(double at, double side, double room) => at.clamp(_edge, math.max(_edge, room - side - _edge));
    double above(Rect rect) => rect.top - _gap - childSize.height;
    double below(Rect rect) => rect.bottom + _gap;
    final text = beside;
    final tops = switch (text) {
      null => [below(anchor), above(anchor)],
      _ when anchor.center.dy < text.center.dy => [above(anchor), below(text)],
      _ => [below(anchor), above(text)],
    };
    final top = tops.firstWhere((top) => top >= _edge && top + childSize.height + _edge <= size.height, orElse: () => tops.first);
    return Offset(
      fit(text == null ? anchor.right - childSize.width : anchor.left, childSize.width, size.width),
      fit(top, childSize.height, size.height),
    );
  }

  @override
  bool shouldRelayout(_RowPlace old) => old.anchor != anchor || old.beside != beside;
}
