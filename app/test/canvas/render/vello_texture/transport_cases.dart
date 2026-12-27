part of '../vello_texture_test.dart';

extension _TransportCases on _TextureCases {
  void registerTransport() {
    testWidgets('channel transport smoke: forwards physical size, retires, handles non-Linux close and platform refusals',
        (tester) async {
      const channel = MethodChannel('canvelis/vello_texture_test_cross_platform');
      final transport = ChannelInkTransport(channel);
      final calls = <MethodCall>[];
      String? refuseOpen;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'open':
            if (refuseOpen case final why?) throw PlatformException(code: 'unsupported', message: why);
            final slots = (call.arguments as Map)['slots'] as int;
            return List<int>.filled(slots, 42);
          case 'present':
          case 'dropUnused':
          case 'close':
            return null;
          case 'stats':
            return {'presented': 1, 'acquired': 1, 'imported': 1, 'released': 1, 'discarded': 0, 'failure': ''};
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

      Future<VelloTexture> openChannel({DirectMode mode = DirectMode.on}) async {
        final texture = VelloTexture(frames: Frames(), mode: mode, core: _Core(), transport: transport)
          ..viewport = const ui.Size(100, 80)
          ..orderAllows = true;
        await texture.open();
        return texture;
      }

      final texture = await openChannel();
      final t1 = _ink(1);
      texture.show([t1], 2);
      await tester.pump();
      final presentCall = calls.firstWhere((c) => c.method == 'present');
      final args = presentCall.arguments as Map;
      expect(args['width'], 200);
      expect(args['height'], 160);
      expect(args['slot'], 0);
      expect(args['generation'], 1);

      await texture.dispose();
      expect(transport.collectorTextureId.value, isNull, reason: 'non-Linux null close reply does not arm GL collector');

      for (final refusal in [
        'Android API 29+ is required for direct Vulkan SurfaceProducer textures',
        'Metal runs on a different GPU than Vello',
        'D3D11 runs on another GPU than the D3D12 renderer',
      ]) {
        refuseOpen = refusal;
        final auto = await openChannel(mode: DirectMode.on);
        expect(auto.opened, isFalse);
        expect(auto.failure, refusal);
        await auto.dispose();

        await expectLater(
          openChannel(mode: DirectMode.force),
          throwsA(isA<DirectUnavailable>().having((e) => e.reason, 'reason', refusal)),
        );
      }
    });

    test('DirectVelloTiles activePath tracks actual per-frame draws, mixed frames and populated-cache vector fallback',
        () async {
      final fallback = _CountingFallback();
      final texture = await opened(withCore: _Core(maxSide: 4096, budgetBytes: 64 << 20));
      final hook = DirectVelloTiles(Frames(), fallback: fallback)..texture = texture;
      final t1 = _ink(1);
      final t2 = _ink(2, x: 20);

        expect(hook.activePath, VelloPresentationPath.unavailable);

      hook.update([t1], 1);
      await pumpEventQueue();
      hook.update([tile(1)], 1);
      var recorder = ui.PictureRecorder();
      expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isTrue);
      expect(hook.activePath, VelloPresentationPath.gpuDirect);
      recorder.endRecording().dispose();

      hook.update([tile(1), tile(VelloTiles.liveId.toInt())], 1);
      fallback.paintDraws = false;
      recorder = ui.PictureRecorder();
      var canvas = ui.Canvas(recorder);
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      expect(hook.paint(canvas, tile(VelloTiles.liveId.toInt()), 1), isFalse);
      expect(hook.activePath, VelloPresentationPath.mixed);
      recorder.endRecording().dispose();

      transport.failed?.call(texture.targetId!, 'Android SurfaceProducer destroyed');
      hook.update([t1, t2], 1);
      fallback
        ..readyCount = 2
        ..gpuCount = 2
        ..paintDraws = false;
      recorder = ui.PictureRecorder();
      expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isFalse);
      expect(hook.activePath, VelloPresentationPath.unavailable,
          reason: 'populated cache must not report readback when vectors painted');
      recorder.endRecording().dispose();

      hook.update([tile(1)], 1);
      fallback
        ..paintDraws = true
        ..paintGpu = true;
      recorder = ui.PictureRecorder();
      expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isTrue);
      expect(hook.activePath, VelloPresentationPath.gpuReadback, reason: 'readback is never labeled gpuDirect');
      recorder.endRecording().dispose();

      hook.update([tile(1)], 1);
      fallback
        ..paintDraws = true
        ..paintGpu = false;
      recorder = ui.PictureRecorder();
      expect(hook.paint(ui.Canvas(recorder), tile(1), 1), isTrue);
      expect(hook.activePath, VelloPresentationPath.cpuReadback);
      recorder.endRecording().dispose();

      hook.update([tile(1), tile(2)], 1);
      fallback
        ..paintDraws = true
        ..paintGpu = true;
      recorder = ui.PictureRecorder();
      canvas = ui.Canvas(recorder);
      expect(hook.paint(canvas, tile(1), 1), isTrue);
      fallback.paintDraws = false;
      expect(hook.paint(canvas, tile(2), 1), isFalse);
      expect(hook.activePath, VelloPresentationPath.mixed);
      recorder.endRecording().dispose();

      hook.dispose();
    });

    testWidgets('repeated poses, drops and per-slot texture ids cycle cleanly over channel transport', (tester) async {
      const channel = MethodChannel('canvelis/vello_texture_test_poses');
      final transport = ChannelInkTransport(channel);
      final presentedSlots = <int>[];
      final dropped = <(int, int)>[];
      final retired = <(int, int)>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, (call) async {
        final args = call.arguments as Map;
        switch (call.method) {
          case 'open':
            final slots = args['slots'] as int;
            return [for (var i = 0; i < slots; i++) 100 + i];
          case 'present':
            presentedSlots.add(args['slot'] as int);
            final drop = args['drop'] as Int64List;
            for (var i = 0; i + 1 < drop.length; i += 2) {
              dropped.add((drop[i], drop[i + 1]));
            }
            final retire = args['retire'] as Int64List;
            for (var i = 0; i + 1 < retire.length; i += 2) {
              retired.add((retire[i], retire[i + 1]));
            }
            return null;
          case 'dropUnused':
            dropped.add((args['slot'] as int, args['generation'] as int));
            return null;
          case 'close':
            return null;
        }
        return null;
      });
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));

      final texture = VelloTexture(frames: Frames(), mode: DirectMode.on, core: _Core(), transport: transport)
        ..viewport = const ui.Size(100, 80)
        ..orderAllows = true;
      await texture.open();

      texture.show([_ink(1)], 1);
      await tester.pump();
      texture.show([tile(1)], 1);
      expect(texture.covering, isTrue);

      texture.update([tile(1, scale: 3)], 1);
      await tester.pump();
      texture.update([tile(1, scale: 9)], 1);
      await tester.pump();

      expect(presentedSlots, [0, 1, 2], reason: 'distinct slots cycle without overwriting an active texture id');
      expect(retired, contains((0, 1)), reason: 'used frame is retired');
      expect(dropped, contains((1, 2)), reason: 'unused intermediate pose is dropped');
      await texture.dispose();
    });

    test('permanent capability refusals stop direct without recovery retry loops', () async {
      for (final error in [
        'llvmpipe (LLVM 19.1.7, 256 bits) is a software adapter',
        'no Vulkan adapter: failed to find an appropriate adapter',
        'Adapter lacks VK_KHR_external_memory_fd',
        'no direct transport on the web',
      ]) {
        final permanentCore = _Core(fails: true, openError: error);
        final texture = await opened(withCore: permanentCore, recoveryDelay: Duration.zero);
        await pumpEventQueue(times: 20);
        expect(texture.opened, isFalse, reason: error);
        expect(texture.failure, contains(error));
        expect(texture.recoveries, 0, reason: '$error must not retry');
        expect(permanentCore.opens, 1, reason: '$error must open once');
        await texture.dispose();
      }
    });

    test('permanent GL interop failures stop direct without recovery retry loops', () async {
      for (final reason in [
        'OpenGL lacks GL_EXT_memory_object',
        'OpenGL runs on another GPU or driver than the Vulkan renderer',
      ]) {
        final texture = await opened(recoveryDelay: Duration.zero);
        transport.failed!(7, reason);
        await pumpEventQueue(times: 20);
        expect(texture.opened, isFalse, reason: reason);
        expect(texture.failure, reason);
        expect(texture.recoveries, 0, reason: '$reason must not retry');
        expect(core.opens, 1, reason: '$reason must not reopen');
        await texture.dispose();
      }
    });

    testWidgets('ChannelInkTransport converts MissingPluginException into permanent DirectUnavailable', (tester) async {
      const channel = MethodChannel('canvelis/vello_texture_missing_test');
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        channel,
        (_) async => throw MissingPluginException('No implementation found'),
      );
      addTearDown(() => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(channel, null));
      final channelTransport = ChannelInkTransport(channel);
      final localCore = _Core();
      final texture = VelloTexture(
        frames: Frames(),
        mode: DirectMode.on,
        core: localCore,
        transport: channelTransport,
        recoveryDelay: const Duration(milliseconds: 10),
      );
      await texture.open();
      expect(texture.opened, isFalse);
      expect(texture.failure, isNotNull);
      expect(texture.recoveries, 0);
      await tester.pump(const Duration(milliseconds: 50));
      expect(localCore.opens, 1);
      expect(texture.recoveries, 0);
      await texture.dispose();
    });

    testWidgets('relieve during scheduled transient loss recovery still recovers and replays latest ink', (tester) async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 200),
        pressureCooldown: const Duration(milliseconds: 300),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      texture.show([_ink(1, color: 0xff112233)], 1);
      await tester.pump();
      expect(texture.opened, isTrue);

      transport.failed!(7, 'the Vulkan renderer is gone');
      await tester.pump();
      expect(texture.opened, isFalse);
      expect(texture.failure, 'the Vulkan renderer is gone');

      texture.relieve();
      texture.show([_ink(1, color: 0xff445566)], 1);
      await tester.pump(const Duration(milliseconds: 250));
      expect(texture.opened, isFalse);

      await tester.pump(const Duration(milliseconds: 100));
      expect((texture.opened, texture.failure, texture.recoveries), (true, null, 1));
      texture.show([tile(1)], 1);
      await tester.pump();
      expect(core.of(1).single.changed.single.runs.single.color, 0xff445566);
      await texture.dispose();
      await tester.pump();
    });

    testWidgets('pressure cooldown expiring during a delayed stale open retries once stale open resolves', (tester) async {
      core = _Core()..holdOpens = true;
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 50),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      final firstOpen = texture.open();
      await tester.pump();
      expect(core.pendingOpens, hasLength(1));

      texture.relieve();
      texture.show([_ink(1, color: 0xff778899)], 1);
      await tester.pump(const Duration(milliseconds: 150));
      expect(core.opens, 1);

      core.holdOpens = false;
      core.pendingOpens.removeAt(0).complete();
      await firstOpen;
      await tester.pump();
      expect(core.closed, [7]);
      expect((texture.opened, texture.failure, core.opens), (true, null, 2));

      texture.show([tile(1)], 1);
      await tester.pump();
      expect(core.of(1).single.changed.single.runs.single.color, 0xff778899);
      await texture.dispose();
      await tester.pump();
    });

    testWidgets('repeated relieve during overlapping pending opens backs off without storms and recovers once calm',
        (tester) async {
      core = _Core()..holdOpens = true;
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 50),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      final initial = texture.open();
      await tester.pump();

      texture.relieve();
      await tester.pump(const Duration(milliseconds: 120));
      texture.relieve();
      await tester.pump(const Duration(milliseconds: 150));
      expect(core.opens, 1);

      core.holdOpens = false;
      core.pendingOpens.removeAt(0).complete();
      await initial;
      await tester.pump();
      expect(core.opens, 1);

      await tester.pump(const Duration(milliseconds: 100));
      expect(core.closed, [7]);
      expect((texture.opened, core.opens), (true, 2));
      await texture.dispose();
      await tester.pump();
    });

    testWidgets('deferred pressure recovery after stale open still waits while writing', (tester) async {
      core = _Core()..holdOpens = true;
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 50),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      final initial = texture.open();
      await tester.pump();

      texture.relieve();
      await tester.pump(const Duration(milliseconds: 120));
      texture.writing = true;

      core.holdOpens = false;
      core.pendingOpens.removeAt(0).complete();
      await initial;
      await tester.pump(const Duration(milliseconds: 200));
      expect((texture.opened, core.opens), (false, 1));

      texture.writing = false;
      await tester.pump(const Duration(milliseconds: 60));
      expect((texture.opened, core.opens), (true, 2));
      await texture.dispose();
      await tester.pump();
    });

    testWidgets('dispose during pending stale open and deferred pressure recovery never resurrects target',
        (tester) async {
      core = _Core()..holdOpens = true;
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 50),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      final initial = texture.open();
      await tester.pump();

      texture.relieve();
      await tester.pump(const Duration(milliseconds: 120));
      final disposing = texture.dispose();
      core.holdOpens = false;
      core.pendingOpens.removeAt(0).complete();
      await initial;
      await disposing;
      await tester.pump(const Duration(milliseconds: 500));
      expect((texture.opened, core.opens), (false, 1));
      expect(core.closed, [7]);
    });

    testWidgets('relieve never retries permanent failure or exhausted transient recovery attempts', (tester) async {
      final permCore = _Core(fails: true, openError: 'llvmpipe is a software adapter');
      final permTransport = _Transport();
      final perm = VelloTexture(
        frames: Frames(),
        core: permCore,
        transport: permTransport,
        recoveryDelay: const Duration(milliseconds: 20),
        pressureCooldown: const Duration(milliseconds: 50),
      );
      await perm.open();
      expect(perm.failure, isNotNull);
      perm.relieve();
      await tester.pump(const Duration(milliseconds: 200));
      expect((perm.opened, perm.recoveries, permCore.opens), (false, 0, 1));
      await perm.dispose();

      final transientCore = _Core(fails: true, openError: 'device lost');
      final transientTransport = _Transport();
      final exhausted = VelloTexture(
        frames: Frames(),
        core: transientCore,
        transport: transientTransport,
        recoveryDelay: const Duration(milliseconds: 10),
        pressureCooldown: const Duration(milliseconds: 50),
      );
      await exhausted.open();
      await tester.pump(const Duration(milliseconds: 500));
      expect(exhausted.recoveries, VelloTexture.maxRecoveries);
      final opensAfterExhaustion = transientCore.opens;
      exhausted.relieve();
      await tester.pump(const Duration(milliseconds: 500));
      expect((exhausted.opened, exhausted.recoveries, transientCore.opens),
          (false, VelloTexture.maxRecoveries, opensAfterExhaustion));
      await exhausted.dispose();
      await tester.pump();
    });

    testWidgets('delayed transient error after second pressure preserves newer cooldown and recovers', (tester) async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 20),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      expect((texture.opened, core.opens), (true, 1));

      texture.relieve();
      core
        ..holdOpens = true
        ..fails = true
        ..openError = 'device lost';
      await tester.pump(const Duration(milliseconds: 100));
      expect((core.opens, core.pendingOpens.length), (2, 1));

      texture.relieve();
      core.pendingOpens.removeAt(0).complete();
      await tester.pump();
      expect((texture.opened, texture.failure, texture.recoveries), (false, null, 0));

      core
        ..holdOpens = false
        ..fails = false;
      await tester.pump(const Duration(milliseconds: 150));
      expect((texture.opened, core.opens), (false, 2));

      await tester.pump(const Duration(milliseconds: 60));
      expect((texture.opened, texture.failure, texture.recoveries, core.opens), (true, null, 0, 3));
      await texture.dispose();
      await tester.pump();
    });

    testWidgets('delayed permanent error after second pressure cleans up, preserves newer cooldown and recovers',
        (tester) async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 20),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      expect((texture.opened, core.opens), (true, 1));

      texture.relieve();
      transport
        ..holdOpens = true
        ..refuse = 'OpenGL lacks GL_EXT_memory_object';
      await tester.pump(const Duration(milliseconds: 100));
      expect((core.opens, transport.pendingOpens.length), (2, 1));

      texture.relieve();
      transport.pendingOpens.removeAt(0).complete();
      await tester.pump();
      expect((texture.opened, texture.failure, texture.recoveries), (false, null, 0));
      expect(core.closed, [7, 8]);

      transport
        ..holdOpens = false
        ..refuse = null;
      await tester.pump(const Duration(milliseconds: 150));
      expect((texture.opened, core.opens), (false, 2));

      await tester.pump(const Duration(milliseconds: 60));
      expect((texture.opened, texture.failure, texture.recoveries, core.opens), (true, null, 0, 3));
      await texture.dispose();
      await tester.pump();
    });

    testWidgets('delayed core permanent error after second pressure and disposal never resurrects target',
        (tester) async {
      core = _Core();
      transport = _Transport();
      final texture = VelloTexture(
        frames: Frames(),
        core: core,
        transport: transport,
        recoveryDelay: const Duration(milliseconds: 20),
        pressureCooldown: const Duration(milliseconds: 100),
      )
        ..orderAllows = true
        ..viewport = const ui.Size(100, 100);
      await texture.open();
      expect((texture.opened, core.opens), (true, 1));

      texture.relieve();
      core
        ..holdOpens = true
        ..fails = true
        ..openError = 'llvmpipe is a software adapter';
      await tester.pump(const Duration(milliseconds: 100));
      expect((core.opens, core.pendingOpens.length), (2, 1));

      texture.relieve();
      core.pendingOpens.removeAt(0).complete();
      await tester.pump();
      expect((texture.opened, texture.failure, texture.recoveries), (false, null, 0));

      core
        ..holdOpens = false
        ..fails = false;
      await texture.dispose();
      await tester.pump(const Duration(milliseconds: 500));
      expect((texture.opened, texture.failure, core.opens), (false, null, 2));
      expect(core.closed, [7]);
    });

    test('every view refusal reason is recorded without touching unrelated probes', () async {
      final unopened = VelloTexture(frames: Frames(), core: _Core(), transport: _Transport())
        ..orderAllows = true
        ..viewport = const ui.Size(100, 50);
      unopened.show([_ink(1)], 1);
      expect(unopened.lastRefuseReason, 'not_opened');
      expect(unopened.refuseReasons['not_opened'], 1);
      await unopened.dispose();

      final tiny = await opened(withCore: _Core(budgetBytes: 1024));
      tiny.show([_ink(1)], 1);
      expect(tiny.lastRefuseReason, 'over_budget');
      await tiny.dispose();

      final texture = await opened();
      addTearDown(texture.dispose);
      void expectReason(String reason, void Function() act) {
        texture.lastRefuseReason = null;
        act();
        expect(texture.lastRefuseReason, reason);
        expect(texture.refuseReasons[reason], greaterThan(0));
      }

      expectReason('order_not_allowed', () {
        texture.orderAllows = false;
        texture.show([_ink(1)], 1);
      });
      texture.orderAllows = true;
      expectReason('empty_size', () {
        texture.viewport = ui.Size.zero;
        texture.show([_ink(1)], 1);
      });
      expectReason('size_not_finite', () {
        texture.viewport = const ui.Size(double.infinity, 50);
        texture.show([_ink(1)], 1);
      });
      expectReason('size_not_whole', () {
        texture.viewport = const ui.Size(100.5, 50);
        texture.show([_ink(1)], 1);
      });
      expectReason('size_too_large', () {
        texture.viewport = const ui.Size(9000, 50);
        texture.show([_ink(1)], 1);
      });
      texture.viewport = const ui.Size(100, 50);
      expectReason('no_tiles', () => texture.show(const [], 1));
      expect(core.renders, isEmpty);
      texture.show([_ink(1)], 1);
      expectReason('extreme_zoom', () => texture.show([tile(1, scale: 1e6)], 1));
      expectReason('extreme_offset', () => texture.show([tile(1, x: 1e7)], 1));
      expect(core.renders, hasLength(1));
    });

    test('every tile refusal reason is recorded', () async {
      final texture = await opened();
      addTearDown(texture.dispose);
      StyleRun run({int color = 0xff000000, int start = 0, int count = 1, int points = 0, bool highlighter = false}) =>
          StyleRun(
            color: color,
            isHighlighter: highlighter,
            indexStart: 0,
            indexCount: 0,
            outlineStart: start,
            outlineCount: count,
            outlinePointStart: points,
            bounds: Float32List(4),
          );
      VisibleTile custom(int id, Mesh mesh, List<StyleRun>? styles, {BigInt? gen}) => VisibleTile(
            id: BigInt.from(id),
            transform: _at(0, 0),
            changedMesh: mesh,
            changedStyles: styles,
            bounds: Float32List(4),
            contentGeneration: gen,
          );
      void expectReason(String reason, List<VisibleTile> tiles) {
        texture.lastRefuseReason = null;
        texture.show(tiles, 1);
        expect(texture.lastRefuseReason, reason);
        expect(texture.refuseReasons[reason], greaterThan(0));
      }

      expectReason('no_styles', [custom(1, square(0, 0, 10, 10), const [])]);
      expectReason('translucent_color', [_ink(2, color: 0x80112233)]);
      final emptyMesh = Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List(0),
        outlineCounts: Uint32List(0),
      );
      expectReason('not_drawable', [custom(3, emptyMesh, [run()])]);
      expectReason('not_drawable', [
        custom(4, square(0, 0, 4, 4, copies: 1025), [
          for (var i = 0; i < 1025; i++) run(color: 0xfff5c518, highlighter: true, start: i, points: i * 8),
        ]),
      ]);
      final manyFloats = Float32List(400002);
      final manyMesh = Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: manyFloats,
        outlineCounts: Uint32List.fromList([200001]),
      );
      expectReason('not_drawable', [custom(5, manyMesh, [run()])]);
      final badMesh = Mesh(
        vertices: Float32List(0),
        indices: Uint32List(0),
        outlinePoints: Float32List.fromList([0, 0, double.infinity, 0, 4, 4, 0, 4]),
        outlineCounts: Uint32List.fromList([4]),
      );
      expectReason('bounds_not_finite', [custom(6, badMesh, [run()])]);
      texture.show([custom(7, square(0, 0, 10, 10), [run()], gen: BigInt.one)], 1);
      expectReason('old_content', [
        VisibleTile(
          id: BigInt.from(7),
          transform: _at(0, 0),
          bounds: Float32List(4),
          contentGeneration: BigInt.two,
        ),
      ]);
      expectReason('missing_ink', [tile(99)]);
    });

    test('too many tiles are refused before calling Rust and keep the GPU target open', () async {
      final texture = await opened();
      addTearDown(texture.dispose);
      final tiles = <VisibleTile>[
        _ink(1),
        for (var i = 2; i <= VelloTexture.maxTiles + 1; i++)
          VisibleTile(
            id: BigInt.from(i),
            transform: _at(0, 0),
            bounds: Float32List(4),
            clonedFrom: BigInt.one,
          ),
      ];
      texture.show(tiles, 1);
      await pumpEventQueue();
      expect(texture.lastRefuseReason, 'too_many_tiles');
      expect(core.renders, isEmpty);
      expect(texture.opened, isTrue);
      expect(texture.failure, isNull);

      texture.show([tile(1)], 1);
      await pumpEventQueue();
      expect(core.renders, hasLength(1));
    });
  }
}
