import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'pdf_finder.dart';

class PdfSearchBar extends StatefulWidget {
  const PdfSearchBar({super.key, required this.finder, required this.narrow, required this.onClose});

  final PdfFinder finder;
  final bool narrow;
  final VoidCallback onClose;

  @override
  State<PdfSearchBar> createState() => _PdfSearchBarState();
}

class _PdfSearchBarState extends State<PdfSearchBar> {
  final _focus = FocusNode();

  @override
  void dispose() {
    _focus.dispose();
    super.dispose();
  }

  String get _count {
    final finder = widget.finder;
    if (finder.empty) return '';
    if (finder.current case final at?) return '${at + 1}${widget.narrow ? '/' : ' of '}${finder.matches.length}';
    return finder.searching ? 'Searching' : 'No matches';
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final finder = widget.finder;
    return ListenableBuilder(
      listenable: finder,
      builder: (context, _) {
        final found = finder.matches.isNotEmpty;
        return Row(children: [
          widget.narrow
              ? const SizedBox(width: 12)
              : SizedBox(width: 48, height: 48, child: Icon(Icons.search, color: t.ink)),
          Expanded(
            child: DefaultTextEditingShortcuts(
              child: CallbackShortcuts(
                bindings: {
                  const SingleActivator(LogicalKeyboardKey.escape): widget.onClose,
                  const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => finder.step(-1),
                },
                child: TextField(
                  key: const ValueKey('pdf-search-field'),
                  focusNode: _focus,
                  autofocus: true,
                  textInputAction: TextInputAction.search,
                  style: TextStyle(fontSize: 15, color: t.ink),
                  decoration: InputDecoration(
                    hintText: 'Search',
                    hintStyle: TextStyle(color: t.graphite),
                    isDense: true,
                    filled: false,
                    border: InputBorder.none,
                    enabledBorder: InputBorder.none,
                    focusedBorder: InputBorder.none,
                    contentPadding: EdgeInsets.zero,
                  ),
                  onChanged: finder.type,
                  onSubmitted: (_) {
                    finder.step(1);
                    _focus.requestFocus();
                  },
                ),
              ),
            ),
          ),
          Semantics(
            liveRegion: true,
            child: Text(_count, style: TextStyle(fontSize: 13, color: t.graphite)),
          ),
          PdfHeaderButton(Icons.keyboard_arrow_up, 'Previous match', found ? () => finder.step(-1) : null),
          PdfHeaderButton(Icons.keyboard_arrow_down, 'Next match', found ? () => finder.step(1) : null),
          PdfHeaderButton(Icons.close, 'Close search', widget.onClose),
        ]);
      },
    );
  }
}

class PdfHeaderButton extends StatelessWidget {
  const PdfHeaderButton(this.icon, this.label, this.onPressed, {super.key, this.selected = false});

  final IconData icon;
  final String label;
  final VoidCallback? onPressed;
  final bool selected;

  @override
  Widget build(BuildContext context) => IconButton(
    icon: Icon(icon),
    tooltip: label,
    isSelected: selected,
    color: BrandTokens.of(context).ink,
    visualDensity: VisualDensity.standard,
    padding: EdgeInsets.zero,
    constraints: const BoxConstraints.tightFor(width: 48, height: 48),
    onPressed: onPressed,
  );
}
