part of '../vello_texture_test.dart';

extension _SelectionCases on _TextureCases {
  void registerSelection() {
    group('selection drags', () {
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

      List<(int, double, double, double, double)> placed(_Render render) => [
        for (final p in render.placements) (p.tile.toInt(), p.scale, p.angle, p.dx, p.dy),
      ];

      FrameOut drag({List<VisibleTile>? lifted, Mesh? mesh, double angle = 0, double dx = 20, double scale = 1,
              List<VisibleTile>? tiles, int? view, List<double> bounds = const [40, 10, 50, 20]}) =>
          infinite(tiles ?? [tile(1)], view: view, selection: selected(lifted: lifted, mesh: mesh, bounds: bounds,
              pivot: [45, 15], dx: dx, angle: angle, scale: scale));

      setUp(() async {
        texture = await opened();
        presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)..viewport = const ui.Size(100, 50);
        presenter.update(infinite([_ink(1), _ink(2, x: 40, y: 10)]));
        await pumpEventQueue();
      });

      tearDown(() => presenter.dispose());

      test('keep order only with a layer above and no live ink between', () {
        final selection = drag();
        expect(VelloTexture.keepsOrder(selection), isFalse);
        expect(VelloTexture.keepsOrder(selection, liveAbove: true), isTrue);
        final lasso = infinite([tile(1)], selection: selected(bounds: [0, 0, 1, 1], pivot: []),
            live: triangles([0, 0, 1, 0, 0, 1]));
        expect(VelloTexture.keepsOrder(lasso, liveAbove: true), isTrue, reason: 'a box without floating ink');
        final both = infinite([tile(1)], selection: drag().selection, live: triangles([0, 0, 1, 0, 0, 1]));
        expect(VelloTexture.keepsOrder(both, liveAbove: true), isFalse,
            reason: 'live ink would have to sit between committed and floating ink');
      });

      ui.Offset shownAt(Widget layer, ui.Offset p) {
        Widget? child = layer;
        while (child is IgnorePointer || child is ClipRect) {
          child = child is IgnorePointer ? child.child : (child as ClipRect).child;
        }
        if (child is! Transform) return p;
        final m = child.transform;
        return ui.Offset(m.entry(0, 0) * p.dx + m.entry(0, 1) * p.dy + m.entry(0, 3),
            m.entry(1, 0) * p.dx + m.entry(1, 1) * p.dy + m.entry(1, 3));
      }

      test('moving floating ink renders on its own target and shows at every frame\'s pose', () async {
        final lifting = drag(lifted: [tile(2, x: 40, y: 10)]);
        presenter.update(lifting);
        expect(texture.covering, isFalse, reason: 'the lifted tile left committed ink, so the old image is stale');
        final at = [(5, 5), (65, 15), (45, 15)];
        final first = await colors((c) => presenter.paint(c, lifting, pixelRatio: 1, selectionChrome: false), at);
        expect([first[0] != paper, first[1] != paper, first[2]], [true, true, paper],
            reason: 'the painter draws the frame a drag starts');
        await pumpEventQueue();
        expect(core.of(0).last.changed, isEmpty);
        expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)], reason: 'the lifted tile left committed ink');
        expect(core.of(0).last.keep, [BigInt.one, BigInt.two], reason: 'the committed target keeps the lifted ink');
        expect(core.of(1), isEmpty, reason: 'the floating target opened during the first frame');

        final moving = drag(dx: 20);
        presenter.update(moving);
        expect((texture.covering, texture.coversFloating), (true, false),
            reason: 'committed ink is on the texture while the floating ink waits for its first render');
        expect(texture.floatingLayer, isNull);
        expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1, selectionChrome: false), at), [paper, paper, paper]);
        final above = await colors(presenter.paintAbove, at);
        expect([above[0], above[1] != clear, above[2]], [clear, true, clear],
            reason: 'until then the painter draws the floating ink once, above the texture');
        await pumpEventQueue();
        expect(core.of(1).single.changed.map((t) => t.id), [BigInt.two], reason: 'the floating target gets the ink once');
        expect(placed(core.of(1).single), [(2, 1.0, 0.0, 60.0, 10.0)], reason: 'only floating ink, at the frame\'s pose');
        expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)], reason: 'committed ink renders without it');

        final draws = texture.floatingFrames;
        var drawnAt = 20.0;
        for (final (step, dx) in [(1, 23.0), (2, 26.5), (3, 30.0)]) {
          final pose = drag(dx: dx);
          presenter.update(pose);
          expect((texture.covering, texture.coversFloating, texture.floatingExact), (true, true, false),
              reason: 'step $step shows the last floating image moved to this frame\'s pose');
          final shown = shownAt(texture.floatingLayer!, ui.Offset(40 + drawnAt, 10));
          expect(shown.dx, closeTo(40 + dx, 0.5), reason: 'step $step places the ink where the drag holds it now');
          final shift = shown.dx - (40 + drawnAt);
          expect(shift, shift.roundToDouble(), reason: 'by whole pixels, so the shift needs no filtering');
          expect(shown.dy, closeTo(10, 1e-9));
          drawnAt = dx;
          expect(await colors((c) => presenter.paint(c, pose, pixelRatio: 1, selectionChrome: false), at), [paper, paper, paper],
              reason: 'the screen paint leaves committed and floating ink to the textures');
          expect(await colors(presenter.paintAbove, at), [clear, clear, clear], reason: 'only chrome goes above');
          await pumpEventQueue();
          expect(placed(core.of(1).last), [(2, 1.0, 0.0, 40 + dx, 10.0)], reason: 'the next image renders at this pose');
          expect(core.of(1).last.changed, isEmpty, reason: 'and reuses the ink the floating target holds');
        }
        expect(texture.floatingFrames - draws, 3);
        presenter.update(drag(dx: 30));
        expect(texture.floatingExact, isTrue, reason: 'a held pose shows its own image, untransformed');
        final export = await colors((c) => presenter.paint(c, drag(dx: 30), selectionChrome: false), [(5, 5), (75, 15), (45, 15)]);
        expect([export[0] != paper, export[1] != paper, export[2]], [true, true, paper],
            reason: 'the CPU reference includes every stroke where the drag holds it');

        final turning = drag(angle: math.pi / 2, dx: 30);
        presenter.update(turning);
        expect((texture.covering, texture.coversFloating), (true, true), reason: 'a turn reuses the image too');
        final corner = shownAt(texture.floatingLayer!, const ui.Offset(70, 10));
        expect([corner.dx, corner.dy], [closeTo(80, 1e-9), closeTo(10, 1e-9)],
            reason: 'the image turns about the pivot to this frame\'s angle');
        await pumpEventQueue();
        final turned = placed(core.of(1).last).single;
        expect(turned.$3, math.pi / 2);
        expect([turned.$4, turned.$5], [closeTo(80, 1e-9), closeTo(10, 1e-9)]);
        presenter.update(turning);
        expect(texture.floatingExact, isTrue);

        presenter.update(drag(dx: 30, scale: 2));
        expect(texture.coversFloating, isFalse, reason: 'an image scaled that far would blur, so the painter draws it');
        await pumpEventQueue();
        presenter.update(drag(dx: 30, scale: 2));
        expect(texture.floatingExact, isTrue, reason: 'until the image at that scale is ready');
      });

      test('while ink is stretched, the last image shows at the new stretch and mirrors, and never in another drag', () async {
        FrameOut pull(double x, double y, {int drag = 1, bool baked = true}) {
          final mesh = square(math.min(0, 10 * x), math.min(0, 10 * y), math.max(0, 10 * x), math.max(0, 10 * y));
          return infinite([tile(1)], selection: selected(mesh: baked ? mesh : null, bounds: [
            40 + math.min(0, 10 * x), 20 + math.min(0, 10 * y), 40 + math.max(0, 10 * x), 20 + math.max(0, 10 * y),
          ], pivot: [40, 20], stretch: Stretch(drag: drag, x: x, y: y)));
        }

        Future<void> held(double x, double y) async {
          for (var i = 0; i < 3; i++) {
            await pumpEventQueue();
            presenter.update(pull(x, y, baked: false));
          }
        }

        presenter.update(pull(1, 1));
        await held(1, 1);
        expect(texture.coversFloating, isTrue);
        var far = const ui.Offset(50, 30);
        for (final (x, y, corner) in const [
          (1.1, 1.0, ui.Offset(51, 30)),
          (1.1, 0.9, ui.Offset(51, 29)),
          (-1.1, 0.9, ui.Offset(29, 29)),
          (-1.1, -0.9, ui.Offset(29, 11)),
        ]) {
          final from = core.of(1).last.placements.single;
          final last = texture.floatingExact;
          presenter.update(pull(x, y));
          expect(texture.coversFloating, isTrue, reason: 'stretched by $x and $y');
          expect((last, texture.floatingExact), (true, false));
          expect((from.dx, from.dy), (40.0, 20.0));
          final shown = shownAt(texture.floatingLayer!, far);
          expect((shown - corner).distance, lessThan(1e-6), reason: 'the far corner at $x and $y');
          far = corner;
          await held(x, y);
          expect(texture.floatingExact, isTrue, reason: 'then an image of the ink as it is now');
        }
        presenter.update(pull(-2, -0.9));
        expect(texture.coversFloating, isFalse, reason: 'pulled that far at once, the painter draws it');
        await held(-2, -0.9);
        expect(texture.floatingExact, isTrue);
        presenter.update(pull(-2, -0.9, drag: 2));
        expect(texture.coversFloating, isFalse, reason: 'another drag never shows an image of this one');
      });

      test('an image holding all the floating ink follows a drag past the edge of the screen', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        presenter.update(drag());
        await pumpEventQueue();
        presenter.update(drag(dx: 21));
        await pumpEventQueue();
        for (final dx in [50.0, 51.0, 60.0, 51.0, 30.0]) {
          presenter.update(drag(dx: dx));
          expect(texture.coversFloating, isTrue, reason: 'at $dx');
          expect(shownAt(texture.floatingLayer!, const ui.Offset(61, 10)).dx, closeTo(40 + dx, 1e-9));
          await pumpEventQueue();
        }
        presenter.update(drag(dx: 30));
        expect(texture.floatingExact, isTrue, reason: 'back inside, the drag renders again');
      });

      test('ink grabbed partly past the edge of the screen still gets an image of all of it', () async {
        for (final (dx, scale, angle, drawnAt) in [
          (57.0, 1.0, 0.0, 88.0),
          (-45.0, 1.0, 0.0, 2.0),
          (55.0, 2.0, 0.0, 78.0),
          (57.0, 1.0, math.pi / 2, 98.0),
        ]) {
          presenter.update(infinite([_ink(1), _ink(2, x: 40, y: 10)], view: 1));
          await pumpEventQueue();
          presenter.update(infinite([tile(1), tile(2, x: 40, y: 10)], view: 1));
          for (final lifted in [[tile(2, x: 40, y: 10)], null, null]) {
            presenter.update(drag(lifted: lifted, dx: dx, scale: scale, angle: angle, view: 1));
            expect(texture.coversFloating, isTrue, reason: 'the last image or the new one holds the ink at $dx');
            await pumpEventQueue();
          }
          presenter.update(drag(dx: dx, scale: scale, angle: angle, view: 1));
          expect(texture.showsFloating, isTrue, reason: 'at $dx');
          final render = placed(core.of(1).last).single;
          expect(render.$4, closeTo(drawnAt, 1e-9), reason: 'drawn whole, two pixels inside the screen');
          final shown = shownAt(texture.floatingLayer!, ui.Offset(render.$4, render.$5));
          final corner = angle == 0 ? ui.Offset(45 + dx - 5 * scale, 15 - 5 * scale) : ui.Offset(50 + dx, 10);
          expect((shown - corner).distance, lessThan(1e-9), reason: 'and shown where the drag holds it');
          final renders = core.of(1).length;
          presenter.update(drag(dx: dx + 1, scale: scale, angle: angle, view: 1));
          await pumpEventQueue();
          expect(texture.showsFloating, isTrue);
          expect(core.of(1), hasLength(renders), reason: 'the image only moves while the ink reaches past the edge');
          presenter.update(infinite([_ink(1), _ink(2, x: 40, y: 10)], view: 2));
          await pumpEventQueue();
        }
      });

      test('a frame never shows a floating image of other ink, nor one the ink did not fit in', () async {
        const taller = [40.0, 0.0, 50.0, 60.0];
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)], dx: 50, bounds: taller));
        await pumpEventQueue();
        presenter.update(drag(dx: 50, bounds: taller));
        await pumpEventQueue();
        expect(placed(core.of(1).single).single.$4, 90);
        final cutOff = drag(dx: 51, bounds: taller);
        presenter.update(cutOff);
        expect(texture.coversFloating, isFalse, reason: 'an image drawn with the ink cut off is never shown');
        await colors((c) => presenter.paint(c, cutOff, pixelRatio: 1, selectionChrome: false), const []);
        final cut = await colors(presenter.paintAbove, [(95, 15)]);
        expect(cut.single != clear, isTrue, reason: 'the painter draws the floating ink instead');

        final other = drag(mesh: square(-5, -5, 5, 5), tiles: [tile(1), tile(2, x: 40, y: 10)]);
        presenter.update(other);
        expect(texture.coversFloating, isFalse, reason: 'another drag\'s ink never shows an older drag\'s image');
      });

      test('a release shows vectors until the texture holds the dropped ink, never both', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        presenter.update(drag());
        await pumpEventQueue();
        presenter.update(drag(dx: 22));
        expect(texture.coversFloating, isTrue);
        final dropped = infinite([tile(1), _ink(2, x: 62, y: 10)], selection: selected(bounds: [62, 10, 72, 20], pivot: []));
        presenter.update(dropped);
        expect((texture.covering, texture.coversFloating), (false, false));
        expect(texture.floatingLayer, isNull, reason: 'the floating image goes the frame the drag ends');
        final at = [(5, 5), (67, 15), (45, 15)];
        final vectors = await colors((c) => presenter.paint(c, dropped, pixelRatio: 1, selectionChrome: false), at);
        expect([vectors[0] != paper, vectors[1] != paper, vectors[2]], [true, true, paper],
            reason: 'no frame misses the dropped ink');
        expect(presenter.leftAbove, isFalse);
        await pumpEventQueue();
        expect(core.of(0).last.changed.map((t) => t.id), [BigInt.two]);
        expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0), (2, 1.0, 0.0, 62.0, 10.0)]);
        final settled = infinite([tile(1), tile(2, x: 62, y: 10)], selection: dropped.selection);
        presenter.update(settled);
        expect((texture.covering, texture.coversFloating), (true, false));
        expect(await colors((c) => presenter.paint(c, settled, pixelRatio: 1, selectionChrome: false), at), [paper, paper, paper]);
      });

      test('a cancelled drag shows the ink where it was, with no floating frame', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        presenter.update(drag());
        await pumpEventQueue();
        presenter.update(drag(dx: 24));
        expect(texture.coversFloating, isTrue);
        final cancelled = infinite([tile(1), _ink(2, x: 40, y: 10)], selection: selected(bounds: [40, 10, 50, 20], pivot: []));
        presenter.update(cancelled);
        expect((texture.covering, texture.coversFloating, texture.floatingLayer), (false, false, null));
        final at = [(5, 5), (45, 15), (65, 15)];
        final vectors = await colors((c) => presenter.paint(c, cancelled, pixelRatio: 1, selectionChrome: false), at);
        expect([vectors[0] != paper, vectors[1] != paper, vectors[2]], [true, true, paper],
            reason: 'the ink shows where it was, and nowhere else');
        await pumpEventQueue();
        expect(core.of(0).last.changed.map((t) => t.id), [BigInt.two]);
        expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0), (2, 1.0, 0.0, 40.0, 10.0)]);
        presenter.update(infinite([tile(1), tile(2, x: 40, y: 10)], selection: cancelled.selection));
        expect((texture.covering, texture.coversFloating), (true, false));
      });

      test('a floating mesh is sent once, and the painter draws new highlighter ink above', () async {
        final mesh = square(-5, -5, 5, 5);
        final tiles = [tile(1), tile(2, x: 40, y: 10)];
        presenter.update(drag(mesh: mesh, tiles: tiles));
        await pumpEventQueue();
        presenter.update(drag(tiles: tiles));
        await pumpEventQueue();
        expect(core.of(1).single.changed.map((t) => t.id), [VelloTiles.floatingId]);
        expect(placed(core.of(1).single), [(-2, 1.0, 0.0, 65.0, 15.0)]);
        presenter.update(drag(tiles: tiles));
        expect(texture.floatingExact, isTrue);
        presenter.update(drag(angle: 0.25, tiles: tiles));
        expect(texture.coversFloating, isTrue);
        await pumpEventQueue();
        expect(core.of(1).last.changed, isEmpty);
        expect(placed(core.of(1).last).single.$3, 0.25);

        final glow = SelectionOut(hasEmbed: false, hasInk: true, outline: Float32List(0),
            bounds: Float32List.fromList([40, 10, 50, 20]), mesh: mesh,
            styles: [StyleRun(color: 0xfff5c518, isHighlighter: true, indexStart: 0, indexCount: 0, outlineStart: 0,
                outlineCount: 1, outlinePointStart: 0, bounds: Float32List.fromList([-5, -5, 5, 5]))],
            pivot: Float32List.fromList([45, 15]), scale: 1, angle: 0, moved: Float32List.fromList([20, 0]));
        final highlighted = infinite(tiles, selection: glow);
        presenter.update(highlighted);
        expect((texture.covering, texture.coversFloating), (true, false));
        expect(await colors((c) => presenter.paint(c, highlighted, pixelRatio: 1, selectionChrome: false), [(65, 15), (5, 5)]),
            [paper, paper]);
        final above = await colors(presenter.paintAbove, [(65, 15), (5, 5)]);
        expect([above[0] != clear, above[1]], [true, clear], reason: 'it blends with the texture from the layer above');
      });

      for (final (name, color, tint) in [
        ('light', 0xffffffff, VelloTint.darken),
        ('dark', 0xff1c1c1e, VelloTint.normal),
      ]) {
        test('lifted highlighters are tinted for $name paper', () async {
          final spec = PaperSpecOut(pattern: PaperPattern.blank, paperColor: color, basePattern: PaperPattern.blank,
              spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: color, imageCoverFit: true);
          final from = drag(mesh: square(-5, -5, 5, 5)).selection!;
          final glow = SelectionOut(hasEmbed: false, hasInk: true, outline: from.outline, bounds: from.bounds, mesh: from.mesh,
              styles: _ink(9, color: 0xfff5c518, highlighter: true).changedStyles, pivot: from.pivot, scale: 1, angle: 0,
              moved: from.moved);
          presenter.update(infinite([tile(1)], paper: spec, selection: glow));
          await pumpEventQueue();
          presenter.update(infinite([tile(1)], paper: spec, selection: drag().selection));
          await pumpEventQueue();
          expect(core.of(1).single.changed.single.runs.single.tint, tint);
        });
      }

      Mesh rings(int contours, int points) => Mesh(
            vertices: Float32List(0),
            indices: Uint32List(0),
            outlinePoints: Float32List.fromList([
              for (var c = 0; c < contours; c++)
                for (var i = 0; i < points; i++) ...[
                  5 * math.cos(2 * math.pi * i / points), 5 * math.sin(2 * math.pi * i / points),
                ],
            ]),
            outlineCounts: Uint32List.fromList(List.filled(contours, points)),
          );

      for (final (what, mesh, sizes) in [
        ('over 1,024 contours', () => square(-5, -5, 5, 5, copies: 2500), [1024, 1024, 452]),
        ('over 400,000 floats', () => rings(5, 50000), [4, 1]),
      ]) {
        test('a floating mesh $what stays on the textures in pieces', () async {
          final tiles = [tile(1), tile(2, x: 40, y: 10)];
          final whole = mesh();
          presenter.update(drag(mesh: whole, tiles: tiles));
          await pumpEventQueue();
          presenter.update(drag(tiles: tiles));
          await pumpEventQueue();
          final sent = core.of(1).single;
          expect(sent.changed.map((piece) => piece.counts.length), sizes);
          expect(sent.placements.map((place) => place.tile), sent.changed.map((piece) => piece.id));
          expect([for (final piece in sent.changed) ...piece.points], whole.outlinePoints);
          presenter.update(drag(dx: 23, tiles: tiles));
          expect((texture.covering, texture.coversFloating), (true, true));
          await pumpEventQueue();
          expect(core.of(1).last.changed, isEmpty, reason: 'a move sends no ink again');
          final still = drag(dx: 23, tiles: tiles);
          presenter.update(still);
          expect(await colors((c) => presenter.paint(c, still, pixelRatio: 1, selectionChrome: false), [(5, 5), (68, 15)]),
              [paper, paper], reason: 'the painter leaves all ink to the textures');
          expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
        });
      }

      test('one contour too large for the GPU leaves all ink to the painter', () async {
        final tiles = [tile(1), tile(2, x: 40, y: 10)];
        presenter.update(drag(mesh: rings(1, 200001), tiles: tiles));
        await pumpEventQueue();
        final moving = drag(tiles: tiles);
        presenter.update(moving);
        expect((texture.covering, texture.coversFloating), (false, false));
        final painted = await colors((c) => presenter.paint(c, moving, pixelRatio: 1, selectionChrome: false), [(5, 5), (65, 15)]);
        expect(painted.every((color) => color != paper), isTrue);
      });

      FrameOut embedDrag({Mesh? mesh, double dx = 20, double angle = 0, double scale = 1}) {
        final at = drag(dx: dx, angle: angle, scale: scale).selection!;
        return infinite([tile(1), tile(2, x: 40, y: 10)], selection: SelectionOut(hasEmbed: true, hasInk: false,
            outline: at.outline, bounds: at.bounds, mesh: mesh, styles: mesh == null ? null : const [], pivot: at.pivot,
            scale: at.scale, angle: at.angle, moved: at.moved));
      }

      test('dragging an embed alone leaves the ink on the texture', () async {
        for (final (what, frame) in [
          ('the start', embedDrag(mesh: triangles([]), dx: 0)),
          ('a move', embedDrag()),
          ('a resize', embedDrag(scale: 1.5)),
          ('a turn', embedDrag(angle: 0.25)),
        ]) {
          presenter.update(frame);
          expect(texture.exactCovering, isTrue, reason: what);
          expect(await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), [(5, 5), (45, 15)]),
              [paper, paper], reason: 'the painter leaves all ink to the texture at $what');
          expect(presenter.lastInkPath, InkPresentationPath.gpuDirect, reason: what);
        }
      });

      test('dragging an embed right after ink shows none of the ink dragged before', () async {
        final tiles = [tile(1), tile(2, x: 40, y: 10)];
        for (final mesh in [triangles([]), null]) {
          presenter.update(drag(mesh: square(-5, -5, 5, 5), tiles: tiles));
          await pumpEventQueue();
          presenter.update(drag(tiles: tiles));
          await pumpEventQueue();
          presenter.update(drag(tiles: tiles));
          expect(texture.floatingLayer, isNotNull);
          presenter.update(embedDrag(mesh: mesh));
          await pumpEventQueue();
          presenter.update(embedDrag(dx: 21));
          expect(texture.floatingLayer, isNull,
              reason: mesh == null ? 'without a floating mesh' : 'with an empty floating mesh');
        }
      });

      test('a drag of everything on screen shows the floating texture alone', () async {
        presenter.update(drag(lifted: [tile(1), tile(2, x: 40, y: 10)], tiles: []));
        await pumpEventQueue();
        presenter.update(drag(tiles: []));
        await pumpEventQueue();
        final moving = drag(dx: 22, tiles: []);
        presenter.update(moving);
        expect((texture.covering, texture.coversFloating, texture.eligible), (false, true, true));
        final at = [(27, 5), (67, 15), (5, 5)];
        expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1, selectionChrome: false), at),
            [paper, paper, paper]);
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
        final unaligned = await colors(
            (c) => presenter.paintScreen(c, moving, pixelRatio: 1, deviceAligned: false, selectionChrome: false), at);
        expect([unaligned[0] != paper, unaligned[1] != paper, unaligned[2]], [true, true, paper],
            reason: 'an unaligned paint cannot use a texture');

        final dropped = infinite([_ink(1, x: 22), _ink(2, x: 62, y: 10)], selection: selected(bounds: [62, 10, 72, 20], pivot: []));
        presenter.update(dropped);
        expect((texture.coversFloating, texture.floatingLayer), (false, null));
        final settled = await colors((c) => presenter.paint(c, dropped, pixelRatio: 1, selectionChrome: false), at);
        expect(texture.covering || (settled[0] != paper && settled[1] != paper), isTrue,
            reason: 'the dropped ink is on the texture or in the painting');
        expect(settled[2], paper);
      });

      test('floating ink waits while committed ink on screen has no image', () async {
        final tiles = [tile(1), tile(2, x: 40, y: 10)];
        presenter.update(drag(mesh: square(-5, -5, 5, 5), tiles: tiles));
        await pumpEventQueue();
        presenter.update(drag(tiles: tiles));
        await pumpEventQueue();
        presenter.update(drag(tiles: tiles));
        expect(texture.coversFloating, isTrue);
        presenter.update(drag(tiles: [_ink(1, x: 3), tile(2, x: 40, y: 10)]));
        expect((texture.covering, texture.coversFloating), (false, false));
      });

      test('the last floating image stays up until the next one is presented', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        presenter.update(drag());
        await pumpEventQueue();
        final gate = transport.presentGate = Completer<void>();
        presenter.update(drag(dx: 21));
        await pumpEventQueue();
        expect(transport.presented.last.retire, isNotEmpty);
        presenter.update(drag(dx: 24));
        expect(texture.coversFloating, isTrue, reason: 'the next image is not up yet');
        final shown = shownAt(texture.floatingLayer!, const ui.Offset(60, 10));
        expect(shown.dx, closeTo(64, 1e-9), reason: 'the last image follows the drag');
        transport.presentGate = null;
        gate.complete();
        await pumpEventQueue();
        presenter.update(drag(dx: 24));
        await pumpEventQueue();
        presenter.update(drag(dx: 24));
        expect(texture.floatingExact, isTrue);
      });

      test('a new floating image is shown before the next one renders', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        presenter.update(drag());
        await pumpEventQueue();
        final before = transport.presented.length;
        final gate = transport.presentGate = Completer<void>();
        presenter.update(drag(dx: 21));
        await pumpEventQueue();
        presenter.update(drag(dx: 22));
        transport.presentGate = null;
        gate.complete();
        await pumpEventQueue();
        expect(placed(core.of(1).last).single.$4, 61, reason: 'no frame has shown the image of that pose yet');
        final next = transport.presentGate = Completer<void>();
        presenter.update(drag(dx: 23));
        expect(texture.coversFloating, isTrue);
        await pumpEventQueue();
        presenter.update(drag(dx: 24));
        expect(texture.coversFloating, isTrue);
        transport.presentGate = null;
        next.complete();
        await pumpEventQueue();
        expect(transport.presented.skip(before).every((frame) => frame.drop.isEmpty), isTrue);
      });

      test('an image that goes back unused is never shown while the next one is presented', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        presenter.update(drag());
        await pumpEventQueue();
        presenter.update(drag(scale: 2));
        final gate = transport.presentGate = Completer<void>();
        await pumpEventQueue();
        expect(transport.presented.last.drop, isNotEmpty);
        presenter.update(drag(dx: 21));
        expect(texture.coversFloating, isFalse);
        transport.presentGate = null;
        gate.complete();
        await pumpEventQueue();
      });

      test('a floating target that fails leaves floating ink to the painter and committed ink on the texture', () async {
        presenter.update(drag(lifted: [tile(2, x: 40, y: 10)]));
        await pumpEventQueue();
        core.answer = (render) => render.target == 8 ? VelloDirectStatus.lost : VelloDirectStatus.ready;
        presenter.update(drag());
        await pumpEventQueue();
        expect(texture.floatingFailure, contains('lost'));
        expect(texture.failure, isNull);
        expect(transport.closed, [8]);
        presenter.update(drag(dx: 25));
        await pumpEventQueue();
        presenter.update(drag(dx: 25));
        expect((texture.covering, texture.coversFloating), (true, false));
        await colors((c) => presenter.paint(c, drag(dx: 25), pixelRatio: 1, selectionChrome: false), const []);
        final above = await colors(presenter.paintAbove, [(70, 15)]);
        expect(above.single != clear, isTrue, reason: 'the painter draws the floating ink above the texture');
      });

      group('holds the images it has', () {
        const at = [(5, 5), (45, 15), (67, 15)];
        final home = _rested(45, 15, 0, 1);
        final away = _rested(67, 15, 0, 1);

        Future<List<bool>> painted(FrameOut frame) async =>
            [for (final color in await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), at))
              color != paper];

        FrameOut still({RestedInk? rested, List<VisibleTile>? tiles, int view = 1}) => infinite(
            tiles ?? [tile(1), tile(2, x: 40, y: 10)], view: view, rested: rested,
            selection: selected(bounds: [40, 10, 50, 20], pivot: []));

        FrameOut part({Mesh? mesh, double dx = 0, int view = 1, double scale = 1, double angle = 0}) =>
            drag(mesh: mesh, dx: dx, view: view, scale: scale, angle: angle);

        Future<void> settle(FrameOut frame) async {
          for (var i = 0; i < 6; i++) {
            presenter.update(frame);
            await pumpEventQueue();
          }
          presenter.update(frame);
        }

        Future<void> dragging() async {
          await settle(still());
          presenter.update(part(mesh: square(-5, -5, 5, 5)));
          await settle(part(dx: 22));
          expect((texture.covering, texture.coversFloating), (true, true));
        }

        setUp(() => settle(still()));

        for (final x in [2.0, 0.5, -1.0]) {
          test('floating highlighter follows the direct texture at stretch $x', () async {
            final left = math.min(0.0, 20 * x), right = math.max(0.0, 20 * x);
            final mesh = square(left, 0, right, 10);
            FrameOut pull({bool send = false}) => infinite([tile(1)], view: 1, selection: SelectionOut(
              hasEmbed: false, hasInk: true, outline: Float32List(0),
              bounds: Float32List.fromList([40 + left, 10, 40 + right, 20]),
              mesh: send ? mesh : null, styles: send ? [styled(mesh, 0xfff5c518, highlighter: true)] : null,
              pivot: Float32List.fromList([40, 10]), scale: 1, angle: 0, moved: Float32List(2),
              stretch: Stretch(drag: 1, x: x, y: 1),
            ));
            presenter.update(pull(send: true));
            await settle(pull());
            expect(texture.floatingExact, isTrue);
            expect(placed(core.of(1).last).single, (-2, 1.0, 0.0, 40.0, 10.0));
            await painted(pull());
            final pixels = await colors(presenter.paintBetween, [
              for (final px in [39 + left, 41 + left, 39 + right, 41 + right]) (px.toInt(), 15),
            ]);
            expect(pixels.map((color) => color != clear), [false, true, true, false]);
          });
        }

        test('a grab keeps the screen on its last image until both new images are up', () async {
          core.answer = null;
          final grab = part(mesh: square(-5, -5, 5, 5));
          presenter.update(grab);
          expect(texture.floatingLayer, isNull);
          expect(await painted(grab), [false, false, false], reason: 'no ink is painted on the CPU');
          expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
          expect(texture.layer, isNotNull);
          await pumpEventQueue();
          presenter.update(part(dx: 3));
          await pumpEventQueue();
          expect(core.of(0), hasLength(1), reason: 'the committed image waits, or it would replace the held one');
          core.finish(core.of(1).single);
          await pumpEventQueue();

          presenter.update(part(dx: 6));
          expect((texture.covering, texture.floatingLayer), (true, null), reason: 'the ink would show twice');
          await pumpEventQueue();
          expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)]);
          core.finish(core.of(0).last);
          await pumpEventQueue();
          final both = part(dx: 9);
          presenter.update(both);
          expect(texture.floatingLayer, isNotNull);
          expect(shownAt(texture.floatingLayer!, const ui.Offset(0, 0)).dx, greaterThan(0));
          expect(await painted(both), [false, false, false]);
        });

        test('a grab of everything switches as soon as the floating image is up', () async {
          core.answer = null;
          final lifted = [tile(1), tile(2, x: 40, y: 10)];
          final grab = drag(lifted: lifted, tiles: [], dx: 0, view: 1);
          presenter.update(grab);
          expect(await painted(grab), [false, false, false]);
          expect(texture.layer, isNotNull);
          await pumpEventQueue();
          presenter.update(drag(tiles: [], dx: 0, view: 1));
          await pumpEventQueue();
          core.finish(core.of(1).single);
          await pumpEventQueue();
          presenter.update(drag(tiles: [], dx: 4, view: 1));
          expect((texture.layer, texture.floatingLayer != null), (null, true));
        });

        test('a grab that cannot reach the GPU goes to the painter', () async {
          core.answer = (render) => render.target == 8 ? VelloDirectStatus.lost : VelloDirectStatus.ready;
          presenter.update(part(mesh: square(-5, -5, 5, 5)));
          expect(texture.covering, isTrue);
          await pumpEventQueue();
          presenter.update(part(dx: 22));
          await pumpEventQueue();
          final after = part(dx: 22);
          presenter.update(after);
          expect(texture.floatingFailure, isNotNull);
          await painted(after);
          expect((await colors(presenter.paintAbove, at)).map((color) => color != clear), [false, false, true]);
        });

        test('a pan during a held grab goes to the painter', () async {
          core.answer = null;
          presenter.update(part(mesh: square(-5, -5, 5, 5)));
          expect(texture.covering, isTrue);
          final panned = part(dx: 22, view: 2);
          presenter.update(panned);
          expect((texture.covering, texture.coversFloating), (false, false));
          expect(await painted(panned), [true, false, true]);
        });

        test('a drop keeps both images, with the ink where it came to rest, until the merged one is up', () async {
          await dragging();
          presenter.update(part(dx: 24));
          await pumpEventQueue();
          core.answer = null;
          List<VisibleTile> merged({bool sent = false}) => [
                tile(1), sent ? tile(2, x: 62, y: 10) : _ink(2, x: 62, y: 10),
              ];
          final drop = still(rested: _rested(70, 15, 0, 1), tiles: merged());
          presenter.update(drop);
          expect((texture.covering, texture.coversFloating, texture.exactCovering), (true, true, false));
          expect(shownAt(texture.floatingLayer!, const ui.Offset(69, 15)).dx, 70);
          expect(await painted(drop), [false, false, false]);
          expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
          await pumpEventQueue();
          final again = still(rested: drop.rested, tiles: merged(sent: true));
          presenter.update(again);
          expect((texture.covering, texture.coversFloating), (true, true));
          core.finish(core.of(0).last);
          await pumpEventQueue();
          presenter.update(again);
          expect((texture.exactCovering, texture.floatingLayer), (true, null));
        });

        test('a grab of everything keeps the highlighters until the floating image is up', () async {
          final glow = _ink(2, x: 40, y: 10, color: 0xfff5c518, highlighter: true);
          await settle(still(tiles: [tile(1), glow]));
          await settle(still());
          Future<bool> shows(FrameOut frame) async =>
              (await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), [(45, 15)])).single != paper;
          expect(await shows(still()), isTrue);

          core.answer = null;
          final grab = drag(lifted: [tile(1), tile(2, x: 40, y: 10)], tiles: [], dx: 0, view: 1);
          presenter.update(grab);
          expect((texture.coversFloating, texture.floatingLayer), (true, null));
          expect(await shows(grab), isTrue);
        });

        for (final again in [false, true]) {
          test('highlighters stay with the image that shows their pens${again ? ' when grabbed again' : ''}', () async {
            const spots = [(45, 15), (67, 15)];
            Future<List<bool>> glows(FrameOut frame) async {
              final base = await colors((c) => presenter.paint(c, frame, pixelRatio: 1, selectionChrome: false), spots);
              final between = presenter.leftBetween ? await colors(presenter.paintBetween, spots) : [clear, clear];
              return [for (final color in base) color != paper, for (final color in between) color != clear];
            }

            VisibleTile glow(double x) => _ink(2, x: x, y: 10, color: 0xfff5c518, highlighter: true);
            final grab = drag(lifted: [tile(2, x: 40, y: 10)], dx: 0, view: 1);
            const none = [false, false], left = [true, false], right = [false, true];
            await settle(still(tiles: [tile(1), glow(40)]));
            await settle(still());
            expect(await glows(still()), [...left, ...none]);

            core.answer = null;
            presenter.update(grab);
            expect(texture.coversFloating, isTrue);
            expect(await glows(grab), [...left, ...none], reason: 'the grab holds the whole screen');
            core.answer = (_) => VelloDirectStatus.ready;
            await pumpEventQueue();
            for (final render in [...core.renders]) {
              if (!render.done.isCompleted) core.finish(render);
            }
            for (var i = 0; i < 6; i++) {
              presenter.update(part(dx: 22));
              await glows(part(dx: 22));
              await pumpEventQueue();
            }
            presenter.update(part(dx: 22));
            expect(texture.floatingLayer, isNotNull);
            expect(await glows(part(dx: 22)), [...none, ...right], reason: 'the drag carries it above the committed ink');

            core.answer = null;
            final drop = still(rested: away, tiles: [tile(1), glow(62)]);
            presenter.update(drop);
            expect(texture.floatingLayer, isNotNull);
            expect(await glows(drop), [...none, ...right], reason: 'the drop holds both images');
            await pumpEventQueue();
            if (again) {
              final regrab = infinite([tile(1)], view: 1, rested: away, selection: selected(
                  lifted: [tile(2, x: 62, y: 10)], bounds: [62, 10, 72, 20], pivot: [67, 15], dx: 0));
              presenter.update(regrab);
              expect((texture.holdsScreen, texture.floatingLayer != null), (true, true));
              expect(await glows(regrab), [...none, ...right], reason: 'the new grab starts from the held images');
              return;
            }
            core.finish(core.of(0).last);
            await pumpEventQueue();
            final rested = still(rested: away, tiles: [tile(1), tile(2, x: 62, y: 10)]);
            presenter.update(rested);
            expect((texture.exactCovering, texture.floatingLayer), (true, null));
            expect(await glows(rested), [...right, ...none], reason: 'the merged image takes over');
          });
        }

        for (final (what, angle, scale) in [('turned', 0.4, 1.0), ('resized', 0.0, 1.1)]) {
          test('$what ink is held at the pose it rests in', () async {
            await dragging();
            await settle(part(angle: angle, scale: scale));
            core.answer = null;
            presenter.update(still(rested: _rested(45, 15, angle, scale), tiles: [tile(1), _ink(2, x: 40, y: 10)]));
            expect((texture.covering, texture.floatingExact), (true, true));
          });
        }

        test('a dropped selection of everything stays on its floating image', () async {
          presenter.update(drag(lifted: [tile(1), tile(2, x: 40, y: 10)], tiles: [], dx: 0, view: 1));
          await settle(drag(tiles: [], angle: 0.4, dx: 0, view: 1));
          core.answer = null;
          final drop = still(rested: _rested(45, 15, 0.4, 1), tiles: [_ink(1), _ink(2, x: 41, y: 10)]);
          presenter.update(drop);
          expect((texture.covering, texture.layer, texture.floatingLayer != null), (true, null, true));
          expect(await painted(drop), [false, false, false]);
        });

        test('a cancelled drag rests at home', () async {
          await dragging();
          core.answer = null;
          presenter.update(still(rested: home, tiles: [tile(1), _ink(2, x: 40, y: 10)]));
          expect(shownAt(texture.floatingLayer!, const ui.Offset(67, 15)).dx, 45);
        });

        for (final (what, next) in [
          ('an undo or another edit', () => still(tiles: [tile(1), tile(2, x: 40, y: 10)])),
          ('a pan or a zoom', () => still(view: 2, rested: away, tiles: [tile(1), tile(2, x: 40, y: 10)])),
        ]) {
          test('$what right after a drop shows the ink of that frame', () async {
            await dragging();
            core.answer = null;
            presenter.update(still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]));
            expect(texture.coversFloating, isTrue);
            final frame = next();
            presenter.update(frame);
            expect((texture.covering, texture.floatingLayer), (false, null));
            expect(await painted(frame), [true, true, false]);
          });
        }

        test('a second grab right after a drop never shows the first drag\'s images', () async {
          await dragging();
          core.answer = null;
          presenter.update(still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]));
          final grab = infinite([_ink(1)], view: 1, selection: selected(mesh: square(-5, -5, 5, 5),
              bounds: [62, 10, 72, 20], pivot: [67, 15], dx: 0));
          presenter.update(grab);
          expect((texture.covering, texture.floatingLayer), (false, null));
          expect(await painted(grab), [true, false, true]);
        });

        group('the same ink grabbed again right after a drop', () {
          final dropped = [tile(1), tile(2, x: 62, y: 10)];
          FrameOut again({Mesh? mesh, double dx = 0, double? carried, List<VisibleTile>? tiles, int view = 1}) =>
              infinite(tiles ?? [tile(1)], view: view,
                  rested: _rested(67 + (carried ?? dx), 15, 0, 1),
                  selection: selected(mesh: mesh, bounds: [62, 10, 72, 20], pivot: [67, 15], dx: dx));

          setUp(() async {
            await dragging();
            core.answer = null;
            presenter.update(still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]));
            await pumpEventQueue();
          });

          test('moves on its old image, then on its new one', () async {
            final grab = again(mesh: square(-5, -5, 5, 5), dx: 4, tiles: [_ink(1)]);
            presenter.update(grab);
            expect((texture.covering, texture.coversFloating), (true, true));
            expect(shownAt(texture.floatingLayer!, const ui.Offset(67, 15)).dx, 71);
            expect(await painted(grab), [false, false, false], reason: 'no ink is painted on the CPU');
            expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
            await pumpEventQueue();
            for (final render in [...core.of(0)]) {
              if (!render.done.isCompleted) core.finish(render);
            }
            await pumpEventQueue();
            presenter.update(again(dx: 6));
            expect((texture.covering, texture.coversFloating), (true, true));

            final fresh = core.of(1).last;
            core.finish(fresh);
            await pumpEventQueue();
            presenter.update(again(dx: 8));
            expect((texture.covering, texture.coversFloating), (true, true));
            expect(shownAt(texture.floatingLayer!, ui.Offset(fresh.placements.single.dx, 15)).dx, 75);
            await pumpEventQueue();
            core.finish(core.of(0).last);
            await pumpEventQueue();
            final settled = again(dx: 9);
            presenter.update(settled);
            expect((texture.covering, texture.coversFloating), (true, true));
            expect(placed(core.of(0).last), [(1, 1.0, 0.0, 0.0, 0.0)]);
            expect(await painted(settled), [false, false, false]);
          });

          test('moves on its old image over ink that is already up', () async {
            final grab = again(mesh: square(-5, -5, 5, 5), dx: 4);
            presenter.update(grab);
            expect((texture.covering, texture.coversFloating), (true, true));
            expect(await painted(grab), [false, false, false]);
          });

          test('goes to the painter when it is dropped before its new image is up', () async {
            presenter.update(again(mesh: square(-5, -5, 5, 5), dx: 4, tiles: [_ink(1)]));
            final drop = still(rested: _rested(71, 15, 0, 1),
                tiles: [tile(1), _ink(2, x: 66, y: 10)]);
            presenter.update(drop);
            expect((texture.covering, texture.floatingLayer), (false, null));
            expect(await painted(drop), [true, false, true]);
          });

          test('goes to the painter when the view moves', () async {
            presenter.update(again(mesh: square(-5, -5, 5, 5), dx: 4, tiles: [_ink(1)]));
            presenter.update(again(dx: 4, view: 2));
            expect((texture.covering, texture.floatingLayer), (false, null));
          });

          test('waits on the merged image when that came up just before the grab', () async {
            core.finish(core.of(0).last);
            await pumpEventQueue();
            final grab = again(mesh: square(-5, -5, 5, 5), tiles: [_ink(1)]);
            presenter.update(grab);
            expect((texture.covering, texture.floatingLayer), (true, null));
            expect(await painted(grab), [false, false, false], reason: 'no ink is painted on the CPU');
            await pumpEventQueue();
            core.finish(core.of(1).last);
            await pumpEventQueue();
            presenter.update(again(dx: 2));
            await pumpEventQueue();
            core.finish(core.of(0).last);
            await pumpEventQueue();
            presenter.update(again(dx: 3));
            expect((texture.covering, texture.floatingLayer != null), (true, true));
            final merged = core.of(0)[core.of(0).length - 2].generation;
            expect(transport.presented.last.retire.map((image) => image.$2), [merged],
                reason: 'the screen used the merged image, so its slot must be released and not dropped');
            expect(transport.presented.last.drop, isEmpty);
          });

          test('waits on the merged image when that comes up during the grab', () async {
            final gate = transport.presentGate = Completer<void>();
            core.finish(core.of(0).last);
            await pumpEventQueue();
            presenter.update(again(mesh: square(-5, -5, 5, 5), tiles: [_ink(1)]));
            expect((texture.covering, texture.floatingLayer != null), (true, true));
            transport.presentGate = null;
            gate.complete();
            await pumpEventQueue();
            final next = again(dx: 1);
            presenter.update(next);
            expect((texture.covering, texture.floatingLayer), (true, null));
            expect(await painted(next), [false, false, false], reason: 'no ink is painted on the CPU');
          });

          test('waits on the screen it has when nothing changed since the drop settled', () async {
            core.finish(core.of(0).last);
            await pumpEventQueue();
            presenter.update(still(rested: away, tiles: dropped));
            expect(texture.exactCovering, isTrue);
            presenter.update(again(mesh: square(-5, -5, 5, 5), tiles: [_ink(1)]));
            expect((texture.covering, texture.floatingLayer), (true, null));
          });
        });

        test('a drop before the grabbed images are up keeps the old screen until the next image is up', () async {
          core.answer = null;
          presenter.update(part(mesh: square(-5, -5, 5, 5)));
          final drop = still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]);
          presenter.update(drop);
          expect((texture.covering, texture.exactCovering, texture.coversFloating), (true, false, false));
          expect(await painted(drop), [false, false, false]);
          core.finish(core.of(0).last);
          await pumpEventQueue();
          final after = still(rested: away, tiles: [tile(1), tile(2, x: 62, y: 10)]);
          presenter.update(after);
          expect((texture.covering, texture.exactCovering, texture.coversFloating), (true, true, false));
          expect(await painted(after), [false, false, false]);
        });

        test('losing the GPU during a held grab or drop hands the ink to the painter', () async {
          await dragging();
          core.answer = (_) => VelloDirectStatus.lost;
          final drop = still(rested: away, tiles: [tile(1), _ink(2, x: 62, y: 10)]);
          presenter.update(drop);
          expect(texture.covering, isTrue);
          await pumpEventQueue();
          final after = still(rested: away, tiles: [tile(1), tile(2, x: 62, y: 10)]);
          presenter.update(after);
          expect((texture.covering, texture.coversFloating), (false, false));
          expect(await painted(after), [true, false, true]);
        });
      });
    });
  }
}
