import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import 'pdf_finder.dart';

class PdfSearchBar extends StatelessWidget {
  const PdfSearchBar({super.key, required this.finder, required this.focus, required this.onClose});

  final PdfFinder finder;
  final FocusNode focus;
  final VoidCallback onClose;

  String get _count {
    if (finder.empty) return '';
    if (finder.current case final at?) return '${at + 1} of ${finder.matches.length}';
    return finder.searching ? 'Searching' : 'No matches';
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return ListenableBuilder(
      listenable: finder,
      builder: (context, _) {
        final found = finder.matches.isNotEmpty;
        return TextFieldTapRegion(child: Material(
          color: t.surface,
          elevation: 4,
          shape: StadiumBorder(side: BorderSide(color: t.line)),
          child: LayoutBuilder(builder: (_, constraints) => Row(children: [
            const SizedBox(width: 14),
            Icon(Icons.search, size: 20, color: t.ink),
            const SizedBox(width: 8),
            Expanded(
              child: DefaultTextEditingShortcuts(
                child: CallbackShortcuts(
                  bindings: {
                    const SingleActivator(LogicalKeyboardKey.enter): () => finder.step(1),
                    const SingleActivator(LogicalKeyboardKey.escape): onClose,
                    const SingleActivator(LogicalKeyboardKey.enter, shift: true): () => finder.step(-1),
                  },
                  child: TextField(
                    key: const ValueKey('pdf-search-field'),
                    focusNode: focus,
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
                      focus.requestFocus();
                    },
                  ),
                ),
              ),
            ),
            ConstrainedBox(
              constraints: BoxConstraints(maxWidth: (constraints.maxWidth - 220).clamp(0.0, 108.0)),
              child: Semantics(
                liveRegion: true,
                child: FittedBox(fit: BoxFit.scaleDown, child: Text(_count, style: TextStyle(fontSize: 13, color: t.graphite))),
              ),
            ),
            const SizedBox(width: 2),
            PdfHeaderButton(Icons.keyboard_arrow_up, 'Previous match', found ? () => finder.step(-1) : null, width: 44),
            PdfHeaderButton(Icons.keyboard_arrow_down, 'Next match', found ? () => finder.step(1) : null, width: 44),
            PdfHeaderButton(Icons.close, 'Close search', onClose, width: 44),
          ])),
        ));
      },
    );
  }
}

class PdfHeaderButton extends StatelessWidget {
  PdfHeaderButton(IconData icon, this.label, this.onPressed, {super.key, this.width = 48, this.selected = false})
      : picture = Icon(icon), lit = false;

  const PdfHeaderButton.picture(this.picture, this.label, this.onPressed,
      {super.key, this.width = 48, this.selected = false, this.lit = false});

  final Widget picture;
  final String label;
  final VoidCallback? onPressed;
  final double width;
  final bool selected;
  final bool lit;

  @override
  Widget build(BuildContext context) => IconButton(
    icon: picture,
    tooltip: label,
    isSelected: selected,
    color: lit ? Colors.white : BrandTokens.of(context).ink,
    style: lit
        ? IconButton.styleFrom(
            backgroundColor: selectionColor,
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(embedRadius)),
          )
        : null,
    padding: EdgeInsets.zero,
    constraints: BoxConstraints.tightFor(width: width, height: 48),
    onPressed: onPressed,
  );
}
