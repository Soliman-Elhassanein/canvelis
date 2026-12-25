import 'package:flutter/material.dart';
import 'package:flutter/services.dart' show FilteringTextInputFormatter;

import '../theme/brand.dart';

class PageNumberField extends StatelessWidget {
  const PageNumberField({
    super.key,
    required this.fieldKey,
    required this.label,
    required this.controller,
    required this.enabled,
    required this.valid,
    required this.onChanged,
  });

  final Key fieldKey;
  final String label;
  final TextEditingController controller;
  final bool enabled;
  final bool valid;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Semantics(
      label: '$label page',
      child: Container(
        constraints: const BoxConstraints(minHeight: 48),
        padding: const EdgeInsets.symmetric(horizontal: 8),
        decoration: BoxDecoration(
          color: t.desk,
          border: Border.all(color: valid ? t.line : t.danger),
          borderRadius: BorderRadius.circular(7),
        ),
        child: Row(children: [
          ExcludeSemantics(child: Text(label, style: TextStyle(fontSize: 12, color: t.graphite))),
          const SizedBox(width: 4),
          Expanded(
            child: TextField(
              key: fieldKey,
              controller: controller,
              enabled: enabled,
              keyboardType: TextInputType.number,
              inputFormatters: [FilteringTextInputFormatter.digitsOnly],
              textAlign: TextAlign.center,
              style: Theme.of(context).textTheme.bodyLarge?.copyWith(color: t.ink),
              decoration: const InputDecoration(
                filled: false,
                border: InputBorder.none,
                enabledBorder: InputBorder.none,
                focusedBorder: InputBorder.none,
                disabledBorder: InputBorder.none,
                errorBorder: InputBorder.none,
                focusedErrorBorder: InputBorder.none,
                isDense: true,
                contentPadding: EdgeInsets.symmetric(vertical: 12),
              ),
              onChanged: onChanged,
            ),
          ),
        ]),
      ),
    );
  }
}
