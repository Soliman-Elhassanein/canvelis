import 'package:flutter/material.dart';

import '../theme/brand.dart';

class PdfSegments<T> extends StatelessWidget {
  const PdfSegments({super.key, required this.values, required this.selected, required this.name, required this.onChanged});

  final List<T> values;
  final T selected;
  final String Function(T value) name;
  final ValueChanged<T>? onChanged;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      padding: const EdgeInsets.all(3),
      decoration: BoxDecoration(
        color: t.desk,
        border: Border.all(color: t.line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: IntrinsicHeight(
        child: Row(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final value in values)
            Flexible(
              fit: FlexFit.tight,
              child: Semantics(
                button: true,
                inMutuallyExclusiveGroup: true,
                selected: value == selected,
                child: Material(
                  color: value == selected ? t.ink : Colors.transparent,
                  borderRadius: BorderRadius.circular(8),
                  clipBehavior: Clip.antiAlias,
                  child: InkWell(
                    onTap: switch (onChanged) { final change? => () => change(value), null => null },
                    child: Container(
                      constraints: const BoxConstraints(minHeight: 42),
                      padding: const EdgeInsets.symmetric(horizontal: 8),
                      child: Center(
                        widthFactor: 1,
                        child: Text(
                          name(value),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w500,
                            color: value == selected ? t.onInk : t.ink,
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            ),
        ]),
      ),
    );
  }
}
