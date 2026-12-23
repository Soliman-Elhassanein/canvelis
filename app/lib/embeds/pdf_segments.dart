import 'package:flutter/material.dart';

import '../theme/brand.dart';

class PdfSegments<T> extends StatelessWidget {
  const PdfSegments({super.key, required this.values, required this.selected, required this.name, required this.onChanged, this.compact = false});

  final List<T> values;
  final T selected;
  final String Function(T value) name;
  final ValueChanged<T>? onChanged;
  final bool compact;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Container(
      padding: EdgeInsets.all(compact ? 2 : 3),
      decoration: BoxDecoration(
        color: t.desk,
        border: Border.all(color: t.line),
        borderRadius: BorderRadius.circular(10),
      ),
      child: IntrinsicHeight(
        child: Row(mainAxisSize: compact ? MainAxisSize.min : MainAxisSize.max, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          for (final value in values)
            Flexible(
              fit: compact ? FlexFit.loose : FlexFit.tight,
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
                      constraints: BoxConstraints(minHeight: compact ? 34 : 42),
                      padding: EdgeInsets.symmetric(horizontal: compact ? 10 : 8),
                      child: Center(
                        widthFactor: 1,
                        child: Text(
                          name(value),
                          textAlign: TextAlign.center,
                          style: TextStyle(
                            fontSize: compact ? 13 : 14,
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
