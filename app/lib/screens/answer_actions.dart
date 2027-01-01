import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'answer_render.dart';

enum AnswerTarget {
  source('Editable source'),
  image('Rendered image'),
  visual('Visual'),
  map('Mind map'),
  page('Page');

  const AnswerTarget(this.label);
  final String label;
}

String answerVisual(String source) {
  final cards = const LineSplitter().convert(source);
  return '<!doctype html><html><head><meta charset="utf-8">'
      '<meta name="viewport" content="width=device-width,initial-scale=1">'
      '<style>body{font:16px/1.5 system-ui;margin:1em;color:#20364a;background:#f4f7fa}'
      'article{white-space:pre-wrap;overflow-wrap:anywhere;background:white;padding:1em;'
      'border-inline-start:4px solid #24756b;margin-block:.75em}article:first-child{font-weight:bold}</style>'
      '</head><body>${cards.map((line) => '<article dir="auto">${htmlEscape.convert(line)}</article>').join()}</body></html>';
}

List<String> answerHeadings(String source) =>
    const LineSplitter().convert(source).where((line) => line.trim().isNotEmpty).toList();

class AnswerActions extends StatelessWidget {
  const AnswerActions({super.key, required this.source, required this.add, required this.notice});

  final String source;
  final ValueChanged<AnswerTarget> add;
  final ValueChanged<String> notice;

  @override
  Widget build(BuildContext context) => Wrap(
    crossAxisAlignment: WrapCrossAlignment.center,
    children: [
      TextButton.icon(
        onPressed: () async {
          try {
            await Clipboard.setData(ClipboardData(text: source));
          } catch (_) {
            if (context.mounted) notice('Could not copy the answer.');
          }
        },
        icon: const Icon(Icons.copy, size: 16),
        label: const Text('Copy'),
      ),
      PopupMenuButton<AnswerTarget>(
        popUpAnimationStyle: AnimationStyle.noAnimation,
        tooltip: 'Add to canvas',
        onSelected: (target) {
          if (context.mounted) add(target);
        },
        itemBuilder: (_) => [
          for (final target in AnswerTarget.values)
            if (target != AnswerTarget.image || canRenderAnswer(source))
              PopupMenuItem(value: target, child: Text(target.label)),
        ],
        child: const Padding(
          padding: EdgeInsets.symmetric(horizontal: 8, vertical: 12),
          child: Text('Add to canvas'),
        ),
      ),
    ],
  );
}
