import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ai/writing.dart';
import '../kit/buttons.dart';
import '../kit/chip.dart';

class AssistantWriting extends StatelessWidget {
  const AssistantWriting({
    super.key,
    required this.name,
    required this.onRemove,
    required this.onAsk,
    required this.answered,
    this.onApply,
    this.onInspect,
    this.proposals,
  });

  final String name;
  final VoidCallback onRemove;
  final VoidCallback? onInspect;
  final ValueChanged<WritingAction> onAsk;
  final bool answered;
  final ValueChanged<WritingApply>? onApply;
  final Map<WritingApply, String>? proposals;

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(builder: (context, constraints) {
      final actions = [
        for (final (action, label) in [
          (WritingAction.explain, 'Explain'),
          (WritingAction.shorten, 'Shorten'),
          (WritingAction.translate, 'Translate'),
        ])
          KitAction(label, () => onAsk(action), key: ValueKey('writing-$label')),
      ];
      final confirm = proposals == null
          ? answered && onApply != null
                ? [for (final apply in WritingApply.values) (apply, '')]
                : const <(WritingApply, String)>[]
          : [
              for (final apply in WritingApply.values)
                if (proposals![apply] case final text?) (apply, text),
            ];
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            height: 44,
            child: SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              child: Row(
                children: [
                  Padding(
                    padding: const EdgeInsets.only(left: 8),
                    child: KitChip(
                      name,
                      width: math.max(48, constraints.maxWidth - 288),
                      press: onInspect,
                      remove: onRemove,
                      removeLabel: 'Remove $name',
                      avatar: const Icon(Icons.notes_outlined, size: 18),
                    ),
                  ),
                  ...actions,
                ],
              ),
            ),
          ),
          if (confirm.isNotEmpty) ...[
            Padding(
              padding: const EdgeInsets.only(left: 8, top: 2),
              child: Text('Use this answer?', style: Theme.of(context).textTheme.titleSmall),
            ),
            for (final (apply, preview) in confirm)
              Padding(
                padding: const EdgeInsets.only(left: 8, top: 4),
                child: Row(
                  children: [
                    KitAction(
                      apply == WritingApply.replaceRange ? 'Replace selection' : 'Insert below',
                      () => onApply!(apply),
                      key: ValueKey(apply == WritingApply.replaceRange ? 'writing-replace' : 'writing-insert'),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 56),
                        child: SingleChildScrollView(
                          child: Text(
                            preview,
                            style: TextStyle(
                              fontFamily: 'monospace',
                              fontSize: 12,
                              height: 1.3,
                              color: Theme.of(context).colorScheme.onSurface,
                            ),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
          ],
        ],
      );
    });
  }
}
