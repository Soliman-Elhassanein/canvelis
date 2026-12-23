import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

const storageAccessChannel = OptionalMethodChannel('canvelis/storage');

Future<bool> _hasAccess() async => await storageAccessChannel.invokeMethod<bool>('hasAccess') ?? true;

Future<void> requestStorageAccess(BuildContext context) async {
  if (await _hasAccess() || !context.mounted) return;
  final agreed = await showDialog<bool>(
    context: context,
    builder: (context) => AlertDialog(
      key: const ValueKey('storage-access-dialog'),
      title: const Text('Allow file access'),
      content: const Text(
        'Canvelis saves your canvases as files in a folder you choose. '
        'Android will ask you to allow file access. Allow it, then come back here.',
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(false),
          child: const Text('Not now'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(true),
          child: const Text('Continue'),
        ),
      ],
    ),
  );
  if (agreed == true) await storageAccessChannel.invokeMethod<bool>('requestAccess');
}
