import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';

class ActionStrip extends StatefulWidget {
  const ActionStrip({super.key, required this.children});

  final List<Widget> children;

  @override
  State<ActionStrip> createState() => _ActionStripState();
}

class _ActionStripState extends State<ActionStrip> {
  final _scroll = ScrollController();

  @override
  void dispose() {
    _scroll.dispose();
    super.dispose();
  }

  void _move(int direction) {
    final p = _scroll.position;
    final target = (p.pixels + direction * p.viewportDimension).clamp(0.0, p.maxScrollExtent);
    if (MediaQuery.disableAnimationsOf(context)) {
      p.jumpTo(target);
    } else {
      p.animateTo(target, duration: const Duration(milliseconds: 160), curve: Curves.easeOutCubic);
    }
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, limits) {
      final row = Row(mainAxisSize: MainAxisSize.min, children: widget.children);
      if (widget.children.length * 48 <= limits.maxWidth) return row;
      final behavior = ScrollConfiguration.of(context);
      return Row(
        children: [
          IconButton(
            tooltip: 'Previous actions',
            onPressed: () => _move(-1),
            icon: const Icon(Icons.chevron_left),
          ),
          Expanded(
            child: ScrollConfiguration(
              behavior: behavior.copyWith(
                scrollbars: false,
                dragDevices: {...behavior.dragDevices, PointerDeviceKind.mouse},
              ),
              child: SingleChildScrollView(controller: _scroll, scrollDirection: Axis.horizontal, child: row),
            ),
          ),
          IconButton(tooltip: 'Next actions', onPressed: () => _move(1), icon: const Icon(Icons.chevron_right)),
        ],
      );
    },
  );
}
