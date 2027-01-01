import 'package:flutter/material.dart';

import '../screens/color_picker_panel.dart';
import '../theme/brand.dart' show highlightColor;
import 'markdown_edit.dart';

class FormatToolbar extends StatelessWidget {
  const FormatToolbar({super.key, required this.field, required this.copyText, required this.pasteText, required this.apply,
      required this.picking, required this.ink, required this.moreFor, this.onAsk});

  final EditableTextState field;
  final VoidCallback copyText;
  final VoidCallback pasteText;
  final void Function(InlineFormat, int?) apply;
  final ValueChanged<bool> picking;
  final Color ink;
  final ValueNotifier<TextSelection?> moreFor;
  final VoidCallback? onAsk;

  Future<void> _color(InlineFormat action) async {
    final before = field.widget.controller.value;
    picking(true);
    field.hideToolbar(false);
    try {
      final color = await showDialog<Color>(
        context: field.context,
        builder: (context) => SimpleDialog(
          title: Text(action == InlineFormat.font ? 'Font color' : 'Highlight color'),
          contentPadding: const EdgeInsets.all(16),
          children: [
            SizedBox(width: 280, child: ColorPickerPanel(
              initial: action == InlineFormat.font ? ink : highlightColor,
              onAdd: (value) => Navigator.pop(context, value),
              onCancel: () => Navigator.pop(context),
              onPick: null,
              full: true,
            )),
          ],
        ),
      );
      if (!field.mounted || field.widget.controller.text != before.text) return;
      field.widget.focusNode.requestFocus();
      field.widget.controller.selection = before.selection;
      if (color != null) apply(action, color.toARGB32());
    } finally {
      picking(false);
    }
  }

  List<Widget> _actions() {
    Widget button(String label, IconData icon, VoidCallback press) =>
        IconButton(tooltip: label, onPressed: press, icon: Icon(icon, size: 20));
    return [
      if (onAsk != null) TextButton(onPressed: onAsk, child: const Text('Ask AI')),
      TextButton(onPressed: () {
        copyText();
        field.hideToolbar();
      }, child: const Text('Copy')),
      TextButton(onPressed: pasteText, child: const Text('Paste')),
      for (final (label, icon, action) in [
        ('Bold', Icons.format_bold, InlineFormat.bold),
        ('Italic', Icons.format_italic, InlineFormat.italic),
        ('Strikethrough', Icons.strikethrough_s, InlineFormat.strike),
        ('Underline', Icons.format_underlined, InlineFormat.underline),
        ('Dashed underline', Icons.line_style, InlineFormat.dashed),
        ('Font color', Icons.format_color_text, InlineFormat.font),
        ('Highlight color', Icons.border_color, InlineFormat.highlight),
        ('Clear formatting', Icons.format_clear, InlineFormat.clear),
      ])
        button(label, icon, () {
          if (action == InlineFormat.font || action == InlineFormat.highlight) {
            _color(action);
          } else {
            field.hideToolbar(false);
            apply(action, null);
          }
        }),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final actions = _actions();
    final anchors = field.contextMenuAnchors;
    final top = field.renderEditable.localToGlobal(Offset.zero).dy;
    final above = anchors.primaryAnchor;
    final nearBar = above.dy < top + kToolbarHeight;
    final below = anchors.secondaryAnchor ?? above;
    final roomBelow = MediaQuery.sizeOf(context).height - MediaQuery.viewInsetsOf(context).bottom - below.dy;
    final preferred = roomBelow >= kToolbarHeight + kMinInteractiveDimension ? 0.0 : top - kToolbarHeight;
    return TextFieldTapRegion(child: TextSelectionToolbar(
      anchorAbove: nearBar ? Offset(above.dx, preferred) : above,
      anchorBelow: below,
      children: MediaQuery.sizeOf(context).width >= 600 ? actions : [
        ValueListenableBuilder<TextSelection?>(
          valueListenable: moreFor,
          builder: (context, selected, _) {
            final selection = field.widget.controller.selection;
            final expanded = selected == selection;
            final labels = MaterialLocalizations.of(context);
            return SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(mainAxisSize: MainAxisSize.min, children: [
                if (!expanded) ...actions.take(5),
                IconButton(
                  tooltip: expanded ? labels.backButtonTooltip : labels.moreButtonTooltip,
                  icon: Icon(expanded ? Icons.arrow_back : Icons.more_vert),
                  onPressed: () => moreFor.value = expanded ? null : selection,
                ),
                if (expanded) ...actions.skip(5),
              ]),
            );
          },
        ),
      ],
    ));
  }
}
