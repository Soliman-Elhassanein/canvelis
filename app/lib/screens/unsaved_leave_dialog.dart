import 'package:flutter/material.dart';

import '../canvas/app/values.dart';

Future<UnsavedLeaveAction?> askLeaveUnsaved(BuildContext context) => showDialog<UnsavedLeaveAction>(
  context: context,
  builder: (ctx) => AlertDialog(
    title: const Text('Unsaved ink'),
    content: const Text(
      "Your latest changes couldn't be saved. Leaving now will lose them.",
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.of(ctx).pop(UnsavedLeaveAction.leave),
        style: TextButton.styleFrom(minimumSize: const Size(80, 48)),
        child: const Text('Leave without saving'),
      ),
      FilledButton(
        onPressed: () => Navigator.of(ctx).pop(UnsavedLeaveAction.retry),
        style: FilledButton.styleFrom(minimumSize: const Size(80, 48)),
        child: const Text('Try again'),
      ),
    ],
  ),
);
