import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'pdf_reading.dart';
import 'pdf_search_bar.dart';

class PdfPopup extends StatelessWidget {
  const PdfPopup({super.key, required this.reading, required this.windowRect, required this.copyLabel, required this.onCopy});

  final PdfReading reading;
  final Rect? Function() windowRect;
  final String copyLabel;
  final VoidCallback onCopy;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: reading,
    builder: (context, _) {
      final window = windowRect();
      final picked = reading.pickedRect;
      if (window == null || picked == null || reading.picker.picking) return const SizedBox.shrink();
      return CustomSingleChildLayout(
        delegate: PdfPopupPlace(picked.shift(window.topLeft)),
        child: Material(
          key: const ValueKey('pdf-popup'),
          color: BrandTokens.of(context).surface,
          surfaceTintColor: Colors.transparent,
          elevation: 6,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(12),
            side: BorderSide(color: BrandTokens.of(context).line),
          ),
          child: Row(mainAxisSize: MainAxisSize.min, children: [
            PdfHeaderButton(Icons.content_copy, copyLabel, onCopy),
          ]),
        ),
      );
    },
  );
}

class PdfPopupPlace extends SingleChildLayoutDelegate {
  const PdfPopupPlace(this.beside);

  final Rect beside;

  static const _gap = 8.0;

  @override
  BoxConstraints getConstraintsForChild(BoxConstraints constraints) =>
      constraints.loosen().deflate(const EdgeInsets.all(_gap));

  @override
  Offset getPositionForChild(Size size, Size childSize) {
    double fit(double at, double side, double room) => at.clamp(_gap, math.max(_gap, room - side - _gap));
    final above = beside.top - childSize.height - _gap;
    return Offset(
      fit(beside.left - 20, childSize.width, size.width),
      fit(above >= _gap ? above : beside.bottom + _gap, childSize.height, size.height),
    );
  }

  @override
  bool shouldRelayout(PdfPopupPlace old) => old.beside != beside;
}
