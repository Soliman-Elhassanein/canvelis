import 'dart:io';
import 'dart:math' as math;

import 'package:canvelis/canvas/app/autosave.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/flutter_presenter.dart';
import 'package:canvelis/embeds/embed_corner.dart';
import 'package:canvelis/main.dart';
import 'package:canvelis/screens/canvas_controls.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart' show selectionColor;
import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/memory_store.dart';
import '../../support/pills.dart';
import '../../support/pump.dart';

const _desktop = Size(1440, 900);
final _shape = find.byKey(const ValueKey('selection-lowerRight'));
final _size = find.byKey(const ValueKey('selection-lowerLeft'));

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  late Size view;
  late double scale;

  void onLinux(String name, Future<void> Function(WidgetTester tester) body) => testWidgets(name, (tester) async {
    debugDefaultTargetPlatformOverride = TargetPlatform.linux;
    try {
      await body(tester);
      await tester.pump(kDoubleTapTimeout);
      await tester.pumpWidget(const SizedBox.shrink());
    } finally {
      debugDefaultTargetPlatformOverride = null;
    }
  });

  Future<void> open(WidgetTester tester, {Size size = _desktop, double uiScale = 1, Autosave? autosave}) async {
    scale = uiScale;
    view = size / uiScale;
    tester.view
      ..devicePixelRatio = 1
      ..physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const SizedBox.shrink());
    core.loadScene(seed: BigInt.zero, strokes: 0);
    await tester.pumpWidget(MaterialApp(
      builder: (_, child) => AppScaleWrapper(scale: uiScale, child: child!),
      home: CanvasScreen(
        inkLayer: false,
        autosave: autosave,
        settings: const DeviceSettings(
          penPopupShown: true,
          defaultToolPosition: ToolPosition.left,
          seenHints: {'penMenuHint', 'highlighterMenuHint', 'pinchExit'},
        ),
        onUpdateSettings: (next) async => next,
      ),
    ));
    await tester.pump();
  }

  core.FrameOut frame() => core.frame(width: view.width, height: view.height, frameIntervalUs: BigInt.zero);

  Rect box() {
    final b = frame().selection!.bounds;
    return Rect.fromLTRB(b[0], b[1], b[2], b[3]);
  }

  core.EmbedFrame card(int id) => frame().pinned.firstWhere((embed) => embed.id == id);

  Future<Uint8List> saved(WidgetTester tester) async =>
      (await tester.runAsync(() => core.saveDocument(canvasId: Uint8List(16))))!;

  var pointer = 5000;

  void stroke(List<Offset> points) {
    final id = BigInt.from(++pointer);
    core.setTool(tool: core.Tool.draw);
    core.pointerDown(id: id, x: points[0].dx, y: points[0].dy, tUs: BigInt.zero);
    for (final (i, p) in points.indexed.skip(1)) {
      core.pointerMove(id: id, x: p.dx, y: p.dy, tUs: BigInt.from(i * 4000));
    }
    core.pointerUp(id: id, tUs: BigInt.from(points.length * 4000));
  }

  Future<void> select(WidgetTester tester, Rect area) async {
    await tester.tap(find.byTooltip('Select'));
    core.clearSelection();
    core.setSelectMode(mode: core.SelectMode.rectangle);
    final id = BigInt.from(++pointer);
    core.pointerDown(id: id, x: area.left, y: area.top, tUs: BigInt.zero);
    core.pointerMove(id: id, x: area.right, y: area.bottom, tUs: BigInt.from(4000));
    core.pointerUp(id: id, tUs: BigInt.from(8000));
    coreChanged(tester);
    await tester.pump();
  }

  Future<void> hook(WidgetTester tester, Offset at) async {
    stroke([
      for (var y = 0.0; y < 120; y += 4) at.translate(0, y),
      for (var x = 0.0; x <= 200; x += 4) at.translate(x, 120),
    ]);
    await select(tester, (at & const Size(200, 120)).inflate(30));
  }

  Future<int> image(WidgetTester tester, Rect at) async {
    final png = await tester.runAsync(() => File('test/fixtures/embeds/clean/opaque.png').readAsBytes());
    final ticket = core.beginAddImages();
    final intake = await tester.runAsync(() => core.intakeBytes(bytes: png!, budgetLeft: core.addBudget(ticket: ticket)));
    final id = core.addImages(ticket: ticket, items: [intake!.item!]).added.single;
    expect(core.resizePinnedEmbed(id: id, rect: [at.left, at.top, at.width, at.height], commit: true), isTrue);
    return id;
  }

  Future<void> pick(WidgetTester tester, List<int> ids) async {
    await tester.tap(find.byTooltip('Select'));
    core.selectEmbeds(ids: ids);
    coreChanged(tester);
    await tester.pump();
  }

  Offset onScreen(Offset at) => at * scale;

  Future<TestGesture> pull(WidgetTester tester, Offset from, Offset by, {PointerDeviceKind kind = PointerDeviceKind.mouse}) async {
    final gesture = await tester.startGesture(from, kind: kind);
    await tester.pump();
    for (var step = 1; step <= 4; step++) {
      await gesture.moveTo(from + onScreen(by) * (step / 4));
      await tester.pump();
    }
    return gesture;
  }

  Future<void> drag(WidgetTester tester, Offset from, Offset by, {PointerDeviceKind kind = PointerDeviceKind.mouse}) async {
    await (await pull(tester, from, by, kind: kind)).up();
    await tester.pump();
  }

  Matcher near(Rect rect) => rectMoreOrLessEquals(rect, epsilon: 0.6);

  void marksSitOn(WidgetTester tester, Rect box) {
    for (final (mark, corner) in [(_shape, EmbedCorner.lowerRight), (_size, EmbedCorner.lowerLeft)]) {
      final area = EmbedCornerMark.areaOf(corner, box);
      expect(tester.getRect(mark), near(Rect.fromPoints(onScreen(area.topLeft), onScreen(area.bottomRight))));
    }
  }

  onLinux('selection corners ignore inverted pen side buttons', (tester) async {
    await open(tester);
    await hook(tester, const Offset(500, 300));
    final before = box();
    final pen = await tester.startGesture(tester.getCenter(_shape), kind: PointerDeviceKind.invertedStylus,
        buttons: kPrimaryButton | kSecondaryStylusButton);
    await pen.moveBy(const Offset(80, 40));
    await tester.pump();
    await pen.up();
    await tester.pump();
    expect(box(), before);
  });

  onLinux('the two lower marks reshape, flip and size ink under a mouse, a pen and a finger, at each UI scale', (tester) async {
    for (final uiScale in const [1.0, 0.75]) {
      for (final kind in const [PointerDeviceKind.mouse, PointerDeviceKind.stylus, PointerDeviceKind.touch]) {
        final why = '$kind at $uiScale';
        await open(tester, uiScale: uiScale);
        await hook(tester, const Offset(700, 400));
        final first = box();
        marksSitOn(tester, first);
        expect(find.byType(EmbedCornerMark), findsNWidgets(2), reason: why);

        await drag(tester, tester.getCenter(_shape) + const Offset(9, -7), const Offset(80, 40), kind: kind);
        final reshaped = box();
        expect(reshaped, near(first.topLeft & first.size + const Offset(80, 40)), reason: why);
        marksSitOn(tester, reshaped);

        await drag(tester, tester.getCenter(_shape), Offset(-reshaped.width - 150, 0), kind: kind);
        final flipped = box();
        expect(flipped, near(Rect.fromLTRB(first.left - 150, first.top, first.left, reshaped.bottom)), reason: why);
        marksSitOn(tester, flipped);

        final held = await pull(tester, tester.getCenter(_size), Offset(-flipped.width / 2, flipped.height / 2), kind: kind);
        final shown = box();
        await held.up();
        await tester.pump();
        final sized = box();
        expect(sized, near(Rect.fromLTRB(flipped.right - flipped.width * 1.5, flipped.top, flipped.right, flipped.top + flipped.height * 1.5)), reason: why);
        expect(shown, near(sized), reason: 'the box shown last is the box it keeps, $why');

        for (final before in [flipped, reshaped, first]) {
          core.undo();
          await select(tester, before.inflate(60));
          expect(box(), near(before), reason: 'one step for each drag, $why');
        }
      }
    }
  });

  onLinux('a press on a mark changes nothing and leaves nothing to undo', (tester) async {
    await open(tester);
    await hook(tester, const Offset(700, 400));
    final before = await saved(tester);
    final outline = await tester.startGesture(tester.getCenter(_shape), kind: PointerDeviceKind.mouse);
    await tester.pump();
    await outline.moveBy(const Offset(1, 1));
    await outline.up();
    await tester.tapAt(tester.getCenter(_size), kind: PointerDeviceKind.mouse);
    await tester.pump();
    expect(await saved(tester), before);
    core.undo();
    expect(frame().tiles, isEmpty, reason: 'the only step is the stroke itself');
  });

  onLinux('the upper corners no longer react', (tester) async {
    await open(tester);
    await hook(tester, const Offset(700, 400));
    final b = box();
    for (final corner in [b.topLeft - const Offset(8, 8), b.topRight + const Offset(8, -8)]) {
      final gesture = await pull(tester, corner, const Offset(-60, -60));
      expect(frame().selection?.pivot ?? const [], isEmpty, reason: 'a press outside the box starts a new selection');
      await gesture.cancel();
      await tester.pump();
      expect(box(), b, reason: 'cancelling a new rectangle preserves the previous selection');
      await select(tester, b.inflate(10));
    }
  });

  onLinux('cancelling a selection transform restores bounds and ink without adding an undo step', (tester) async {
    await open(tester);
    await hook(tester, const Offset(700, 400));
    final home = box();
    final before = await saved(tester);
    final history = core.debugSessionStats().undoLen;
    for (final (name, from, delta) in [
      ('move', home.center, const Offset(40, 20)),
      ('rotate', rotateHandle(home).center, const Offset(40, 20)),
      ('resize', tester.getCenter(_size), const Offset(-40, 20)),
      ('reshape', tester.getCenter(_shape), const Offset(40, 20)),
    ]) {
      final gesture = await pull(tester, from, delta);
      final held = frame().selection!;
      expect(held.pivot, hasLength(2), reason: name);
      if (name == 'rotate') {
        expect(held.angle, isNot(0));
      } else {
        expect(box(), isNot(home), reason: name);
      }
      await gesture.cancel();
      await tester.pump();
      expect(frame().selection!.pivot, isEmpty, reason: name);
      expect(box(), home, reason: name);
      expect(core.selectionCount(), 1, reason: name);
      expect(await saved(tester), before, reason: name);
      expect(core.debugSessionStats().undoLen, history, reason: name);
    }
    core.undo();
    expect(frame().tiles, isEmpty);
  });

  for (final cornerFirst in [true, false]) {
    onLinux('a second finger cannot cancel a selection ${cornerFirst ? 'reshape' : 'move'}', (tester) async {
      await open(tester);
      await hook(tester, const Offset(700, 400));
      final home = box();
      final before = await saved(tester);
      final history = core.debugSessionStats().undoLen;
      final corner = tester.getCenter(_shape);
      final owner = await tester.startGesture(cornerFirst ? corner : home.center);
      final other = await tester.startGesture(cornerFirst ? home.center : corner);
      await tester.pump();
      const by = Offset(40, 20);
      await owner.moveBy(by);
      await tester.pump();
      final held = box();
      expect(held, near(cornerFirst ? home.topLeft & (home.size + by) : home.shift(by)));
      await other.cancel();
      await tester.pump();
      expect(frame().selection!.pivot, hasLength(2));
      expect(box(), held);
      final retry = await tester.startGesture(cornerFirst ? held.center : tester.getCenter(_shape));
      await retry.moveBy(const Offset(-30, -10));
      await tester.pump();
      await retry.up();
      await tester.pump();
      expect(frame().selection!.pivot, hasLength(2));
      expect(box(), held);
      expect(core.debugSessionStats().undoLen, history);
      await owner.moveBy(const Offset(20, 10));
      await tester.pump();
      final target = box();
      expect(target, isNot(held));
      await owner.up();
      await tester.pump();
      expect(box(), near(target));
      expect(core.debugSessionStats().undoLen, history + BigInt.one);
      core.undo();
      expect(await saved(tester), before);
    });
  }

  onLinux('a cancelled pull puts the ink back, and losing focus ends a pull where it is', (tester) async {
    await open(tester);
    await hook(tester, const Offset(700, 400));
    final before = await saved(tester);
    final home = box();
    await (await pull(tester, tester.getCenter(_shape), const Offset(-400, 50))).cancel();
    await tester.pump();
    expect(box(), near(home));
    expect(await saved(tester), before);

    final gesture = await pull(tester, tester.getCenter(_shape), const Offset(-400, 50));
    final shown = box();
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
    await tester.pump();
    expect(frame().selection!.pivot, isEmpty);
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await gesture.moveBy(const Offset(30, 30));
    await gesture.up();
    await tester.pump();
    expect(box(), near(shown));
    core.undo();
    expect(await saved(tester), before);
  });

  for (final corner in [false, true]) {
    onLinux('a pull interrupted by focus loss cannot block or end a new ${corner ? 'resize' : 'move'}', (tester) async {
      for (final cancel in [true, false]) {
        final store = MemoryStore();
        final autosave = Autosave(store);
        await open(tester, autosave: autosave);
        await hook(tester, const Offset(700, 400));
        await autosave.flush();
        final saves = store.saved;
        final history = core.debugSessionStats().undoLen;
        final old = await pull(tester, tester.getCenter(_shape), const Offset(60, 30));
        final shown = box();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
        await tester.pump();
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        expect(box(), near(shown));
        expect(core.debugSessionStats().undoLen, history + BigInt.one);
        expect(store.saved, saves + 1);
        final fresh = await pull(tester, corner ? tester.getCenter(_size) : shown.center, const Offset(-40, 20));
        final held = box();
        expect(frame().selection!.pivot, hasLength(2));
        expect(held, isNot(near(shown)));
        await old.moveBy(const Offset(80, 60));
        if (cancel) {
          await old.cancel();
        } else {
          await old.up();
        }
        await tester.pump();
        expect(frame().selection!.pivot, hasLength(2));
        expect(box(), held);
        expect(core.debugSessionStats().undoLen, history + BigInt.one);
        await fresh.up();
        await tester.pump();
        expect(frame().selection!.pivot, isEmpty);
        expect(box(), near(held));
        expect(core.debugSessionStats().undoLen, history + BigInt.two);
      }
    });
  }

  onLinux('both marks can be reached on tiny and thin selections, clear of the handles and the action bar', (tester) async {
    for (final size in const [Size(375, 740), Size(820, 1180), _desktop]) {
      for (final (what, points) in [
        ('a dot', [const Offset(0, 0), const Offset(1, 0)]),
        ('a flat line', [const Offset(-60, 0), const Offset(0, 0), const Offset(60, 0)]),
        ('an upright line', [const Offset(0, -60), const Offset(0, 0), const Offset(0, 60)]),
        ('a tall page of ink', [Offset(0, 130 - size.height / 2), Offset.zero, Offset(4, size.height / 2 - 90)]),
      ]) {
        for (final y in [size.height * 0.35, size.height / 2, size.height * 0.75]) {
          if (what == 'a tall page of ink' && y != size.height / 2) continue;
          await open(tester, size: size);
          final at = Offset(size.width / 2 + (what == 'a tall page of ink' ? -40 : 20), y);
          stroke([for (final p in points) at + p]);
          await select(tester, Rect.fromPoints(at + points.first, at + points.last).inflate(20));
          final why = '$what at $y on $size';
          expect(core.selectionCount(), 1, reason: why);
          final areas = [tester.getRect(_shape), tester.getRect(_size), moveHandle(box()), rotateHandle(box()),
            tester.getRect(find.byType(SelectionActionBar))];
          for (var i = 0; i < areas.length; i++) {
            for (var j = i + 1; j < areas.length; j++) {
              if (i >= 2 && j < 4) continue;
              if (what == 'a tall page of ink' && i >= 2) continue;
              expect(areas[i].deflate(0.01).overlaps(areas[j]), isFalse, reason: '$i and $j, $why');
            }
          }
          for (final mark in [_shape, _size]) {
            final gesture = await tester.startGesture(tester.getCenter(mark), kind: PointerDeviceKind.touch);
            await tester.pump();
            expect(frame().selection!.pivot, isNotEmpty, reason: '$mark, $why');
            await gesture.cancel();
            await tester.pump();
          }
        }
      }
    }
  });

  onLinux('ink with an image has only the size mark, and an image has the two marks of a website', (tester) async {
    final semantics = tester.ensureSemantics();
    await open(tester);
    final id = await image(tester, const Rect.fromLTWH(700, 420, 200, 120));
    stroke(const [Offset(650, 400), Offset(660, 450), Offset(690, 500)]);
    await select(tester, const Rect.fromLTRB(600, 340, 960, 600));
    expect(core.selectionCount(), 2);
    expect(_shape, findsNothing);
    expect(_size, findsOneWidget);
    expect(find.byType(EmbedCornerMark), findsOneWidget);
    expect(find.bySemanticsLabel('Rotate selection'), findsNothing);
    final both = box();
    await drag(tester, tester.getCenter(_size), Offset(-both.width, both.height));
    expect(box(), near(Rect.fromLTRB(both.left - both.width, both.top, both.right, both.bottom + both.height)));
    expect(card(id).pictureRect.size, within(distance: 0.5, from: const Size(400, 240)));

    await pick(tester, [id]);
    expect(_shape, findsNothing);
    expect(_size, findsNothing);
    for (final label in const ['Resize image', 'Resize image, keeping its shape']) {
      expect(find.bySemanticsLabel(label), findsOneWidget);
    }
    semantics.dispose();
  });

  onLinux('the marks have names and steps for a screen reader, and Ctrl with an arrow still sizes', (tester) async {
    final semantics = tester.ensureSemantics();
    await open(tester);
    await hook(tester, const Offset(700, 400));
    for (final label in const ['Reshape or flip selection', 'Resize selection, keeping its shape']) {
      final before = box();
      tester.semantics.increase(find.semantics.byLabel(label));
      await tester.pump();
      expect(box().width, greaterThan(before.width), reason: label);
      tester.semantics.decrease(find.semantics.byLabel(label));
      await tester.pump();
      expect(box(), near(before), reason: label);
    }
    expect(find.bySemanticsLabel(RegExp('^Resize from')), findsNothing);
    semantics.dispose();
  });

  onLinux('the marks of a pinned image stretch it and size it, whatever its shape', (tester) async {
    for (final uiScale in const [1.0, 0.75]) {
      for (final at in const [Rect.fromLTWH(300, 400, 860, 94), Rect.fromLTWH(700, 400, 41, 24), Rect.fromLTWH(700, 400, 60, 56), Rect.fromLTWH(600, 300, 200, 260)]) {
        await open(tester, uiScale: uiScale);
        final id = await image(tester, at);
        await pick(tester, [id]);
        final why = '$at at $uiScale';
        expect(gripOf(id), findsOneWidget, reason: why);
        final resize = find.byKey(ValueKey('pinned-resize-$id')), size = find.byKey(ValueKey('pinned-scale-$id'));
        expect(tester.getCenter(resize), onScreen(at.bottomRight), reason: why);
        expect(tester.getCenter(size), onScreen(at.bottomLeft), reason: why);

        await drag(tester, tester.getCenter(resize), const Offset(70, 110));
        final stretched = at.topLeft & at.size + const Offset(70, 110);
        expect(card(id).pictureRect, near(stretched), reason: why);

        await drag(tester, tester.getCenter(size), Offset(-stretched.width / 4, stretched.height / 4));
        expect(card(id).pictureRect, near(Rect.fromLTRB(stretched.left - stretched.width / 4, stretched.top,
            stretched.right, stretched.top + stretched.height * 1.25)), reason: 'sized in the shape it has now, $why');

        await drag(tester, tester.getCenter(resize), const Offset(-3000, -3000));
        final least = card(id).pictureRect;
        expect((least.width > 0, least.height > 0), (true, true), reason: 'an image never flips, $why');
        core.undo();
        core.undo();
        expect(card(id).pictureRect, near(stretched), reason: 'one step for each drag, $why');
        core.undo();
        expect(card(id).pictureRect, near(at), reason: why);
      }
    }
  });

  onLinux('a pinned image as wide as the resting pill hides its controls', (tester) async {
    for (final uiScale in const [1.0, 0.75]) {
      await open(tester, uiScale: uiScale);
      final id = await image(tester, const Rect.fromLTWH(700, 400, 40, 24));
      await pick(tester, [id]);
      expect(card(id).pictureRect.width, 40);
      expect(pillOf(id), findsNothing);
      expect(find.byKey(ValueKey('pinned-resize-$id')), findsNothing);
      expect(find.byKey(ValueKey('pinned-scale-$id')), findsNothing);
    }
  });

  onLinux('the action bar leaves the marks of a very small image free', (tester) async {
    for (final top in const [90.0, 120.0, 400.0]) {
      await open(tester);
      final tiny = await image(tester, Rect.fromLTWH(700, top, 30, 12));
      await pick(tester, [tiny]);
      expect(pillOf(tiny), findsNothing);
      expect(find.byKey(ValueKey('pinned-resize-$tiny')), findsNothing);
      expect(find.byKey(ValueKey('pinned-scale-$tiny')), findsNothing);

      await open(tester);
      final id = await image(tester, Rect.fromLTWH(700, top, 60, 56));
      await pick(tester, [id]);
      await settlePill(tester);
      final bar = tester.getRect(faceOf(id));
      for (final mark in ['resize', 'scale']) {
        final area = tester.getRect(find.byKey(ValueKey('pinned-$mark-$id')));
        expect(area.overlaps(bar), isFalse, reason: '$mark at $area under the bar at $bar');
      }
    }
  });

  onLinux('a stretched image keeps its shape when floated, stretched there and pinned again', (tester) async {
    await open(tester);
    final id = await image(tester, const Rect.fromLTWH(500, 300, 400, 100));
    await pick(tester, [id]);
    await tester.tap(find.byTooltip('Float on screen'));
    await tester.pump();
    final picture = find.byKey(ValueKey('floating-picture-$id'));
    expect(tester.getSize(picture).aspectRatio, closeTo(4, 0.01));
    await openPill(tester, id);
    final before = tester.getRect(picture);
    await drag(tester, tester.getCenter(find.byKey(const ValueKey('floating-resize'))), const Offset(-60, 90));
    final stretched = tester.getRect(picture);
    expect(stretched, near(before.topLeft & before.size + const Offset(-60, 90)));
    await drag(tester, tester.getCenter(find.byKey(const ValueKey('floating-scale'))), const Offset(-60, 0));
    final sized = tester.getRect(picture);
    expect(sized.size.aspectRatio, closeTo(stretched.size.aspectRatio, 0.01));
    expect(sized.width, greaterThan(stretched.width + 20));
    core.pinEmbed(id: id, shown: [sized.left, sized.top, sized.width, sized.height]);
    expect(card(id).pictureRect, near(sized));
  });

  onLinux('pressing the title bar of a selected image grabs no corner', (tester) async {
    await open(tester);
    const at = Rect.fromLTWH(300, 400, 860, 94);
    final id = await image(tester, at);
    await pick(tester, [id]);
    await settlePill(tester);
    final bar = tester.getRect(faceOf(id));
    for (final press in [bar.bottomLeft + const Offset(6, -6), bar.bottomRight + const Offset(-6, -6), at.topLeft, at.topRight - const Offset(1, 0)]) {
      final gesture = await tester.startGesture(press, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await gesture.moveBy(const Offset(50, 40));
      await tester.pump();
      expect(card(id).pictureRect.size, within(distance: 0.01, from: at.size), reason: '$press');
      await gesture.cancel();
      await tester.pump();
    }
  });

  onLinux('no title bar covers the box, the handles or the marks', (tester) async {
    await open(tester);
    final under = await image(tester, const Rect.fromLTWH(500, 300, 300, 200));
    await image(tester, const Rect.fromLTWH(520, 405, 260, 60));
    final ink = await image(tester, const Rect.fromLTWH(560, 520, 400, 200));
    stroke(const [Offset(600, 530), Offset(700, 640), Offset(800, 530)]);
    await pick(tester, [under]);

    Future<Color Function(Offset)> shown() async {
      final layer = tester.binding.renderViews.first.debugLayer! as OffsetLayer;
      final data = await tester.runAsync(() async {
        final image = await layer.toImage(Offset.zero & _desktop);
        final bytes = await image.toByteData();
        image.dispose();
        return bytes!;
      });
      return (at) {
        final i = (at.dy.floor() * _desktop.width.toInt() + at.dx.floor()) * 4;
        return Color.fromARGB(255, data!.getUint8(i), data.getUint8(i + 1), data.getUint8(i + 2));
      };
    }

    void ring(Color Function(Offset) color, Offset center, String what) {
      for (var turn = 0.0; turn < 2 * math.pi; turn += math.pi / 8) {
        final at = center + Offset.fromDirection(turn, 13);
        final seen = color(at);
        expect((seen.r - 1).abs() + (seen.g - 1).abs() + (seen.b - 1).abs(), lessThan(0.05), reason: '$what is whole at $at');
      }
      final rim = color(center.translate(0, 16));
      expect(rim.r, closeTo(selectionColor.r, 0.1), reason: what);
      expect(rim.g, closeTo(selectionColor.g, 0.1), reason: what);
      expect(rim.b, closeTo(selectionColor.b, 0.1), reason: what);
    }

    await settlePill(tester);
    await drag(tester, tester.getCenter(gripOf(under)), const Offset(0, -20));
    expect(card(under).pictureRect.top, closeTo(280, 0.6), reason: 'and the handle can be pulled there');

    core.clearSelection();
    await select(tester, const Rect.fromLTRB(580, 500, 820, 660));
    core.selectEmbeds(ids: const []);
    await select(tester, const Rect.fromLTRB(590, 526, 810, 645));
    final onlyInk = frame().selection!;
    if (onlyInk.hasEmbed) fail('the rectangle picks only the ink');
    final top = rotateHandle(box());
    expect(pillOf(ink), findsOneWidget);
    ring(await shown(), top.center, 'the rotate handle');
    final turning = await pull(tester, top.center, const Offset(30, 0));
    expect(frame().selection!.angle, isNot(0));
    await turning.cancel();
  });

  onLinux('scrolling over a handle or a mark zooms the canvas once, as it does beside them', (tester) async {
    await open(tester);
    await hook(tester, const Offset(700, 400));
    Future<double> zoomed(Offset at) async {
      final before = box();
      await tester.sendEventToBinding(PointerScrollEvent(position: at, scrollDelta: const Offset(0, -40)));
      await tester.pump();
      final by = box().width / before.width;
      core.zoomAt(x: at.dx, y: at.dy, factor: 1 / by);
      coreChanged(tester);
      await tester.pump();
      return by;
    }

    final beside = await zoomed(const Offset(300, 700));
    expect(beside, greaterThan(1.01));
    for (final at in [box().center, rotateHandle(box()).center, tester.getCenter(_shape), tester.getCenter(_size)]) {
      expect(await zoomed(at), closeTo(beside, 0.002), reason: '$at');
    }
  });

  onLinux('a second finger during a pull changes neither the pull nor the canvas', (tester) async {
    await open(tester);
    await hook(tester, const Offset(700, 400));
    final before = box();
    final first = await pull(tester, tester.getCenter(_shape), const Offset(60, 30), kind: PointerDeviceKind.touch);
    final held = box();
    await drag(tester, const Offset(400, 600), const Offset(80, -90), kind: PointerDeviceKind.touch);
    expect(box(), near(held));
    await first.up();
    await tester.pump();
    expect(box(), near(held));
    core.undo();
    await select(tester, before.inflate(60));
    expect(box(), near(before));
    core.undo();
    expect(frame().tiles, isEmpty, reason: 'the second finger drew nothing');
  });

  onLinux('at any zoom the parts of a selection show only where they are in the window', (tester) async {
    for (final withImage in [false, true]) {
      for (final (what, at) in [
        ('its middle', (Rect box) => box.center),
        ('its lower right corner', (Rect box) => box.bottomRight),
        ('a point beside it', (Rect box) => box.centerLeft - const Offset(4, 0)),
      ]) {
        await open(tester);
        await hook(tester, const Offset(700, 400));
        if (withImage) {
          await image(tester, const Rect.fromLTWH(690, 390, 240, 150));
          await select(tester, const Rect.fromLTRB(650, 340, 980, 600));
        }
        final from = at(box());
        var last = Rect.zero;
        for (var power = 0; power < (withImage ? 15 : 42); power++) {
          core.zoomAt(x: from.dx, y: from.dy, factor: 10);
          coreChanged(tester);
          await tester.pump();
          final why = '$what, zoomed 1e${power + 1}, image $withImage';
          expect(tester.takeException(), isNull, reason: why);
          if (frame().selection == null) break;
          last = box();
          final off = Offset.zero & view;
          for (final (mark, corner) in [(_shape, EmbedCorner.lowerRight), (_size, EmbedCorner.lowerLeft)]) {
            final area = EmbedCornerMark.areaOf(corner, last);
            final wanted = !(withImage && corner == EmbedCorner.lowerRight) && area.isFinite && area.overlaps(off);
            expect(mark, wanted ? findsOneWidget : findsNothing, reason: '$corner, $why');
          }
        }
        if (!withImage) expect(last.isFinite, isFalse, reason: 'the zoom reached past the largest number, $what');
      }
    }
  });
}
