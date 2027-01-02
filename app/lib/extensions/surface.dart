import 'dart:async';

import 'package:flutter/material.dart';

import '../canvas/app/canvas_session.dart';
import '../canvas/app/map_registry.dart';
import '../canvas/app/map_requests.dart';
import '../embeds/native_map_preview.dart';
import '../keyboard_shortcuts.dart';
import '../kit/buttons.dart';
import '../kit/dialog.dart';
import 'contract.dart';
import 'host.dart';
import 'panel.dart';

typedef ExtensionAction = ({String id, String label, VoidCallback run});

final class ExtensionSurface implements ExtensionCanvas {
  ExtensionSurface({
    required this.host,
    required this.id,
    required this._context,
    required this._refresh,
    required this._maps,
    required this._selection,
    required this._ready,
    this._beforeReview,
    required this._notice,
  }) {
    host.addListener(_changed);
    host.attach(this);
  }

  final ExtensionHost host;
  @override
  final String? id;
  final BuildContext Function() _context;
  final VoidCallback _refresh;
  final MapRegistry Function() _maps;
  final MapSelection? Function() _selection;
  final bool Function() _ready;
  final VoidCallback? _beforeReview;
  final ValueChanged<String> _notice;
  final _panelKey = GlobalKey();
  (ExtensionPackage, ExtensionPanel)? _panel;
  MapSelection? _lastSelection;
  Map<int, BigInt>? _revisions;
  bool _closed = false;
  bool _reviewing = false;
  Map<String, List<StoredKey>>? _overrides;
  Map<SingleActivator, VoidCallback> _bindings = const {};

  @override
  MapSelection? get selection => _selection();

  BuildContext? get panelContext => _panelKey.currentContext;

  void _changed() {
    _overrides = null;
    if (_panel case (final package, final panel) when !package.panels.contains(panel)) _panel = null;
    _refresh();
  }

  void close() {
    _closed = true;
    host.removeListener(_changed);
    host.detach(this);
    _panel = null;
  }

  void follow(Map<int, BigInt> revisions) {
    final selected = _selection();
    if (_lastSelection != selected) {
      _lastSelection = selected;
      host.tell(ExtensionEvent.selectionChanged);
    }
    final previous = _revisions;
    _revisions = revisions;
    if (selected == null) return;
    final before = previous?[selected.map];
    final after = revisions[selected.map];
    if (before != null && after != null && before != after) host.tell(ExtensionEvent.mapChanged);
  }

  Map<SingleActivator, VoidCallback> shortcuts(Map<String, List<StoredKey>> overrides) {
    if (!identical(overrides, _overrides)) {
      _overrides = overrides;
      _bindings = host.shortcuts(overrides);
    }
    return _bindings;
  }

  List<ExtensionAction> actions([ExtensionMenu? menu]) => [
    for (final package in host.packages) ...[
      for (final command in package.commands)
        if (menu == null || command.menus.contains(menu))
          (
            id: '${package.id}/${command.id}',
            label: '${command.title} · ${package.name}',
            run: host.callback(package, command.id),
          ),
      if (menu == ExtensionMenu.more)
        for (final panel in package.panels)
          (
            id: '${package.id}/panel/${panel.id}',
            label: panel.title,
            run: () {
              if (_closed || !package.panels.contains(panel) || !_ready()) return;
              _panel = (package, panel);
              _refresh();
            },
          ),
    ],
  ];

  bool dismiss() {
    if (_panel == null) return false;
    _panel = null;
    _refresh();
    return true;
  }

  Widget? panel(int count) {
    final shown = _panel;
    if (shown == null) return null;
    final (package, panel) = shown;
    return Positioned.fill(
      child: SafeArea(
        minimum: const EdgeInsets.all(12),
        child: Align(
          alignment: Alignment.centerRight,
          child: SizedBox(
            key: _panelKey,
            width: 320,
            child: ExtensionPanelCard(
              key: ObjectKey(panel),
              host: host,
              package: package,
              panel: panel,
              selection: _selection() != null ? 'Map branch selected' : count == 0 ? 'Nothing selected' : '$count selected',
              close: dismiss,
            ),
          ),
        ),
      ),
    );
  }

  @override
  MapClient? open(Set<MapGrant> grants, {required bool settle}) {
    if (_closed || settle && (_reviewing || !_ready())) return null;
    return _maps().open(grants, branch: grants.contains(MapGrant.read) ? _selection() : null);
  }

  @override
  void notice(String text) {
    if (!_closed) _notice(text);
  }

  @override
  Future<MapResult<MapTopicRef>> review(String extension, MapPreview preview, Future<void> stopped) async {
    if (_closed || _reviewing || preview.topics.isEmpty) return const MapResult(MapStatus.refused);
    final context = _context();
    if (ModalRoute.of(context)?.isCurrent != true) return const MapResult(MapStatus.busy);
    _beforeReview?.call();
    final navigator = Navigator.of(context);
    final session = _maps().session;
    final route = DialogRoute<bool>(
      context: context,
      builder: (context) => KitDialog(
        title: Text('Map preview · $extension'),
        scrollable: true,
        content: SizedBox(width: 460, child: NativeMapPreview(preview)),
        actions: [
          KitAction('Cancel', () => Navigator.pop(context, false)),
          KitAction('Apply', () => Navigator.pop(context, true), tone: KitTone.filled),
        ],
      ),
    );
    _reviewing = true;
    try {
      unawaited(stopped.then((_) {
        if (route.isActive) navigator.removeRoute(route);
      }));
      final apply = await navigator.push(route);
      if (_closed || apply != true || preview.topics.isEmpty) {
        preview.cancel();
        return const MapResult(MapStatus.cancelled);
      }
      final result = session.accept(preview);
      if (result.status != MapStatus.applied) notice(mapRefusal(result.status));
      return result;
    } finally {
      _reviewing = false;
    }
  }
}
