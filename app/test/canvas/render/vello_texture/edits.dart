part of '../vello_texture_test.dart';

extension _EditsCases on _TextureCases {
  void registerEdits() {
    group('the last good image', () {
      const paper = 0xffffffff, clear = 0;
      late VelloTexture texture;
      late FlutterPresenter presenter;

      Future<List<int>> colors(void Function(ui.Canvas) paint, List<(int, int)> at) async {
        final recorder = ui.PictureRecorder();
        paint(ui.Canvas(recorder));
        final image = await recorder.endRecording().toImage(100, 50);
        final bytes = (await image.toByteData())!;
        image.dispose();
        return [for (final (x, y) in at) bytes.getUint32((y * 100 + x) * 4)];
      }

      VisibleTile grown(int id, double x, {int? base, int after = 0, bool highlighter = false, double by = 20}) {
        final whole = _ink(id, x: x), added = square(0, by, 10, by + 10);
        final last = BigInt.from(base ?? whole.base!.toInt() - 1);
        final run = tile(id, mesh: added, highlighter: highlighter, base: last.toInt()).changedStyles;
        return VisibleTile(id: whole.id, transform: whole.transform, changedMesh: whole.changedMesh,
            changedStyles: whole.changedStyles, bounds: whole.bounds, base: last, addedMesh: added, addedStyles: run, addedAfter: after);
      }

      Future<void> settle(FrameOut frame) async {
        core.answer = (_) => VelloDirectStatus.ready;
        for (var i = 0; i < 3; i++) {
          presenter.update(frame);
          await pumpEventQueue();
        }
        core.answer = null;
      }

      Future<List<bool>> behind(FrameOut frame, List<(int, int)> at) async =>
          [for (final color in await colors((c) => presenter.paint(c, frame, pixelRatio: 1), at)) color != paper];

      Future<List<bool>> above(FrameOut frame, List<(int, int)> at) async {
        await behind(frame, at);
        return [for (final color in await colors(presenter.paintAbove, at)) color != clear];
      }

      FrameOut seen(List<VisibleTile> tiles, {double scale = 1, double x = 0, double y = 0, int canvas = 1}) =>
          infinite(tiles, mark: mark(scale, x, y, canvas: canvas));

      setUp(() async {
        texture = await opened();
        presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)..viewport = const ui.Size(100, 50);
      });

      tearDown(() => presenter.dispose());

      for (final (what, before, after, ref) in [
        ('an old tile', () => [_ink(1), _ink(2, x: 40)], () => [tile(1), grown(2, 40)], () => [tile(1), tile(2, x: 40)]),
        ('a new tile', () => [_ink(1)], () => [tile(1), grown(2, 40, base: 7)], () => [tile(1), tile(2, x: 40)]),
        ('the only tile', () => [_ink(2, x: 40)], () => [grown(2, 40)], () => [tile(2, x: 40)]),
      ]) {
        test('a stroke added to $what is drawn above it in the same frame, and only until the next image is up', () async {
          await settle(seen(before()));
          const stroke = [(45, 25), (5, 5), (45, 5)];
          final written = seen(after());
          presenter.update(written);
          expect((texture.covering, texture.exactCovering), (true, false));
          expect(await behind(written, stroke), [false, false, false], reason: 'the painter draws none of the old ink');
          expect(await above(written, stroke), [true, false, false]);
          expect(presenter.lastInkPath, InkPresentationPath.mixed);

          final still = seen(ref());
          presenter.update(still);
          expect(await above(still, stroke), [true, false, false]);
          core.finish(core.renders.last);
          await pumpEventQueue();
          presenter.update(still);
          expect(texture.exactCovering, isTrue);
          expect(await behind(still, stroke), [false, false, false]);
          expect(presenter.leftAbove, isFalse);
          expect(texture.motionRejectReasons.keys, ['no_shown'], reason: 'only the first frame had no image');
        });
      }

      test('of three quick strokes each shows once, before and after each image', () async {
        await settle(seen([_ink(1)]));
        const at = [(5, 15), (5, 25), (5, 35)];
        final frames = <FrameOut>[];
        for (final (n, highlighter) in [false, true, false].indexed) {
          frames.add(seen([grown(1, 0, highlighter: highlighter, by: 10.0 * (n + 1), base: 9)]));
          if (n == 0) await settle(seen([tile(1, base: 9)]));
          presenter.update(frames.last);
          expect(await above(frames.last, at), [true, n > 0, n > 1]);
        }
        final still = seen([tile(1)]);
        core.finish(core.renders.last);
        await pumpEventQueue();
        presenter.update(still);
        expect(await above(still, at), [false, true, true], reason: 'the image holds the first stroke only');
        core.finish(core.renders.last);
        await pumpEventQueue();
        presenter.update(still);
        expect(texture.exactCovering, isTrue);
        expect(await above(still, at), [false, false, false]);
      });

      test('busy recolor matches full ink across the clip and undo rejects a pending recolor', () async {
        const blue = 0xff0000ff, red = 0xffff0000, green = 0xff00ff00;
        final view = mark(1, 0, 0);
        final selection = selected(bounds: [65, 10, 75, 20], pivot: [], angle: math.pi / 2);
        final all = [for (var y = 0; y < 50; y++) for (var x = 0; x < 100; x++) (x, y)];
        final reference = FlutterPresenter()..viewport = presenter.viewport;
        addTearDown(reference.dispose);
        Future<List<int>> full(int color) {
          final frame = infinite([_ink(11, x: 65, y: 10, color: color), _ink(12, x: 74, y: 15, color: green)], mark: view);
          reference.update(frame);
          return colors((c) => reference.paintExportScreen(c, frame, pixelRatio: 1), all);
        }

        await settle(infinite([_ink(1, x: 10, y: 10, color: blue), _ink(2, x: 74, y: 15, color: green)], mark: view));
        final accepted = transport.presented.length;
        presenter.update(infinite([_ink(1, x: 65, y: 10, color: blue), tile(2, x: 74, y: 15)],
            mark: view, selection: selection,
            rested: const RestedInk(x: 70, y: 15, xx: 0, xy: -1, yx: 1, yy: 0),
            changed: const ChangedInk(left: 10, top: 10, right: 75, bottom: 20, onlyAdded: false)));
        final rotation = core.renders.last;
        const area = ChangedInk(left: 65, top: 10, right: 75, bottom: 20, onlyAdded: false);
        final recolor = infinite([_ink(1, x: 65, y: 10, color: red), tile(2, x: 74, y: 15)],
            mark: view, selection: selection, changed: area, presentationEpoch: BigInt.one);
        presenter.update(recolor);
        expect(texture.patch, const ui.Rect.fromLTRB(8, 8, 77, 22));
        final clip = ((texture.layer! as IgnorePointer).child! as ClipPath).clipper!.getClip(presenter.viewport);
        final under = await colors((c) => presenter.paint(c, recolor, pixelRatio: 1), all);
        expect([for (final (i, (x, y)) in all.indexed)
          if (clip.contains(ui.Offset(x + 0.5, y + 0.5))) under[i]], everyElement(paper));
        final preview = await colors((c) {
          presenter.paint(c, recolor, pixelRatio: 1);
          c.save();
          c.clipPath(clip, doAntiAlias: false);
          c.drawRect(const ui.Rect.fromLTWH(10, 10, 10, 10), ui.Paint()..color = const ui.Color(blue));
          c.drawRect(const ui.Rect.fromLTWH(74, 15, 10, 10), ui.Paint()..color = const ui.Color(green));
          c.restore();
        }, all);
        expect(preview, await full(red));
        core.finish(rotation);
        await pumpEventQueue();
        final pending = core.renders.last;
        expect(pending.generation, rotation.generation + 1);
        final undo = infinite([_ink(1, x: 65, y: 10, color: blue), tile(2, x: 74, y: 15)],
            mark: view, changed: area, presentationEpoch: BigInt.two);
        presenter.update(undo);
        expect(texture.covering, isFalse);
        expect(await colors((c) => presenter.paint(c, undo, pixelRatio: 1), all), await full(blue));
        core.finish(pending);
        await pumpEventQueue();
        expect(core.discarded.map((reply) => reply.$2), [rotation.generation, pending.generation]);
        expect(transport.presented, hasLength(accepted));
        core.finish(core.renders.last);
        await pumpEventQueue();
        presenter.update(infinite([tile(1, x: 65, y: 10), tile(2, x: 74, y: 15)],
            mark: view, presentationEpoch: BigInt.two));
        expect(texture.exactCovering, isTrue);
        expect(transport.presented, hasLength(accepted + 1));
      });

      test('busy recolor repairs both positions and rejects the rotation reply', () async {
        final view = mark(1, 0, 0);
        final selection = selected(bounds: [65, 10, 75, 20], pivot: [], angle: math.pi / 2);
        await settle(infinite([_ink(1, x: 10, y: 10), _ink(2, x: 85, y: 10)], mark: view));
        final before = core.renders.length;
        presenter.update(infinite([_ink(1, x: 65, y: 10), tile(2, x: 85, y: 10)],
            mark: view, selection: selection,
            rested: const RestedInk(x: 70, y: 15, xx: 0, xy: -1, yx: 1, yy: 0),
            changed: const ChangedInk(left: 10, top: 10, right: 75, bottom: 20, onlyAdded: false)));
        expect(core.renders, hasLength(before + 1));
        final rotation = core.renders.last;
        final recolor = infinite([_ink(1, x: 65, y: 10, color: 0xffff0000), tile(2, x: 85, y: 10)],
            mark: view, selection: selection,
            changed: const ChangedInk(left: 65, top: 10, right: 75, bottom: 20, onlyAdded: false));
        presenter.update(recolor);
        expect((texture.covering, texture.exactCovering), (true, false));
        expect(texture.patch, const ui.Rect.fromLTRB(8, 8, 77, 22));
        final clip = ((texture.layer! as IgnorePointer).child! as ClipPath).clipper!.getClip(presenter.viewport);
        const points = [(15, 15), (70, 15), (90, 15)];
        expect([for (final (x, y) in points) clip.contains(ui.Offset(x.toDouble(), y.toDouble()))],
            [false, false, true]);
        expect(await colors((c) => presenter.paint(c, recolor, pixelRatio: 1), points), [paper, 0xff0000ff, paper]);
        expect(core.renders.last, same(rotation));
        core.finish(rotation);
        await pumpEventQueue();
        expect(core.discarded.single.$2, rotation.generation);
        expect(core.renders, hasLength(before + 2));
        final still = infinite([tile(1, x: 65, y: 10), tile(2, x: 85, y: 10)], mark: view, selection: selection);
        presenter.update(still);
        expect(texture.patch, const ui.Rect.fromLTRB(8, 8, 77, 22));
        core.finish(core.renders.last);
        await pumpEventQueue();
        presenter.update(still);
        expect(texture.exactCovering, isTrue);
        expect(texture.patch, isNull);
        expect(transport.presented.last.generation, core.renders.last.generation);
      });

      test('undo after selection clears redraws oversized damage until the delayed texture arrives', () async {
        final selection = selected(bounds: [0, 0, 80, 10], pivot: []);
        presenter.update(infinite([_ink(1, color: 0xffff0000), _ink(2, x: 70, color: 0xffff0000)], selection: selection));
        await pumpEventQueue();
        FrameOut still({SelectionOut? selection}) => infinite([tile(1), tile(2, x: 70)], selection: selection);
        presenter.update(still(selection: selection));
        expect(texture.exactCovering, isTrue);
        core.answer = null;
        final before = core.renders.length;
        final undo = infinite([_ink(1, color: 0xff0000ff), _ink(2, x: 70, color: 0xff0000ff)],
            changed: const ChangedInk(left: 0, top: 0, right: 80, bottom: 10, onlyAdded: false));
        for (final frame in [undo, still()]) {
          presenter.update(frame);
          expect(texture.covering, isFalse);
          expect(texture.patch, isNull);
          expect(await colors((c) => presenter.paint(c, frame, pixelRatio: 1), [(5, 5), (45, 5), (75, 5)]),
              [0x0000ffff, paper, 0x0000ffff]);
          expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
        }
        expect(core.renders, hasLength(before + 1));
        core.finish(core.renders.last);
        await pumpEventQueue();
        final restored = still();
        presenter.update(restored);
        expect(texture.exactCovering, isTrue);
        expect(await behind(restored, const [(5, 5), (75, 5)]), [false, false]);
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
      });

      test('oversized undo after clean deselection waits for fresh ink without delaying other edits', () async {
        final selection = selected(bounds: [0, 0, 80, 10], pivot: []);
        final view = mark(1, 0, 0);
        FrameOut frame(BigInt epoch, {int? color, bool selected = false, bool changed = false}) => infinite(
          color == null ? [tile(1), tile(2, x: 70)] : [_ink(1, color: color), _ink(2, x: 70, color: color)],
          presentationEpoch: epoch, mark: view, selection: selected ? selection : null,
          changed: changed ? const ChangedInk(left: 0, top: 0, right: 80, bottom: 10, onlyAdded: false) : null,
        );
        presenter.update(frame(BigInt.one, color: 0xffff0000, selected: true));
        await pumpEventQueue();
        presenter.update(frame(BigInt.one, selected: true));
        presenter.update(frame(BigInt.one));
        expect(texture.exactCovering, isTrue);
        core.answer = null;
        final before = core.renders.length;
        for (final shown in [frame(BigInt.two, color: 0xff0000ff, changed: true), frame(BigInt.two)]) {
          presenter.update(shown);
          expect(texture.covering, isFalse);
          expect(await colors((c) => presenter.paint(c, shown, pixelRatio: 1), [(5, 5), (75, 5)]),
              [0x0000ffff, 0x0000ffff]);
        }
        expect(core.renders, hasLength(before + 1));
        core.finish(core.renders.last);
        await pumpEventQueue();
        presenter.update(frame(BigInt.two));
        expect(texture.exactCovering, isTrue);
        presenter.update(frame(BigInt.two, selected: true));
        presenter.update(frame(BigInt.two));
        for (final color in [0xff00ff00, 0xffff0000, 0xff0000ff]) {
          presenter.update(frame(BigInt.two, color: color, changed: true));
          expect((texture.covering, texture.exactCovering), (true, false));
          core.finish(core.renders.last);
          await pumpEventQueue();
        }
        presenter.update(frame(BigInt.two));
        expect(texture.exactCovering, isTrue);
      });

      for (final outlines in [2000, 2001]) {
        test('changed ink at $outlines outlines respects the patch limit', () async {
          await settle(seen([_ink(1)]));
          final count = core.renders.length;
          presenter.update(infinite([tile(1, mesh: square(0, 0, 9, 9, copies: outlines))],
              changed: const ChangedInk(left: 0, top: 0, right: 10, bottom: 10, onlyAdded: false)));
          expect(texture.covering, isTrue);
          expect(core.renders.length, count + (outlines > 2000 ? 1 : 0));
        });
      }

      testWidgets('a late picture drops only the area it already holds', (tester) async {
        final view = mark(1, 0, 0);
        presenter.update(infinite([_ink(1), _ink(2, x: 75, y: 30), _ink(3, x: 40)], mark: view));
        await tester.pump();
        core.answer = null;
        presenter.update(infinite([tile(2, x: 75, y: 30), tile(3, x: 40)], mark: view,
            changed: const ChangedInk(left: 0, top: 0, right: 10, bottom: 10, onlyAdded: false)));
        await tester.pump(const Duration(milliseconds: 250));
        final late = core.renders.last;
        presenter.update(infinite([tile(3, x: 40)], mark: view,
            changed: const ChangedInk(left: 75.2, top: 30.1, right: 84.8, bottom: 39.9, onlyAdded: false)));
        expect(texture.patch, isNull);
        core.finish(late);
        await tester.pump();
        presenter.update(infinite([tile(3, x: 40)], mark: view));
        expect(texture.patch, const ui.Rect.fromLTRB(73, 28, 87, 42));
        presenter.dispose();
      });

      testWidgets('changed ink asks for a picture as soon as the 65th piece arrives', (tester) async {
        final initial = _ink(1);
        presenter.update(seen([initial]));
        await tester.pump();
        for (var i = 0; i < 65; i++) {
          expect(core.renders, hasLength(1));
          presenter.update(infinite([grown(1, 0, base: initial.base!.toInt(), after: i)], mark: mark(1, 0, 0),
              changed: const ChangedInk(left: 0, top: 20, right: 10, bottom: 30, onlyAdded: true)));
        }
        expect(core.renders, hasLength(2));
        await tester.pump();
      });

      testWidgets('changed ink waits 250 ms after ten quick additions for one picture', (tester) async {
        final initial = _ink(1);
        presenter.update(seen([initial]));
        await tester.pump();
        presenter.update(seen([tile(1)]));
        for (var i = 0; i < 10; i++) {
          presenter.update(infinite([grown(1, 0, base: initial.base!.toInt(), after: i)], mark: mark(1, 0, 0),
              changed: const ChangedInk(left: 0, top: 20, right: 10, bottom: 30, onlyAdded: true)));
          await tester.pump(const Duration(milliseconds: 20));
        }
        await tester.pump(const Duration(milliseconds: 229));
        expect(core.renders, hasLength(1));
        await tester.pump(const Duration(milliseconds: 1));
        expect(core.renders, hasLength(2));
      });

      for (final (name, wait, view) in [
        ('250 ms after the edit', 250, (int step) => mark(1, step * 0.5, 0)),
        ('at once when ink comes in past an edge', 16, (int step) => mark(1, step * 10.0, 0)),
        ('at once when zoomed far', 16, (int step) => mark(1.0 + step * 2, 0, 0)),
      ]) {
        testWidgets('changed ink asks for a picture $name while the view keeps moving', (tester) async {
          FrameOut frame(InkMark at, {bool send = false, ChangedInk? changed}) {
            VisibleTile placed(int id, double x) => tile(id,
                x: at.x + x * at.scale, y: at.y + 40 * at.scale, scale: at.scale, mesh: send ? square(0, 0, 10, 10) : null);
            return infinite([if (send) placed(1, 40), placed(2, 60), placed(3, -5)], mark: at, changed: changed);
          }
          presenter.update(frame(mark(1, 0, 0), send: true));
          await tester.pump();
          core.answer = null;
          presenter.update(frame(mark(1, 0, 0), changed: const ChangedInk(left: 40, top: 40, right: 50, bottom: 50, onlyAdded: false)));
          expect(texture.patch, isNotNull);
          expect(core.renders, hasLength(1));
          for (var step = 1; step * 10 <= wait + 10; step++) {
            await tester.pump(const Duration(milliseconds: 10));
            presenter.update(frame(view(step)));
          }
          expect(core.renders, hasLength(2));
          presenter.dispose();
        });
      }

      test('added ink moves with the image and never reaches past its part of the screen', () async {
        await settle(seen([_ink(1), _ink(2, x: 90)]));
        presenter.update(seen([tile(1), grown(2, 90)]));
        final panned = seen([tile(1, x: -30), tile(2, x: 60)], x: -30);
        presenter.update(panned);
        expect(await above(panned, const [(65, 25), (95, 25)]), [true, false]);
        expect(texture.kept, const ui.Rect.fromLTRB(0, 0, 69, 50));
        expect((await above(panned, const [(68, 25), (69, 25)])), [true, false]);
      });

      test('taken away ink stays until the next image, and a long erase shows images as it goes', () async {
        await settle(seen([_ink(1), _ink(2, x: 40)]));
        final shown = <int>{};
        for (var step = 0; step < 5; step++) {
          final frame = seen([tile(1), _ink(2, x: 40)]);
          presenter.update(frame);
          shown.add(((texture.layer! as IgnorePointer).child! as Texture).textureId);
          expect((texture.covering, texture.exactCovering), (true, false));
          expect(await behind(frame, const [(5, 5), (45, 5)]), [false, false]);
          core.finish(core.renders.last);
          await pumpEventQueue();
        }
        expect(shown, hasLength(3), reason: 'each finished image is shown though the ink changed again');
        final still = seen([tile(1), tile(2, x: 40)]);
        presenter.update(still);
        expect(texture.exactCovering, isTrue);
        presenter.update(seen([tile(1)]));
        expect((texture.covering, texture.exactCovering), (true, false), reason: 'a tile that lost all its ink');
      });

      test('a zoom of any size stretches the image and asks for a sharp one at once', () async {
        for (final (scale, kept) in [(3.0, null), (0.3, const ui.Rect.fromLTRB(0, 0, 29, 14))]) {
          await settle(seen([_ink(1), _ink(2, x: 95)]));
          final renders = core.renders.length;
          presenter.update(seen([tile(1, scale: scale), if (scale < 1) tile(2, x: 95 * scale, scale: scale)], scale: scale));
          expect((texture.covering, texture.kept), (true, kept), reason: 'at $scale');
          final clip = (texture.layer! as IgnorePointer).child! as ClipRect;
          expect((clip.child! as Transform).transform.storage[0], closeTo(scale, 1e-9));
          expect(core.renders, hasLength(renders + 1));
          core.finish(core.renders.last);
          await pumpEventQueue();
        }
      });

      test('a zoom that only leaves out a tile with no stroke in view waits for the next image', () async {
        await settle(seen([_ink(1, x: 45, y: 20), tile(2, mesh: spread(0, 0, right: 100, bottom: 50))]));
        final renders = core.renders.length;
        presenter.update(seen([tile(1, x: 43.5, y: 18.5, scale: 1.3)], scale: 1.3, x: -15, y: -7.5));
        expect((texture.covering, texture.kept), (true, null));
        expect(core.renders, hasLength(renders));
      });

      VisibleTile numbered(int id, {required int generation, required int base, double x = 0, bool changed = true, int? after}) {
        final whole = _ink(id, x: x), added = after == null ? null : grown(id, x);
        return VisibleTile(id: whole.id, transform: whole.transform, changedMesh: changed ? whole.changedMesh : null,
            changedStyles: changed ? whole.changedStyles : null, bounds: whole.bounds, contentGeneration: BigInt.from(generation),
            base: BigInt.from(base), addedMesh: added?.addedMesh, addedStyles: added?.addedStyles, addedAfter: after);
      }

      for (final (what, changed) in [
        ('written', () => numbered(1, generation: 2, base: 1, after: 1)),
        ('erased', () => numbered(1, generation: 2, base: 2)),
      ]) {
        for (final moreInk in [false, true]) {
          test('undoing ink just $what throws away the image under way${moreInk ? ', also when the tile changes once more' : ''}', () async {
            await settle(seen([numbered(1, generation: 1, base: 1)]));
            final before = transport.presented.length;
            presenter.update(seen([changed()]));
            final late = core.renders.last;
            presenter.update(seen([numbered(1, generation: 1, base: 3)]));
            expect((texture.exactCovering, texture.added.length), (true, 0), reason: 'the image holds this very ink');
            if (moreInk) presenter.update(seen([numbered(1, generation: 4, base: 4)]));
            core.finish(late);
            await pumpEventQueue();
            expect((transport.presented.length, core.discarded.length), (before, 1));
            expect(texture.covering, isTrue);
          });
        }
      }

      VisibleTile first(double x) => numbered(1, generation: 1, base: 1, x: x, changed: false);
      for (final (what, id, written, erased) in [
        ('other ink', 1, () => [numbered(1, generation: 2, base: 1, x: 3, after: 1)], () => [numbered(1, generation: 3, base: 3, x: 6)]),
        ('it', 2, () => [first(3), numbered(2, generation: 2, base: 7, x: 3, after: 0)], () => [first(6)]),
      ]) {
        test('a new stroke outlives erasing $what and an undo while an image without the erased ink is under way', () async {
          await settle(seen([numbered(1, generation: 1, base: 1)]));
          presenter.update(seen([first(3)], x: 3));
          final moved = core.renders.last;
          presenter.update(seen(written(), x: 3));
          presenter.update(seen(erased(), x: 6));
          core.finish(moved);
          await pumpEventQueue();
          presenter.update(seen(erased(), x: 6));
          final late = core.renders.last, before = transport.presented.length;
          expect(late, isNot(moved));
          final undone = seen([if (id == 2) first(6), numbered(id, generation: 2, base: 9, x: 6)], x: 6);
          presenter.update(undone);
          expect(await above(undone, const [(11, 25)]), [true]);
          core.finish(late);
          await pumpEventQueue();
          presenter.update(undone);
          expect(transport.presented, hasLength(before));
          expect(await above(undone, const [(11, 25)]), [true]);
        });
      }

      test('undoing the last of two quick strokes takes it away at once, and the image under way does not bring it back', () async {
        await settle(seen([numbered(1, generation: 1, base: 1)]));
        presenter.update(seen([first(3)], x: 3));
        final moved = core.renders.last;
        for (final generation in [2, 3]) {
          presenter.update(seen([numbered(1, generation: generation, base: 1, x: 3, after: generation - 1)], x: 3));
        }
        core.finish(moved);
        await pumpEventQueue();
        presenter.update(seen([numbered(1, generation: 3, base: 1, x: 3)], x: 3));
        expect(texture.added, hasLength(2));
        final late = core.renders.last, before = transport.presented.length;
        final undone = seen([numbered(1, generation: 2, base: 4, x: 3)], x: 3);
        presenter.update(undone);
        expect((texture.covering, texture.added.length), (true, 1));
        core.finish(late);
        await pumpEventQueue();
        presenter.update(undone);
        expect((transport.presented.length, texture.added.length), (before, 1));
      });

      for (final (what, written, left) in [
        ('taken back with its new tile', () => [tile(1), grown(2, 40, base: 7)], () => [tile(1, x: 3)]),
        ('in a tile whose other ink was never sent', () => [tile(1)], () => [tile(1, x: 3), grown(2, 43, base: 8, after: 3)]),
      ]) {
        testWidgets('an image counts as old with ink $what', (tester) async {
          presenter.update(seen([_ink(1)]));
          await tester.pump();
          presenter.update(seen([tile(1)]));
          core.answer = null;
          presenter.update(seen(written()));
          presenter.update(seen(left(), x: 3));
          expect(texture.covering, isTrue);
          await tester.pump(texture.staleLimit);
          presenter.update(seen(left(), x: 3));
          expect((texture.covering, texture.lastMotionRejectReason), (false, 'picture_too_late'));
          presenter.dispose();
          await tester.pump(const Duration(seconds: 5));
        });
      }

      test('ink the painter left out does not come back when a new tile gets the same number', () async {
        await settle(seen([_ink(1)]));
        presenter.update(seen([tile(1), grown(2, 40, base: 7)]));
        presenter.update(seen([tile(1)], canvas: 2));
        expect(texture.covering, isFalse);
        presenter.update(seen([tile(1), grown(2, 40, base: 9)]));
        expect((texture.covering, texture.added.length), (true, 1));
      });

      for (final x in [0.0, 3.0]) {
        test('an image made while the painter drew holds the next erase too${x > 0 ? ' after a pan' : ''}', () async {
          core.answer = null;
          presenter.update(seen([_ink(1, x: 5)], x: 5));
          presenter.update(seen([tile(1, x: 5)], x: 5));
          core.finish(core.renders.single);
          await pumpEventQueue();
          presenter.update(seen([tile(1, x: 5 + x)], x: 5 + x));
          expect(texture.exactCovering, x == 0);
          presenter.update(seen([_ink(1, x: 5 + x)], x: 5 + x));
          expect((texture.covering, texture.lastMotionRejectReason), (true, 'no_shown'));
        });
      }

      test('an image that is behind only where the screen is too still comes up', () async {
        await settle(seen([_ink(1), _ink(2, x: 40)]));
        presenter.update(seen([tile(1), _ink(2, x: 40)]));
        final late = core.renders.last, before = transport.presented.length;
        presenter.update(seen([tile(1), tile(2, x: 40)]));
        presenter.update(seen([_ink(1), tile(2, x: 40)]));
        core.finish(late);
        await pumpEventQueue();
        expect(transport.presented, hasLength(before + 1));
      });

      for (final picture in [200, 1100, 3000]) {
        testWidgets('a long erase never waits for the painter when an image takes $picture ms', (tester) async {
          presenter.update(seen([_ink(1)]));
          await tester.pump();
          presenter.update(seen([tile(1)]));
          core.answer = null;
          final done = <_Render, Timer>{};
          final painted = <int>[];
          for (var now = 0; now < 9000; now += 100) {
            presenter.update(seen([_ink(1)]));
            if (!texture.covering) painted.add(now);
            for (final render in core.renders.skip(1)) {
              done[render] ??= Timer(Duration(milliseconds: picture), () => core.finish(render));
            }
            await tester.pump(const Duration(milliseconds: 100));
          }
          expect(painted, isEmpty);
          expect(transport.presented.length, greaterThan(9000 ~/ (picture + 200)));
          presenter.dispose();
          await tester.pump(const Duration(seconds: 5));
        });
      }

      test('a frame between two images still shows one', () async {
        await settle(seen([_ink(1)]));
        texture.motionRejectReasons.clear();
        transport.presentGate = Completer<void>();
        presenter.update(seen([grown(1, 0)]));
        core.finish(core.renders.last);
        await pumpEventQueue();
        expect(transport.presented, hasLength(2));
        presenter.update(seen([tile(1)]));
        expect(texture.covering, isTrue);
        transport.presentGate!.complete();
        await pumpEventQueue();
        final renders = core.renders.length;
        await pumpEventQueue();
        expect(core.renders, hasLength(renders), reason: 'no third image before a frame has used the second');
        presenter.update(seen([tile(1, x: 3)], x: 3));
        expect(texture.covering, isTrue);
        expect(texture.motionRejectReasons, isEmpty);
      });

      test('an image never brings back what the painter already replaced', () async {
        await settle(seen([_ink(1)]));
        presenter.update(seen([_ink(1)], canvas: 2));
        expect(texture.covering, isFalse, reason: 'ink of another canvas');
        presenter.update(seen([_ink(1)]));
        expect((texture.covering, texture.lastMotionRejectReason), (false, 'older_than_screen'));
      });

      test('a resized window keeps the image at its own size', () async {
        await settle(seen([_ink(1)]));
        texture.viewport = presenter.viewport = const ui.Size(140, 70);
        presenter.update(seen([tile(1, x: 20, y: 10)], x: 20, y: 10));
        expect(texture.covering, isTrue);
        final box = (((texture.layer! as IgnorePointer).child! as ClipRect).child! as Transform).child! as OverflowBox;
        expect((box.maxWidth, box.maxHeight, box.alignment), (100, 50, Alignment.topLeft));
        expect((core.renders.last.width, core.renders.last.height), (140, 70));
      });
    });
  }
}
