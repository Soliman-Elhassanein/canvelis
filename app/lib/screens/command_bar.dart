import 'dart:async';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../canvas_folder.dart';
import 'library_results.dart';
import '../theme/brand.dart';
import '../theme/zoom_label.dart';

enum CommandKind { canvas, folder, bookmark, command }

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

  final int? recencyIndex;
}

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

Future<void> showCommandBar({
  required BuildContext context,
  required List<CommandItem> items,
  bool canvasOnly = false,
  Rect? area,
  bool Function()? searchPdf,
  LibraryQuery? search,
  Set<String> excluded = const {},
  ValueChanged<Set<String>>? change,
  ValueChanged<LibraryHit>? open,
}) {
  return showGeneralDialog<void>(
    context: context,
    barrierDismissible: true,
    barrierLabel: canvasOnly ? 'Close canvas search' : 'Close command bar',
    barrierColor: canvasOnly ? Colors.transparent : BrandTokens.of(context).shadow.withValues(alpha: 0.12),
    transitionDuration: Duration.zero,
    pageBuilder: (context, _, _) => _CommandBar(
      area: area, searchPdf: searchPdf,
      canvasOnly: canvasOnly, items: items, search: search, excluded: excluded, change: change, open: open,
    ),
    transitionBuilder: (_, _, _, child) => child,
  );
}

class _CommandBar extends StatefulWidget {
  const _CommandBar({this.area, this.searchPdf, required this.canvasOnly, required this.items, this.search, required this.excluded, this.change, this.open});

  final List<CommandItem> items;
  final Rect? area;
  final bool Function()? searchPdf;
  final bool canvasOnly;
  final LibraryQuery? search;
  final Set<String> excluded;
  final ValueChanged<Set<String>>? change;
  final ValueChanged<LibraryHit>? open;

  @override
  State<_CommandBar> createState() => _CommandBarState();
}

class _CommandBarState extends State<_CommandBar> {
  final _controller = TextEditingController();
  final _focus = FocusNode();
  late Set<String> _excluded = widget.excluded;
  List<CommandItem> _results = const [];
  final _hits = <LibraryHit>[];
  final _scroll = ScrollController();
  int get _count => _hits.length + _results.length;
  int _selected = 0;
  int _generation = 0;

  @override
  void initState() {
    super.initState();
    _results = rankCommands('', widget.items);
  }

  @override
  void dispose() {
    _scroll.dispose();
    _controller.dispose();
    _focus.dispose();
    super.dispose();
  }

  Future<void> _onQuery(String query) async {
    final gen = ++_generation;
    final commands = rankCommands(query, widget.items);
    setState(() {
      _hits.clear();
      _results = commands;
      _selected = 0;
    });
    if (_scroll.hasClients) _scroll.jumpTo(0);
    final search = widget.search;
    if (search == null || query.trim().isEmpty) return;
    bool wanted() => mounted && gen == _generation;
    try {
      await for (final batch in search(query, includedKinds(_excluded), wanted)) {
        if (!wanted()) return;
        setState(() => _hits.addAll(batch));
      }
    } on FileSystemException {
      return;
    }
  }

  void _run(int index) {
    Navigator.of(context).pop();
    if (index < _hits.length) {
      widget.open!(_hits[index]);
    } else {
      _results[index - _hits.length].run();
    }
  }

  void _step(int by) {
    if (_count == 0) return;
    setState(() => _selected = (_selected + by) % _count);
    if (!_scroll.hasClients) return;
    final top = _selected < _hits.length ? _selected * 64.0 : _hits.length * 64.0 + (_selected - _hits.length) * 32.0;
    final position = _scroll.position;
    if (top < position.pixels || top + 64 > position.pixels + position.viewportDimension) {
      _scroll.jumpTo(top.clamp(0.0, position.maxScrollExtent));
    }
  }

  KeyEventResult _onKey(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) return KeyEventResult.ignored;
    if (widget.canvasOnly && event.logicalKey == LogicalKeyboardKey.keyF &&
        (HardwareKeyboard.instance.isControlPressed || HardwareKeyboard.instance.isMetaPressed)) {
      if (widget.searchPdf?.call() == true) {
        Navigator.of(context).pop();
      } else {
        _focus.requestFocus();
        _controller.selection = TextSelection(baseOffset: 0, extentOffset: _controller.text.length);
      }
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowDown) {
      _step(1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.arrowUp) {
      _step(-1);
      return KeyEventResult.handled;
    }
    if (event.logicalKey == LogicalKeyboardKey.enter && _count > 0) {
      _run(_selected);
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
    for (final (index, item) in _results.indexed) {
      final i = _hits.length + index;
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
          onTap: () => _run(i),
          onHover: (inside) {
            if (inside) setState(() => _selected = i);
          },
          child: FocusRing(child: Container(
            constraints: const BoxConstraints(minHeight: 32),
            padding: const EdgeInsets.symmetric(horizontal: 16),
            color: selected ? t.selected : null,
            child: Row(children: [
              Icon(_icon(item.kind), size: 18, color: selected ? t.accent : t.graphite),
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
          )),
        ),
      ));
    }
    final area = widget.area;
    return Align(
      alignment: area == null ? Alignment.topCenter : AlignmentDirectional.topEnd,
      child: Padding(
        padding: area == null
            ? EdgeInsets.only(top: width < 720 ? 16 : 80, left: 16, right: 16)
            : EdgeInsets.fromLTRB(area.left, area.top, width - area.right, MediaQuery.sizeOf(context).height - area.bottom),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 600, maxHeight: 520),
          child: Material(
            key: const ValueKey('command-bar'),
            color: t.surface,
            elevation: 12,
            shadowColor: t.shadow.withValues(alpha: 0.4),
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
                      hintText: widget.canvasOnly ? 'Search this canvas' : 'Search canvases, bookmarks, or type a command',
                      suffixIcon: widget.change == null ? null : SearchFilters(
                        canvasOnly: widget.canvasOnly,
                        excluded: _excluded,
                        change: (next) {
                          _excluded = next;
                          widget.change!(next);
                          unawaited(_onQuery(_controller.text));
                          _focus.requestFocus();
                        },
                      ),
                      prefixIcon: Icon(Icons.search, color: t.graphite),
                    ),
                  ),
                ),
                Divider(height: 1, color: t.divider),
                Flexible(
                  child: _count == 0
                      ? Padding(
                          padding: const EdgeInsets.all(20),
                          child: Text('No matches', style: TextStyle(color: t.graphite)),
                        )
                      : ListView.builder(
                          controller: _scroll,
                          shrinkWrap: true,
                          padding: const EdgeInsets.only(bottom: 8),
                          itemCount: _hits.length + rows.length,
                          itemBuilder: (context, i) {
                            if (i >= _hits.length) return rows[i - _hits.length];
                            return LibraryRow(
                              canvasOnly: widget.canvasOnly,
                              key: ValueKey('command-result-$i'), hit: _hits[i], selected: i == _selected,
                              open: () => _run(i), hover: (inside) {
                                if (inside) setState(() => _selected = i);
                              },
                            );
                          },
                        ),
                ),
              ]),
            ),
          ),
        ),
      ),
    );
  }
}
