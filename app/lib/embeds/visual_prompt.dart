import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../ai/service.dart';
import '../theme/brand.dart';
import 'embed_bar.dart';
import 'visual_request.dart';
import 'visual_windows.dart';

const _names = {
  AiService.claude: 'Claude',
  AiService.openAI: 'OpenAI',
  AiService.google: 'Google',
  AiService.openRouter: 'OpenRouter',
  AiService.ollama: 'Ollama',
  AiService.lmStudio: 'LM Studio',
  AiService.other: 'Other',
};

String _fault(AiFault fault, String who) => switch (fault) {
  AiFault.wrongKey => '$who did not take this key. Change the key.',
  AiFault.quota => 'Your $who account has no money left. Add some on its site, then try again.',
  AiFault.rateLimit => 'Too many requests. Wait a minute and try again.',
  AiFault.offline => 'No connection. Check your network and try again.',
  AiFault.server => '$who is having trouble. Try again later.',
  AiFault.address => 'Check the model name and the service address.',
  AiFault.malformed => 'The reply could not be read. Check the service and try again.',
  AiFault.timeout => 'The service stopped answering. Try again later.',
  AiFault.capped => 'The answer reached the token limit. Ask for a simpler visual.',
  AiFault.refused => 'The model declined this request. Try different words.',
  AiFault.empty => 'The model sent nothing. Try different words.',
  AiFault.incomplete => 'The visual could not be completed. Try again.',
  AiFault.tooLarge => 'The visual is too large. Ask for a simpler one.',
  AiFault.storage => 'Unlock your key store and try again.',
};

class VisualPrompt extends StatelessWidget {
  const VisualPrompt(this.windows, this.draft, {super.key});

  final VisualWindows windows;
  final VisualDraft draft;

  static double room(VisualDraft draft) => draft.configuring
      ? 442
      : draft.details
      ? 396
      : draft.waiting
      ? 144
      : 246;

  static Widget below(VisualWindows windows, VisualDraft draft, Rect box, double height) => Positioned(
    left: box.left,
    top: box.bottom,
    width: box.width,
    child: TapRegion(
      key: const ValueKey('visual-prompt'),
      groupId: pinnedEmbedGroup,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: math.max(0, height)),
        child: box.width >= 310
            ? VisualPrompt(windows, draft, key: ObjectKey(draft))
            : SingleChildScrollView(
                scrollDirection: Axis.horizontal,
                child: SizedBox(width: 310, child: VisualPrompt(windows, draft, key: ObjectKey(draft))),
              ),
      ),
    ),
  );

  Widget _small(String text) => Text(text, style: const TextStyle(fontSize: 12, height: 1.4));

  Widget _field(
    TextEditingController controller,
    String hint, {
    bool secret = false,
    bool words = false,
    ValueChanged<String>? change,
  }) => DefaultTextEditingShortcuts(child: TextField(
    focusNode: words ? windows.promptFocus : null,
    onTapOutside: (_) => windows.focusCanvas(),
    controller: controller,
    enabled: !draft.busy,
    obscureText: secret,
    enableSuggestions: !secret,
    autocorrect: !secret,
    enableIMEPersonalizedLearning: !secret,
    minLines: words ? 2 : 1,
    maxLines: words ? 3 : 1,
    onChanged: change,
    style: const TextStyle(fontSize: 15),
    decoration: InputDecoration(
      hintText: hint,
      isDense: true,
      filled: true,
      border: OutlineInputBorder(borderRadius: BorderRadius.circular(9)),
      contentPadding: const EdgeInsets.all(10),
    ),
  ));

  List<Widget> _settings(String who) {
    final service = draft.service;
    return [
      Row(
        children: [
          const Expanded(
            child: Text('Who writes the visual?', style: TextStyle(fontWeight: FontWeight.w600)),
          ),
          IconButton(
            onPressed: draft.busy ? null : () => draft.configure(false),
            icon: const Icon(Icons.close),
            tooltip: 'Back',
          ),
        ],
      ),
      Wrap(
        spacing: 6,
        children: [
          for (final entry in _names.entries)
            ChoiceChip(
              label: Text(entry.value),
              selected: entry.key == service,
              showCheckmark: false,
              onSelected: draft.busy
                  ? null
                  : (_) => draft.select(entry.key, entry.key == AiService.claude ? defaultModel : '', ''),
            ),
        ],
      ),
      if (service.customAddress) _field(draft.address, 'Service address', change: (_) => draft.lookup()),
      _field(draft.model, 'Model name'),
      if (draft.saved)
        Row(
          children: [
            const Expanded(child: Text('Key saved')),
            TextButton(
              onPressed: draft.busy
                  ? null
                  : () {
                      draft.saved = false;
                      draft.changed();
                    },
              child: const Text('Change'),
            ),
            TextButton(onPressed: draft.busy ? null : () => draft.save(remove: true), child: const Text('Remove')),
          ],
        )
      else
        _field(draft.key, service.customAddress ? 'Key, if it needs one' : 'Paste your $who key', secret: true),
      _small(
        '${service == AiService.claude ? 'Get a key at platform.claude.com/settings/keys. Anthropic bills you, not Canvelis. ' : ''}The key goes only to this service and is never saved in a canvas.',
      ),
      Wrap(
        alignment: WrapAlignment.end,
        children: [
          TextButton(onPressed: draft.busy ? null : () => draft.configure(false), child: const Text('Not now')),
          FilledButton(onPressed: draft.busy ? null : draft.save, child: const Text('Check and save')),
        ],
      ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    final visual = windows.engine.visual(draft.target);
    if (visual == null) return const SizedBox.shrink();
    final has = visual.$1.isNotEmpty;
    final ask = draft.request(visual.$1);
    final service = draft.configuring ? draft.service : ask.service;
    final who = service == AiService.claude
        ? 'Anthropic'
        : service.customAddress
        ? (draft.configuring ? _names[service]! : draft.prefs.settings.aiAddress)
        : _names[service]!;
    final model = service == AiService.claude && ask.model == defaultModel ? 'Claude Opus 5.6' : ask.model;
    final receipt = windows.receipt(draft.target, visual.$1);
    final max = ask.maximumDollars;
    final price = max == null ? 'The price is not known.' : 'Costs at most \$${max.toStringAsFixed(2)}.';
    final sent = 'your words${has ? ' and this visual’s code' : ''}';
    final progress = draft.progress;
    final children = [
      if (draft.fault case final error?)
        Text('${_fault(error, who)} Your words are kept.', style: TextStyle(color: t.danger)),
      if (draft.memoryOnly) _small('This key is kept only until Canvelis closes.'),
      if (draft.configuring)
        ..._settings(who)
      else if (draft.waiting) ...[
        const LinearProgressIndicator(),
        Text(draft.words.text, maxLines: 1, overflow: TextOverflow.ellipsis),
        Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text('$model is writing'),
                  _small(
                    '${draft.seconds} s${progress == null ? '' : ' · ${progress.estimated ? 'about ' : ''}${progress.tokens} tokens so far'}',
                  ),
                ],
              ),
            ),
            OutlinedButton.icon(onPressed: draft.stop, icon: const Icon(Icons.stop), label: const Text('Stop')),
          ],
        ),
        _small('If you stop, $who may still charge for what it has written.'),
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
                      Text(receipt.$1, maxLines: 1, overflow: TextOverflow.ellipsis, style: const TextStyle(fontSize: 12)),
                  ],
                ),
              ),
              IconButton(onPressed: windows.closePrompt, tooltip: 'Close prompt', icon: const Icon(Icons.close)),
            ],
          ),
        _field(
          draft.words,
          has ? 'What should change?' : 'What should it show, and what can one click?',
          words: true,
          change: (_) => draft.changed(),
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
        Row(
          mainAxisAlignment: MainAxisAlignment.spaceBetween,
          children: [
            Flexible(
              child: OutlinedButton(
                onPressed: draft.busy ? null : () => draft.configure(true),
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
              onPressed: draft.busy || draft.words.text.trim().isEmpty ? null : windows.send,
              child: Text(
                draft.fault != null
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
            'Not sent: your drawing, other boxes, the name of the canvas, your files.\n'
            '${service == AiService.claude && ask.model == defaultModel ? 'Kept by Anthropic for 30 days.\n' : ''}'
            'The most it can cost counts a full-length answer of 16,000 tokens.',
          ),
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
