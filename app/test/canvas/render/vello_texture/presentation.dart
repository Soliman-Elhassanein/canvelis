part of '../vello_texture_test.dart';

extension _PresentationCases on _TextureCases {
  void registerPresentation() {
    test('the define picks the mode and anything unknown is off', () {
      expect(DirectMode.fromDefine('on'), DirectMode.on);
      expect(DirectMode.fromDefine('force'), DirectMode.force);
      expect(DirectMode.fromDefine(''), DirectMode.off);
      expect(DirectMode.fromDefine('yes'), DirectMode.off);
    });

    test('off never opens the GPU', () async {
      final texture = await opened(mode: DirectMode.off);
      expect(texture.opened, isFalse);
      expect(texture.failure, isNotNull);
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(core.renders, isEmpty);
    });

    test('when the platform refuses, on falls back quietly and closes the GPU target', () async {
      final texture = await opened(withTransport: _Transport(refuse: 'Flutter renders in software'));
      expect(texture.opened, isFalse);
      expect(texture.failure, 'Flutter renders in software');
      expect(core.closed, [7]);
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(core.renders, isEmpty);
      expect(texture.layer, isNull);
    });

    testWidgets('force turns any fallback into an error', (tester) async {
      await expectLater(opened(mode: DirectMode.force, withTransport: _Transport(refuse: 'no GL import')),
          throwsA(isA<DirectUnavailable>().having((e) => e.reason, 'reason', 'no GL import')));
      expect(core.closed, [7]);
      await expectLater(opened(mode: DirectMode.force, withCore: _Core(fails: true)), throwsA(isA<DirectUnavailable>()));
    });

    test('a still frame renders once at physical size and then covers the ink', () async {
      final texture = await opened();
      texture.show([_ink(1, x: 3, y: 4), _ink(2, x: 20)], 2);
      expect(texture.covering, isFalse, reason: 'nothing is rendered yet');
      await pumpEventQueue();
      final render = core.renders.single;
      expect((render.width, render.height), (200, 100));
      expect(render.changed.map((t) => t.id), [BigInt.one, BigInt.two]);
      expect(render.keep, [BigInt.one, BigInt.two]);
      expect([for (final p in render.placements) (p.tile, p.scale, p.dx, p.dy)],
          [(BigInt.one, 2.0, 6.0, 8.0), (BigInt.two, 2.0, 40.0, 0.0)]);
      expect(transport.presented.single.slot, 0);
      expect(transport.presented.single.retire, isEmpty);
      expect(changes, 2, reason: 'once opened and once the frame is ready');

      texture.show([tile(1, x: 3, y: 4), tile(2, x: 20)], 2);
      expect(texture.covering, isTrue);
      expect(texture.shownFrames, 1);
      final layer = texture.layer!;
      expect(layer, isA<IgnorePointer>());
      expect(((layer as IgnorePointer).child! as Texture).textureId, 10);
      await pumpEventQueue();
      expect(core.renders, hasLength(1), reason: 'a covered frame needs no new render');
    });

    test('a pan reuses sent tiles and retires the image the screen used', () async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      texture.show([tile(1)], 1);
      expect(texture.covering, isTrue);

      texture.show([tile(1, x: 5)], 1);
      expect(texture.kept, const ui.Rect.fromLTRB(6, 0, 100, 50), reason: 'ink cut off at the left edge is drawn afresh');
      await pumpEventQueue();
      expect(core.renders.last.changed, isEmpty, reason: 'Rust already holds the tile');
      expect(core.renders.last.placements.single.dx, 5);
      final present = transport.presented.last;
      expect((present.slot, present.generation), (1, 2));
      expect(present.retire, [(0, 1)]);
      expect(present.drop, isEmpty);
    });

    test('a presented image no screen frame used goes back at once', () async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      texture.show([tile(1, scale: 3)], 1, mark: mark(3, 0, 0, canvas: 2));
      await pumpEventQueue();
      expect(transport.presented.last.drop, [(0, 1)]);
      expect(transport.presented.last.retire, isEmpty);
    });

    test('a frame finished after the screen moved on is discarded, never shown', () async {
      final texture = await opened();
      core.answer = null;
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      texture.show([tile(1, scale: 3)], 1, mark: mark(3, 0, 0, canvas: 2));
      core.finish(core.renders.single);
      await pumpEventQueue();
      expect(core.discarded, [(0, 1)]);
      expect(texture.lateFrames, 1);
      expect(transport.presented, isEmpty);
      expect(core.renders, hasLength(2), reason: 'the wanted frame renders next');
      expect(core.renders.last.placements.single.scale, 3);
      core.finish(core.renders.last);
      await pumpEventQueue();
      expect(transport.presented.single.generation, 2);
      texture.show([tile(1, scale: 3)], 1);
      expect(texture.covering, isTrue);
    });

    test('new ink in a tile is sent again', () async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      texture.show([_ink(1)], 1);
      expect((texture.covering, texture.exactCovering), (true, false), reason: 'the old image stays until the next is up');
      await pumpEventQueue();
      expect(core.renders.last.changed, hasLength(1));
    });

    test('frames the texture cannot draw in order stay with the painter', () async {
      final texture = await opened();
      texture.orderAllows = false;
      texture.show([_ink(1)], 1);
      texture.orderAllows = true;
      texture.show([_ink(3, color: 0x80112233)], 1);
      texture.viewport = const ui.Size(100.5, 50);
      texture.show([_ink(4)], 1);
      texture.viewport = const ui.Size(100, 50);
      texture.show([tile(5)], 1);
      texture.show([], 1);
      await pumpEventQueue();
      expect(core.renders, isEmpty);
      expect(texture.covering, isFalse);

      texture.viewport = const ui.Size(100.5, 50);
      texture.show([_ink(6)], 2);
      await pumpEventQueue();
      expect((core.renders.single.width, core.renders.single.height), (201, 100),
          reason: 'a fractional logical size is fine when the physical size is whole');
    });

    test('mixed pen colors and triangle-only pen ink go to the texture as contiguous runs', () async {
      final texture = await opened();
      final fan = triangles([0, 0, 10, 0, 0, 10, 10, 10, 10, 0, 0, 10]);
      final mixed = Mesh(
        vertices: fan.vertices,
        indices: fan.indices,
        outlinePoints: square(0, 0, 4, 4, copies: 2).outlinePoints,
        outlineCounts: square(0, 0, 4, 4, copies: 2).outlineCounts,
      );
      StyleRun run(int color, {int outlines = 0, int start = 0, int points = 0, bool highlighter = false}) => StyleRun(
          color: color, isHighlighter: highlighter, indexStart: 0, indexCount: 6, outlineStart: start,
          outlineCount: outlines, outlinePointStart: points, bounds: Float32List(0));
      VisibleTile tileOf(List<StyleRun> runs) => VisibleTile(base: BigInt.one, id: BigInt.one, transform: tile(1).transform,
          changedMesh: mixed, changedStyles: runs, bounds: Float32List(4));
      texture.show([tileOf([run(0xff1565c0, outlines: 1), run(0xffc62828, outlines: 1, start: 1, points: 8)])], 1);
      await pumpEventQueue();
      final sent = core.renders.single.changed.single;
      expect([for (final r in sent.runs) (r.color, r.outlineStart, r.outlineCount, r.outlinePointStart)],
          [(0xff1565c0, 0, 1, 0), (0xffc62828, 1, 1, 8)]);
      final triangleOnly = Mesh(vertices: fan.vertices, indices: fan.indices, outlinePoints: Float32List(0),
          outlineCounts: Uint32List(0));
      texture.show([VisibleTile(base: BigInt.one, id: BigInt.two, transform: tile(2).transform, changedMesh: triangleOnly,
          changedStyles: [run(0xff202020)], bounds: Float32List(4))], 1);
      await pumpEventQueue();
      final triangle = core.renders.last.changed.single;
      expect(triangle.counts, [3, 3], reason: 'each triangle becomes a contour');
      expect([for (final r in triangle.runs) (r.outlineStart, r.outlineCount)], [(0, 2)]);
      texture.show([tileOf([run(0x80202020, outlines: 2)])], 1);
      expect(texture.eligible, isFalse, reason: 'translucent pen ink stays with the painter');

      final glow = [run(0xff1565c0, outlines: 1), run(0xfff5c518, outlines: 1, start: 1, points: 8, highlighter: true)];
      Future<List<(int, VelloTint?)>> sentAs(VisibleTile content, VelloStyle style) async {
        texture.show([content], 1, style: style);
        await pumpEventQueue();
        return [for (final r in core.renders.last.changed.single.runs) (r.color, r.tint)];
      }

      final light = highlighterInk(0xfff5c518).toARGB32();
      expect(await sentAs(tileOf(glow), const VelloStyle()), [(0xff1565c0, null), (light, VelloTint.darken)]);
      expect(await sentAs(tile(1), const VelloStyle(overlap: HighlighterOverlap.darken)),
          [(0xff1565c0, null), (light, VelloTint.multiply)], reason: 'a new overlap setting sends the kept ink again');
      expect(await sentAs(tile(1), VelloStyle(overlap: HighlighterOverlap.darken, darkPaper: {BigInt.one})),
          [(0xff1565c0, null), (0x70f5c518, VelloTint.normal)], reason: 'so does dark paper');
      final white = run(0xffffffff, outlines: 1, start: 1, points: 8, highlighter: true);
      expect(await sentAs(tileOf([glow.first, white]), const VelloStyle()), [(0xff1565c0, null), (0x60ffffff, VelloTint.normal)]);
    });

    test('matching clones share a native fill until the last placement leaves', () async {
      final texture = await opened();
      addTearDown(texture.dispose);
      final one = BigInt.one, two = BigInt.two;
      final source = _ink(1, color: 0xff112233);
      final original = VisibleTile(id: one, transform: source.transform, bounds: source.bounds,
          changedMesh: source.changedMesh, changedStyles: source.changedStyles, contentGeneration: one);
      final clone = VisibleTile(id: two, transform: _at(12.25, 3.5), bounds: Float32List(4),
          clonedFrom: one, contentGeneration: two);
      texture.show([original], 1);
      await pumpEventQueue();
      texture.show([tile(1), clone], 1, pages: (
        rects: const [ui.Rect.fromLTWH(0, 0, 12, 50), ui.Rect.fromLTWH(12, 0, 88, 50)],
        of: {one: 0, two: 1},
      ));
      await pumpEventQueue();
      expect(core.renders.last.changed, isEmpty);
      expect(core.renders.last.keep, [one]);
      expect(core.renders.last.placements.map((p) => (p.tile, p.dx, p.dy, p.page)),
          [(one, 0.0, 0.0, 0), (one, 12.25, 3.5, 1)]);
      texture.show([tile(2, x: 15.125)], 1);
      await pumpEventQueue();
      expect(core.renders.last.changed, isEmpty);
      expect(core.renders.last.placements.single.tile, one);
      texture.show([_ink(1, color: 0xff445566), tile(2, x: 15.125)], 1);
      await pumpEventQueue();
      expect({for (final t in core.renders.last.changed) t.id: t.runs.single.color},
          {one: 0xff445566, two: 0xff112233});
      texture.show([tile(1)], 1);
      await pumpEventQueue();
      expect(core.renders.last.keep, [one]);
      expect(texture.debugSentCount, 1);
    });

    testWidgets('a lifted clone shares only on its own target and survives pressure', (tester) async {
      final texture = await opened();
      addTearDown(texture.dispose);
      final one = BigInt.one, two = BigInt.two;
      final ink = _ink(1, highlighter: true);
      final source = VisibleTile(id: one, transform: ink.transform, bounds: ink.bounds,
          changedMesh: ink.changedMesh, changedStyles: ink.changedStyles, contentGeneration: one);
      final clone = VisibleTile(id: two, transform: _at(20, 0), bounds: Float32List(4),
          clonedFrom: one, contentGeneration: two);
      texture.show([source, clone], 1);
      await tester.pump();
      expect(core.renders.single.changed.single.id, one);
      texture.prepareFloating();
      await tester.pump();
      texture.show([tile(1)], 1, floating: VelloFloating([tile(2)], at: const ui.Offset(20.5, 10),
          angle: 0, scale: 1, box: const ui.Rect.fromLTWH(0, 0, 10, 10)));
      await tester.pump();
      expect(core.of(0).last.keep, [one]);
      expect(core.of(1).first.changed.single.id, one);
      texture.show([tile(2, x: 20.5)], 1);
      await tester.pump();
      expect(core.of(0).last.changed, isEmpty);
      texture.relieve();
      await tester.pump(texture.pressureCooldown);
      await tester.pump();
      texture.show([tile(2, x: 20.5)], 1);
      await tester.pump();
      expect(core.renders.last.changed.single.id, two);
      expect(core.renders.last.changed.single.runs.single.tint, VelloTint.darken);
      texture.show([tile(2, x: 20.5)], 1, style: VelloStyle(darkPaper: {two}));
      await tester.pump();
      final restored = core.renders.last;
      expect(restored.keep, [two]);
      expect(restored.changed.single.id, two);
      expect(restored.changed.single.runs.single.tint, VelloTint.normal);
    });

    test('a copied highlighter tile goes by its own paper and its own id', () async {
      final one = BigInt.one, two = BigInt.two;
      for (final (name, paper, wanted) in [
        ('dark', {one, two}, VelloTint.normal),
        ('light', {one}, VelloTint.darken),
      ]) {
        final texture = await opened();
        VisibleTile copy({BigInt? of}) =>
            VisibleTile(id: two, transform: tile(2).transform, bounds: Float32List(4), base: one, clonedFrom: of);
        Future<VelloInkTile> sent(List<VisibleTile> tiles, VelloStyle style) async {
          texture.show(tiles, 1, style: style);
          await pumpEventQueue();
          return core.renders.expand((render) => render.changed).last;
        }

        await sent([_ink(1, highlighter: true)], VelloStyle(darkPaper: {one}));
        final copied = await sent([tile(1), copy(of: one)], VelloStyle(darkPaper: paper));
        expect((copied.id, copied.runs.single.tint), (two, wanted), reason: 'copied to $name paper');
        final alone = await sent([copy()], VelloStyle(darkPaper: {...paper}..remove(one)));
        expect((alone.id, alone.runs.single.tint), (two, wanted), reason: 'on $name paper once the first has gone');
        final again = await sent([copy()], VelloStyle(overlap: HighlighterOverlap.darken, darkPaper: {...paper}..remove(one)));
        expect((again.id, again.runs.single.tint), (two, name == 'dark' ? VelloTint.normal : VelloTint.multiply),
            reason: 'a new overlap on $name paper');
        expect(core.renders.last.keep, [two]);
        await texture.dispose();
      }
    });

    for (final size in [const ui.Size(375, 667), const ui.Size(768, 1024), const ui.Size(1920, 1080)]) {
      test('a translucent pen between overlapping pens keeps its place on the texture at $size', () async {
        final texture = await opened();
        final presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)..viewport = size;
        addTearDown(presenter.dispose);
        const paper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xffffffff, basePattern: PaperPattern.blank,
            spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: 0xffffffff, imageCoverFit: true);
        presenter.update(infinite([
          _ink(1, color: 0xff0000ff), _ink(2, x: 5, color: 0x80ff0000), _ink(3, x: 12, color: 0xff00ff00),
        ], paper: paper));
        await pumpEventQueue();
        final still = infinite([tile(1), tile(2, x: 5), tile(3, x: 12)], paper: paper);
        presenter.update(still);
        expect(texture.covering, isTrue);
        final sent = core.renders.single;
        expect(sent.placements.map((p) => (p.tile.toInt(), p.dx)), [(1, 0), (2, 5), (3, 12)]);
        expect(sent.changed.map((t) => (t.runs.single.color, t.runs.single.tint)),
            [(0xff0000ff, null), (0x80ff0000, VelloTint.normal), (0xff00ff00, null)]);
        final recorder = ui.PictureRecorder();
        presenter.paint(ui.Canvas(recorder), still, pixelRatio: 1);
        final picture = recorder.endRecording();
        final image = await picture.toImage(size.width.toInt(), size.height.toInt());
        final data = (await image.toByteData())!;
        int pixel(int x) => data.getUint32((size.width.toInt() * 5 + x) * 4);
        expect(pixel(3), 0xffffffff);
        expect(pixel(11), 0xff7f7fff);
        expect(pixel(18), 0xffffffff);
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
        image.dispose();
        picture.dispose();
      });
    }

    for (final byPoints in [false, true]) {
      test('an oversized middle tile splits only between fills by ${byPoints ? 'points' : 'runs'}', () async {
        final texture = await opened();
        final count = byPoints ? 2 : 1025;
        final contours = byPoints ? 25001 : 1;
        final mesh = square(0, 0, 4, 4, copies: count * contours);
        final middle = VisibleTile(
          id: BigInt.two, transform: _at(2, 3), changedMesh: mesh, bounds: Float32List(4),
          changedStyles: [
            for (var i = 0; i < count; i++)
              StyleRun(color: 0xff336600 + i, isHighlighter: false, indexStart: 0, indexCount: 0, outlineStart: i * contours,
                  outlineCount: contours, outlinePointStart: i * 8 * contours, bounds: Float32List(4)),
          ],
        );
        texture.show([_ink(1), middle, _ink(3)], 1);
        await pumpEventQueue();
        expect(texture.eligible, isTrue);
        final call = core.renders.single;
        expect(call.keep.toSet(), hasLength(4));
        expect(call.placements.map((p) => p.dx), [0, 2, 2, 0]);
        final parts = call.placements.sublist(1, 3).map((p) => call.changed.singleWhere((t) => t.id == p.tile));
        expect(parts.expand((t) => t.runs).map((r) => r.color), [for (var i = 0; i < count; i++) 0xff336600 + i]);
        expect(parts.expand((t) => t.counts), mesh.outlineCounts);
        expect(parts.expand((t) => t.points), mesh.outlinePoints);
        for (final part in parts) {
          expect(part.runs.length, lessThanOrEqualTo(1024));
          expect(part.points.length, lessThanOrEqualTo(400000));
          expect(part.runs.first.outlineStart, 0);
          expect(part.runs.first.outlinePointStart, 0);
        }
      });
    }

    test('a split avoids a real tile id, including when the next frame needs a previous spare', () async {
      final texture = await opened();
      final largest = (BigInt.one << 63) - BigInt.one;
      VisibleTile real(BigInt id) => VisibleTile(id: id, transform: _at(4, 0), changedMesh: square(0, 0, 10, 10),
          changedStyles: [outlineRun(0xff009900)], bounds: Float32List(4));
      final middle = VisibleTile(id: BigInt.one, transform: _at(0, 0), bounds: Float32List(4),
          changedMesh: square(0, 0, 1, 1, copies: 1025), changedStyles: [
            for (var n = 0; n < 1025; n++)
              StyleRun(color: 0xff001122, isHighlighter: false, indexStart: 0, indexCount: 0, outlineStart: n,
                  outlineCount: 1, outlinePointStart: 8 * n, bounds: Float32List(4)),
          ]);
      texture.show([middle, real(largest)], 1);
      await pumpEventQueue();
      final spill = core.renders.single.placements[1].tile;
      expect(spill, isNot(largest));
      texture.show([tile(1), real(largest), real(spill)], 1);
      await pumpEventQueue();
      final next = core.renders.last;
      expect(next.keep.toSet(), hasLength(4));
      expect(next.changed.singleWhere((t) => t.id == spill).runs.single.color, 0xff009900);
      expect(next.changed.singleWhere((t) => t.id == next.placements[1].tile).runs.single.color, 0xff001122);
    });

    test('a mix of translucent pen and highlighter or a single oversized fill stays with the painter', () async {
      final texture = await opened();
      texture.show([_ink(1), _ink(2, color: 0x80aa0000), _ink(3, highlighter: true)], 1);
      expect(texture.eligible, isFalse);
      texture.show([_ink(1), tile(2, mesh: square(0, 0, 4, 4, copies: 50001))], 1);
      expect(texture.eligible, isFalse);
      expect(core.renders, isEmpty);
    });

    test('a tile with hundreds of highlighter strokes still goes to the texture', () async {
      final texture = await opened();
      VisibleTile crowded(int strokes) => VisibleTile(
            base: BigInt.one,
            id: BigInt.one,
            transform: tile(1).transform,
            changedMesh: square(0, 0, 4, 4, copies: strokes),
            changedStyles: [
              for (var i = 0; i < strokes; i++)
                StyleRun(color: 0xfff5c518, isHighlighter: true, indexStart: 0, indexCount: 0, outlineStart: i,
                    outlineCount: 1, outlinePointStart: i * 8, bounds: Float32List(4)),
            ],
            bounds: Float32List(4),
          );
      texture.show([crowded(1000)], 1);
      await pumpEventQueue();
      expect(core.renders.single.changed.single.runs, hasLength(1000));
      texture.show([crowded(1025)], 1);
      expect(texture.eligible, isFalse, reason: 'the GPU takes at most 1,024 runs in a tile');
    });

    test('order holds without live ink or a selection', () {
      final still = infinite([tile(1)]);
      expect(VelloTexture.keepsOrder(still), isTrue);
      expect(VelloTexture.keepsOrder(infinite([tile(1)], live: triangles([]))), isTrue);
      expect(VelloTexture.keepsOrder(infinite([tile(1)], live: square(0, 0, 4, 4))), isFalse);
      expect(VelloTexture.keepsOrder(infinite([tile(1)], live: triangles([0, 0, 1, 0, 0, 1]))), isFalse);
      expect(VelloTexture.keepsOrder(infinite([tile(1)], selection: selected(bounds: [0, 0, 1, 1], pivot: [0, 0]))),
          isFalse);
      PageFrameOut sheet({Mesh? live}) => page(1, [0, 0, 60, 60], [tile(1)], live: live);
      final writing = paged([sheet(), sheet(live: triangles([0, 0, 1, 0, 0, 1]))]);
      expect(VelloTexture.keepsOrder(paged([sheet()])), isTrue);
      expect(VelloTexture.keepsOrder(writing), isFalse);
      expect(VelloTexture.keepsOrder(writing, liveAbove: true), isTrue);
      final dragging = selected(bounds: [0, 0, 1, 1], pivot: [0, 0]);
      expect(VelloTexture.keepsOrder(paged([sheet()], selection: dragging), liveAbove: true), isTrue);
      expect(VelloTexture.keepsOrder(paged(writing.pages, selection: dragging), liveAbove: true), isFalse);
    });

    test('each tile is drawn on its own page, and a new page needs a new image', () async {
      final texture = await opened();
      InkPages sheets(List<ui.Rect> rects) => (rects: rects, of: {BigInt.one: 0, BigInt.two: 1});
      const first = ui.Rect.fromLTRB(1, 2, 30, 20), second = ui.Rect.fromLTRB(1, 24, 30, 48);
      texture.show([_ink(1), _ink(2, y: 24)], 2, pages: sheets([first, second]));
      await pumpEventQueue();
      final picture = core.renders.single.picture;
      expect([for (final p in picture.placements) (p.tile, p.page)], [(BigInt.one, 0), (BigInt.two, 1)]);
      expect([for (final p in picture.pages) (p.left, p.top, p.right, p.bottom)], [(2, 4, 60, 40), (2, 48, 60, 96)]);

      texture.show([tile(1), tile(2, y: 24)], 2, pages: sheets([first, second]));
      expect(texture.exactCovering, isTrue);
      texture.show([tile(1), tile(2, y: 24)], 2, pages: sheets([first, second, const ui.Rect.fromLTRB(1, 49, 30, 50)]));
      expect((texture.covering, texture.exactCovering), (true, false));
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(core.renders.last.picture.pages, hasLength(3));
    });

    test('scrolling from highlighters on light paper to dark paper keeps the image, and new paper under them does not', () async {
      final texture = await opened();
      VelloStyle dark(Set<int> ids) => VelloStyle(darkPaper: {for (final id in ids) BigInt.from(id)});
      final top = _ink(1, y: -5, highlighter: true), low = _ink(2, y: 30, highlighter: true);
      texture.show([top, low], 1, style: dark({2}));
      await pumpEventQueue();
      texture.show([tile(1, y: -5), tile(2, y: 30)], 1, style: dark({2}));
      expect(texture.exactCovering, isTrue);
      texture.show([tile(2, y: 10)], 1, mark: mark(1, 0, -25), style: dark({2}));
      expect(texture.covering, isTrue, reason: 'the light page only left the view');
      texture.show([tile(2, y: 10)], 1, mark: mark(1, 0, -25), style: dark({}));
      expect(texture.covering, isFalse, reason: 'the highlighter has another colour now');
    });

    test('a tile with thousands of outlines goes to the image', () async {
      final texture = await opened();
      texture.show([tile(1, mesh: square(0, 0, 10, 10, copies: 5000))], 1);
      await pumpEventQueue();
      expect(core.renders.single.changed.single.counts, hasLength(5000));
    });

    test('a busy GPU is retried and the tiles are not sent twice', () async {
      final texture = await opened();
      var first = true;
      core.answer = (_) {
        final status = first ? VelloDirectStatus.busy : VelloDirectStatus.ready;
        first = false;
        return status;
      };
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(core.renders, hasLength(1));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(core.renders, hasLength(2));
      expect(core.renders.last.changed, isEmpty);
      expect(transport.presented, hasLength(1));
      expect(changes, 3, reason: 'once opened, once for the retry and once the frame is ready');
    });

    test('a full ring reclaims the bound image that never entered a layer tree', () async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      for (var i = 0; i < 2; i++) {
        texture.update([tile(1, scale: scales[i])], 1);
        expect(texture.layer, isNotNull);
        texture.update([tile(1, scale: scales[i + 1])], 1);
        await pumpEventQueue();
      }

      expect(transport.presented, hasLength(3));
      expect(texture.layer, isNull);
      core.answer = (_) => transport.dropped.isEmpty ? VelloDirectStatus.busy : null;
      texture.update([tile(1, scale: 27)], 1);
      await pumpEventQueue();
      expect(transport.dropped, [(2, 3)]);
      expect(core.renders.last.placements.single.scale, 27);
      core.finish(core.renders.last, VelloDirectStatus.ready, 2);
      await pumpEventQueue();
      texture.show([tile(1, scale: 27)], 1);
      expect(texture.covering, isTrue);
      expect(transport.presented.last.slot, 2);
      expect(texture.failure, isNull);
      await texture.dispose();
    });

    testWidgets('skipped raster trees can fill the ring without reusing a referenced slot', (tester) async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        texture.update([tile(1, scale: scales[i])], 1);
        expect(texture.layer, isNotNull);
        if (i == 2) core.answer = (_) => VelloDirectStatus.busy;
        texture.update([tile(1, scale: scales[i + 1])], 1);
        expect(texture.covering, isFalse);
        await tester.pump();
      }

      expect(transport.presented, hasLength(3));
      expect(transport.presented.skip(1).map((frame) => frame.retire), [[(0, 1)], [(1, 2)]]);
      expect(transport.presented.every((frame) => frame.drop.isEmpty), isTrue);
      for (var i = 0; i < 40 && texture.opened; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(texture.failure, contains('did not retire'));
      expect(texture.layer, isNull);
      expect(core.discarded, isEmpty);
      expect(transport.closed, [7]);
      expect(core.closed, [7]);
      final renders = core.renders.length;
      await tester.pump(const Duration(seconds: 2));
      expect(core.renders, hasLength(renders));
    });

    test('the live stroke goes to the fallback and never into the texture', () async {
      final texture = await opened();
      final fallback = _Fallback();
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      texture.orderAllows = false;
      final live = VisibleTile(base: BigInt.one, id: VelloTiles.liveId, transform: tile(1).transform,
          changedMesh: square(0, 0, 4, 4), changedStyles: _ink(1).changedStyles, bounds: Float32List(4));
      hook.update([_ink(1), live], 1);
      expect(fallback.updates.single.map((t) => t.id), [BigInt.one, VelloTiles.liveId]);
      texture.orderAllows = true;
      hook.update([_ink(1), live], 1);
      await pumpEventQueue();
      expect(core.renders.single.changed.map((t) => t.id), [BigInt.one]);
      expect(core.renders.single.keep, [BigInt.one]);
    });

    test('on pages, where the texture never draws, the composed view gets its ink from the fallback', () {
      final fallback = VelloTiles(Frames(), rasterizer: _Rasterizer((_) => Completer<VelloResult?>().future));
      addTearDown(fallback.dispose);
      final hook = DirectVelloTiles(Frames(), fallback: fallback);
      hook.update([_ink(1)], 1);
      expect(hook.inkOf(BigInt.one), isNotNull);
      expect(hook.inkOf(BigInt.one), same(fallback.inkOf(BigInt.one)));
    });

    test('while the texture covers committed ink, the live stroke is not claimed by it', () async {
      final texture = await opened();
      final pending = Completer<VelloResult?>();
      final fallback = VelloTiles(Frames(), rasterizer: _Rasterizer((_) => pending.future));
      addTearDown(fallback.dispose);
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      final live = VisibleTile(base: BigInt.one, id: VelloTiles.liveId, transform: tile(1).transform,
          changedMesh: square(0, 0, 4, 4), changedStyles: _ink(1).changedStyles, bounds: Float32List(4));
      hook.update([_ink(1)], 1);
      await pumpEventQueue();
      hook.update([tile(1), live], 1);
      expect(texture.covering, isTrue);
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      expect(hook.canPaint(live, 1), isFalse, reason: 'the texture holds no live ink');
      expect(hook.paint(canvas, live, 1), isFalse);
      expect(hook.usedInLastPaint, isFalse, reason: 'painting live ink leaves nothing to the texture');
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      expect(hook.usedInLastPaint, isTrue);
      hook.update([tile(1), live], 1);
      expect(fallback.debugPending, 1, reason: 'a held live stroke is rasterized beside the texture');
      recorder.endRecording().dispose();
    });

    test('live pen ink goes to the layer above a covering texture exactly once', () async {
      final texture = await opened();
      final hook = DirectVelloTiles(Frames())..texture = texture;
      final presenter = FlutterPresenter(vello: hook)..viewport = const ui.Size(100, 50);
      addTearDown(presenter.dispose);
      final stroke = square(40, 10, 60, 30);
      presenter.update(infinite([_ink(1)]));
      await pumpEventQueue();
      Future<(int, int)> colors(void Function(ui.Canvas) paint) async {
        final recorder = ui.PictureRecorder();
        paint(ui.Canvas(recorder));
        final image = await recorder.endRecording().toImage(100, 50);
        final bytes = (await image.toByteData())!;
        image.dispose();
        return (bytes.getUint32((5 * 100 + 5) * 4), bytes.getUint32((20 * 100 + 50) * 4));
      }

      const paper = 0xffffffff, live = 0x00897bff, ink = 0xc62828ff, clear = 0;
      final moving = infinite([tile(1)], live: stroke);
      expect(VelloTexture.keepsOrder(moving), isFalse, reason: 'without a layer above, live ink breaks order');
      expect(VelloTexture.keepsOrder(moving, liveAbove: true), isTrue);
      presenter.update(moving);
      expect(texture.covering, isTrue, reason: 'committed ink stays on the texture while the pen moves');
      expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1)), (paper, paper),
          reason: 'the screen paint leaves committed ink to the texture and live ink above it');
      expect(presenter.leftAbove, isTrue);
      expect(await colors(presenter.paintAbove), (clear, live), reason: 'the layer above holds only live ink');
      expect(await colors((c) => presenter.paint(c, moving)), (ink, live), reason: 'the CPU reference contains both ink layers');
      expect(presenter.leftAbove, isFalse);

      final released = infinite([tile(1)]);
      presenter.update(released);
      expect(await colors((c) => presenter.paint(c, released, pixelRatio: 1)), (paper, paper));
      expect(presenter.leftAbove, isFalse, reason: 'no live ink, no layer above');

      texture.orderAllows = false;
      presenter.update(moving);
      expect(await colors((c) => presenter.paint(c, moving, pixelRatio: 1)), (ink, live),
          reason: 'without the texture the painter draws everything in order');
      expect(presenter.leftAbove, isFalse);

      final highlight = FrameOut(floatingEmbeds: const [], pinnedEmbeds: const [], tiles: [tile(1)],
          activeMesh: stroke, activeStyle: StyleRun(color: 0xfff5c518, isHighlighter: true, indexStart: 0,
              indexCount: 0, outlineStart: 0, outlineCount: 1, outlinePointStart: 0, bounds: Float32List.fromList([40, 10, 60, 30])),
          activeTransform: tile(1).transform, infinitePaper: moving.infinitePaper, spaceKind: SpaceKind.infinite,
          pages: const [], activePageIndex: 0, pageCount: 0);
      texture.orderAllows = VelloTexture.keepsOrder(highlight, liveAbove: true);
      presenter.update(highlight);
      expect(await colors((c) => presenter.paint(c, highlight, pixelRatio: 1)), (paper, paper));
      expect(presenter.leftAbove, isTrue);
      final light = highlighterInk(0xfff5c518).toARGB32();
      expect(await colors((c) {
        c.drawColor(const ui.Color(0xff1565c0), ui.BlendMode.src);
        presenter.paintAbove(c);
      }), (0x1565c0ff, (_darkest(0xff1565c0, light) << 8 & 0xffffffff) | 0xff), reason: 'a live highlighter darkens what is below it');
    });

    for (final (name, overlap, paperColor, onPaper) in [
      ('light paper', HighlighterOverlap.blend, 0xffffffff, highlighterInk(0xfff5c518).toARGB32()),
      ('light paper, darker overlaps', HighlighterOverlap.darken, 0xffffffff, highlighterInk(0xfff5c518).toARGB32()),
      ('dark paper', HighlighterOverlap.blend, 0xff000000, 0xff5c4a09),
    ]) {
      test('a committed highlighter is painted under the texture on $name', () async {
        final texture = await opened();
        final presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)
          ..viewport = const ui.Size(100, 50)
          ..overlap = overlap;
        final paper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: paperColor, basePattern: PaperPattern.blank,
            spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: paperColor, imageCoverFit: true);
        Future<List<int>> colors(FrameOut frame, List<(int, int)> at) async {
          final recorder = ui.PictureRecorder();
          presenter.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
          final image = await recorder.endRecording().toImage(100, 50);
          final bytes = (await image.toByteData())!;
          image.dispose();
          return [for (final (x, y) in at) bytes.getUint32((y * 100 + x) * 4) >>> 8 | 0xff000000];
        }

        presenter.update(infinite([_ink(1), _ink(2, x: 40, color: 0xfff5c518, highlighter: true)], paper: paper));
        await pumpEventQueue();
        final still = infinite([tile(1), tile(2, x: 40)], paper: paper);
        presenter.update(still);
        expect(texture.covering, isTrue);
        final [pen, glow, empty] = await colors(still, [(5, 5), (45, 5), (80, 40)]);
        expect((pen, empty), (paperColor, paperColor), reason: 'pen ink is left to the texture');
        for (final shift in [0, 8, 16]) {
          expect((glow >> shift) & 0xff, closeTo((onPaper >> shift) & 0xff, 1));
        }
        expect(presenter.lastInkPath, InkPresentationPath.gpuDirect);
        expect(presenter.leftAbove, isFalse);

        final panned = infinite([tile(1, x: 10), tile(2, x: 50)], paper: paper);
        await pumpEventQueue();
        presenter.update(panned);
        await pumpEventQueue();
        presenter.update(panned);
        final [before, after] = await colors(panned, [(45, 5), (55, 5)]);
        expect((before, after), (paperColor, glow), reason: 'it moves with the view');
        presenter.dispose();
      });
    }

    for (final overlap in HighlighterOverlap.values) {
      test('a strip coming into view shows its highlighters over its pens when they ${overlap.name}', () async {
        final texture = await opened();
        final presenter = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = texture)
          ..viewport = const ui.Size(100, 50)
          ..overlap = overlap;
        final painter = FlutterPresenter()
          ..viewport = const ui.Size(100, 50)
          ..overlap = overlap;
        const white = 0xffffffff;
        const paper = PaperSpecOut(pattern: PaperPattern.blank, paperColor: white, basePattern: PaperPattern.blank,
            spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: white, imageCoverFit: true);
        Future<List<int>> colors(FlutterPresenter from, FrameOut frame) async {
          final recorder = ui.PictureRecorder();
          from.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
          final image = await recorder.endRecording().toImage(100, 50);
          final bytes = (await image.toByteData())!;
          image.dispose();
          return [for (final (x, y) in [(3, 5), (3, 25), (45, 5), (98, 5)]) bytes.getUint32((y * 100 + x) * 4)];
        }

        VisibleTile pen(double x, {bool send = false}) => send ? _ink(1, x: x, color: 0xff2060c0) : tile(1, x: x);
        VisibleTile glow(int id, double x, double y, {bool send = false}) =>
            send ? _ink(id, x: x, y: y, color: 0xfff5c518, highlighter: true) : tile(id, x: x, y: y);
        final first = infinite([pen(-8, send: true), glow(2, -8, 0, send: true), glow(3, 40, 0, send: true)], paper: paper);
        presenter.update(first);
        painter.update(first);
        await pumpEventQueue();
        presenter.update(infinite([pen(-8), glow(2, -8, 0), glow(3, 40, 0)], paper: paper));
        core.answer = null;
        final moved = infinite([pen(0), glow(2, 0, 0), glow(3, 48, 0), glow(4, -2, 20, send: true)], paper: paper);
        presenter.update(moved);
        painter.update(moved);
        expect(texture.kept, const ui.Rect.fromLTRB(9, 0, 100, 50));
        expect(await colors(presenter, moved), await colors(painter, moved));
        expect(presenter.lastInkPath, InkPresentationPath.mixed);
        presenter.dispose();
        painter.dispose();
      });
    }

    group('on a screen too large to draw sharp at once', () {
      late EmbedImages images;
      late FlutterPresenter presenter;
      late VelloTexture texture;

      setUp(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawColor(const ui.Color(0xff3366cc), ui.BlendMode.src);
        final png = (await (await recorder.endRecording().toImage(8, 8)).toByteData(format: ui.ImageByteFormat.png))!;
        images = EmbedImages((_) => png.buffer.asUint8List());
        texture = await opened()
          ..viewport = wide;
        presenter = FlutterPresenter(embeds: images, vello: DirectVelloTiles(Frames())..texture = texture)..viewport = wide;
      });

      tearDown(() {
        presenter.dispose();
        images.dispose();
      });

      Future<List<int>> colors(FrameOut frame, List<ui.Offset> at) async {
        presenter.update(frame);
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder);
        presenter.paint(canvas, frame, pixelRatio: 1);
        if (presenter.leftOver) presenter.paintOver(canvas);
        final image = await recorder.endRecording().toImage(wide.width.toInt(), wide.height.toInt());
        final bytes = (await image.toByteData())!;
        image.dispose();
        return [for (final ui.Offset(:dx, :dy) in at) bytes.getUint32((dy.toInt() * image.width + dx.toInt()) * 4)];
      }

      for (final live in [false, true]) {
        test('a view the last image can not show has paper, pictures and all ink at once${live ? ' with a live page' : ''}', () async {
          if (live) presenter.livePages = {1};
          final picture = [pinned(1, 5, [900, 300, 200, 200])];
          await colors(infinite([
            tile(1, mesh: spread(10, 10)),
            tile(2, mesh: spread(10, 40), highlighter: true),
            tile(3, mesh: spread(10, 70)),
          ], images: picture), const []);
          await pumpEventQueue();
          final still = infinite([tile(1), tile(2), tile(3)], images: picture);
          await colors(still, const []);
          expect(texture.covering, isTrue);

          core.answer = null;
          final zoomed = infinite([for (var id = 1; id <= 3; id++) tile(id, scale: 3)], images: picture, mark: mark(3, 0, 0, canvas: 2));
          const at = [ui.Offset(600, 600), ui.Offset(1000, 400), ui.Offset(45, 45), ui.Offset(45, 135), ui.Offset(45, 225),
            ui.Offset(1845, 1045), ui.Offset(1845, 955), ui.Offset(1845, 865)];
          final shown = await colors(zoomed, at);
          expect(texture.covering, isFalse, reason: 'the last image is of another canvas');
          final [paper, blue, pen, marker, other, penFar, markerFar, otherFar] = shown;
          expect((paper, blue), (0xffffffff, 0x3366ccff));
          expect({pen, marker, other}, hasLength(3));
          expect({pen, marker, other}, isNot(contains(paper)));
          expect((penFar, markerFar, otherFar), (pen, marker, other));
          expect(presenter.screenFrame, same(zoomed));
          expect(presenter.lastInkPath, InkPresentationPath.cpuReadback);
        });
      }

      test('a strip coming into view keeps its ink when there is too much to draw sharp', () async {
        const pairs = 140;
        List<VisibleTile> ink({bool send = false, double scale = 1}) => [
          for (var n = 0; n <= pairs * 2; n++)
            tile(n + 1, mesh: send ? spread(-600, n < pairs * 2 ? -300 : -240, right: 2600, bottom: n < pairs * 2 ? -10 : -70) : null,
                scale: scale, x: scale == 1 ? 0 : 500, y: scale == 1 ? 0 : 300, highlighter: n.isOdd),
        ];
        await colors(infinite(ink(send: true)), const []);
        await pumpEventQueue();
        core.answer = null;
        final [paper, near, far, top, topFar] = await colors(infinite(ink(scale: .55)),
            const [ui.Offset(1000, 200), ui.Offset(172, 137), ui.Offset(1927, 292),
              ui.Offset(172, 170), ui.Offset(1927, 259)]);
        expect(texture.kept, isNotNull);
        expect(paper, 0xffffffff);
        expect({near, top}, isNot(contains(paper)));
        expect((far, topFar), (near, top));
      });
    });
  }
}
