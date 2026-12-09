import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import '../theme/zoom_label.dart';

enum CommandKind { canvas, folder, bookmark, command }

/// One thing the command bar can find and run.
class CommandItem {
  const CommandItem({
    required this.kind,
    required this.label,
    required this.run,
    this.keywords = const [],
    this.detail,
    this.recencyIndex,
  });

  final CommandKind kind;
  final String label;
  final List<String> keywords;
  final String? detail;
  final VoidCallback run;

  /// 0 is the newest opened; null for never.
  final int? recencyIndex;
}

/// How well [item] matches [query]: lower is better, null for no match. Prefix beats word prefix
/// beats substring beats keyword.
int? matchScore(CommandItem item, String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return item.kind == CommandKind.command ? 3 : null;
  final label = item.label.toLowerCase();
  if (label.startsWith(q)) return 0;
  if (label.split(RegExp(r'[\s\-_·]+')).any((w) => w.startsWith(q))) return 1;
  if (label.contains(q)) return 2;
  if (item.keywords.any((k) => k.toLowerCase().startsWith(q))) return 3;
  return null;
}

/// Matching items grouped by kind (canvases, folders, bookmarks, commands), best first in each.
List<CommandItem> rankCommands(String query, Iterable<CommandItem> items) {
  final scored = <(CommandItem, int)>[
    for (final item in items)
      if (matchScore(item, query) case final score?) (item, score),
  ];
  scored.sort((a, b) {
    final kind = a.$1.kind.index.compareTo(b.$1.kind.index);
    if (kind != 0) return kind;
    final score = a.$2.compareTo(b.$2);
    if (score != 0) return score;
    final recent = (a.$1.recencyIndex ?? 1 << 20).compareTo(b.$1.recencyIndex ?? 1 << 20);
    if (recent != 0) return recent;
    return a.$1.label.toLowerCase().compareTo(b.$1.label.toLowerCase());
  });
  return [for (final (item, _) in scored) item];
}

/// Opens the command bar. [search] adds canvases and folders for a query; [items] are always there.
Future<void> showCommandBar({
  required BuildContext context,
  required List<CommandItem> items,
  Future<List<CommandItem>> Function(String query)? search,
}) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: 'Close command bar',
    barrierColor: Colors.black.withValues(alpha: 0.12),
    transitionDuration: MediaQuery.disableAnimationsOf(context)
        ? const Duration(milliseconds: 120)
        : const Duration(milliseconds: 180),
    pageBuilder: (dialogContext, _, _) => _CommandBar(items: items, search: search),
    transitionBuilder: (dialogContext, animation, _, child) => FadeTransition(
      opacity: animation,
      child: ScaleTransition(
        scale: Tween(begin: 0.97, end: 1.0).animate(CurvedAnimation(parent: animation, curve: Curves.easeOutCubic)),
        alignment: Alignment.topCenter,
        child: child,
      ),
    ),
  );
}

class _CommandBar extends StatefulWidget {
  const _CommandBar({required this.items, this.search});

  final List<CommandItem> items;
  final Future<List<CommandItem>> Function(String query)? search;

  @override
  State<_CommandBar> createState() => _CommandBarState();
}

class _CommandBarState extends State<_CommandBar> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  List<CommandItem> _found = const [];
  List<CommandItem> _results = const [];
  int _selected = 0;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _results = rankCommands('', widget.items);
  }

  @override
  void dispose() {
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _onQuery(String query) async {
    final gen = ++_generation;
    setState(() {
      _results = rankCommands(query, [..._found, ...widget.items]);
      _selected = 0;
    });
    final search = widget.search;
    if (search == null || query.trim().isEmpty) return;
    final found = await search(query);
    if (!mounted || gen != _generation) return;
    setState(() {
      _found = found;
      _results = rankCommands(query, [...found, ...widget.items]);
      _selected = _selected.clamp(0, _results.isEmpty ? 0 : _results.length - 1);
    });
  }

  void _run(CommandItem item) {
    Navigator.of(context).pop();
    item.run();
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      setState(() => _selected = _results.isEmpty ? 0 : (_selected + 1) % _results.length);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      setState(() => _selected = _results.isEmpty ? 0 : (_selected - 1 + _results.length) % _results.length);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter && _results.isNotEmpty) {
      _run(_results[_selected]);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.escape) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  static String _group(CommandKind kind) => switch (kind) {
    CommandKind.canvas => 'Canvases',
    CommandKind.folder => 'Folders',
    CommandKind.bookmark => 'Bookmarks',
    CommandKind.command => 'Commands',
  };

  static IconData _icon(CommandKind kind) => switch (kind) {
    CommandKind.canvas => Icons.description_outlined,
    CommandKind.folder => Icons.folder_outlined,
    CommandKind.bookmark => Icons.bookmark_outline,
    CommandKind.command => Icons.keyboard_command_key,
  };

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final width = MediaQuery.sizeOf(context).width;
    final rows = <Widget>[];
    CommandKind? lastKind;
    for (var i = 0; i < _results.length; i++) {
      final item = _results[i];
      if (item.kind != lastKind) {
        lastKind = item.kind;
        rows.add(Padding(
          padding: const EdgeInsets.fromLTRB(16, 10, 16, 4),
          child: Text(
            _group(item.kind).toUpperCase(),
            style: TextStyle(fontSize: 11, fontWeight: FontWeight.w600, letterSpacing: 0.8, color: t.graphite),
          ),
        ));
      }
      final selected = i == _selected;
      rows.add(Semantics(
        button: true,
        selected: selected,
        label: '${_group(item.kind)}: ${item.label}',
        excludeSemantics: true,
        child: InkWell(
          key: ValueKey('command-result-$i'),
          onTap: () => _run(item),
          onHover: (inside) {
            if (inside) setState(() => _selected = i);
          },
          child: Container(
            constraints: const BoxConstraints(minHeight: 48),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            color: selected ? t.desk : null,
            child: Row(children: [
              Icon(_icon(item.kind), size: 18, color: selected ? t.ink : t.graphite),
              const SizedBox(width: 12),
              Expanded(
                child: Text(item.label, maxLines: 1, overflow: TextOverflow.ellipsis,
                  style: TextStyle(fontSize: 14, fontWeight: selected ? FontWeight.w600 : FontWeight.w500, color: t.ink)),
              ),
              if (item.detail case final detail?)
                Flexible(
                  child: item.kind == CommandKind.bookmark
                      ? ZoomLabel(detail, style: TextStyle(fontSize: 12, color: t.graphite))
                      : Text(detail, maxLines: 1, overflow: TextOverflow.ellipsis,
                          style: TextStyle(fontSize: 12, color: t.graphite)),
                ),
            ]),
          ),
        ),
      ));
    }
    return Align(
      alignment: Alignment.topCenter,
      child: Padding(
        padding: EdgeInsets.only(top: width < 720 ? 16 : 80, left: 16, right: 16),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600, maxHeight: 520),
          child: Material(
            key: const ValueKey('command-bar'),
            color: t.surface,
            elevation: 12,
            shadowColor: Colors.black.withValues(alpha: 0.4),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16), side: BorderSide(color: t.line)),
            clipBehavior: Clip.antiAlias,
            child: Focus(
              onKeyEvent: _onKey,
              child: Column(mainAxisSize: MainAxisSize.min, children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 10),
                  child: TextField(
                    controller: _controller,
                    focusNode: _focus,
                    autofocus: true,
                    onChanged: (q) => unawaited(_onQuery(q)),
                    decoration: InputDecoration(
                      hintText: 'Search canvases, bookmarks, or type a command',
                      prefixIcon: Icon(Icons.search, color: t.graphite),
                    ),
                  ),
                ),
                Divider(height: 1, color: t.line),
                Flexible(
                  child: rows.isEmpty
                      ? Padding(
                          padding: const EdgeInsets.all(20),
                          child: Text('No matches', style: TextStyle(color: t.graphite)),
                        )
                      : ListView(shrinkWrap: true, padding: const EdgeInsets.only(bottom: 8), children: rows),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
