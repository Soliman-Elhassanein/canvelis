import 'package:canvelis/main.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/controller_sequences.dart';
import 'support/memory_store.dart';
import 'support/recording_engine.dart';

/// Rewrites the fixtures instead of comparing. Only for an intended change of engine calls.
const _write = String.fromEnvironment('SEQUENCES_WRITE') == '1';

const _provenance = 'Recorded from CanvasScreen through RecordingEngine (test/support/recording_engine.dart) '
    'by test/controller_sequences_test.dart, before any command moved into CanvasController: the screen '
    'called the bridge one-to-one through RustEngine. Rewrite only for an intended change of engine calls: '
    'flutter test test/controller_sequences_test.dart --dart-define=SEQUENCES_WRITE=1';

const _settings = DeviceSettings(
  penPopupShown: true,
  defaultToolPosition: ToolPosition.left,
  seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
);

/// The settings the screen opens with, for replaying the opening calls.
Map<String, Object?> _openArgs(DeviceSettings s) => {
  'selectMode': s.selectMode.name,
  'pen': [s.penColor, s.penWidth],
  'highlighter': [s.highlighterColor, s.highlighterWidth],
  'smoothing': s.penSmoothing,
  'prediction': s.penPrediction,
};

class _Screen {
  _Screen(this.tester);

  final WidgetTester tester;
  final sequence = Sequence();
  RecordingEngine? engine;

  Future<void> open({DeviceSettings settings = _settings}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(1440, 900);
    addTearDown(tester.view.reset);
    sequence.step('open', _openArgs(settings));
    await tester.pumpWidget(MaterialApp(home: CanvasScreen(
      inkLayer: false,
      settings: settings,
      onUpdateSettings: (next) async => next,
      engine: (inner) => engine = RecordingEngine(inner, sequence),
      autosave: NotedAutosave(sequence.add),
    )));
    await tester.pump();
  }

  Future<void> stroke(String action, List<Offset> points) async {
    sequence.step(action, {'points': [for (final p in points) [p.dx, p.dy]]});
    final gesture = await tester.startGesture(points.first, kind: PointerDeviceKind.mouse);
    await tester.pump();
    for (final p in points.skip(1)) {
      await gesture.moveTo(p);
      await tester.pump();
    }
    await gesture.up();
    await tester.pump();
  }

  Future<void> tap(String action, Finder target, [Map<String, Object?> args = const {}]) async {
    sequence.step(action, args);
    await tester.tap(target);
    await tester.pump();
  }

  Future<void> key(String action, LogicalKeyboardKey key,
      {bool control = false, bool shift = false, bool alt = false, Map<String, Object?> args = const {}}) async {
    sequence.step(action, args);
    final held = [
      if (control) LogicalKeyboardKey.controlLeft,
      if (shift) LogicalKeyboardKey.shiftLeft,
      if (alt) LogicalKeyboardKey.altLeft,
    ];
    for (final k in held) {
      await tester.sendKeyDownEvent(k);
    }
    await tester.sendKeyEvent(key);
    for (final k in held.reversed) {
      await tester.sendKeyUpEvent(k);
    }
    await tester.pump();
  }

  /// Picks [item] from the zoom gauge's View menu.
  Future<void> viewMenu(String action, String item, [Map<String, Object?> args = const {}]) async {
    sequence.step('openViewMenu');
    await tester.tap(find.byKey(const ValueKey('gauge-menu')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tap(action, find.text(item).last, args);
    await tester.pump(const Duration(milliseconds: 400));
  }

  Future<void> wait(String action, Duration duration) async {
    sequence.step(action, {'ms': duration.inMilliseconds});
    await tester.pump(duration);
  }

  Future<void> close() async {
    sequence.step('close');
    await tester.pumpWidget(const SizedBox.shrink());
    await tester.pump();
  }

  void check(String scenario) {
    expect(engine!.callsWhilePainting, isEmpty, reason: 'the engine was called while painting');
    if (_write) {
      sequence.write(scenario, _provenance);
      return;
    }
    final expected = Sequence.read(scenario).steps;
    final actual = sequence.steps;
    for (var i = 0; i < expected.length && i < actual.length; i++) {
      expect('${actual[i].action}: ${actual[i].calls.join('\n')}', '${expected[i].action}: ${expected[i].calls.join('\n')}',
          reason: '$scenario step $i (${expected[i].action})');
    }
    expect(actual.length, expected.length, reason: '$scenario step count');
  }
}

/// The engine clipboard outlives a canvas, so every scenario starts with one copied stroke instead of
/// whatever the scenario before it left.
void _fillClipboard() {
  core.loadScene(seed: BigInt.zero, strokes: 0);
  core.setTool(tool: core.Tool.draw);
  core.pointerDown(id: BigInt.one, x: 100, y: 100, tUs: BigInt.zero);
  core.pointerMove(id: BigInt.one, x: 200, y: 100, tUs: BigInt.from(1000));
  core.pointerUp(id: BigInt.one, tUs: BigInt.from(2000));
  core.finishStroke();
  core.setTool(tool: core.Tool.select);
  core.pointerDown(id: BigInt.two, x: 150, y: 100, tUs: BigInt.from(3000));
  core.pointerUp(id: BigInt.two, tUs: BigInt.from(4000));
  core.finishStroke();
  if (!core.copySelection()) throw StateError('the clipboard stroke was not selected');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  Future<void> scenario(WidgetTester tester, String name, Future<void> Function(_Screen screen) body,
      {void Function()? canvas}) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await tester.pumpWidget(const SizedBox.shrink());
      _fillClipboard();
      core.loadScene(seed: BigInt.zero, strokes: 0);
      canvas?.call();
      final screen = _Screen(tester);
      await body(screen);
      await screen.close();
      screen.check(name);
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  }

  const across = [Offset(600, 400), Offset(700, 400), Offset(800, 400)];
  const below = [Offset(600, 600), Offset(700, 620), Offset(800, 600)];

  testWidgets('pen strokes and brush changes', (tester) => scenario(tester, 'pen', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.tap('toggleToolControls', find.byTooltip('Pen'), {'tool': 'draw'});
    await s.tap('setBrush', find.byTooltip('Red'), {'color': 'Red'});
    await s.tap('setBrush', find.byTooltip('1.5 px'), {'width': '1.5 px'});
    await s.stroke('stroke', below);
  }));

  testWidgets('highlighter strokes', (tester) => scenario(tester, 'highlighter', (s) async {
    await s.open();
    await s.tap('switchTool', find.byTooltip('Highlighter'), {'tool': 'highlight'});
    await s.stroke('stroke', across);
    await s.tap('toggleToolControls', find.byTooltip('Highlighter'), {'tool': 'highlight'});
    await s.tap('setBrush', find.byTooltip('Blue'), {'color': 'Blue'});
    await s.stroke('stroke', below);
    await s.key('shortcutTool', LogicalKeyboardKey.keyP, args: {'tool': 'draw'});
  }));

  testWidgets('erasing', (tester) => scenario(tester, 'erase', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.stroke('stroke', below);
    await s.tap('switchTool', find.byTooltip('Eraser'), {'tool': 'erasePart'});
    await s.stroke('stroke', const [Offset(700, 350), Offset(700, 450)]);
    await s.tap('toggleToolControls', find.byTooltip('Eraser'), {'tool': 'erasePart'});
    await s.tap('setEraserMode', find.text('Erase stroke').last, {'tool': 'eraseStroke'});
    await s.stroke('stroke', const [Offset(700, 560), Offset(700, 660)]);
  }));

  testWidgets('selecting, the hand and tool keys', (tester) => scenario(tester, 'select', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.tap('switchTool', find.byTooltip('Select'), {'tool': 'select'});
    await s.stroke('stroke', const [Offset(700, 400)]);
    await s.key('escape', LogicalKeyboardKey.escape);
    await s.stroke('stroke', const [Offset(560, 360), Offset(840, 360), Offset(840, 440), Offset(560, 440), Offset(560, 361)]);
    await s.tap('hand', find.byTooltip('Hand'));
    await s.key('shortcutTool', LogicalKeyboardKey.keyS, args: {'tool': 'select'});
    await s.tap('toggleToolControls', find.byTooltip('Select'), {'tool': 'select'});
    await s.tap('setSelectMode', find.text('Rectangle').last, {'mode': 'rectangle'});
    await s.stroke('stroke', const [Offset(560, 360), Offset(840, 440)]);
    await s.key('shortcutTool', LogicalKeyboardKey.keyE, args: {'tool': 'erasePart'});
  }));

  testWidgets('dragging a selection', (tester) => scenario(tester, 'drag', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.tap('switchTool', find.byTooltip('Select'), {'tool': 'select'});
    await s.stroke('stroke', const [Offset(700, 400)]);
    await s.stroke('stroke', const [Offset(700, 400), Offset(720, 450), Offset(760, 500)]);
    await s.stroke('stroke', const [Offset(300, 200)]);
  }));

  testWidgets('clipboard and keyboard selection commands', (tester) => scenario(tester, 'clipboard', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.tap('switchTool', find.byTooltip('Select'), {'tool': 'select'});
    await s.stroke('stroke', const [Offset(700, 400)]);
    await s.key('copy', LogicalKeyboardKey.keyC, control: true);
    await s.key('paste', LogicalKeyboardKey.keyV, control: true);
    await s.key('duplicate', LogicalKeyboardKey.keyD, control: true);
    await s.key('nudge', LogicalKeyboardKey.arrowRight, args: {'dx': 1.0, 'dy': 0.0});
    await s.key('nudge', LogicalKeyboardKey.arrowDown, shift: true, args: {'dx': 0.0, 'dy': 10.0});
    await s.key('resize', LogicalKeyboardKey.bracketRight, args: {'px': 1.0});
    await s.key('resize', LogicalKeyboardKey.bracketLeft, shift: true, args: {'px': -10.0});
    await s.key('cut', LogicalKeyboardKey.keyX, control: true);
    await s.key('cut', LogicalKeyboardKey.keyX, control: true);
    await s.key('paste', LogicalKeyboardKey.keyV, control: true);
    await s.tap('cloneButton', find.byTooltip('Clone (Ctrl+D)'));
    await s.tap('copyButton', find.byTooltip('Copy (Ctrl+C)'));
    await s.tap('deleteButton', find.byTooltip('Delete (Del)'));
    await s.key('delete', LogicalKeyboardKey.delete);
    await s.key('copy', LogicalKeyboardKey.keyC, control: true);
  }));

  testWidgets('restyling selected ink', (tester) => scenario(tester, 'restyle', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.tap('switchTool', find.byTooltip('Select'), {'tool': 'select'});
    await s.stroke('stroke', const [Offset(700, 400)]);
    await s.tap('openRestyle', find.byTooltip('Pen'), {'tool': 'draw'});
    await s.tap('restyle', find.byTooltip('Red'), {'color': 'Red'});
    await s.tap('restyle', find.byTooltip('Blue'), {'color': 'Blue'});
    await s.tap('openRestyle', find.byTooltip('Pen'), {'tool': 'draw'});
  }));

  testWidgets('undo and redo', (tester) => scenario(tester, 'history', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.stroke('stroke', below);
    await s.tap('undo', find.byTooltip('Undo'));
    await s.key('undo', LogicalKeyboardKey.keyZ, control: true);
    await s.key('undo', LogicalKeyboardKey.keyZ, control: true);
    await s.tap('redo', find.byTooltip('Redo'));
    await s.key('redo', LogicalKeyboardKey.keyZ, control: true, shift: true);
    await s.key('redo', LogicalKeyboardKey.keyZ, control: true, shift: true);
  }));

  testWidgets('view commands', (tester) => scenario(tester, 'view', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.viewMenu('zoomStep', 'Zoom in', {'factor': 1.5});
    await s.viewMenu('zoomStep', 'Zoom out', {'factor': 1 / 1.5});
    await s.viewMenu('home', 'Home');
    await s.viewMenu('fitAll', 'Fit everything');
    await s.viewMenu('viewBack', 'Previous view');
    await s.key('fitAll', LogicalKeyboardKey.digit0, control: true);
    await s.key('viewBack', LogicalKeyboardKey.arrowLeft, alt: true);
    await s.key('stepPage', LogicalKeyboardKey.pageDown, args: {'delta': 1});
    await s.tap('minimap', find.byKey(const ValueKey('minimap-surface')));
  }));

  testWidgets('page jumps', (tester) => scenario(tester, 'pages', canvas: () {
    core.newConfiguredCanvas(config: const core.NewCanvasConfig(
      spaceKind: core.SpaceKind.pages,
      pageWidthMm: 210,
      pageHeightMm: 297,
      infiniteZoom: false,
      defaultPaper: core.PaperSpecOut(
        pattern: core.PaperPattern.grid,
        paperColor: 0xFFFDF6E3,
        basePattern: core.PaperPattern.grid,
        spacingMm: 8.0,
        marginEnabled: false,
        marginMm: 25.0,
        lineColor: 0xFFCBD5E1,
        imageCoverFit: false,
      ),
      cover: core.CoverSpecOut(hasCover: false, builtInDesign: 0, showTitle: false),
      assets: [],
    ));
    core.addPage(afterActive: false);
    core.addPage(afterActive: false);
  }, (s) async {
    await s.open();
    core.jumpToPage(index: 0, fitMode: 1);
    await s.tester.pump();
    await s.key('stepPage', LogicalKeyboardKey.pageDown, args: {'delta': 1});
    await s.key('stepPage', LogicalKeyboardKey.pageUp, args: {'delta': -1});
    await s.key('stepPage', LogicalKeyboardKey.pageUp, args: {'delta': -1});
    await s.key('stepPage', LogicalKeyboardKey.pageUp, args: {'delta': -1});
    await s.key('stepPage', LogicalKeyboardKey.pageDown, args: {'delta': 1});
    await s.viewMenu('fitPage', 'Fit page');
    await s.viewMenu('fitWidth', 'Fit width');
    await s.viewMenu('home', 'Home');
  }));

  testWidgets('autosave after strokes, undo and leaving', (tester) => scenario(tester, 'autosave', (s) async {
    await s.open();
    await s.stroke('stroke', across);
    await s.wait('wait', const Duration(milliseconds: 500));
    await s.stroke('stroke', below);
    await s.wait('wait', const Duration(milliseconds: 1100));
    await s.key('undo', LogicalKeyboardKey.keyZ, control: true);
    await s.wait('wait', const Duration(milliseconds: 1100));
    await s.stroke('stroke', across);
  }));
}
