import 'package:flutter/material.dart';

import '../theme/brand.dart';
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
  Widget build(BuildContext context) => AlertDialog(
    backgroundColor: BrandTokens.of(context).surface,
    surfaceTintColor: Colors.transparent,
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
      TextButton(
        style: TextButton.styleFrom(minimumSize: const Size(80, 48)),
        onPressed: () => Navigator.of(context).pop(),
        child: const Text('Cancel'),
      ),
      FilledButton(
        style: FilledButton.styleFrom(minimumSize: const Size(80, 48)),
        onPressed: () => _field.currentState!.submit(),
        child: const Text('Add'),
      ),
    ],
  );
}
