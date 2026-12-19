import 'package:flutter/material.dart';

import '../canvas/app/values.dart';
import '../theme/brand.dart';

/// Asks what to do when the latest changes could not be saved on the way out: try the save again
/// or leave without it. Null when the dialog is dismissed, which stays on the canvas.
Future<UnsavedLeaveAction?> askLeaveUnsaved(BuildContext context) => showDialog<UnsavedLeaveAction>(
  context: context,
  builder: (ctx) => AlertDialog(
    backgroundColor: BrandTokens.of(ctx).surface,
    surfaceTintColor: Colors.transparent,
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
        style: FilledButton.styleFrom(
          backgroundColor: BrandTokens.of(ctx).ink,
          minimumSize: const Size(80, 48),
        ),
        child: const Text('Try again'),
      ),
    ],
  ),
);
