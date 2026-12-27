import 'package:flutter/material.dart';

import '../keyboard_shortcuts.dart';
import '../settings.dart';
import '../theme/brand.dart';

enum InspectorSection { paper, pages, view, cover, bookmarks, embeds, help }

class Inspector extends StatefulWidget {
  const Inspector({
    super.key,
    this.panelKey,
    required this.section,
    required this.isPages,
    required this.wide,
    required this.onSection,
    required this.onAddBookmark,
    required this.onClose,
    required this.builder,
  });

  final Key? panelKey;
  final InspectorSection section;
  final bool isPages;
  final bool wide;
  final ValueChanged<InspectorSection> onSection;
  final VoidCallback onAddBookmark;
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
    InspectorSection.help => 'Help',
  };

  @override
  State<Inspector> createState() => _InspectorState();
}

class _InspectorState extends State<Inspector> {
  double _fraction = Inspector._openFraction;
  bool _dragging = false;

  List<InspectorSection> get _sections => [
    InspectorSection.paper,
    InspectorSection.view,
    if (widget.isPages) InspectorSection.pages,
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
    final fitBookmarks = bookmarks && !_dragging && _fraction == Inspector._openFraction;
    final standalone = bookmarks || widget.section == InspectorSection.embeds || widget.section == InspectorSection.help;
    final section = standalone || _sections.contains(widget.section) ? widget.section : InspectorSection.paper;
    final title = Inspector.label(section);
    final header = Padding(
      padding: bookmarks ? const EdgeInsets.only(left: 14, right: 4) : const EdgeInsets.fromLTRB(20, 8, 8, 4),
      child: Row(children: [
        Expanded(
          child: Text(title, style: TextStyle(fontSize: 17, fontWeight: FontWeight.w700, color: t.ink)),
        ),
        if (bookmarks)
          IconButton(
            autofocus: true,
            tooltip: 'Bookmark this view',
            icon: const Icon(Icons.add),
            onPressed: widget.onAddBookmark,
          ),
        IconButton(
          tooltip: section == InspectorSection.embeds ? 'Close embeds' : 'Close',
          icon: Icon(Icons.close, color: t.ink, semanticLabel: standalone ? 'Close ${title.toLowerCase()}' : 'Close canvas settings'),
          onPressed: widget.onClose,
        ),
      ]),
    );
    final tabs = Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Row(spacing: 6, children: [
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
                    margin: const EdgeInsets.symmetric(vertical: 4),
                    constraints: const BoxConstraints(minHeight: 34),
                    alignment: Alignment.center,
                    decoration: BoxDecoration(
                      color: s == section ? t.selected : t.hover,
                      borderRadius: BorderRadius.circular(9),
                      border: s == section ? Border.all(color: t.accent, width: 1.5) : null,
                    ),
                    child: Text(
                      Inspector.label(s),
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: s == section ? FontWeight.w600 : FontWeight.w500,
                        color: s == section ? t.actionFill : t.ink,
                      ),
                    ),
                  ),
                ),
              ),
            ),
      ]),
    );
    final scroll = SingleChildScrollView(
      key: ValueKey('inspector-scroll-${section.name}'),
      padding: bookmarks ? EdgeInsets.zero : const EdgeInsets.only(bottom: 10),
      child: KeyedSubtree(key: ValueKey('inspector-body-${section.name}'), child: widget.builder(section)),
    );
    final body = Flexible(
      fit: widget.wide || fitBookmarks ? FlexFit.loose : FlexFit.tight,
      child: bookmarks ? scroll : ShaderMask(
        shaderCallback: (rect) => LinearGradient(
          begin: Alignment.topCenter,
          end: Alignment.bottomCenter,
          colors: const [Colors.white, Colors.white, Colors.transparent],
          stops: [0, 1 - 24 / rect.height.clamp(48, double.infinity), 1],
        ).createShader(rect),
        blendMode: BlendMode.dstIn,
        child: scroll,
      ),
    );
    final panel = Material(
      key: const ValueKey('inspector'),
      color: t.surface,
      surfaceTintColor: Colors.transparent,
      elevation: 4,
      shadowColor: t.shadow.withValues(alpha: 0.22),
      shape: widget.wide
          ? RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: t.line))
          : RoundedRectangleBorder(
              borderRadius: const BorderRadius.vertical(top: Radius.circular(20)),
              side: BorderSide(color: t.line),
            ),
      clipBehavior: Clip.antiAlias,
      child: SafeArea(
        key: widget.panelKey,
        top: false,
        left: false,
        child: Column(mainAxisSize: MainAxisSize.min, children: [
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
          body,
        ]),
      ),
    );
    if (widget.wide) {
      return SizedBox(width: bookmarks ? 308 : Inspector.width, child: Padding(
        padding: const EdgeInsetsDirectional.only(end: 12, bottom: 12),
        child: Align(alignment: AlignmentDirectional.topEnd, child: panel),
      ));
    }
    return LayoutBuilder(
      builder: (context, constraints) => Align(
        alignment: Alignment.bottomCenter,
        child: AnimatedContainer(
          duration: _dragging ? Duration.zero : const Duration(milliseconds: 180),
          curve: Curves.easeOutCubic,
          constraints: BoxConstraints(
            minHeight: fitBookmarks ? 0 : constraints.maxHeight * _fraction,
            maxHeight: constraints.maxHeight * _fraction,
          ),
          child: panel,
        ),
      ),
    );
  }
}

class CanvasHelp extends StatelessWidget {
  const CanvasHelp({super.key, required this.settings});

  final DeviceSettings settings;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final apple = [TargetPlatform.macOS, TargetPlatform.iOS].contains(Theme.of(context).platform);
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 18),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        const Text('Tap the selected tool to see its options. Drag the dotted grip to move the palette.'),
        for (final (group, shortcuts) in AppShortcuts.groupsFor(settings.shortcutOverrides))
          if (group != 'Desk') ...[
            const SizedBox(height: 16),
            Text(group, style: TextStyle(color: t.ink, fontWeight: FontWeight.w600)),
            Divider(color: t.line),
            for (final shortcut in shortcuts)
              if (shortcut.keys.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 6),
                  child: Row(children: [
                    Expanded(child: Text(shortcut.label)),
                    const SizedBox(width: 12),
                    Flexible(child: Text(AppShortcuts.display(shortcut, apple: apple).map((keys) => keys.join(' + ')).join(' / '),
                        textAlign: TextAlign.end, style: TextStyle(color: t.graphite))),
                  ]),
                ),
          ],
      ]),
    );
  }
}
