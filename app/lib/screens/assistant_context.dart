import 'dart:typed_data';

import 'package:flutter/material.dart';

import '../kit/buttons.dart';
import '../kit/dialog.dart';

enum PictureOrigin { imported, handwriting, snapshot }

class AssistantReference {
  AssistantReference.canvas(this.name, int this.id) : image = null, text = null, current = null, origin = null;
  AssistantReference.picture(this.name, Uint8List this.image, PictureOrigin this.origin)
    : id = null, text = null, current = null;
  AssistantReference.answer(String this.text)
    : name = 'Last answer', id = null, image = null, current = null, origin = null;
  AssistantReference.browser(this.name, String this.text) : id = null, image = null, current = null, origin = null;
  AssistantReference.excerpt(this.name, String this.text, Future<bool> Function() this.current)
    : id = null,
      image = null,
      origin = null;

  final PictureOrigin? origin;
  bool get snapshot => origin == PictureOrigin.snapshot;
  final String name;
  final int? id;
  final Uint8List? image;
  final String? text;
  final Future<bool> Function()? current;
}

List<AssistantReference> assistantReferences(Map<int, String> names, Iterable<AssistantReference> attachments) {
  final items = <AssistantReference>[];
  final counts = <String, int>{};
  for (final name in names.values) {
    counts[name] = (counts[name] ?? 0) + 1;
  }
  final seen = <String, int>{};
  for (final entry in names.entries) {
    final name = entry.value;
    final index = seen[name] = (seen[name] ?? 0) + 1;
    items.add(AssistantReference.canvas(counts[name] == 1 ? name : '$name · $index', entry.key));
  }
  items.addAll(attachments);
  return items;
}

Future<void> reviewContext(
  BuildContext context,
  String draft,
  List<AssistantReference> items,
  AssistantReference? item, {
  required List<String>? headings,
  required ValueChanged<int> locate,
  required ValueChanged<AssistantReference> remove,
}) => showDialog<void>(
  context: context,
  builder: (dialog) => StatefulBuilder(
    builder: (context, refresh) {
      final one = item;
      final count = items.length + (headings?.length ?? 0);
      return KitDialog(
        scrollable: true,
        title: Text(
          one == null ? 'Context ($count)' : 'Reference ${items.indexOf(one) + 1} of ${items.length}',
        ),
        content: SizedBox(
          width: 380,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              if (one == null && draft.isNotEmpty) Text(draft),
              if (one == null && headings != null) ...[
                const Divider(),
                Text('Map headings', style: Theme.of(context).textTheme.titleSmall),
                for (final heading in headings) Text(heading),
              ] else if (items.isEmpty)
                const Text('No references selected.'),
              for (final ref in one == null ? items : [one]) ...[
                const Divider(),
                Text(ref.name, style: Theme.of(context).textTheme.titleSmall),
                if (ref.image case final png?) Image.memory(png) else Text(ref.text ?? 'Canvas reference'),
                Wrap(
                  children: [
                    if (ref.id case final id?)
                      KitAction(
                        'Locate', () {
                          Navigator.pop(dialog);
                          locate(id);
                        },
                      ),
                    KitAction(
                      'Remove', () {
                        Navigator.pop(dialog);
                        remove(ref);
                      },
                    ),
                  ],
                ),
              ],
            ],
          ),
        ),
        actions: [
          if (one != null)
            KitAction('View full context ($count)', () => refresh(() => item = null)),
          KitAction('Close', () => Navigator.pop(dialog)),
        ],
      );
    },
  ),
);
