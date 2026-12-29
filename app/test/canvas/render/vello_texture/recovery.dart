part of '../vello_texture_test.dart';

extension _RecoveryCases on _TextureCases {
  void registerRecovery() {
    for (final lost in [false, true]) {
      final cause = lost ? 'surface loss' : 'an unavailable Vulkan adapter';
      test('first and settled software frames preserve edits after $cause', () async {
        final texture = await opened(
          withCore: _Core(fails: !lost, openError: 'no Vulkan adapter: failed to find an appropriate adapter'),
          recoveryDelay: const Duration(minutes: 1),
        );
        final cpu = VelloTiles(Frames(), preferGpu: false);
        final direct = DirectVelloTiles(Frames(), fallback: cpu)..texture = texture;
        final presenter = FlutterPresenter(vello: direct)..viewport = const ui.Size(100, 50);
        addTearDown(() async {
          presenter.dispose();
          await texture.dispose();
          expect(cpu.bytes, 0);
          expect(core.closed, lost ? [7] : isEmpty);
          expect(transport.closed, core.closed);
        });

        final dense = square(0, 0, 10, 10, copies: 64);
        presenter.update(infinite([tile(1, mesh: dense, x: 10, y: 10)]));
        if (lost) {
          await pumpEventQueue();
          presenter.update(infinite([tile(1, x: 10, y: 10)]));
          expect(texture.covering, isTrue);
          transport.failed!(7, 'surface lost');
        }
        expect(texture.opened, isFalse);
        expect(texture.failure, contains(lost ? 'surface lost' : 'no Vulkan adapter'));

        Future<void> check(FrameOut frame) async {
          presenter.update(frame);
          final recorder = ui.PictureRecorder();
          presenter.paint(ui.Canvas(recorder), frame, pixelRatio: 1);
          final picture = recorder.endRecording();
          final image = await picture.toImage(100, 50);
          picture.dispose();
          final bytes = (await image.toByteData())!;
          image.dispose();
          int pixel(int x) => bytes.getUint32((15 * 100 + x) * 4);
          expect([pixel(15), pixel(45), pixel(75)], [0xffffffff, 0xc62828ff, 0x2e7d32ff]);
          expect(texture.layer, isNull);
          expect(direct.usedInLastPaint, isFalse);
        }

        await check(infinite([tile(1, x: 40, y: 10), tile(2, mesh: dense, x: 70, y: 10)]));
        final end = DateTime.now().add(const Duration(seconds: 15));
        while (cpu.ready != 2 || cpu.debugPending != 0) {
          if (DateTime.now().isAfter(end)) fail('CPU fallback did not settle after $cause');
          await Future<void>.delayed(const Duration(milliseconds: 5));
        }
        final draws = cpu.debugCpuDraws;
        await check(infinite([tile(1, x: 40, y: 10), tile(2, x: 70, y: 10)]));
        expect(cpu.debugCpuDraws - draws, 2);
        expect(cpu.debugGpuDraws, 0);
        expect(core.opens, 1);
      });
    }

    test('coverage and paint use the same path and fallback receives missed deltas', () async {
      final texture = await opened();
      final fallback = _Fallback();
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final one = _ink(1);
      final two = _ink(2);
      hook.viewport = const ui.Size(73, 47);
      hook.update([one, two], 2);
      expect(fallback.size, const ui.Size(73, 47));
      expect(hook.canPaint(one, 2, interim: true), isFalse);
      expect(fallback.updates, isEmpty);
      await pumpEventQueue();
      expect((core.renders.single.width, core.renders.single.height), (146, 94));

      hook.update([tile(1), tile(2)], 2);
      expect(hook.ready, 2);
      expect(hook.canPaint(one, 2, interim: true), isTrue);
      expect(hook.canPaint(two, 2, interim: true), isTrue);
      expect(hook.paint(canvas, one, 2, interim: true), isTrue);
      expect(hook.paint(canvas, two, 2, interim: true), isTrue);
      expect(fallback.updates, isEmpty);

      texture.orderAllows = false;
      hook.update([tile(1, x: 5), tile(2)], 2);
      expect(hook.usedInLastPaint, isFalse);
      expect(texture.layer, isNull);
      expect(fallback.updates.single.first.changedMesh, same(one.changedMesh));
      expect(fallback.updates.single.first.transform.translateX, 5);
      expect(fallback.updates.single.last.changedStyles, same(two.changedStyles));
      expect(hook.moving, isTrue);
      expect(hook.canPaint(one, 2, interim: true), isTrue);
      expect(hook.paint(canvas, one, 2, interim: true), isTrue);
      expect(fallback.checkedInterim, isTrue);
      expect(fallback.paintedInterim, isTrue);
      expect(hook.usedInLastPaint, isFalse);

      recorder.endRecording().dispose();
      hook.dispose();
      await pumpEventQueue();
    });

    for (final status in [VelloDirectStatus.lost, VelloDirectStatus.gone, VelloDirectStatus.invalid]) {
      test('a ${status.name} frame frees the target, and a new one starts from the latest ink', () async {
        final texture = await opened(recoveryDelay: Duration.zero);
        texture.show([_ink(1), _ink(2, x: 20)], 1);
        await pumpEventQueue(times: 1);
        texture.show([tile(1), tile(2, x: 20)], 1);
        expect(texture.covering, isTrue);
        core.answer = (_) => status;
        texture.show([tile(1, x: 1), tile(2, x: 20)], 1);
        await pumpEventQueue(times: 1);
        expect(texture.failure, contains(status.name));
        expect(texture.opened, isFalse);
        expect(texture.covering, isFalse);
        expect(texture.layer, isNull);
        expect(transport.closed, [7]);
        expect(core.closed, [7]);
        final edited = _ink(1, color: 0xff445566);
        texture.show([edited, tile(2, x: 20)], 1);
        expect(core.renders, hasLength(2), reason: 'a failed texture renders nothing');

        core.answer = (_) => VelloDirectStatus.ready;
        await pumpEventQueue();
        expect((texture.recoveries, texture.failure, texture.opened), (1, null, true));
        texture.show([tile(1), tile(2, x: 20)], 1);
        await pumpEventQueue();
        final fresh = core.of(1).single;
        expect(fresh.changed.map((t) => t.id), [BigInt.one, BigInt.two], reason: 'the new target is sent every tile');
        expect(fresh.changed.first.runs.single.color, 0xff445566, reason: 'ink edited while failed is not lost');
        expect(transport.presented.last.retire, isEmpty, reason: 'nothing of the old target is retired on the new');
        texture.show([tile(1), tile(2, x: 20)], 1);
        expect(texture.covering, isTrue);
        await texture.dispose();
        expect(transport.closed, [7, 8]);
      });
    }

    testWidgets('recovery is bounded: targets that will not open leave the ink to the painter for good', (tester) async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await tester.pump();
      core
        ..fails = true
        ..answer = (_) => VelloDirectStatus.lost;
      texture.show([_ink(1, x: 2)], 1);
      await tester.pump(const Duration(seconds: 3));
      expect(texture.recoveries, VelloTexture.maxRecoveries);
      expect(core.opens, 1 + VelloTexture.maxRecoveries);
      expect(texture.failure, contains('no Vulkan device'));
      expect(texture.opened, isFalse);
      core.fails = false;
      await tester.pump(const Duration(seconds: 3));
      expect(core.opens, 1 + VelloTexture.maxRecoveries, reason: 'no more attempts');
      texture.show([_ink(1)], 1);
      await tester.pump();
      expect(core.renders, hasLength(2));
      await texture.dispose();
    });

    testWidgets('losses far apart never add up, and losses one after another still end it', (tester) async {
      final texture = await opened();
      Future<void> lose({required Duration after}) async {
        texture.show([_ink(1)], 1);
        await tester.pump();
        expect(texture.opened, isTrue);
        await tester.pump(after);
        transport.failed!(texture.targetId!, 'surface lost');
        await tester.pump(const Duration(seconds: 3));
      }

      for (var n = 0; n < 2 * VelloTexture.maxRecoveries; n++) {
        await lose(after: texture.heldAfter);
        expect((texture.opened, texture.recoveries), (true, 1), reason: 'loss $n');
      }
      for (var n = 1; n < VelloTexture.maxRecoveries; n++) {
        await lose(after: texture.heldAfter ~/ 2);
        expect((texture.opened, texture.recoveries), (true, 1 + n));
      }
      await lose(after: Duration.zero);
      await tester.pump(const Duration(minutes: 1));
      expect((texture.opened, texture.recoveries), (false, VelloTexture.maxRecoveries));
      await texture.dispose();
    });

    testWidgets('a GPU lost while the app is hidden comes back with the app, however often that happens', (tester) async {
      addTearDown(() => tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed));
      final texture = await opened();
      for (var n = 1; n <= 2 * VelloTexture.maxRecoveries; n++) {
        texture.show([_ink(1)], 1);
        await tester.pump();
        final pressed = n.isEven;
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
        pressed ? texture.relieve() : transport.failed!(texture.targetId!, 'surface lost');
        await tester.pump(const Duration(minutes: 1));
        expect((texture.opened, core.opens), (false, n), reason: 'nothing opens while hidden');
        tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
        await tester.pump();
        await tester.pump();
        expect((texture.opened, core.opens), (true, n + 1), reason: 'return $n');
      }
      await texture.dispose();
    });

    testWidgets('dragged ink that failed gets an image in a later drag, and none once it fails each time', (tester) async {
      final texture = await opened();
      Future<bool> drag({required bool works}) async {
        core.answer = (render) =>
            render.placements.any((placed) => placed.tile == BigInt.two) && !works ? VelloDirectStatus.lost : VelloDirectStatus.ready;
        var shown = false;
        for (var n = 0; n < 6; n++) {
          texture.show([n == 0 ? _ink(1) : tile(1)], 1,
              floating: VelloFloating([n == 0 ? _ink(2, x: 40, y: 10) : tile(2, x: 40, y: 10)],
                  box: const ui.Rect.fromLTWH(40, 10, 10, 10), at: const ui.Offset(45, 15), scale: 1, angle: 0));
          await tester.pump();
          shown = texture.showsFloating;
        }
        texture.show([tile(1)], 1);
        await tester.pump(texture.floatingIdleDelay);
        return shown;
      }

      for (var n = 0; n < 2 * VelloTexture.maxRecoveries; n++) {
        expect(await drag(works: false), isFalse);
        expect(await drag(works: true), isTrue, reason: 'drag $n');
      }
      for (var n = 0; n < VelloTexture.maxRecoveries; n++) {
        expect(await drag(works: false), isFalse);
      }
      final opens = core.opens;
      expect(await drag(works: true), isFalse);
      expect((core.opens, texture.failure), (opens, null));
      await texture.dispose();
    });

    testWidgets('a full card keeps the image it has and is asked again, at once for another size', (tester) async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await tester.pump();
      core.answer = (render) => render.width > 100 ? VelloDirectStatus.full : VelloDirectStatus.ready;
      texture.viewport = const ui.Size(120, 50);
      for (var n = 0; n < 5; n++) {
        texture.show([_ink(1)], 1);
        await tester.pump(const Duration(seconds: 2));
      }
      expect((texture.failure, texture.recoveries, core.opens), (null, 0, 1));
      expect(transport.closed, isEmpty);
      final asked = core.renders.length;
      expect(asked, inInclusiveRange(3, 9));
      texture.viewport = const ui.Size(90, 50);
      texture.show([_ink(1)], 1);
      await tester.pump(texture.motionSettleDelay);
      expect((core.renders.length, transport.presented.last.width), (asked + 1, 90));
      texture.viewport = const ui.Size(120, 50);
      texture.show([_ink(1)], 1);
      await tester.pump(texture.motionSettleDelay);
      core.answer = (_) => VelloDirectStatus.ready;
      await tester.pump(const Duration(seconds: 1));
      expect(transport.presented.last.width, 120, reason: 'a card with room again gets the picture');
      await texture.dispose();
    });

    testWidgets('shared pictures keep the main texture until a second warning inside the cooldown', (tester) async {
      final texture = await opened();
      texture.show([_ink(1)], 1);
      await tester.pump();
      texture.memory.relieve(hidden: false);
      expect(texture.opened, isTrue);
      await tester.pump(texture.pressureCooldown);
      texture.memory.relieve(hidden: false);
      expect(texture.opened, isTrue);
      texture.memory.relieve(hidden: false);
      expect(texture.opened, isFalse);
      await texture.dispose();
    });

    testWidgets('shared pictures stay gone after a hidden warning until shown', (tester) async {
      final texture = await opened();
      addTearDown(texture.dispose);
      texture.show([_ink(1)], 1);
      await tester.pump();
      texture.memory.relieve(hidden: true);
      expect(texture.bytes, 0);
      await tester.pump(texture.pressureCooldown * 2);
      expect(core.opens, 1);
      texture.memory.resume();
      await tester.pump();
      expect(core.opens, 2);
    });

    test('a large card reserves at most half the picture limit', () async {
      final memory = PictureMemory();
      final texture = VelloTexture(frames: Frames(), core: _Core(budgetBytes: (24576 << 20) ~/ 16),
          transport: _Transport(), memory: memory)
        ..orderAllows = true
        ..viewport = const ui.Size(6016, 3384);
      await texture.open();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(memory.limit, 1024 << 20);
      expect(memory.gpuShare, 6016 * 3384 * 16);
      expect(memory.gpuShare, lessThanOrEqualTo(memory.limit ~/ 2));
      await texture.dispose();
    });

    testWidgets('its images count in the shared memory, and those of the last drag go before a photo turns away', (tester) async {
      const lane = 100 * 50 * 4 * 4;
      final memory = PictureMemory(limit: 4 * lane);
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(frames: Frames(), core: core, transport: transport, memory: memory)
        ..orderAllows = true
        ..viewport = const ui.Size(100, 50);
      await texture.open();
      texture.show([_ink(1)], 1);
      await tester.pump();
      expect((memory.used, memory.gpuShare), (lane, 2 * lane), reason: 'room for dragged ink is kept free');
      final floating = VelloFloating([_ink(2, x: 40, y: 10)],
          box: const ui.Rect.fromLTWH(40, 10, 10, 10), at: const ui.Offset(45, 15), scale: 1, angle: 0);
      for (var n = 0; n < 3; n++) {
        texture.show([_ink(1)], 1, floating: floating);
        await tester.pump();
      }
      expect((memory.used, memory.gpuShare), (2 * lane, 2 * lane));
      expect(memory.room(3 * lane, Kept.shown), isFalse, reason: 'a drag keeps its image');
      texture.show([_ink(1)], 1);
      expect(memory.room(3 * lane, Kept.shown), isTrue);
      expect((memory.used, texture.opened), (lane, true));
      expect(transport.closed, [8]);
      texture.orderAllows = false;
      texture.show([_ink(1)], 1);
      expect(memory.gpuShare, 2 * lane, reason: 'photos keep their size while the painter draws');
      texture.relieve();
      expect(memory.used, 0);
      await texture.dispose();
      expect(memory.gpuShare, 0);
    });

    test('a GPU that will not open at first is tried again, a platform that cannot show images is not', () async {
      final retried = await opened(withCore: _Core(fails: true), recoveryDelay: Duration.zero);
      expect(retried.failure, contains('no Vulkan device'));
      core.fails = false;
      await pumpEventQueue();
      expect((retried.opened, retried.recoveries), (true, 1));
      await retried.dispose();

      final refused = await opened(withTransport: _Transport(refuse: 'Flutter renders in software'),
          recoveryDelay: Duration.zero);
      await pumpEventQueue();
      expect((refused.opened, refused.recoveries, core.opens), (false, 0, 1));
      await refused.dispose();
    });

    testWidgets('a canvas stays busy until a texture retry answers', (tester) async {
      final texture = await opened(withCore: _Core(fails: true));
      final tiles = DirectVelloTiles(Frames())..texture = texture;
      expect(tiles.debugPending, 1);
      core
        ..fails = false
        ..holdOpens = true;
      await tester.pump(texture.recoveryDelay);
      expect(tiles.debugPending, 1);
      core.pendingOpens.single.complete();
      await tester.pump();
      expect(tiles.debugPending, 0);
      tiles.dispose();
    });

    testWidgets('recovery waits while a stroke is drawn and backs off between attempts', (tester) async {
      final texture = await opened();
      final hook = DirectVelloTiles(Frames(), fallback: _Fallback())..texture = texture;
      hook.update([_ink(1)], 1);
      await tester.pump();
      core
        ..fails = true
        ..answer = (_) => VelloDirectStatus.lost;
      hook.update([_ink(1, x: 1)], 1);
      await tester.pump();
      expect(texture.failure, contains('lost'));
      final live = tile(-1, mesh: square(0, 0, 4, 4));
      hook.update([tile(1, x: 1), live], 1);
      expect(texture.writing, isTrue);
      await tester.pump(const Duration(seconds: 2));
      expect(core.opens, 1, reason: 'no new target while writing');
      hook.update([tile(1, x: 1)], 1);
      await tester.pump(const Duration(milliseconds: 260));
      expect(core.opens, 2, reason: 'the first attempt follows the stroke');
      await tester.pump(const Duration(milliseconds: 400));
      expect(core.opens, 2, reason: 'the second waits twice as long');
      await tester.pump(const Duration(milliseconds: 200));
      expect(core.opens, 3);
      core.fails = false;
      await tester.pump(const Duration(seconds: 1));
      expect((core.opens, texture.opened), (4, true));
      hook.dispose();
      await tester.pump();
    });

    testWidgets('a platform failure stops the texture, and force reports it', (tester) async {
      final reported = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = previous);
      final texture = await opened(mode: DirectMode.force);
      texture.show([_ink(1)], 1);
      await tester.pump();
      transport.failed!(8, 'another target');
      expect(texture.failure, isNull);
      transport.failed!(7, 'GL import failed');
      await tester.pump();
      expect(texture.failure, 'GL import failed');
      expect(reported.single.exception, isA<DirectUnavailable>());
      expect(transport.closed, [7]);
      await texture.dispose();
    });

    testWidgets('a platform failure mid-render hands the latest ink to the fallback, and the late frame never shows',
        (tester) async {
      final texture = await opened(recoveryDelay: const Duration(seconds: 10));
      final fallback = _Fallback();
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      final recorder = ui.PictureRecorder();
      final canvas = ui.Canvas(recorder);
      final first = _ink(1);
      final second = _ink(2);
      hook.update([first, second], 1);
      await tester.pump();
      hook.update([tile(1), tile(2)], 1);
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      expect(hook.skippedTiles, 1);

      core.answer = null;
      final newer = _ink(1, color: 0xff445566);
      hook.update([newer, tile(2)], 1);
      await tester.pump();
      expect(core.renders, hasLength(2), reason: 'the new ink is rendering');
      transport.failed!(7, 'GL import failed');
      expect(texture.layer, isNull);

      hook.update([tile(1), tile(2)], 1);
      expect(texture.layer, isNull);
      expect(fallback.updates, hasLength(2));
      expect(fallback.updates.last, hasLength(2));
      final styleBatch = fallback.updates.lastWhere(
        (batch) => batch.any((tile) => tile.changedStyles != null),
      );
      expect(styleBatch, hasLength(2));
      expect(styleBatch[0].changedStyles, same(newer.changedStyles));
      expect(styleBatch[1].changedStyles, same(second.changedStyles));
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      expect(hook.usedInLastPaint, isFalse);
      expect(hook.skippedTiles, 1, reason: 'the painter draws the ink again');

      core.finish(core.renders.last);
      await tester.pump(const Duration(seconds: 2));
      expect(transport.presented, hasLength(1), reason: 'the late frame is never shown');
      expect(core.renders, hasLength(2), reason: 'no retries before the recovery');
      expect(transport.closed, [7]);
      expect(core.closed, [7]);
      transport.failed!(7, 'the old target fails again');
      expect(texture.failure, 'GL import failed');

      core.answer = (_) => VelloDirectStatus.ready;
      await tester.pump(const Duration(seconds: 10));
      expect(texture.opened, isTrue);
      hook.update([tile(1), tile(2)], 1);
      await tester.pump();
      expect(core.of(1).single.changed.first.runs.single.color, 0xff445566, reason: 'the new target gets the edit');
      hook.update([tile(1), tile(2)], 1);
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      expect(hook.usedInLastPaint, isTrue, reason: 'the texture covers again');
      recorder.endRecording().dispose();
      hook.dispose();
      await tester.pump();
    });

    testWidgets('a busy give-up hands the ink to the fallback without reusing a slot', (tester) async {
      final texture = await opened(recoveryDelay: const Duration(seconds: 10));
      final fallback = _Fallback();
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      final canvas = ui.Canvas(ui.PictureRecorder());
      final one = _ink(1);
      hook.update([one], 1);
      await tester.pump();
      for (var i = 0; i < 3; i++) {
        hook.update([tile(1, scale: scales[i])], 1);
        expect(hook.paint(canvas, tile(1), 1), isTrue);
        if (i == 2) core.answer = (_) => VelloDirectStatus.busy;
        hook.update([tile(1, scale: scales[i + 1])], 1);
        await tester.pump();
      }
      final skipped = hook.skippedTiles;
      for (var i = 0; i < 40 && texture.opened; i++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      expect(texture.failure, contains('did not retire'));

      hook.update([tile(1, scale: 27)], 1);
      expect(fallback.updates, hasLength(6));
      expect(fallback.updates.last, hasLength(1));
      final meshBatch = fallback.updates.lastWhere(
        (batch) => batch.any((tile) => tile.changedMesh != null),
      );
      expect(meshBatch, hasLength(1));
      expect(meshBatch.single.changedMesh, same(one.changedMesh));
      expect(meshBatch.single.transform.scale, 27);
      expect(hook.paint(canvas, tile(1, scale: 27), 1), isTrue);
      expect((hook.usedInLastPaint, hook.skippedTiles), (false, skipped));
      expect(texture.layer, isNull);
      final renders = core.renders.length;
      await tester.pump(const Duration(seconds: 2));
      expect(core.renders, hasLength(renders), reason: 'no retries on the stalled target');
      expect(transport.presented, hasLength(3));
      expect(core.discarded, isEmpty);
      expect(transport.dropped, isEmpty);
      expect(core.closed, [7]);
      core.answer = (_) => VelloDirectStatus.ready;
      await tester.pump(const Duration(seconds: 10));
      hook.update([tile(1, scale: 27)], 1);
      await tester.pump();
      expect(core.of(1), hasLength(1), reason: 'a new target recovers from the stall');
      hook.update([tile(1, scale: 27)], 1);
      expect(texture.covering, isTrue);
      hook.dispose();
      await tester.pump();
    });

    test('dispose while opening closes the new target', () async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(frames: Frames(), core: core, transport: transport);
      final opening = texture.open();
      await texture.dispose();
      await opening;
      expect(texture.opened, isFalse);
      expect(transport.opened, isEmpty);
      expect(transport.closed, isEmpty);
      expect(core.closed, [7]);

      core = _Core();
      transport = _Transport()..holdOpens = true;
      final second = VelloTexture(frames: Frames(), core: core, transport: transport);
      final openingTransport = second.open();
      await pumpEventQueue();
      expect(transport.pendingOpens, hasLength(1));
      final disposing = second.dispose();
      transport.holdOpens = false;
      transport.pendingOpens.removeAt(0).complete();
      await Future.wait([openingTransport, disposing]);
      expect(second.opened, isFalse);
      expect(transport.closed, [7]);
      expect(core.closed, [7]);
    });

    test('the presenter hook leaves ink to the texture only while it covers', () async {
      final texture = await opened();
      final hook = DirectVelloTiles(Frames())..texture = texture;
      final canvas = ui.Canvas(ui.PictureRecorder());
      final one = _ink(1);
      hook.update([one], 1);
      expect(hook.paint(canvas, one, 1), isFalse, reason: 'no fallback: the painter draws vectors');
      expect(hook.ready, 0);
      await pumpEventQueue();
      hook.update([tile(1)], 1);
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      expect(hook.usedInLastPaint, isTrue);
      expect(hook.skippedTiles, 1);
      expect(hook.ready, 1);
      hook.update([tile(1, scale: 3)], 1);
      expect(hook.usedInLastPaint, isFalse);
      expect(hook.paint(canvas, tile(1, scale: 3), 1), isFalse);
      hook.dispose();
      await pumpEventQueue();
      expect(hook.texture, isNull);
      expect(transport.closed, [7]);
    });

    test('constrained device limits bound both targets before allocating', () async {
      core = _Core(maxSide: 120, budgetBytes: 100 * 100 * 16 + 1024);
      transport = _Transport();
      final texture = VelloTexture(frames: Frames(), core: core, transport: transport)
        ..orderAllows = true
        ..viewport = const ui.Size(150, 100);
      await texture.open();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(core.renders, isEmpty, reason: 'exceeds device maxSide before rendering');
      expect(texture.covering, isFalse);

      texture.viewport = const ui.Size(100, 100);
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(core.of(0), hasLength(1), reason: 'main target fits in the budget');

      final floating = VelloFloating(
        [_ink(2, x: 40, y: 10)],
        box: const ui.Rect.fromLTWH(40, 10, 10, 10),
        at: const ui.Offset(45, 15),
        scale: 1,
        angle: 0,
      );
      texture.show([tile(1)], 1, floating: floating);
      await pumpEventQueue();
      expect(core.opens, 1, reason: 'floating target is not opened when main + floating would exceed budget');
      expect(texture.covering, isTrue);
      expect(texture.coversFloating, isFalse);
      await texture.dispose();
    });

    testWidgets('idle selection target is released after drag ends and reopens for a later drag', (tester) async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        floatingIdleDelay: const Duration(milliseconds: 200),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      final floating = VelloFloating(
        [_ink(2, x: 40, y: 10)],
        box: const ui.Rect.fromLTWH(40, 10, 10, 10),
        at: const ui.Offset(45, 15),
        scale: 1,
        angle: 0,
      );
      texture.show([_ink(1)], 1, floating: floating);
      await tester.pump();
      expect(core.opens, 2, reason: 'floating target opened for drag');

      texture.show([tile(1), tile(2, x: 40, y: 10)], 1);
      await tester.pump(const Duration(milliseconds: 100));
      expect(transport.closed, isEmpty, reason: 'still within idle grace window');
      await tester.pump(const Duration(milliseconds: 150));
      expect(transport.closed, [8], reason: 'idle floating target released');
      expect(core.closed, [8]);
      expect(texture.floatingFailure, isNull);

      texture.show([tile(1)], 1, floating: floating);
      await tester.pump();
      expect(core.opens, 3, reason: 'a later drag opens a fresh floating target');
      await texture.dispose();
    });

    testWidgets('direct-only memory pressure frees both targets, avoids allocation loops, preserves edits and recovers',
        (tester) async {
      final reported = <FlutterErrorDetails>[];
      final previous = FlutterError.onError;
      FlutterError.onError = reported.add;
      addTearDown(() => FlutterError.onError = previous);

      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        mode: DirectMode.force,
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 50),
        pressureCooldown: const Duration(milliseconds: 300),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      final hook = DirectVelloTiles(Frames())..texture = texture;
      final floating = VelloFloating(
        [_ink(2, x: 40, y: 10)],
        box: const ui.Rect.fromLTWH(40, 10, 10, 10),
        at: const ui.Offset(45, 15),
        scale: 1,
        angle: 0,
      );
      hook
        ..floating = floating
        ..update([_ink(1)], 1);
      await tester.pump();
      hook.update([tile(1)], 1);
      expect(core.opens, 2);
      expect(texture.covering, isTrue);

      hook.relieve();
      await tester.pump();
      expect(reported, isEmpty, reason: 'memory pressure is not a transport failure');
      expect(texture.failure, isNull);
      expect(texture.opened, isFalse);
      expect(texture.covering, isFalse);
      expect(texture.layer, isNull);
      expect(texture.floatingLayer, isNull);
      expect(transport.closed, containsAll([7, 8]));
      expect(core.closed, containsAll([7, 8]));

      final edited = _ink(1, color: 0xff334455);
      hook
        ..floating = null
        ..update([edited, tile(2, x: 40, y: 10)], 1);
      expect(hook.canPaint(edited, 1), isFalse, reason: 'direct-only falls back to painter vectors');

      await tester.pump(const Duration(milliseconds: 200));
      expect(core.opens, 2, reason: 'no immediate allocation loop during cooldown');

      hook.relieve();
      await tester.pump(const Duration(milliseconds: 350));
      expect(core.opens, 2, reason: 'repeated pressure backs off the cooldown');

      hook.update([tile(1), tile(2, x: 40, y: 10), tile(-1, mesh: square(0, 0, 4, 4))], 1);
      await tester.pump(const Duration(milliseconds: 400));
      expect(core.opens, 2, reason: 'recovery waits while writing');

      hook.update([tile(1), tile(2, x: 40, y: 10)], 1);
      await tester.pump(const Duration(milliseconds: 100));
      expect((core.opens, texture.opened), (3, true));
      hook.update([tile(1), tile(2, x: 40, y: 10)], 1);
      await tester.pump();
      expect(core.of(2).single.changed.first.runs.single.color, 0xff334455,
          reason: 'unsaved edits drawn during pressure reach the recovered target');
      hook.dispose();
      await tester.pump();
    });

    testWidgets('combined mode memory pressure relieves both direct texture and readback fallback', (tester) async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        pressureCooldown: const Duration(seconds: 5),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      final fallback = _Fallback();
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      hook.update([_ink(1)], 1);
      await tester.pump();
      hook.relieve();
      await tester.pump();
      expect(fallback.relieved, 1);
      expect(transport.closed, [7]);
      expect(texture.opened, isFalse);
      hook.dispose();
      await tester.pump();
    });

    test('floating target opening while main fails is closed and never leaked', () async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(seconds: 10),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      core.holdOpens = true;
      texture.prepareFloating();
      await pumpEventQueue();
      expect(core.pendingOpens, hasLength(1));

      transport.failed!(7, 'main lost while floating opened');
      core.holdOpens = false;
      core.pendingOpens.removeAt(0).complete();
      await pumpEventQueue();
      expect(core.closed, containsAll([7, 8]), reason: 'late floating target is closed immediately');
      expect(texture.opened, isFalse);
      await texture.dispose();
    });

    test('memory pressure during async open closes the late target without installing it', () async {
      core = _Core()..holdOpens = true;
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        pressureCooldown: const Duration(seconds: 10),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      final opening = texture.open();
      await pumpEventQueue();
      expect(core.pendingOpens, hasLength(1));

      texture.relieve();
      core.holdOpens = false;
      core.pendingOpens.removeAt(0).complete();
      await opening;
      await pumpEventQueue();
      expect(texture.opened, isFalse);
      expect(core.closed, [7], reason: 'target opened during pressure is closed immediately');
      await texture.dispose();
    });

    test('memory pressure mid-render drops the late frame and never presents it', () async {
      core = _Core()..answer = null;
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        pressureCooldown: const Duration(seconds: 10),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      texture.show([_ink(1)], 1);
      await pumpEventQueue();
      expect(core.renders, hasLength(1));

      texture.relieve();
      core.finish(core.renders.single);
      await pumpEventQueue();
      expect(transport.presented, isEmpty, reason: 'late frame after pressure is never presented');
      expect(transport.closed, [7]);
      expect(core.closed, [7]);
      expect(texture.covering, isFalse);
      await texture.dispose();
    });

    testWidgets('stale collector acknowledgement with pending 0 does not clear a newer close request', (tester) async {
      const channel = MethodChannel('canvelis/vello_texture_test_collector');
      final transport = ChannelInkTransport(channel);
      var nextSeq = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'close') {
          nextSeq += 3;
          return {'collector': 99, 'seq': nextSeq};
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

      Future<void> deliverCollected(int pending, int seq) async {
        final data = const StandardMethodCodec().encodeMethodCall(
          MethodCall('collected', {'pending': pending, 'seq': seq}),
        );
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(channel.name, data, (_) {});
      }

      await transport.close(1);
      expect(transport.collectorTextureId.value, 99);

      await transport.close(2);
      expect(transport.collectorTextureId.value, 99);

      await deliverCollected(0, 3);
      expect(transport.collectorTextureId.value, 99, reason: 'stale pending=0 for seq 3 must not clear seq 6');

      expect(tester.binding.hasScheduledFrame, isTrue, reason: 'collecting goes on in the next frame');
      await tester.pump();
      await deliverCollected(1, 6);
      expect(transport.collectorTextureId.value, 99, reason: 'non-zero pending keeps collector active');
      expect(tester.binding.hasScheduledFrame, isTrue);
      await tester.pump();

      await deliverCollected(0, 6);
      expect(transport.collectorTextureId.value, isNull, reason: 'matching seq with pending=0 clears collector');
      expect(tester.binding.hasScheduledFrame, isFalse, reason: 'nothing is left to collect');

      await deliverCollected(0, 9);
      await transport.close(3);
      expect(transport.collectorTextureId.value, isNull, reason: 'already-collected seq does not re-arm collector');
    });

    test('replacing a texture while its floating target closes releases each target once', () async {
      final core = _Core();
      final transport = _Transport();
      VelloTexture create() => VelloTexture(frames: Frames(), core: core, transport: transport);
      var current = create();
      await current.open();
      for (var cycle = 0; cycle < 5; cycle++) {
        current.prepareFloating();
        await pumpEventQueue();
        final floating = transport.opened.last;
        expect(floating, isNot(current.targetId));
        final gate = core.closeGates[floating] = Completer<void>();
        final closing = current.dispose();
        expect(current.dispose(), same(closing));
        final next = create();
        await next.open();
        final replacement = next.targetId;
        expect(replacement, isNotNull);
        gate.complete();
        await closing;
        expect(next.targetId, replacement);
        expect(next.opened, isTrue);
        expect(core.closed, unorderedEquals(transport.opened.where((id) => id != replacement)));
        expect(transport.closed, unorderedEquals(core.closed));
        current = next;
      }
      await current.dispose();
      expect(transport.opened, hasLength(11));
      expect(core.closed, unorderedEquals(transport.opened));
      expect(transport.closed, unorderedEquals(transport.opened));
    });

    test('dispose awaits in-flight close initiated by relieve', () async {
      final core = _Core();
      final transport = _Transport();
      final texture = VelloTexture(frames: Frames(), transport: transport, core: core);
      texture.open();
      await Future<void>.delayed(Duration.zero);
      expect(texture.opened, isTrue);

      final id = texture.targetId!;
      final gate = Completer<void>();
      core.closeGates[id] = gate;
      texture.relieve();
      await Future<void>.delayed(Duration.zero);
      expect(core.closed, [id]);

      var disposed = false;
      final disposeFuture = texture.dispose().then((_) => disposed = true);
      await Future<void>.delayed(Duration.zero);
      expect(disposed, isFalse);

      gate.complete();
      await disposeFuture;
      expect(disposed, isTrue);
    });

    test('dispose awaits floating idle close, delayed open, and concurrent dispose joins completion', () async {
      final core = _Core();
      final transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        transport: transport,
        core: core,
        floatingIdleDelay: const Duration(milliseconds: 10),
      );
      texture.open();
      await Future<void>.delayed(Duration.zero);
      final mainId = texture.targetId!;

      texture.prepareFloating();
      await Future<void>.delayed(Duration.zero);
      final floatId = mainId + 1;
      final floatGate = Completer<void>();
      core.closeGates[floatId] = floatGate;

      texture.show(const [], 1.0);
      await Future<void>.delayed(const Duration(milliseconds: 25));
      expect(core.closed, contains(floatId));

      var firstDone = false;
      var secondDone = false;
      final d1 = texture.dispose().then((_) => firstDone = true);
      final d2 = texture.dispose().then((_) => secondDone = true);
      await Future<void>.delayed(Duration.zero);
      expect(firstDone, isFalse);
      expect(secondDone, isFalse);

      floatGate.complete();
      await Future.wait([d1, d2]);
      expect(firstDone, isTrue);
      expect(secondDone, isTrue);
      expect(core.closed, containsAll([mainId, floatId]));
    });

    test('dispose awaits in-flight delayed core open and its late close before resolving', () async {
      final core = _Core()..holdOpens = true;
      final transport = _Transport();
      final texture = VelloTexture(frames: Frames(), transport: transport, core: core);

      final openFuture = texture.open();
      await Future<void>.delayed(Duration.zero);

      final closeGate = Completer<void>();
      core.closeGates[7] = closeGate;
      var disposed = false;
      final disposeFuture = texture.dispose().then((_) => disposed = true);
      await Future<void>.delayed(Duration.zero);
      expect(disposed, isFalse);

      core.pendingOpens.single.complete();
      await Future<void>.delayed(Duration.zero);
      expect(core.closed, [7]);
      expect(disposed, isFalse);

      closeGate.complete();
      await Future.wait([openFuture, disposeFuture]);
      expect(disposed, isTrue);
    });
  }
}
