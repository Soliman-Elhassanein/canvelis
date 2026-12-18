import 'package:flutter/material.dart';

import '../theme/brand.dart';

enum InspectorSection { paper, pages, view, cover, bookmarks, embeds }

/// Canvas settings in one panel with no dark overlay, so changes show on the canvas as you pick:
/// a side panel on wide windows, a bottom sheet on narrow ones that drags between 60% and full
/// height and closes when dragged down.
class Inspector extends StatefulWidget {
  const Inspector({
    super.key,
    required this.section,
    required this.isPages,
    required this.wide,
    required this.onSection,
    required this.onClose,
    required this.builder,
  });

  final InspectorSection section;
  final bool isPages;
  final bool wide;
  final ValueChanged<InspectorSection> onSection;
  final VoidCallback onClose;
  final Widget Function(InspectorSection section) builder;

  static const width = 384.0;
  static const _openFraction = 0.6;
  static const _closeBelow = 0.4;

  static String label(InspectorSection s) => switch (s) {
    InspectorSection.paper => 'Paper',
    InspectorSection.pages => 'Pages',
    InspectorSection.view => 'View',
    InspectorSection.cover => 'Cover',
    InspectorSection.bookmarks => 'Bookmarks',
    InspectorSection.embeds => 'Embeds',
  };

  @override
  State<Inspector> createState() => _InspectorState();
}

class _InspectorState extends State<Inspector> {
  double _fraction = Inspector._openFraction;
  bool _dragging = false;

  List<InspectorSection> get _sections => [
    InspectorSection.paper,
    if (widget.isPages) InspectorSection.pages,
    InspectorSection.view,
    if (widget.isPages) InspectorSection.cover,
  ];

  void _drag(DragUpdateDetails d, double height) =>
      setState(() => _fraction = (_fraction - d.delta.dy / height).clamp(0.2, 1.0));

  void _dragEnd(DragEndDetails d) {
    if (_fraction < Inspector._closeBelow || d.velocity.pixelsPerSecond.dy > 900) {
      widget.onClose();
      return;
    }
    setState(() {
      _dragging = false;
      _fraction = _fraction > 0.8 || d.velocity.pixelsPerSecond.dy < -900 ? 1.0 : Inspector._openFraction;
    });
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final bookmarks = widget.section == InspectorSection.bookmarks;
    final standalone = bookmarks || widget.section == InspectorSection.embeds;
    final section = standalone || _sections.contains(widget.section) ? widget.section : InspectorSection.paper;
    final title = standalone ? Inspector.label(section) : 'Canvas';
    final header = Padding(
      padding: const EdgeInsets.fromLTRB(20, 8, 8, 4),
      child: Row(children: [
        Expanded(
          child: Text(title, style: Theme.of(context).textTheme.headlineSmall?.copyWith(color: t.ink)),
        ),
        IconButton(
          tooltip: section == InspectorSection.embeds ? 'Close embeds' : 'Close',
          style: IconButton.styleFrom(visualDensity: VisualDensity.standard, minimumSize: const Size(48, 48)),
          icon: Icon(Icons.close, color: t.ink, semanticLabel: standalone ? 'Close ${title.toLowerCase()}' : 'Close canvas settings'),
          onPressed: widget.onClose,
        ),
      ]),
    );
    final tabs = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Container(
        padding: const EdgeInsets.all(3),
        decoration: BoxDecoration(color: t.desk, borderRadius: BorderRadius.circular(12)),
        child: Row(children: [
          for (final s in _sections)
            Expanded(
              child: Semantics(
                button: true,
                selected: s == section,
                label: Inspector.label(s),
                excludeSemantics: true,
                child: InkWell(
                  key: ValueKey('inspector-section-${s.name}'),
                  borderRadius: BorderRadius.circular(9),
                  onTap: () => widget.onSection(s),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 160),
                    constraints: const BoxConstraints(minHeight: 44),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: s == section ? t.surface : null,
                      borderRadius: BorderRadius.circular(9),
                      boxShadow: s == section
                          ? [BoxShadow(color: Colors.black.withValues(alpha: 0.1), blurRadius: 3, offset: const Offset(0, 1))]
                          : null,
                    ),
                    child: Text(
                      Inspector.label(s),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: s == section ? FontWeight.w600 : FontWeight.w500,
                        color: s == section ? t.ink : t.graphite,
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
    final body = Expanded(
      child: ShaderMask(
        shaderCallback: (rect) => LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: const [Colors.white, Colors.white, Colors.transparent],
          stops: [0, 1 - 24 / rect.height.clamp(48, double.infinity), 1],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: SingleChildScrollView(
          key: ValueKey('inspector-scroll-${section.name}'),
          padding: const EdgeInsets.only(bottom: 24),
          child: KeyedSubtree(key: ValueKey('inspector-body-${section.name}'), child: widget.builder(section)),
        ),
      ),
    );
    final panel = Material(
      key: const ValueKey('inspector'),
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 8,
      shadowColor: Colors.black.withValues(alpha: 0.4),
      shape: widget.wide
          ? Border(left: BorderSide(color: t.line))
          : RoundedRectangleBorder(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
              side: BorderSide(color: t.line),
            ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        top: widget.wide,
        left: false,
        child: Column(children: [
          if (!widget.wide)
            LayoutBuilder(
              builder: (context, _) => GestureDetector(
                key: const ValueKey('inspector-handle'),
                behavior: HitTestBehavior.opaque,
                onVerticalDragStart: (_) => setState(() => _dragging = true),
                onVerticalDragUpdate: (d) => _drag(d, MediaQuery.sizeOf(context).height),
                onVerticalDragEnd: _dragEnd,
                child: Semantics(
                  label: 'Drag to resize canvas settings',
                  child: SizedBox(
                    height: 24,
                    child: Center(
                      child: Container(
                        width: 36,
                        height: 4,
                        decoration: BoxDecoration(color: t.line, borderRadius: BorderRadius.circular(2)),
                      ),
                    ),
                  ),
                ),
              ),
            ),
          header,
          if (!standalone) tabs,
          Divider(height: 1, color: t.line),
          body,
        ]),
      ),
    );
    if (widget.wide) return SizedBox(width: Inspector.width, child: panel);
    return LayoutBuilder(
      builder: (context, constraints) => Align(
        alignment: Alignment.bottomCenter,
        child: AnimatedContainer(
          duration: _dragging ? Duration.zero : const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          height: constraints.maxHeight * _fraction,
          child: panel,
        ),
      ),
    );
  }
}
