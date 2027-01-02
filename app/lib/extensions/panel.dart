import 'package:flutter/material.dart';

import '../kit/buttons.dart';
import '../kit/instant_dropdown.dart';
import '../kit/surfaces.dart';
import 'contract.dart';
import 'host.dart';

class ExtensionPanelCard extends StatelessWidget {
  const ExtensionPanelCard({
    super.key,
    required this.host,
    required this.package,
    required this.panel,
    required this.selection,
    required this.close,
  });

  final ExtensionHost host;
  final ExtensionPackage package;
  final ExtensionPanel panel;
  final String selection;
  final VoidCallback close;

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: host,
    builder: (context, _) => KitPanel(
      child: SingleChildScrollView(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.stretch, children: [
          Row(children: [
            Expanded(child: Text(panel.title, style: Theme.of(context).textTheme.titleMedium)),
            KitIconAction(Icons.close, 'Close', close),
          ]),
          for (final control in panel.controls)
            Padding(padding: const EdgeInsets.only(top: 8), child: _control(context, control)),
        ]),
      ),
    ),
  );

  Widget _control(BuildContext context, ExtensionControl control) => switch (control) {
    ExtensionText(:final text) => Text(text),
    ExtensionSelection() => Text(selection, style: Theme.of(context).textTheme.bodySmall),
    ExtensionButton(:final label, :final command) => KitAction(
      label, package.busy ? null : host.callback(package, command), tone: KitTone.filled,
    ),
    final ExtensionChoice choice => Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
      Text(choice.label),
      InstantDropdown<String>(
        value: host.chosen(package, choice),
        isExpanded: true,
        items: [
          for (final option in choice.options.entries)
            DropdownMenuItem(value: option.key, child: Text(option.value, maxLines: 1, overflow: TextOverflow.ellipsis)),
        ],
        onChanged: !host.canChoose(choice) ? null : (value) {
          if (value != null && package.panels.contains(panel)) host.choose(package, choice, value);
        },
      ),
    ]),
  };
}
