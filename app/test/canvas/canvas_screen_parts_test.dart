import 'dart:typed_data';
import 'dart:ui';

import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/values.dart' show FloatingImageState;
import 'package:canvelis/canvas_prefs.dart';
import 'package:canvelis/embeds/floating_layer.dart' show FloatingFit;
import 'package:canvelis/embeds/image_actions.dart';
import 'package:canvelis/input.dart';
import 'package:canvelis/screens/canvas_controls.dart' show DockMoreOptionsPopover;
import 'package:canvelis/screens/canvas_pulls.dart';
import 'package:canvelis/screens/hold_to_paste.dart';
import 'package:canvelis/screens/minimap.dart';
import 'package:canvelis/screens/tool_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart'
    show EmbedKind, EmbedListItem, FloatingEmbedOut, FloatingState, LayerRoom, MinimapSnapshot, MinimapUpdate, Tool;
import 'package:canvelis/theme/brand.dart' show CanvelisTheme;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart' show Clip, Material, MaterialApp, Scaffold, ValueKey;
import 'package:flutter_test/flutter_test.dart';

import '../support/fake_engine.dart';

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

    test('a late settings refresh preserves independent Auto unselect choices', () async {
      final p = prefs();
      expect(DeviceSettings.fromJson({}).eraserOnce, isFalse);
      expect(DeviceSettings.fromJson({'eraserOnce': 'true'}).eraserOnce, isFalse);
      await p.keep(p.settings.copyWith(textOnce: true, eraserOnce: true));
      p.adopt(const DeviceSettings());
      expect(p.settings.textOnce, isTrue);
      expect(p.settings.eraserOnce, isTrue);
      final loaded = DeviceSettings.fromJson(saved.single.toJson());
      expect(loaded.copyWith(eraserOnce: false).textOnce, isTrue);
      expect(loaded.copyWith(textOnce: false).eraserOnce, isTrue);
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
    test('the ring counts a fifth of the viewport after the last edge enters view', () {
      final p = PagePull()..lastBottomY = 1100;
      void move(double dy) => p.step(0, dy, active: true, viewportHeight: 1000);
      move(-100);
      expect(p.progress, 0);
      move(-100);
      expect(p.progress, .5);
      move(-99);
      expect(p.progress, lessThan(1));
      move(-1);
      expect(p.progress, 1);
      move(-100);
      move(20);
      expect(p.progress, closeTo(.9, 1e-9));
      move(180);
      expect(p.progress, 0);
    });

    test('zooming out contributes no progress and still allows a full pull', () {
      for (final bottom in [990.0, 750.0, 580.0]) {
        final p = PagePull()..lastBottomY = bottom;
        void move(double dy) => p.step(0, dy, active: true, viewportHeight: 1000);
        move(-1);
        expect(p.progress, closeTo(.005, 1e-9));
        move(-198);
        expect(p.progress, lessThan(1));
        move(-1);
        expect(p.progress, 1);
        p.reset();
        move(-10);
        expect(p.progress, closeTo(.05, 1e-9));
      }
    });

    test('inactive gestures and horizontal motion cannot start a pull', () {
      final p = PagePull()..lastBottomY = 700;
      p.step(40, 0, active: true, viewportHeight: 900);
      expect(p.progress, 0);
      p.step(0, -300, active: false, viewportHeight: 900);
      expect(p.progress, 0);
    });
  });

  group('PinchExit', () {
    const lift = InputSample(id: 0, kind: InputKind.up, device: InputDevice.touch);

    test('pinching out past the lowest zoom and lifting after enough travel leaves', () {
      final p = PinchExit()..track(300, 200, atMin: true);
      expect(p.progress, 1);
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

    test('closing or switching compact Tools discards the captured text target', () {
      final c = controls();
      addTearDown(c.dispose);
      c.toolsText = 42;
      c.togglePanel(CompactPanel.tools);
      c.close();
      c.select(Tool.text);
      expect(c.recolorBox, isNull);
      c.close();
      c.toolsText = 19;
      c.togglePanel(CompactPanel.tools);
      c.select(Tool.text);
      expect(c.recolorBox, isNotNull);
      c.togglePanel(CompactPanel.map);
      expect(c.toolsText, isNull);
      expect(c.recolorBox, isNull);
    });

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
        id: id, assetId: id, name: 'image $id', textStamp: 0, rect: Float64List(4), state: state, kind: EmbedKind.image, pageWidth: 340, damaged: false);
    final actions = CanvasImageActions(
      layerRoom: (_) => const LayerRoom(above: false, below: false),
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
    MinimapUpdate take(BigInt known) {
      final rev = BigInt.from(++taken);
      return MinimapUpdate(rev: rev, inkRev: rev, vpLeft: 0, vpTop: 0, vpRight: 1, vpBottom: 1, canViewBack: false,
          inkScale: 1, inkDx: 0, inkDy: 0,
          snapshot: MinimapSnapshot(rev: rev, strokes: const [], pins: const [],
              vpLeft: 0, vpTop: 0, vpRight: 1, vpBottom: 1, hasInk: false, canViewBack: false, pageRects: const []));
    }
    final first = snapshots.takeUpdate((BigInt.one, 1.5, 800.0, 600.0), take);
    expect(snapshots.takeUpdate((BigInt.one, 1.5, 800.0, 600.0), take), same(first));
    expect(snapshots.takeUpdate((BigInt.two, 1.5, 800.0, 600.0), take).rev, BigInt.two);
    snapshots.clear();
    expect(snapshots.takeUpdate((BigInt.two, 1.5, 800.0, 600.0), take).rev, BigInt.from(3));
  });

  test('CanvasImageActions clears both menus in joined actions without over-clearing single-field calls', () {
    const pinnedItem = EmbedListItem(
      id: 1,
      name: 'pinned.png',
      floating: false,
      pageIndex: 0,
      assetId: 1,
      kind: EmbedKind.image,
      damaged: false,
      layerIndex: 0,
      layerCount: 1,
    );
    const floatingItem = EmbedListItem(
      id: 2,
      name: 'float.png',
      floating: true,
      state: FloatingState.open,
      assetId: 2,
      kind: EmbedKind.image,
      damaged: false,
      layerIndex: 0,
      layerCount: 1,
    );
    const clonedItem = EmbedListItem(
      id: 99,
      name: 'copy.png',
      floating: true,
      state: FloatingState.open,
      assetId: 2,
      kind: EmbedKind.image,
      damaged: false,
      layerIndex: 0,
      layerCount: 2,
    );
    final openEmbed = FloatingEmbedOut(
      id: 2,
      assetId: 2,
      name: 'float.png',
      textStamp: 0,
      rect: Float64List.fromList([0, 0, 100, 80]),
      state: FloatingState.open,
      kind: EmbedKind.image,
      pageWidth: 100,
      damaged: false,
    );
    final engine = _AllowEmbedsEngine();
    final actions = CanvasImageActions(
      layerRoom: (_) => const LayerRoom(above: false, below: false),
      controller: CanvasController(engine),
      list: () => const [pinnedItem, floatingItem, clonedItem],
      announce: (_) {},
      toast: (_, {actionLabel, onAction}) {},
      navigate: (change) => change(),
      selectTool: () {},
      focusCanvas: () {},
      closeInspector: () {},
      closeStyle: () {},
      keyText: (_) => '',
      viewport: () => const Size(800, 600),
      openWebsite: (_) {},
      websitePicture: (_, _) async => null,
    )..floating = [openEmbed];
    const anchor = Rect.fromLTWH(10, 10, 48, 48);
    void seed({int focused = 2, int actionsFor = 2, int menuId = 2}) {
      actions
        ..focused = focused
        ..actionsFor = actionsFor
        ..layerMenu = (id: menuId, anchor: anchor, scale: 1.0, room: actions.layerRoom(menuId));
    }

    seed();
    actions.clearFocus();
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (null, null, null));

    seed();
    actions.goTo(pinnedItem);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (null, null, null));

    seed();
    actions.setFloating(2, FloatingImageState.open);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (2, null, null));

    seed();
    actions.setFloating(2, FloatingImageState.closed);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (null, null, null));

    seed(focused: 99);
    actions.setFloating(2, FloatingImageState.closed);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (99, null, null));

    seed();
    actions.float(1);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (1, null, null));

    const FloatingFit fit = (
      rect: Rect.fromLTWH(0, 0, 100, 80),
      width: 100.0,
    );
    seed();
    actions.pin(2, fit);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (null, null, null));

    seed();
    actions.clone(2);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (99, null, null));

    seed();
    actions.copy(2, cut: false, toSystem: false);
    expect((actions.focused, actions.actionsFor, actions.layerMenu?.id), (2, 2, 2));

    seed();
    actions.copy(2, cut: true, toSystem: false);
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (null, null, null));

    seed();
    expect(actions.unfocus(), isTrue);
    expect((actions.focused, actions.actionsFor, actions.layerMenu?.id), (null, 2, 2));

    seed();
    actions.hideActions(2);
    expect((actions.focused, actions.actionsFor, actions.layerMenu?.id), (2, null, 2));

    seed();
    actions.dismissLayerMenu();
    expect((actions.focused, actions.actionsFor, actions.layerMenu), (2, 2, null));

    seed();
    actions.delete(1);
    expect((actions.focused, actions.actionsFor, actions.layerMenu?.id), (2, 2, 2));

    seed();
    actions.showFrame(const [], area: Rect.zero, withoutInspector: Rect.zero, selected: null);
    expect((actions.focused, actions.actionsFor, actions.layerMenu?.id), (null, null, 2));

    actions.dispose();
  });

  testWidgets('DockMoreOptionsPopover clips anti-aliased and wires all three add rows', (tester) async {
    final semantics = tester.ensureSemantics();
    final tapped = <String>[];
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: DockMoreOptionsPopover(
          onPage: (size) => tapped.add(size?.name ?? 'continuous'),
          onAddImage: () => tapped.add('image'),
          onAddPdf: () => tapped.add('pdf'),
          onAddWebsite: () => tapped.add('website'),
          floatingPaletteVisible: true,
          embedsOverTools: false,
          onEmbedsOverToolsChanged: (_) {},
          onFloatingPaletteChanged: (_) {},
        ),
      ),
    ));
    final card = tester.widget<Material>(
      find.descendant(of: find.byType(DockMoreOptionsPopover), matching: find.byType(Material)).first,
    );
    expect(card.clipBehavior, Clip.antiAlias);
    for (final (key, label, name) in const [
      ('dock-add-image', 'Add image', 'image'),
      ('dock-add-pdf', 'Add PDF', 'pdf'),
      ('dock-add-website', 'Add website', 'website'),
    ]) {
      final row = find.byKey(ValueKey(key));
      final node = tester.getSemantics(row);
      expect(node.label, label);
      expect(node.flagsCollection.isButton, isTrue);
      await tester.tap(row);
      await tester.pump();
      expect(tapped.last, name);
    }
    await tester.tap(find.byKey(const ValueKey('dock-page')));
    await tester.pump();
    for (final label in ['Continuous', 'A4', 'Letter']) {
      await tester.tap(find.text(label));
      await tester.pump();
    }
    expect(tapped, const ['image', 'pdf', 'website', 'continuous', 'a4', 'letter']);
    semantics.dispose();
  });
}

class _AllowEmbedsEngine extends FakeEngine {
  @override
  bool goToEmbed(int id, double width, double height, double dx, double dy) => true;

  @override
  bool setFloatingEmbedState(int id, FloatingImageState state) => true;

  @override
  bool floatEmbed(int id) => true;

  @override
  bool pinEmbed(int id, List<double> shown, {double? width}) => true;

  @override
  int? cloneEmbed(int id) => 99;

  @override
  bool deleteEmbed(int id) => true;

  @override
  bool copyFloatingEmbed(int id, {required bool cut}) => true;
}
