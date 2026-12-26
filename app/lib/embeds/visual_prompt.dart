import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ai/labels.dart';
import '../ai/service.dart';
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'visual_request.dart';
import 'visual_windows.dart';

class VisualPrompt extends StatelessWidget {
  const VisualPrompt(this.windows, this.draft, {super.key});

  final VisualWindows windows;
  final VisualDraft draft;

  static const _layoutWidth = 560.0;

  static double heightFor(VisualDraft draft, double width) => (draft.height ?? 0) * width / _layoutWidth;

  static Widget below(VisualWindows windows, VisualDraft draft, Rect box, Rect area) {
    final scale = box.width / _layoutWidth;
    return Positioned(
      left: box.left,
      top: box.bottom,
      width: box.width,
      child: TapRegion(
        key: const ValueKey('visual-prompt'),
        groupId: pinnedEmbedGroup,
        child: FittedBox(
          fit: BoxFit.fitWidth,
          child: ConstrainedBox(
            constraints: BoxConstraints.tightFor(
              width: _layoutWidth,
            ).copyWith(maxHeight: math.max(0, area.bottom - box.bottom) / scale),
            child: NotificationListener<ScrollMetricsNotification>(
              onNotification: (event) {
                if (event.depth != 0 || windows.prompt != draft) return false;
                final height = event.metrics.extentTotal;
                if (height != draft.height) {
                  draft.height = height;
                  draft.changed();
                }
                return false;
              },
              child: VisualPrompt(windows, draft, key: ObjectKey(draft)),
            ),
          ),
        ),
      ),
    );
  }

  Widget _small(String text) => Text(text, style: const TextStyle(fontSize: 12, height: 1.4));

  Future<void> _settings() async {
    final before = draft.prefs.settings;
    await windows.openAiSettings(draft.client);
    if (windows.prompt == draft) await draft.refresh(saved: draft.prefs.settings != before);
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final visual = windows.engine.visual(draft.target);
    if (visual == null) return const SizedBox.shrink();
    final has = visual.$1.isNotEmpty;
    final ask = draft.request(visual.$1);
    final service = ask.service;
    final who = service == AiService.claude
        ? 'Anthropic'
        : service.customAddress
        ? draft.prefs.settings.aiAddress
        : aiNames[service]!;
    final model = service == AiService.claude && ask.model == defaultModel ? 'Claude Opus 5.6' : ask.model;
    final receipt = windows.receipt(draft.target, visual.$1);
    final max = ask.maximumDollars;
    final price = max != null
        ? 'Costs at most \$${max.toStringAsFixed(2)}.'
        : ask.cost(0, 0) == null
        ? 'The price is not known.'
        : 'Cost depends on usage.';
    final sent = 'your words${has ? ' and this visual’s code' : ''}';
    final progress = draft.progress;
    final children = [
      if (draft.fault case final error?)
        Text('${aiFaultMessage(error, who)} Your words are kept.', style: TextStyle(color: t.danger)),
      if (draft.memoryOnly) _small('This key is kept only until Canvelis closes.'),
      if (draft.waiting) ...[
        const LinearProgressIndicator(),
        Text(draft.words.text, maxLines: 1, overflow: TextOverflow.ellipsis),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(progress == null ? '$model is working' : '$model is writing'),
                  _small(
                    '${draft.seconds} s${progress == null ? '' : ' · ${progress.estimated ? 'about ' : ''}${progress.tokens} tokens so far'}',
                  ),
                ],
              ),
            ),
            OutlinedButton.icon(onPressed: draft.stop, icon: const Icon(Icons.stop), label: const Text('Stop')),
          ],
        ),
        _small('If you stop, $who may still charge for work so far.'),
      ] else ...[
        if (has)
          Row(
            children: [
              Expanded(
                child: Column(
                  children: [
                    Text(
                      'Version ${visual.$2 + 1} of ${visual.$3} · cost ${receipt?.$2 == null ? 'not known' : '\$${receipt!.$2!.toStringAsFixed(2)}'}',
                    ),
                    if (receipt != null)
                      Text(
                        receipt.$1,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontSize: 12),
                      ),
                  ],
                ),
              ),
              IconButton(onPressed: windows.closePrompt, tooltip: 'Close prompt', icon: const Icon(Icons.close)),
            ],
          ),
        DefaultTextEditingShortcuts(
          child: TextField(
            focusNode: windows.promptFocus,
            onTapOutside: (_) => windows.focusCanvas(),
            controller: draft.words,
            enabled: !draft.busy,
            minLines: 2,
            maxLines: 3,
            onChanged: (_) => draft.changed(),
            style: const TextStyle(fontSize: 15),
            decoration: InputDecoration(
              hintText: has ? 'What should change?' : 'What should it show, and what can one click?',
              isDense: true,
              filled: true,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
              contentPadding: const EdgeInsets.all(10),
            ),
          ),
        ),
        if (!has && draft.words.text.isEmpty)
          SingleChildScrollView(
            scrollDirection: Axis.horizontal,
            child: Row(
              children: [
                for (final text in [
                  'Binary search with a “Next step” button',
                  'A pendulum I can drag',
                  'A circle that draws its sine wave',
                ])
                  OutlinedButton(
                    onPressed: () {
                      draft.words.text = text;
                      draft.changed();
                    },
                    child: Text(text),
                  ),
              ],
            ),
          ),
        if (!draft.ready)
          Row(
            children: [
              Expanded(child: _small('Set up a service to make visuals.')),
              FilledButton(onPressed: _settings, child: const Text('AI settings')),
            ],
          )
        else ...[
          Row(
            mainAxisAlignment: MainAxisAlignment.spaceBetween,
            children: [
              Flexible(
                child: OutlinedButton(
                  onPressed: draft.busy ? null : _settings,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Flexible(child: Text(model, overflow: TextOverflow.ellipsis)),
                      const Icon(Icons.expand_more),
                    ],
                  ),
                ),
              ),
              const SizedBox(width: 6),
              FilledButton(
                onPressed: draft.fault == AiFault.wrongKey
                    ? _settings
                    : draft.busy || draft.words.text.trim().isEmpty
                    ? null
                    : windows.send,
                child: Text(
                  draft.fault == AiFault.wrongKey
                      ? 'Change the key'
                      : draft.fault != null
                      ? 'Try again'
                      : has
                      ? 'Change it'
                      : 'Make it',
                ),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(child: _small('Goes to $who: $sent. $price')),
              TextButton(
                onPressed: () {
                  draft.details = !draft.details;
                  draft.changed();
                },
                child: Text(draft.details ? 'Less' : 'What is sent'),
              ),
            ],
          ),
          if (draft.details)
            _small(
              'Sent to $who: Canvelis’s rules for a visual, $sent.\n'
              'Not sent: your drawing, other boxes, the name of the canvas, your files.'
              '${service == AiService.claude && ask.model == defaultModel ? '\nKept by Anthropic for 30 days.' : ''}'
              '${max == null ? '' : '\nThe estimate includes 64,000 tokens for thinking and writing.'}',
            ),
        ],
      ],
    ];
    return Material(
      color: t.surface,
      borderRadius: const BorderRadius.vertical(bottom: Radius.circular(12)),
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: t.line)),
        ),
        child: SingleChildScrollView(
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            spacing: 5,
            children: children,
          ),
        ),
      ),
    );
  }
}
