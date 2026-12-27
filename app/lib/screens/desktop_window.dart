import 'dart:async';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../theme/brand.dart';
import '../theme/endless_sheet.dart';

const _window = OptionalMethodChannel('canvelis/window');

class DesktopWindow extends StatefulWidget {
  const DesktopWindow({super.key, required this.child});

  final Widget child;

  static Widget wrap(Widget child) => !kIsWeb &&
      (defaultTargetPlatform == TargetPlatform.linux || defaultTargetPlatform == TargetPlatform.windows)
      ? DesktopWindow(child: child) : child;

  static bool present(BuildContext context) => context.findAncestorWidgetOfExactType<DesktopWindow>() != null;

  static Widget? dragArea(BuildContext context) => !present(context) ? null : GestureDetector(
    behavior: HitTestBehavior.opaque,
    excludeFromSemantics: true,
    onPanStart: (_) => move(),
    onDoubleTap: maximize,
  );

  static void move() => unawaited(_window.invokeMethod<void>('move'));
  static void maximize() => unawaited(_window.invokeMethod<void>('maximize'));

  @override
  State<DesktopWindow> createState() => _DesktopWindowState();
}

class _DesktopWindowState extends State<DesktopWindow> {
  BrandTokens? _colors;
  final maximized = ValueNotifier(false);
  int headers = 0;
  bool? _integrated;

  @override
  void initState() {
    super.initState();
    _window.setMethodCallHandler((call) async {
      if (mounted && call.method == 'maximized') maximized.value = call.arguments == true;
    });
    syncHeader();
  }

  void syncHeader() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      final integrated = mounted && headers > 0;
      if (_integrated == integrated) return;
      _integrated = integrated;
      unawaited(_window.invokeMethod<void>('integrate', integrated));
    });
  }

  @override
  void dispose() {
    _window.setMethodCallHandler(null);
    maximized.dispose();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final colors = BrandTokens.of(context);
    if (_colors == colors) return;
    _colors = colors;
    unawaited(_setIcon(colors));
  }

  Future<void> _setIcon(BrandTokens colors) async {
    final recorder = ui.PictureRecorder();
    EndlessSheetPainter(colors: colors).paint(Canvas(recorder), const Size.square(128));
    final picture = recorder.endRecording();
    final image = await picture.toImage(128, 128);
    picture.dispose();
    final data = await image.toByteData(format: ui.ImageByteFormat.rawStraightRgba);
    image.dispose();
    if (mounted && _colors == colors && data != null) {
      await _window.invokeMethod<void>('icon', Uint8List.sublistView(data));
    }
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

class DesktopWindowButtons extends StatefulWidget {
  const DesktopWindowButtons({super.key});

  static const width = 160.0;

  @override
  State<DesktopWindowButtons> createState() => _DesktopWindowButtonsState();
}

class _DesktopWindowButtonsState extends State<DesktopWindowButtons> {
  late final _DesktopWindowState _owner;

  @override
  void initState() {
    super.initState();
    _owner = context.findAncestorStateOfType<_DesktopWindowState>()!;
    _owner.headers++;
    _owner.syncHeader();
  }

  @override
  void dispose() {
    _owner.headers--;
    _owner.syncHeader();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final t = BrandTokens.of(context);
    Widget button(String label, IconData icon, VoidCallback action) => IconButton(
      tooltip: label,
      icon: Icon(icon, size: 17, semanticLabel: label),
      color: t.ink,
      onPressed: action,
    );
    return Material(
      color: t.surface,
      child: SizedBox(width: DesktopWindowButtons.width, height: 48, child: Row(children: [
        SizedBox(height: 22, child: VerticalDivider(width: 16, color: t.line)),
        button('Minimize', Icons.remove, () => _window.invokeMethod<void>('minimize')),
        ValueListenableBuilder(
          valueListenable: _owner.maximized,
          builder: (_, maximized, _) => button(maximized ? 'Restore' : 'Maximize',
              maximized ? Icons.filter_none : Icons.crop_square, DesktopWindow.maximize),
        ),
        button('Close window', Icons.close, () => _window.invokeMethod<void>('close')),
      ])),
    );
  }
}
