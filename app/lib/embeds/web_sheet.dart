import 'package:flutter/material.dart';

import '../kit/buttons.dart';
import '../kit/dialog.dart';
import 'web_address_field.dart';

Future<String?> askWebAddress(BuildContext context) =>
    showDialog<String>(context: context, builder: (_) => const _WebSheet());

class _WebSheet extends StatefulWidget {
  const _WebSheet();

  @override
  State<_WebSheet> createState() => _WebSheetState();
}

class _WebSheetState extends State<_WebSheet> {
  final _field = GlobalKey<WebAddressFieldState>();

  @override
  Widget build(BuildContext context) => KitDialog(
    title: const Text('Add website'),
    content: SizedBox(
      width: 360,
      child: WebAddressField(
        key: _field,
        decoration: const InputDecoration(labelText: 'Search or web address', hintText: 'example.com'),
        onAddress: (address) => Navigator.of(context).pop(address),
      ),
    ),
    actions: [
      KitAction('Cancel', () => Navigator.of(context).pop(), size: const Size(80, 48)),
      KitAction(
        'Add', () => _field.currentState!.submit(),
        tone: KitTone.filled,
        size: const Size(80, 48),
      ),
    ],
  );
}
