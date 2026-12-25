import 'package:flutter/widgets.dart';

import '../canvas/render/frame_owner.dart';
import '../screens/bookmarks_sheet.dart';
import 'canvas_host.dart';

class CanvasBookmarks {
  CanvasBookmarks(this._host, {required this.open, required this.isOpen});

  final CanvasHost _host;
  final VoidCallback open;
  final bool Function() isOpen;

  final _nameFocus = FocusNode(debugLabel: 'bookmark name');

  late List<String> names = _readNames();

  List<String> _readNames() => [for (final b in _host.engine.bookmarks()) b.name];

  void reread() => names = _readNames();

  void jump(int index) => _host.navigate(() => _host.controller.jumpToBookmark(index));

  void add() => show(focusName: true);

  void show({bool focusName = false}) {
    open();
    if (focusName) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (_host.mounted() && isOpen()) _nameFocus.requestFocus();
      });
    }
  }

  String? _changed(String? error) {
    if (error == null && _host.mounted()) {
      reread();
      _host.frames.changed(FrameReason.tools);
    }
    return error;
  }

  Widget panel() => bookmarksSection(
    loadBookmarks: _host.engine.bookmarks,
    nameFocus: _nameFocus,
    onSaveBookmark: (name) => _changed(_host.controller.saveBookmark(name)),
    onRenameBookmark: (index, newName) => _changed(_host.controller.renameBookmark(index, newName)),
    onDeleteBookmark: (index) {
      if (_host.controller.deleteBookmark(index)) _changed(null);
    },
    onJumpBookmark: jump,
  );

  void dispose() => _nameFocus.dispose();
}
