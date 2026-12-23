import 'package:flutter/widgets.dart';

import '../canvas_prefs.dart';
import '../input.dart';
import 'canvas_controls.dart' show showPenDetectedDialog;

Future<void> askPenSetup(BuildContext context, CanvasPrefs prefs, CanvasInput input) => showPenDetectedDialog(
  context: context,
  initialPalmRejection: prefs.settings.palmRejection,
  initialFingerToPan: prefs.settings.fingerToPan,
  onChanged: ({required bool palmRejection, required bool fingerToPan}) async {
    input
      ..palmRejection = palmRejection
      ..fingerToPan = fingerToPan;
    await prefs.keep(prefs.settings.copyWith(
      palmRejection: palmRejection,
      fingerToPan: fingerToPan,
      penPopupShown: true,
    ));
  },
);
