import 'package:flutter/widgets.dart';

import '../canvas/render/frame_owner.dart';
import '../screens/canvas_controls.dart' show CanvasTopBar;
import '../screens/canvas_layout.dart';
import '../settings.dart';
import 'canvas_host.dart';

class CanvasViewOptions {
  CanvasViewOptions(this._host, {required this.canvasIdHex});

  final CanvasHost _host;
  final String? Function() canvasIdHex;

  final _toolbar = GlobalKey();
  final _titleText = TextPainter(maxLines: 1);
  bool _backHidden = false;
  bool _settingsHidden = false;
  ToolPosition? _localToolPosition;

  void strokeStarted() {
    if (_host.settings.keepHeaderHidden) _backHidden = _settingsHidden = true;
  }

  void setLayout(CanvasLayout layout) {
    _backHidden = _settingsHidden = false;
    _host.keep(_host.settings.withLayout(layout));
  }

  ToolPosition get toolPosition =>
      _localToolPosition ?? _host.settings.effectivePosition(canvasIdHex: canvasIdHex());

  ToolPosition? get toolPositionOverride {
    final idHex = canvasIdHex();
    return idHex == null ? _localToolPosition : _host.settings.perCanvasPositions[idHex];
  }

  Future<void> setToolPosition(ToolPosition? position) async {
    final idHex = canvasIdHex();
    if (idHex == null) {
      _localToolPosition = position;
      _host.frames.changed(FrameReason.tools);
      return;
    }
    final saved = _host.prefs.setCanvasToolPosition(idHex, position);
    _host.frames.changed(FrameReason.tools);
    await saved;
  }

  ZoomGaugePosition gaugePosition(ToolPosition toolbar) =>
      (_host.settings.zoomGaugePosition ?? (Directionality.of(_host.context()) == TextDirection.rtl
          ? ZoomGaugePosition.left : ZoomGaugePosition.right)).availableWith(toolbar);

  void setGaugePosition(ZoomGaugePosition position) =>
      _host.keep(_host.settings.copyWith(zoomGaugePosition: position));

  void remeasure() {
    if (_host.compact) return _host.ink.followCanvasTop(0);
    final box = _toolbar.currentContext?.findRenderObject() as RenderBox?;
    if (box == null || !box.hasSize) return;
    _host.ink.followCanvasTop(box.localToGlobal(Offset(0, box.size.height)).dy);
  }

  double titleWidth(BuildContext context, String title, {required bool back}) {
    _titleText
      ..text = TextSpan(text: title, style: CanvasTopBar.titleStyle(context))
      ..textDirection = Directionality.of(context)
      ..textScaler = MediaQuery.textScalerOf(context)
      ..layout();
    return CanvasTopBar.titleWidth(_titleText.width, back: back);
  }

  void dispose() => _titleText.dispose();

  Widget topBar(
    CanvasChromeLayout layout, {
    required String title,
    required VoidCallback? onBack,
    required VoidCallback? onRename,
    required VoidCallback onMore,
    required VoidCallback onBookmarks,
    required VoidCallback onCopyArea,
    required VoidCallback onSearch,
    required VoidCallback onAssistant,
    required VoidCallback onEmbeds,
    required VoidCallback? onPages,
    required VoidCallback onHelp,
  }) {
    final hides = _host.settings.keepHeaderHidden;
    return Positioned(
      top: 0, left: 0, right: 0,
      child: _host.quiet(CanvasTopBar(
        cardKey: _toolbar,
        insets: EdgeInsets.fromLTRB(layout.leftSafe, layout.topSafe, layout.rightSafe, layout.headerBottomPadding),
        shortcuts: layout.headerShortcuts,
        topDock: layout.toolPosition == ToolPosition.top,
        windowControls: layout.windowControls,
        onBookmarks: onBookmarks,
        onCopyArea: onCopyArea,
        onSearch: onSearch,
        onAssistant: onAssistant,
        onEmbeds: onEmbeds,
        onPages: onPages,
        onHelp: onHelp,
        title: title,
        onBack: onBack,
        onRename: onRename,
        onRevealBack: hides && _backHidden
            ? () {
                _backHidden = false;
                _host.frames.changed(FrameReason.tools);
              }
            : null,
        onRevealSettings: hides && _settingsHidden
            ? () {
                _settingsHidden = false;
                _host.frames.changed(FrameReason.tools);
              }
            : null,
        onMore: onMore,
      )),
    );
  }
}
