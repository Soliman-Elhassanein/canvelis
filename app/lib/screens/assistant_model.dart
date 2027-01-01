import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ai/labels.dart';
import '../ai/service.dart';

class AssistantModel extends StatelessWidget {
  const AssistantModel({
    super.key,
    required this.service,
    required this.model,
    required this.tokens,
    required this.openSettings,
    required this.notice,
  });

  final AiService service;
  final String model;
  final int? tokens;
  final VoidCallback openSettings;
  final ValueChanged<String> notice;

  static double rowHeight(TextScaler scaler) {
    final scaled = scaler.scale(13);
    return scaled <= 13 ? 40 : math.max(40, scaled * 2.3 + 16);
  }

  @override
  Widget build(BuildContext context) {
    final label = '${aiNames[service]} · ${model.trim().isEmpty ? 'Choose model' : model}';
    final capacity = switch ((service, model)) {
      (AiService.openAI, 'gpt-4.1-mini') => 1047576,
      _ => null,
    };
    final count = tokens;
    final detail = count == null
        ? 'Context estimate unavailable for this request.'
        : capacity == null
        ? '$count estimated tokens. Model context size unknown.'
        : '$count estimated tokens out of $capacity for this model.';
    return SizedBox(
      height: rowHeight(MediaQuery.textScalerOf(context)),
      child: Row(
        children: [
          Expanded(
            child: Tooltip(
              message: 'AI settings · $label',
              child: TextButton(
                key: const ValueKey('assistant-model'),
                onPressed: openSettings,
                style: TextButton.styleFrom(
                  alignment: AlignmentDirectional.centerStart,
                  padding: const EdgeInsetsDirectional.only(start: 12, end: 4),
                ),
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(fontSize: 13, height: 1.15),
                ),
              ),
            ),
          ),
          IconButton(
            key: const ValueKey('assistant-usage'),
            tooltip: count == null || capacity == null ? 'Context usage unknown' : 'Estimated context usage',
            onPressed: () => notice(detail),
            icon: count == null || capacity == null
                ? const Icon(Icons.help_outline, size: 18)
                : SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(
                      semanticsLabel: detail,
                      value: (count / capacity).clamp(0.0, 1.0).toDouble(),
                      strokeCap: StrokeCap.round,
                      strokeWidth: 3,
                      backgroundColor: Theme.of(context).colorScheme.surfaceContainerHighest,
                    ),
                  ),
          ),
        ],
      ),
    );
  }
}
