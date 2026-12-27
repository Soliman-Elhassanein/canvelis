import 'dart:async';

import 'package:flutter/material.dart';

class HoldToPaste {
  HoldToPaste({required this.canPaste, required this.stillWanted, required this.open});

  static const holdTime = Duration(milliseconds: 500);

  static const slopPx = 8.0;

  final Future<bool> Function() canPaste;

  final bool Function() stillWanted;

  final Future<void> Function(Offset at) open;

  Timer? _timer;
  Offset? _at;

  void start(Offset at) {
    cancel();
    _at = at;
    late final Timer hold;
    hold = Timer(holdTime, () async {
      if (!await canPaste()) return;
      if (_timer != hold || _at == null || !stillWanted()) return;
      await open(at);
    });
    _timer = hold;
  }

  void track(PointerEvent event, {double slop = slopPx}) {
    final at = _at;
    if (at != null && (event is! PointerMoveEvent || (event.localPosition - at).distance >= slop)) cancel();
  }

  void cancel() {
    _timer?.cancel();
    _at = null;
  }
}

Future<bool> showPasteMenu(BuildContext context, RenderBox canvas, Offset at) async {
  final overlay = Navigator.of(context).overlay!.context.findRenderObject()! as RenderBox;
  final anchor = canvas.localToGlobal(at, ancestor: overlay);
  final paste = await showMenu<bool>(
    context: context,
    position: RelativeRect.fromSize(anchor & Size.zero, overlay.size),
    popUpAnimationStyle: AnimationStyle.noAnimation,
    items: const [
      PopupMenuItem(value: true, height: 48, child: Row(children: [
        Icon(Icons.content_paste), SizedBox(width: 12), Text('Paste'),
      ])),
    ],
  );
  return paste == true;
}
