import 'package:flutter/material.dart';

import '../canvas/app/values.dart';
import '../kit/dialog.dart';

Future<UnsavedLeaveAction?> askLeaveUnsaved(BuildContext context) async => switch (await askKit(
  context,
  title: const Text('Unsaved ink'),
  content: const Text("Your latest changes couldn't be saved. Leaving now will lose them."),
  no: 'Leave without saving',
  yes: 'Try again',
  size: const Size(80, 48),
)) {
  true => UnsavedLeaveAction.retry,
  false => UnsavedLeaveAction.leave,
  null => null,
};
