import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../kit/surfaces.dart';
import 'embed_bar.dart' show EmbedMenu, embedMenu, pinnedEmbedGroup;

class PdfRowMenu extends StatefulWidget {
  const PdfRowMenu({super.key, this.beside, this.owner, this.compact = true, required this.button, required this.choices});

  final Object? owner;
  final bool compact;
  final Rect Function(RenderBox overlay)? beside;
  final Widget Function(VoidCallback toggle, {required bool open}) button;
  final List<Widget> Function(VoidCallback close) choices;

  @override
  State<PdfRowMenu> createState() => _PdfRowMenuState();
}

class _PdfRowMenuState extends State<PdfRowMenu> with EmbedMenu {
  final _focus = FocusNode(debugLabel: 'PDF row menu', skipTraversal: true);
  FocusNode? _focusBefore;
  Rect? _beside;

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  void _toggle() {
    if (menu.isOpen) return menu.close();
    _beside = widget.beside?.call(Overlay.of(context).context.findRenderObject()! as RenderBox);
    _focusBefore = FocusManager.instance.primaryFocus;
    _focus.requestFocus();
    menu.open();
  }

  void _closed() => scheduleMicrotask(() {
    if (mounted && _focus.hasFocus && _focusBefore?.context != null) _focusBefore!.requestFocus();
  });

  KeyEventResult _key(FocusNode node, KeyEvent event) {
    if (!menu.isOpen || event is! KeyDownEvent || event.logicalKey != LogicalKeyboardKey.escape) return KeyEventResult.ignored;
    menu.close();
    return KeyEventResult.handled;
  }

  @override
  Widget build(BuildContext context) => Focus(
    focusNode: _focus,
    onKeyEvent: _key,
    child: RawMenuAnchor(
      controller: menu,
      onClose: _closed,
      builder: (context, menu, _) => widget.button(_toggle, open: menu.isOpen),
      overlayBuilder: (context, info) {
        final beside = widget.beside?.call(Overlay.of(context).context.findRenderObject()! as RenderBox) ?? _beside;
        return embedMenu(
          context, info, (anchor) => _RowPlace(anchor, beside),
          TapRegion(
            groupId: info.tapRegionGroupId,
            onTapOutside: (_) => menu.close(),
            child: TapRegion(
              groupId: pinnedEmbedGroup,
              child: MetaData(metaData: widget.owner, child: PopoverCard(
                key: const ValueKey('pdf-row-menu'),
                child: Padding(
                  padding: const EdgeInsets.all(4),
                  child: Wrap(crossAxisAlignment: WrapCrossAlignment.center, spacing: 4, runSpacing: 4, children: [
                    for (final choice in widget.choices(menu.close))
                      if (widget.compact)
                        ConstrainedBox(constraints: const BoxConstraints(maxWidth: 32, maxHeight: 32), child: choice)
                      else
                        choice,
                  ]),
                ),
              )),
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
