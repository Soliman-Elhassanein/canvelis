import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas_prefs.dart';
import 'package:canvelis/embeds/image_actions.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/screens/canvas_pulls.dart';
import 'package:canvelis/screens/hold_to_paste.dart';
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/screens/pages_panel.dart' show PullToAddPageIndicator;
import 'package:canvelis/screens/tool_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, FloatingEmbedOut, FloatingState, MinimapSnapshot, Tool;
import 'package:flutter/gestures.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/fake_engine.dart';

void main() {
  group('CanvasPrefs', () {
    late List<DeviceSettings> saved;
    var highlighter = false;
    CanvasPrefs prefs({bool enqueue = false, DeviceSettings start = const DeviceSettings()}) {
      saved = [];
      highlighter = false;
      Future<void> write(DeviceSettings next) async => saved.add(next);
      return CanvasPrefs(start,
          highlighting: () => highlighter,
          writers: () => enqueue ? (enqueue: write, update: null) : (enqueue: null, update: write));
    }

    testWidgets('a brush drag is saved once, 400 ms after its last change', (tester) async {
      final p = prefs();
      p.setBrush(0xFF112233, 3);
      await tester.pump(const Duration(milliseconds: 300));
      p.setBrush(0xFF112233, 5);
      await tester.pump(const Duration(milliseconds: 399));
      expect(saved, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(saved.single.penWidth, 5);
    });

    testWidgets('a waiting brush save happens on leaving, and only once', (tester) async {
      final p = prefs();
      p.setSmoothing(2);
      expect(p.settings.penSmoothing, 1, reason: 'clamped');
      p.saveWaitingBrushes();
      await tester.pump(const Duration(seconds: 1));
      p.dispose();
      expect(saved, hasLength(1));
    });

    test('brush changes go to the tool in use', () async {
      final p = prefs();
      highlighter = true;
      p.setBrush(0xFF445566, 20);
      p.setPrediction(false);
      expect((p.settings.highlighterColor, p.settings.highlighterWidth, p.settings.highlighterPrediction),
          (0xFF445566, 20, false));
      expect(p.settings.penWidth, const DeviceSettings().penWidth);
      await Future<void>.delayed(Duration.zero);
      expect(saved, hasLength(1), reason: 'prediction saves at once, the drag after its pause');
    });

    test('saved colors stop at their limit and swap or go away', () {
      final p = prefs();
      final start = [for (final (_, value) in p.brushPresets.colors) value];
      var added = 0;
      while (p.addColor(0xFF000000 + added + 1)) {
        added++;
      }
      expect(start.length + added, BrushPresets.savedColorLimit);
      expect(p.brushColor, 0xFF000000 + added);
      final full = [for (final (_, value) in p.brushPresets.colors) value];
      expect(p.moveColor(0, 1), isTrue);
      expect([for (final (_, value) in p.brushPresets.colors) value].take(2), [full[1], full[0]]);
      expect(p.moveColor(0, null), isTrue);
      expect(p.brushPresets.colors, hasLength(full.length - 1));
      expect(p.moveColor(99, 0), isFalse);
    });

    test('a size is saved once', () {
      final p = prefs();
      p.setBrush(p.brushColor, 7.5);
      final sizes = p.brushPresets.sizes.length;
      expect(p.addSize(), sizes < BrushPresets.savedSizeLimit);
      expect(p.addSize(), isFalse);
    });

    test('new settings from outside keep what the canvas changed', () {
      final p = prefs();
      p.setBrush(0xFF010203, 9);
      p.adopt(const DeviceSettings(palmRejection: true, penWidth: 1));
      expect((p.settings.palmRejection, p.settings.penWidth, p.settings.penColor), (true, 9, 0xFF010203));
    });

    test('a hint is open until dismissed, and only where settings save', () async {
      final p = prefs();
      expect(p.hintOpen('pinchExit'), isTrue);
      expect(p.dismissHint('pinchExit'), isTrue);
      expect(p.hintOpen('pinchExit'), isFalse);
      expect(p.dismissHint('pinchExit'), isFalse);
      await Future<void>.delayed(Duration.zero);
      expect(saved.single.seenHints, {'pinchExit'});
      final unsaved = CanvasPrefs(const DeviceSettings(),
          highlighting: () => false, writers: () => (enqueue: null, update: null));
      expect(unsaved.hintOpen('pinchExit'), isFalse);
    });

    test('a failed save is logged and the next one still runs', () async {
      var calls = 0;
      final p = CanvasPrefs(const DeviceSettings(), highlighting: () => false, writers: () => (
        enqueue: null,
        update: (next) async {
          if (calls++ == 0) throw StateError('disk full');
        },
      ));
      await p.keep(p.settings.copyWith(minimapVisible: false));
      await p.keep(p.settings.copyWith(minimapVisible: true));
      expect(calls, 2);
    });

    test('the toolbar position of a canvas is set and cleared', () async {
      final p = prefs();
      await p.setCanvasToolPosition('ab', ToolPosition.left);
      expect(p.settings.perCanvasPositions, {'ab': ToolPosition.left});
      await p.setCanvasToolPosition('ab', null);
      expect(p.settings.perCanvasPositions, isEmpty);
    });
  });

  group('PagePull', () {
    PagePull pull() => PagePull()..lastBottomY = 900;

    test('dragging the last page above the bottom grows the pull, and letting go far enough adds a page', () {
      final p = pull();
      p.step(0, -100, active: true, viewportHeight: 900, handPanning: false);
      expect(p.overscrollPx, 76, reason: 'only the part past 876 px counts');
      p.step(0, -200, active: true, viewportHeight: 900, handPanning: false);
      expect(p.overscrollPx, PullToAddPageIndicator.triggerThresholdPx * 1.35, reason: 'capped');
      expect(p.end(active: true), isTrue);
      expect(p.overscrollPx, 0);
    });

    test('a short pull, a locked or infinite canvas and a hand pan add nothing', () {
      final short = pull()..step(0, -100, active: true, viewportHeight: 900, handPanning: false);
      expect(short.end(active: true), isFalse);
      final locked = pull()..overscrollPx = 50;
      locked.step(0, -300, active: false, viewportHeight: 900, handPanning: false);
      expect((locked.overscrollPx, locked.lastBottomY), (0, 900));
      final hand = pull()..lastCenterX = 100;
      hand.step(5, -300, active: true, viewportHeight: 900, handPanning: true);
      expect((hand.overscrollPx, hand.lastBottomY, hand.lastCenterX), (0, 600, 105));
      final ready = pull()..overscrollPx = 120;
      expect(ready.end(active: false), isFalse);
    });

    test('dragging back down shrinks the pull, and past the threshold clears it', () {
      final p = PagePull()
        ..lastBottomY = 700
        ..overscrollPx = 120;
      p.step(0, 20, active: true, viewportHeight: 900, handPanning: false);
      expect(p.overscrollPx, 100);
      p
        ..lastBottomY = 878
        ..step(0, 5, active: true, viewportHeight: 900, handPanning: false);
      expect(p.overscrollPx, 0);
    });
  });

  group('PinchExit', () {
    const lift = InputSample(id: 0, kind: InputKind.up, device: InputDevice.touch);

    test('pinching out past the lowest zoom and lifting after enough travel leaves', () {
      final p = PinchExit()..track(300, 200, atMin: true);
      expect(p.indicatorPx, closeTo(100 * PullToAddPageIndicator.triggerThresholdPx / PinchExit.travelPx, 1e-9));
      expect(p.finish(const [], touching: false), isFalse, reason: 'no finger lifted yet');
      expect(p.finish(const [lift], touching: true), isFalse, reason: 'another finger still down');
      expect(p.finish(const [lift], touching: false), isTrue);
      expect(p.overscrollPx, 0);
    });

    test('pinching back in or above the lowest zoom never leaves', () {
      final p = PinchExit()
        ..track(300, 250, atMin: false)
        ..track(300, 250, atMin: true)
        ..track(250, 300, atMin: true);
      expect(p.overscrollPx, 0);
      p.track(300, 240, atMin: true);
      expect(p.finish(const [lift], touching: false), isFalse);
    });
  });

  group('ToolControls', () {
    late FakeEngine engine;
    late List<Tool?> activated;
    var tool = Tool.draw;
    var hand = false;
    var ink = false;
    ToolControls controls() {
      engine = FakeEngine();
      activated = [];
      tool = Tool.draw;
      hand = false;
      ink = false;
      return ToolControls(
        controller: CanvasController(engine),
        prefs: CanvasPrefs(const DeviceSettings(),
            highlighting: () => tool == Tool.highlight, writers: () => (enqueue: null, update: null)),
        tool: () => tool,
        handSelected: () => hand,
        inkSelected: () => ink,
        activate: activated.add,
        brushChanged: () {},
        feelChanged: ({required prediction}) {},
        overlapChanged: (_) {},
      );
    }

    test('tapping the tool in use opens and closes its controls; another tool switches', () {
      final c = controls();
      c.select(Tool.draw);
      expect(c.styleOpen, isTrue);
      c.select(Tool.draw);
      expect(c.anyOpen, isFalse);
      tool = Tool.select;
      c.select(Tool.select);
      expect(c.selectModeOpen, isTrue);
      c.select(Tool.highlight);
      expect(activated, [Tool.highlight]);
      hand = true;
      c.select(Tool.select);
      expect(activated, [Tool.highlight, Tool.select], reason: 'from the hand, a tap switches');
    });

    test('with ink selected the drawing tools restyle it instead', () {
      final c = controls()..select(Tool.draw);
      ink = true;
      c.select(Tool.highlight);
      expect((c.restyleTool, c.styleOpen), (Tool.highlight, false));
      expect(activated, isEmpty);
      c.restyle(width: 12);
      expect(c.restyleStyle, (null, 12));
      expect(engine.log.last, 'restyleSelection(true, null, 12.0, false)', reason: 'a new restyle does not merge');
      c.select(Tool.highlight);
      expect(c.restyleTool, isNull);
    });

    test('holding a drawing tool switches to it and opens its controls', () {
      final c = controls()..hold(Tool.select);
      expect(c.anyOpen, isFalse);
      c.hold(Tool.highlight);
      expect(activated, [Tool.highlight]);
      expect(c.styleOpen, isTrue);
    });

    test('More options measures where it opens and follows when that moves', () {
      final c = controls()..select(Tool.draw);
      c.toggleMore(() => (button: const Rect.fromLTWH(0, 0, 10, 10), dock: const Rect.fromLTWH(0, 0, 50, 10)));
      expect((c.moreOpen, c.styleOpen, c.moreButton), (true, false, const Rect.fromLTWH(0, 0, 10, 10)));
      var notified = 0;
      c.addListener(() => notified++);
      c.remeasure((button: const Rect.fromLTWH(0, 0, 10, 10), dock: const Rect.fromLTWH(0, 0, 50, 10)));
      expect(notified, 0);
      c.remeasure((button: const Rect.fromLTWH(5, 0, 10, 10), dock: const Rect.fromLTWH(0, 0, 50, 10)));
      expect((notified, c.moreButton), (1, const Rect.fromLTWH(5, 0, 10, 10)));
      c.toggleMore(() => throw StateError('closing measures nothing'));
      expect((c.moreOpen, c.moreButton, c.dock), (false, null, null));
    });
  });

  group('HoldToPaste', () {
    testWidgets('a still hold opens the menu after 500 ms; moving or lifting ends it', (tester) async {
      final opened = <Offset>[];
      final hold = HoldToPaste(canPaste: () async => true, stillWanted: () => true, open: (at) async => opened.add(at));
      hold.start(const Offset(10, 10));
      hold.track(const PointerMoveEvent(position: Offset(17, 10)));
      await tester.pump(const Duration(milliseconds: 500));
      expect(opened, [const Offset(10, 10)]);

      hold.start(const Offset(10, 10));
      hold.track(const PointerMoveEvent(position: Offset(18, 10)));
      await tester.pump(const Duration(milliseconds: 600));
      hold.start(const Offset(10, 10));
      hold.track(const PointerUpEvent(position: Offset(10, 10)));
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, hasLength(1));
    });

    testWidgets('nothing to paste, or a tool change meanwhile, opens nothing', (tester) async {
      var paste = false;
      var wanted = true;
      final opened = <Offset>[];
      final hold = HoldToPaste(canPaste: () async => paste, stillWanted: () => wanted, open: (at) async => opened.add(at));
      hold.start(Offset.zero);
      await tester.pump(const Duration(milliseconds: 600));
      paste = true;
      wanted = false;
      hold.start(Offset.zero);
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, isEmpty);
    });
  });

  test('a phone keeps the floating image opened last and closes the others', () {
    FloatingEmbedOut image(int id, FloatingState state) => FloatingEmbedOut(
        id: id, assetId: id, name: 'image $id', rect: Float64List(4), state: state, kind: EmbedKind.image, pageWidth: 340, damaged: false);
    final actions = CanvasImageActions(
      controller: CanvasController(FakeEngine()),
      list: () => const [],
      announce: (_) {},
      toast: (_, {actionLabel, onAction}) {},
      navigate: (_) {},
      selectTool: () {},
      focusCanvas: () {},
      closeInspector: () {},
      closeStyle: () {},
      keyText: (_) => '',
      viewport: () => null,
      openWebsite: (_) {},
      websitePicture: (_, _) async => null,
    )..floating = [image(1, FloatingState.open), image(2, FloatingState.minimized)];
    final open = [image(1, FloatingState.open), image(2, FloatingState.open)];
    expect(actions.keptOnPhone(open), isNull, reason: 'not a phone');
    actions.phone = true;
    expect(actions.keptOnPhone(open), 2, reason: 'image 2 was just opened');
    expect(actions.keptOnPhone([open.first]), isNull);
    actions.floating = open;
    expect(actions.keptOnPhone(open), 2, reason: 'none newly opened: the last one stays');
    actions.dispose();
  });

  test('MinimapSnapshots takes a new snapshot only when its key changed, or after clear', () {
    final snapshots = MinimapSnapshots();
    var taken = 0;
    MinimapSnapshot take() => MinimapSnapshot(rev: BigInt.from(++taken), strokes: const [], pins: const [],
        vpLeft: 0, vpTop: 0, vpRight: 1, vpBottom: 1, hasInk: false, canViewBack: false, pageRects: const []);
    final first = snapshots.take((BigInt.one, 1.5, 800.0, 600.0), take);
    expect(snapshots.take((BigInt.one, 1.5, 800.0, 600.0), take), same(first));
    expect(snapshots.take((BigInt.two, 1.5, 800.0, 600.0), take).rev, BigInt.two);
    snapshots.clear();
    expect(snapshots.take((BigInt.two, 1.5, 800.0, 600.0), take).rev, BigInt.from(3));
  });
}
