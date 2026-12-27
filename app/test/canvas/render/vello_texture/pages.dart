part of '../vello_texture_test.dart';

extension _PagesCases on _TextureCases {
  void registerPages() {
    group('pages on the image', () {
      const size = ui.Size(120, 120), first = [10.0, 5.0, 90.0, 55.0], second = [10.0, 60.0, 90.0, 110.0];
      const pen = 0xff1565c0, red = 0xffc62828, marker = 0xfff5c518;
      const night = PaperSpecOut(pattern: PaperPattern.blank, paperColor: 0xff14161a, basePattern: PaperPattern.blank,
          spacingMm: 8, marginEnabled: false, marginMm: 25, lineColor: 0xff3a4150, imageCoverFit: true);
      late EmbedImages images;
      late VelloTexture texture;
      late FlutterPresenter presenter, painter;

      setUp(() async {
        final recorder = ui.PictureRecorder();
        ui.Canvas(recorder).drawColor(const ui.Color(0xff3aa06a), ui.BlendMode.src);
        final png = (await (await recorder.endRecording().toImage(8, 8)).toByteData(format: ui.ImageByteFormat.png))!;
        images = EmbedImages((_) => png.buffer.asUint8List());
        texture = await opened()
          ..viewport = size;
        presenter = FlutterPresenter(embeds: images, vello: DirectVelloTiles(Frames())..texture = texture)..viewport = size;
        painter = FlutterPresenter(embeds: images)..viewport = size;
      });

      tearDown(() {
        presenter.dispose();
        painter.dispose();
        images.dispose();
      });

      VisibleTile box(int id, double l, double t, double r, double b,
          {int color = pen, bool marks = false, double x = 0, double y = 0, bool send = true, double? then, BigInt? base}) {
        final key = BigInt.from(id);
        final whole = then == null ? square(l, t, r, b) : _both(square(l, t, r, b), square(l, then, r, then + 6));
        final added = then == null ? null : square(l, then, r, then + 6);
        StyleRun run(Mesh mesh) => StyleRun(color: color, isHighlighter: marks, indexStart: 0, indexCount: 0, outlineStart: 0,
            outlineCount: mesh.outlineCounts.length, outlinePointStart: 0, bounds: Float32List(4));
        final old = BigInt.one, now = then == null ? old : BigInt.two;
        return VisibleTile(id: key, transform: _at(x, y), changedMesh: send ? whole : null, changedStyles: send ? [run(whole)] : null,
            bounds: Float32List(4), base: base ?? (send && then != null ? old : now), addedMesh: send ? added : null,
            addedStyles: send && added != null ? [run(added)] : null, addedAfter: 0);
      }

      void outlines(ui.Canvas canvas, _Render render, int? page, {required bool marks}) {
        final sent = {for (final call in core.renders) if (call.target == render.target && call.generation <= render.generation) for (final tile in call.changed) tile.id: tile};
        for (final placement in render.placements.where((placement) => placement.page == page)) {
          final tile = sent[placement.tile]!;
          canvas
            ..save()
            ..translate(placement.dx, placement.dy)
            ..scale(placement.scale);
          for (final run in tile.runs) {
            if (run.tint != null && !marks) continue;
            var at = run.outlinePointStart;
            final path = ui.Path();
            for (final count in tile.counts.skip(run.outlineStart).take(run.outlineCount)) {
              path.addPolygon([for (var i = at; i < at + count * 2; i += 2) ui.Offset(tile.points[i], tile.points[i + 1])], true);
              at += count * 2;
            }
            canvas.drawPath(path, ui.Paint()
              ..color = ui.Color(run.color)
              ..blendMode = switch (run.tint) {
                VelloTint.darken => ui.BlendMode.darken,
                VelloTint.multiply => ui.BlendMode.multiply,
                _ => ui.BlendMode.srcOver,
              });
          }
          canvas.restore();
        }
      }

      void image(ui.Canvas canvas, _Render render) {
        final sheets = [for (final page in render.picture.pages) ui.Rect.fromLTRB(page.left, page.top, page.right, page.bottom)];
        outlines(canvas, render, null, marks: false);
        for (var page = 0; page < sheets.length; page++) {
          canvas.save();
          for (final sheet in sheets) {
            canvas.clipRect(sheet, clipOp: ui.ClipOp.difference);
          }
          canvas.saveLayer(null, ui.Paint()..color = const ui.Color(0xffffffff).withValues(alpha: 0.32));
          outlines(canvas, render, page, marks: true);
          canvas
            ..restore()
            ..restore()
            ..save()
            ..clipRect(sheets[page]);
          outlines(canvas, render, page, marks: false);
          canvas.restore();
        }
      }

      Future<ByteData> screen(FlutterPresenter from, FrameOut frame, {Set<int> live = const {}}) async {
        final recorder = ui.PictureRecorder();
        final canvas = ui.Canvas(recorder)..clipRect(ui.Offset.zero & size);
        from.vello == null ? from.paintExportScreen(canvas, frame, pixelRatio: 1) : from.paint(canvas, frame, pixelRatio: 1);
        for (final id in live) {
          canvas
            ..save()
            ..clipRRect(frame.pinned.firstWhere((embed) => embed.id == id).card(size))
            ..drawColor(const ui.Color(0xff8040a0), ui.BlendMode.src);
          from.paintOnPage(canvas, frame.pinned, id);
          canvas.restore();
        }
        if (from.leftOver) from.paintOver(canvas);
        if (from.vello case final DirectVelloTiles tiles when tiles.usedInLastPaint) {
          _Render shown(int target) => core.renders.lastWhere((call) =>
              call.target == target && transport.presented.any((frame) => frame.generation == call.generation));
          if (texture.layer != null) {
            canvas.save();
            var layer = (texture.layer! as IgnorePointer).child;
            while (layer is ClipPath) {
              canvas.clipPath(layer.clipper!.getClip(size), doAntiAlias: layer.clipBehavior != Clip.hardEdge);
              layer = layer.child;
            }
            if (texture.kept case final kept?) canvas.clipRect(kept);
            if (texture.moved case final moved?) canvas.transform(moved.storage);
            image(canvas, shown(7));
            canvas.restore();
          }
          void layer(void Function(ui.Canvas) paint) {
            final recorder = ui.PictureRecorder();
            paint(ui.Canvas(recorder));
            canvas.drawPicture(recorder.endRecording());
          }

          if (from.leftBetween) layer(from.paintBetween);
          if (texture.showsFloating) image(canvas, shown(8));
          if (from.leftAbove) layer(from.paintAbove);
        }
        final shot = await recorder.endRecording().toImage(size.width.toInt(), size.height.toInt());
        final bytes = (await shot.toByteData())!;
        shot.dispose();
        return bytes;
      }

      Future<void> looksPainted(FrameOut frame, String what, {Set<int> live = const {}, int within = 4}) async {
        expect(texture.covering, isTrue, reason: '$what: the image stays (${texture.lastMotionRejectReason})');
        final shown = await screen(presenter, frame, live: live);
        expect((presenter.vello! as DirectVelloTiles).usedInLastPaint, isTrue, reason: '$what: the image is used');
        painter.livePages = live;
        final wanted = await screen(painter, frame, live: live);
        final off = [
          for (var i = 0; i < shown.lengthInBytes; i += 4)
            if ([for (var c = i; c < i + 3; c++) (shown.getUint8(c) - wanted.getUint8(c)).abs()].reduce(math.max) case final by when by > within)
              '(${i ~/ 4 % 120}, ${i ~/ 480}) ${(shown.getUint32(i) >>> 8).toRadixString(16)} for ${(wanted.getUint32(i) >>> 8).toRadixString(16)}',
        ];
        expect(off.length, 0, reason: '$what is off at ${off.take(4)} … ${off.reversed.take(4)}');
      }

      void both(FrameOut frame) {
        presenter.update(frame);
        painter.update(frame);
      }

      Future<void> settled(FrameOut Function({bool send}) of) async {
        both(of(send: true));
        await pumpEventQueue();
        final still = of(send: false);
        both(still);
        while (still.pinned.any((embed) => !embed.fullLength && images.lookup(embed.assetId, 12, 1) == null)) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
        }
      }

      for (final pages in [false, true]) {
        for (final undo in [false, true]) {
          test('changed ink shows ${undo ? 'undo' : 'erase'} immediately on ${pages ? 'two pages' : 'dark paper'}', () async {
            FrameOut frame({bool send = false, bool edit = false, double x = 0}) {
              final tiles = [
                box(1, 15, 20, 45, 28, x: x, send: send),
                if (!edit || !undo)
                  box(2, 21, 17, edit ? 25 : 33, 31, marks: true, color: marker, x: x, send: send || edit && x == 0,
                      base: edit ? BigInt.two : BigInt.one),
              ];
              final other = [box(3, 20, 70, 40, 80, x: x, send: send)];
              final change = edit && x == 0 ? const ChangedInk(left: 21, top: 17, right: 33, bottom: 31, onlyAdded: false) : null;
              final view = mark(1, x, 0);
              return pages ? paged([
                page(1, [10 + x, 5, 90 + x, 55], tiles, paper: night),
                page(2, [10 + x, 60, 90 + x, 110], other),
              ], mark: view, changed: change) : infinite([...tiles, ...other], paper: night, mark: view, changed: change);
            }
            await settled(frame);
            core.answer = null;
            final edited = frame(edit: true);
            both(edited);
            await looksPainted(edited, 'first frame');
            final moved = frame(edit: true, x: 7);
            both(moved);
            await looksPainted(moved, 'moved');
          });
        }
      }

      test('changed ink joins distant edits even when the first frame was never painted', () async {
        FrameOut frame({bool send = false, int step = 0}) => infinite([
          if (step < 1) box(1, 10, 10, 20, 20, send: send),
          if (step < 2) box(2, 80, 80, 90, 90, send: send),
          box(3, 50, 50, 55, 55, send: send),
        ], mark: mark(1, 0, 0), changed: switch (step) {
          1 => const ChangedInk(left: 10, top: 10, right: 20, bottom: 20, onlyAdded: false),
          2 => const ChangedInk(left: 80, top: 80, right: 90, bottom: 90, onlyAdded: false),
          _ => null,
        });
        await settled(frame);
        core.answer = null;
        final before = await screen(presenter, frame());
        both(frame(step: 1));
        expect(core.renders, hasLength(1));
        both(frame(step: 2));
        expect(core.renders, hasLength(2));
        expect((await screen(presenter, frame(step: 2))).buffer.asUint8List(), before.buffer.asUint8List());
      });

      test('ink past an edge is faint beside the page, and the edge line lies over ink', () async {
        FrameOut frame({bool send = false}) => paged([
          page(1, first, [box(1, 70, 20, 100, 30, send: send), box(2, 20, 50, 30, 58, color: red, send: send)], overflow: true),
          page(2, second, [box(3, 20, 57, 40, 70, send: send)], overflow: true),
        ]);
        await settled(frame);
        await looksPainted(frame(), 'ink past an edge');
      });

      for (final (name, card) in [('', [70.0, 30.0, 28.0, 40.0]), (' that ends between pixels', [70.4, 30.4, 28.2, 40.1])]) {
        test('a card past an edge$name keeps the ink of both pages that lies on it', () async {
          FrameOut frame({bool send = false}) => paged([
            page(1, first, [box(1, 75, 45, 94, 57, send: send)], images: [pinned(1, 5, card)], overflow: true),
            page(2, second, [box(2, 80, 50, 96, 75, color: red, send: send)], overflow: true),
          ]);
          await settled(frame);
          await looksPainted(frame(), 'a card past an edge');
        });
      }

      for (final grabbed in [false, true]) {
        test('ink ${grabbed ? 'picked up from' : 'erased on'} a card past an edge leaves all of the card at once', () async {
          FrameOut frame({bool send = false, bool gone = false, Mesh? mesh}) => paged([
            page(1, first, [
              gone ? box(1, 20, 10, 30, 14, send: send, base: BigInt.two) : box(1, 75, 45, 96, 50, send: send),
              box(2, 75, 55, 96, 60, color: red, send: send && !gone),
            ], images: [pinned(1, 5, [70, 30, 28, 40])], overflow: true),
          ], view: 1, selection: grabbed
              ? selected(mesh: mesh, bounds: [75, 45, 96, 50], pivot: gone ? [85, 47] : [], dy: gone ? -20 : 0)
              : null);
          await settled(frame);
          both(frame());
          expect(texture.exactCovering, isTrue);
          final before = await screen(presenter, frame());
          core.answer = null;
          both(frame(send: true, gone: true, mesh: grabbed ? square(75, 45, 96, 50) : null));
          expect((texture.covering, texture.exactCovering, texture.holdsScreen), (true, false, grabbed));
          final held = await screen(presenter, frame(gone: true)), after = await screen(painter, frame(gone: true));
          int apart(ByteData a, ByteData b, int x) => [
            for (var c = (47 * 120 + x) * 4, i = 0; i < 3; i++) (a.getUint8(c + i) - b.getUint8(c + i)).abs(),
          ].reduce(math.max);
          expect(apart(held, before, 80), 0, reason: 'the old image stays on the page');
          expect(apart(before, after, 93), greaterThan(20), reason: 'the ink shows past the edge');
          expect(apart(held, before, 93), lessThan(apart(held, after, 93)), reason: 'and so it stays past the edge');
          if (grabbed) return;
          core.finish(core.renders.last);
          await pumpEventQueue();
          both(frame(gone: true));
          expect(texture.exactCovering, isTrue);
          await looksPainted(frame(gone: true), 'the next image');
        });
      }

      test('highlighters keep to their page on light and dark paper', () async {
        FrameOut frame({bool send = false}) => paged([
          page(1, first, [box(1, 70, 20, 100, 30, color: marker, marks: true, send: send)], overflow: true),
          page(2, second, [
            box(2, 70, 70, 100, 80, color: marker, marks: true, send: send),
            box(3, 20, 70, 30, 80, color: 0xffe8eaf0, send: send),
          ], overflow: true, paper: night),
        ]);
        await settled(frame);
        await looksPainted(frame(), 'highlighters');
      });

      for (final raised in [false, true]) {
        test('a full PDF between photos and ink on the ${raised ? 'raised' : 'base'} pass', () async {
          images.paintColumn = (canvas, id, rect, viewport, ratio) =>
              canvas.drawRect(rect, ui.Paint()..color = const ui.Color(0xff8040a0));
          EmbedFrame item(int id, List<double> at, {bool book = false}) => EmbedFrame(
              id: id, assetId: book ? 0 : 5, name: '', rect: Float64List.fromList(at), kind: book ? EmbedKind.pdf : EmbedKind.image,
              textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: book, seeThrough: false,
              inkFrom: raised && id > 1 ? 1 : null);
          FrameOut frame({bool send = false}) => infinite([
            box(1, 16, 20, 70, 26, send: send),
            box(2, 30, 34, 80, 40, color: red, send: send),
          ], images: [
            item(1, [10, 45, 36, 26]),
            item(2, [20, -100000, 60, 200000], book: true),
            item(3, [54, 45, 40, 26]),
          ], mark: mark(1, 0, 0));
          await settled(frame);
          final shown = await screen(presenter, frame());
          int at(int x, int y) => shown.getUint32((y * 120 + x) * 4) >>> 8;
          expect(at(40, 23), raised ? 0x8040a0 : pen & 0xffffff);
          expect(at(40, 37), red & 0xffffff);
          expect(at(36, 60), 0x8040a0);
          expect(at(64, 60), 0x3aa06a);
          await looksPainted(frame(), 'full PDF');
        });
      }

      test('ink lies on a live website past an edge', () async {
        presenter.livePages = {1};
        FrameOut frame({bool send = false}) => paged([
          page(1, first, [box(1, 60, 46, 97, 50, send: send), box(2, 86, 40, 97, 44, color: marker, marks: true, send: send)],
              images: [pinned(1, 5, [70, 30, 28, 22])], overflow: true),
          page(2, second, [box(3, 20, 70, 30, 80, send: send)]),
        ]);
        await settled(frame);
        await looksPainted(frame(), 'a live website', live: {1}, within: 8);
      });

      for (final pages in [false, true]) {
        test('a raised live page on ${pages ? 'a page' : 'an endless canvas'} hides older ink and photos and shows later ink', () async {
          EmbedFrame raised(int id, List<double> at, int from) => EmbedFrame(id: id, assetId: 5, name: '', rect: Float64List.fromList(at), kind: EmbedKind.image,
              textStamp: 0, pageWidth: 340, damaged: false, selected: false, fullLength: false, seeThrough: false, inkFrom: from);
          FrameOut frame({bool send = false}) {
            final tiles = [box(1, 16, 20, 70, 26, send: send), box(2, 30, 34, 80, 40, color: red, send: send)];
            final cards = [raised(2, [20, 16, 24, 30], 1), raised(1, [36, 14, 28, 32], 1)];
            return pages
                ? paged([page(1, [10, 5, 90, 55], tiles, images: cards)], view: 1)
                : infinite(tiles, images: cards, mark: mark(1, 0, 0));
          }

          presenter.livePages = {1};
          await settled(frame);
          final shown = await screen(presenter, frame(), live: {1});
          int at(int x, int y) => shown.getUint32((y * 120 + x) * 4) >>> 8;
          expect(at(50, 23), 0x8040a0, reason: 'older ink stays under the live page');
          expect(at(40, 30), 0x8040a0, reason: 'so does the lower photo');
          expect(at(50, 37), red & 0xffffff, reason: 'later ink lies on the live page');
          expect(at(68, 23), isNot(0x8040a0));
          await looksPainted(frame(), 'a raised live page', live: {1}, within: 8);
        });
      }

      for (final card in [false, true]) {
        test('while writing over an edge${card ? ' and a card' : ''}, each stroke shows once and keeps to its page', () async {
          final pictures = [if (card) pinned(1, 5, [70, 30, 28, 40])];
          FrameOut frame({bool send = false, Mesh? live, double? then}) => paged([
            page(1, first, [box(1, 80, 10, 96, 20, send: send || then != null, then: then)], images: pictures, live: live, overflow: true),
            page(2, second, [box(2, 20, 57, 40, 70, color: red, send: send)], overflow: true),
          ]);
          await settled(frame);
          core.answer = null;
          final writing = frame(live: square(78, 32, 95, 38));
          both(writing);
          await looksPainted(writing, 'the live stroke');
          final written = frame(then: 32);
          both(written);
          await looksPainted(written, 'the new stroke');
          core.finish(core.renders.last);
          await pumpEventQueue();
          final after = FrameOut(mark: written.mark, floatingEmbeds: const [], pinnedEmbeds: const [], tiles: const [],
              activeMesh: triangles([]), spaceKind: SpaceKind.pages, activePageIndex: 0, pageCount: 2, pages: [
            page(1, first, [VisibleTile(id: BigInt.one, transform: _at(0, 0), bounds: Float32List(4), base: BigInt.two)],
                images: pictures, overflow: true),
            written.pages.last,
          ]);
          both(after);
          expect(texture.exactCovering, isTrue);
          await looksPainted(after, 'the next image');
        });
      }

      test('scrolled ink fills the strip that comes in, page by page', () async {
        FrameOut frame({bool send = false, double y = 0}) => paged([
          page(1, [10, 5 + y, 90, 55 + y], [box(1, 70, 20, 100, 30, y: y, send: send), box(2, 20, 50, 30, 58, y: y, color: red, send: send)],
              overflow: true),
          page(2, [10, 60 + y, 90, 110 + y], [box(3, 20, 57, 40, 135, y: y, send: send), box(4, 60, 112, 80, 140, y: y, color: marker, marks: true, send: send)],
              overflow: true, paper: night),
        ], mark: mark(1, 0, y));
        await settled(frame);
        core.answer = null;
        final scrolled = frame(y: -20);
        both(scrolled);
        expect(texture.kept, isNotNull);
        await looksPainted(scrolled, 'a scrolled page');
      });

      test('dragged ink lies over the edge lines', () async {
        FrameOut frame({bool send = false, SelectionOut? selection}) => paged([
          page(1, first, [box(1, 70, 20, 100, 30, send: send)], overflow: true),
          page(2, second, [box(2, 20, 57, 40, 70, color: red, send: send)], overflow: true),
        ], selection: selection);
        await settled(frame);
        SelectionOut drag({Mesh? mesh}) =>
            selected(mesh: mesh, bounds: [50, 35, 70, 65], pivot: [0, 0]);
        for (var i = 0; i < 4; i++) {
          both(frame(selection: drag(mesh: i == 0 ? square(50, 35, 70, 65) : null)));
          await pumpEventQueue();
        }
        expect(texture.showsFloating, isTrue);
        await looksPainted(frame(selection: drag()), 'dragged ink');
      });

      for (final width in [375.0, 768.0, 1280.0]) {
        test('changed ink survives a real undo at width $width', () async {
          final view = ui.Size(width, 720);
          presenter.viewport = view;
          rust.loadScene(seed: BigInt.zero, strokes: 0);
          FrameOut read() => rust.frame(width: width, height: view.height, frameIntervalUs: BigInt.from(16000));
          read();
          for (final i in [1, 2]) {
            final id = BigInt.from(i), time = BigInt.from(i * 100000);
            rust.pointerDown(id: id, x: 100, y: i * 100.0, pressure: 0.5, tUs: time);
            rust.pointerMove(id: id, x: 140, y: i * 100.0, pressure: 0.5, tUs: time + BigInt.from(8000));
            rust.pointerUp(id: id, tUs: time + BigInt.from(16000));
          }
          presenter.update(read());
          await pumpEventQueue();
          presenter.update(read());
          expect(texture.exactCovering, isTrue);
          core.answer = null;
          rust.undo();
          final undone = read();
          expect(undone.changed?.onlyAdded, isFalse);
          presenter.update(undone);
          expect(texture.layer, isA<IgnorePointer>().having((layer) => layer.child, 'clip', isA<ClipPath>()));
        });
      }

      test('no image of the pages before shows once a page with ink has come or gone at the end', () async {
        const view = ui.Size(800, 600);
        final sheets = await opened()
          ..viewport = view;
        final shown = FlutterPresenter(vello: DirectVelloTiles(Frames())..texture = sheets,
            onRetainedAcks: (acks) => rust.acknowledgeRetainedTiles(acks: acks))..viewport = view;
        addTearDown(shown.dispose);
        rust.loadScene(seed: BigInt.zero, strokes: 0);
        rust.newConfiguredCanvas(config: const NewCanvasConfig(spaceKind: SpaceKind.pages, pageWidthMm: 100, pageHeightMm: 60,
            infiniteZoom: true, defaultPaper: white, cover: CoverSpecOut(hasCover: false, showTitle: false), assets: []));
        rust.acknowledgeRetainedTiles(acks: const []);
        void show() => shown.update(rust.frame(width: view.width, height: view.height, frameIntervalUs: BigInt.from(16000)));
        Future<void> settle() async {
          core.answer = (_) => VelloDirectStatus.ready;
          show();
          for (var i = 0; i < 100 && !sheets.exactCovering; i++) {
            await Future<void>.delayed(const Duration(milliseconds: 10));
            show();
          }
          expect(sheets.exactCovering, isTrue);
        }

        show();
        rust.pointerDown(id: BigInt.one, x: 380, y: 285, pressure: 0.5, tUs: BigInt.from(100000));
        rust.pointerMove(id: BigInt.one, x: 420, y: 285, pressure: 0.5, tUs: BigInt.from(108000));
        rust.pointerUp(id: BigInt.one, tUs: BigInt.from(116000));
        await settle();
        for (final (what, act, stays) in <(String, void Function(), bool)>[
          ('an empty page added', () => rust.addPage(afterActive: false), true),
          ('the empty page deleted', () => rust.deletePage(index: 1), false),
          ('the page with ink copied', () => rust.duplicatePage(index: 0), false),
          ('the copy undone', rust.undo, false),
          ('the copy back', rust.redo, false),
          ('the copy deleted', () => rust.deletePage(index: 1), false),
          ('the deleted copy back', rust.undo, false),
        ]) {
          rust.home();
          await settle();
          core.answer = null;
          rust.zoomAt(x: 400, y: 300, factor: 0.9);
          show();
          await Future<void>.delayed(sheets.motionSettleDelay * 1.5);
          final late = core.renders.last, before = transport.presented.length;
          expect(late.done.isCompleted, isFalse, reason: 'an image is under way before: $what');
          act();
          rust.home();
          rust.zoomAt(x: 400, y: 300, factor: 0.9);
          show();
          expect(sheets.covering, stays, reason: what);
          core.finish(late);
          await pumpEventQueue();
          show();
          expect(sheets.covering, stays, reason: '$what, with the image that was under way');
          if (!stays) expect(transport.presented, hasLength(before), reason: what);
          for (final render in core.renders.where((render) => !render.done.isCompleted)) {
            core.finish(render);
          }
        }
      });

      test('a page with nothing past its edge opens no faint layer', () {
        FrameOut frame({bool send = false, Mesh? live, bool past = false}) => paged([
          page(1, first, [box(1, 20, 20, past ? 100 : 40, 30, send: send)], live: live, overflow: true),
        ]);
        for (final (past, live, wanted) in [(false, null, 0), (false, square(30, 30, 40, 40), 0), (true, null, 1), (false, square(80, 30, 99, 40), 1)]) {
          final sent = frame(send: true, live: live, past: past), before = painter.debugFaintLayers;
          painter.update(sent);
          painter.paintExportScreen(ui.Canvas(ui.PictureRecorder()), sent, pixelRatio: 1);
          expect(painter.debugFaintLayers - before, wanted, reason: 'ink past the edge: $past, live: ${live?.outlinePoints}');
        }
      });
    });

    testWidgets('an old image leaves when no next one comes, also on a still canvas', (tester) async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await tester.pump();
      texture.show([tile(1)], 1);
      core.answer = null;
      texture.show([_ink(1)], 1);
      expect((texture.covering, texture.exactCovering), (true, false));
      final asked = changes;
      await tester.pump(texture.staleLimit);
      expect(changes, asked + 1, reason: 'nothing else draws a still canvas');
      texture.show([tile(1)], 1);
      expect((texture.covering, texture.lastMotionRejectReason), (false, 'picture_too_late'));
      core.finish(core.renders.last);
      await tester.pump();
      texture.show([tile(1)], 1);
      expect(texture.exactCovering, isTrue);
      await texture.dispose();
    });
  }
}
