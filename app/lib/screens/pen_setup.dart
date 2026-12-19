import 'package:flutter/widgets.dart';

import '../canvas_prefs.dart';
import '../input.dart';
import 'canvas_controls.dart' show showPenDetectedDialog;

/// Asks, after the first pen stroke on this device, whether palms are ignored and fingers pan.
/// Each answer reaches [input] at once and is kept in [prefs].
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
