import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/material.dart';

import '../theme/brand.dart';
import 'embed_bar.dart';
import 'embed_title.dart';
import 'helper_page_view.dart';
import 'pdf_search_bar.dart' show PdfHeaderButton;
import 'visual_windows.dart';

class VisualBar extends StatelessWidget {
  const VisualBar({super.key, required this.windows, required this.id, required this.title});

  final VisualWindows windows;
  final int id;
  final EmbedTitle title;

  @override
  Widget build(BuildContext context) {
    final visual = windows.engine.visual(id);
    final editing = windows.id == id && windows.editing;
    return EmbedBar(
      title: title,
      leading: Padding(padding: const EdgeInsets.only(left: 14),
          child: Icon(Icons.auto_awesome, size: 20, color: BrandTokens.of(context).graphite)),
      pinned: editing ? null : PinnedUse(
        on: windows.id == id && windows.page != null,
        start: () => windows.use(id),
        leave: windows.rest,
      ),
      children: [
        if (Platform.isLinux && !editing && visual != null) ...[
          if (visual.$3 > 1) ...[
            PdfHeaderButton(Icons.chevron_left, 'Previous version', visual.$2 == 0 ? null : () => windows.choose(id, visual.$2 - 1), width: 36),
            Text('${visual.$2 + 1}/${visual.$3}'),
            PdfHeaderButton(Icons.chevron_right, 'Next version',
                visual.$2 + 1 == visual.$3 ? null : () => windows.choose(id, visual.$2 + 1), width: 36),
          ],
          PdfHeaderButton(Icons.edit_outlined, 'See the code', () => windows.edit(id)),
        ],
      ],
    );
  }
}

class VisualBox extends StatelessWidget {
  const VisualBox({super.key, required this.windows, required this.id, required this.zoom, this.still});

  final VisualWindows windows;
  final int id;
  final double zoom;
  final Widget? still;

  @override
  Widget build(BuildContext context) {
    final active = windows.id == id;
    if (active && windows.editing) {
      return _Code(key: ValueKey(id), initial: windows.engine.visual(id)!.$1, cancel: windows.rest, save: (code) => windows.save(id, code));
    }
    if (active && windows.page != null) {
      final page = windows.page!;
      return HelperPageView(key: ObjectKey(page), page: page, focus: windows.focus, accepts: windows.accepts,
          zoom: zoom, onEscape: windows.rest);
    }
    final ask = active && windows.asking;
    final error = active ? windows.failure : null;
    return Stack(fit: StackFit.expand, children: [
      GestureDetector(
        behavior: HitTestBehavior.opaque,
        onTap: () => windows.use(id),
        child: still,
      ),
      if (ask || error != null)
        Align(alignment: Alignment.bottomCenter, child: Material(
          color: BrandTokens.of(context).surface,
          child: SingleChildScrollView(padding: const EdgeInsets.all(12), child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Row(crossAxisAlignment: CrossAxisAlignment.start, children: [
                Icon(ask ? Icons.shield_outlined : Icons.error_outline, size: 20),
                const SizedBox(width: 8),
                Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  if (ask) const Text('Someone else wrote this visual.', style: TextStyle(fontWeight: FontWeight.bold)),
                  Text(error ?? 'It came with the canvas. Run it only if you trust the code.', maxLines: 5, overflow: TextOverflow.ellipsis),
                ])),
              ]),
              const SizedBox(height: 8),
              Wrap(alignment: WrapAlignment.end, crossAxisAlignment: WrapCrossAlignment.center, spacing: 6, children: [
                if (!Platform.isLinux)
                  FilledButton(onPressed: windows.rest, child: const Text('Done'))
                else ...[
                  TextButton(onPressed: () => windows.edit(id), child: const Text('See the code')),
                  if (ask) OutlinedButton(onPressed: windows.rest, child: const Text('Not now')),
                  FilledButton(onPressed: () => ask ? windows.confirm(id) : windows.use(id), child: Text(ask ? 'Run it' : 'Start over')),
                ],
              ]),
            ],
          )),
        )),
    ]);
  }
}

class _Code extends StatefulWidget {
  const _Code({super.key, required this.initial, required this.cancel, required this.save});

  final String initial;
  final VoidCallback cancel;
  final ValueChanged<String> save;

  @override
  State<_Code> createState() => _CodeState();
}

class _CodeState extends State<_Code> {
  late final text = TextEditingController(text: widget.initial);

  @override
  void dispose() {
    text.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    return Material(color: t.surface, child: Column(children: [
      Expanded(child: TextField(
        controller: text,
        autofocus: true,
        expands: true,
        maxLines: null,
        autocorrect: false,
        enableSuggestions: false,
        smartDashesType: SmartDashesType.disabled,
        smartQuotesType: SmartQuotesType.disabled,
        textAlignVertical: TextAlignVertical.top,
        style: const TextStyle(fontFamily: 'IBMPlexMono', fontSize: 12, height: 1.55),
        decoration: const InputDecoration(hintText: 'Paste code', contentPadding: EdgeInsets.all(12),
            enabledBorder: InputBorder.none, focusedBorder: InputBorder.none),
      )),
      ValueListenableBuilder(valueListenable: text, builder: (context, value, _) {
        final bytes = utf8.encode(value.text).length;
        final tooLong = bytes > visualCodeBytes;
        return Padding(padding: const EdgeInsets.all(6), child: Row(children: [
          Expanded(child: FittedBox(fit: BoxFit.scaleDown, child: Text(
            tooLong ? 'Over 200 KB' : '${(bytes / 1000).toStringAsFixed(1)} KB of 200 KB',
            style: TextStyle(fontSize: 12, color: tooLong ? Theme.of(context).colorScheme.error : t.graphite),
          ))),
          const SizedBox(width: 6),
          OutlinedButton(onPressed: widget.cancel, child: const Text('Cancel')),
          const SizedBox(width: 6),
          FilledButton(onPressed: tooLong || value.text.trim().isEmpty ? null : () => widget.save(value.text),
              child: const Text('Save and run')),
        ]));
      }),
    ]));
  }
}
