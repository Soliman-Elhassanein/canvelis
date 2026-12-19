import 'dart:async';

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/semantics.dart' show SemanticsService;
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';

/// Tells screen reader users what just happened. On Linux the app's accessibility channel speaks
/// it; elsewhere Flutter does, or, where it can't, a live region repeats it ([text]).
class LiveAnnouncer extends ChangeNotifier {
  static const _channel = MethodChannel('canvelis/accessibility');

  /// What the live region says now; empty while it says nothing.
  String text = '';
  int _revision = 0;
  bool _disposed = false;

  void announce(BuildContext context, String text) {
    if (defaultTargetPlatform == TargetPlatform.linux) {
      unawaited(_announceOnLinux(context, text));
    } else {
      _announceThroughFlutter(context, text);
    }
  }

  Future<void> _announceOnLinux(BuildContext context, String text) async {
    if (!await _sendOnLinux(text) && context.mounted) _announceThroughFlutter(context, text);
  }

  Future<bool> _sendOnLinux(String text) async {
    try {
      return await _channel.invokeMethod<bool>('announce', text) == true;
    } on Exception {
      return false;
    }
  }

  /// A live region speaks only when its text changes, so the same text twice is cleared for a frame
  /// in between.
  void _announceThroughFlutter(BuildContext context, String text) {
    if (defaultTargetPlatform != TargetPlatform.android && MediaQuery.supportsAnnounceOf(context)) {
      unawaited(SemanticsService.sendAnnouncement(View.of(context), text, Directionality.of(context)));
    } else if (this.text != text) {
      _revision++;
      _say(text);
    } else {
      final revision = ++_revision;
      _say('');
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!_disposed && _revision == revision) _say(text);
      });
    }
  }

  void _say(String text) {
    this.text = text;
    notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// The live region of a [LiveAnnouncer], a single invisible pixel at the top left of a [Stack].
class LiveRegion extends StatelessWidget {
  const LiveRegion({super.key, required this.text});

  final String text;

  @override
  Widget build(BuildContext context) => Positioned(
    top: 0,
    left: 0,
    child: Semantics(
      container: true,
      liveRegion: true,
      label: text,
      child: const SizedBox(width: 1, height: 1),
    ),
  );
}
