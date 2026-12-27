import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'embed_pill.dart';
import 'pdf_popup.dart';
import 'pdf_row_menu.dart';
import 'pdf_search_bar.dart';

class TextBackground extends StatelessWidget {
  const TextBackground({super.key, required this.width, required this.current, required this.highlights, required this.choose});

  final double width;
  final int? current;
  final List<(String, int)> highlights;
  final ValueChanged<int?> choose;

  @override
  Widget build(BuildContext context) => PillTools.of(context)?.extra == true ? const SizedBox.shrink() : PdfRowMenu(
    button: (toggle, {required open}) => SizedBox(
      width: math.min(48, width / 2),
      child: PdfHeaderButton.picture(const FittedBox(child: Icon(Icons.format_color_fill)), 'Text background', toggle, selected: open),
    ),
    choices: (close) => [
      for (final (label, color) in [('None', null), ('White', 0xFFFFFFFF), ('Dark', darkTextColor.toARGB32()), ...highlights])
        PdfHeaderButton.picture(ColorDot(color: color == null ? null : Color(color), chosen: color == current), label, () {
          close();
          choose(color);
        }, selected: color == current),
    ],
  );
}
