import 'package:flutter/widgets.dart';

import '../canvas_prefs.dart';
import '../input.dart';
import 'canvas_controls.dart' show showPenDetectedDialog;

Future<void> askPenSetup(BuildContext context, CanvasPrefs prefs, CanvasInput input) async {
  final choice = await showPenDetectedDialog(
    context: context,
    initialPalmRejection: prefs.settings.palmRejection,
  );
  if (choice == null) return;
  input
    ..palmRejection = choice.palmRejection
    ..fingerToPan = choice.fingerToPan;
  await prefs.keep(prefs.settings.copyWith(
    palmRejection: choice.palmRejection,
    fingerToPan: choice.fingerToPan,
    penPopupShown: true,
  ));
}
