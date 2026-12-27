import 'package:flutter/widgets.dart';

import '../canvas/render/frame_owner.dart';
import '../screens/bookmarks_sheet.dart';
import 'canvas_host.dart';

class CanvasBookmarks {
  CanvasBookmarks(this._host, {required this.show, required this.close});

  final CanvasHost _host;
  final VoidCallback show;
  final VoidCallback close;
  late List<String> names = _readNames();

  List<String> _readNames() => [for (final b in _host.engine.bookmarks()) b.name];

  void reread() => names = _readNames();

  void jump(int index) {
    close();
    _host.navigate(() => _host.controller.jumpToBookmark(index));
  }

  void add({bool announce = false}) {
    final taken = _readNames().map((name) => name.toLowerCase()).toSet();
    var number = 1;
    while (taken.contains('bookmark $number')) {
      number++;
    }
    final name = 'Bookmark $number';
    final error = _changed(_host.controller.saveBookmark(name));
    if (error != null || announce) _host.toasts.show(error ?? '$name saved');
  }

  String? _changed(String? error) {
    if (error == null && _host.mounted()) {
      reread();
      _host.frames.changed(FrameReason.tools);
    }
    return error;
  }

  Widget panel(VoidCallback home) => BookmarksSection(
    items: _host.engine.bookmarks(),
    onHome: () {
      close();
      home();
    },
    onRenameBookmark: (index, newName) => _changed(_host.controller.renameBookmark(index, newName)),
    onDeleteBookmark: (index) {
      if (_host.controller.deleteBookmark(index)) _changed(null);
    },
    onJumpBookmark: jump,
  );
}
