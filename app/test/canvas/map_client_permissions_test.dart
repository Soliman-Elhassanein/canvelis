import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/ai/client.dart';
import 'package:canvelis/ai/keys.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/assistant/map_goal.dart';
import 'package:canvelis/assistant/map_target.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/canvas_session.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/screens/assistant_chat.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';
import '../support/map_loopback.dart';
import '../support/openrouter_reply.dart';

const _document =
    '[["root",0,"ROOT-SECRET"],["add",-1,"Valves"],["add",-1,"SIBLING-SECRET"],["add",-2,"/home/student/CHILD-SECRET.png"]]';
const _elsewhere = '[["root",0,"OTHER-SECRET"],["add",-1,"OTHER-CHILD-SECRET"]]';
const _edit = 'Add a branch';
const _outside = ['ROOT-SECRET', 'SIBLING-SECRET', 'OTHER-SECRET', 'OTHER-CHILD-SECRET'];
const _hidden = [..._outside, 'CHILD-SECRET', '/home/student'];
const _keys = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

typedef _Answer = Future<void> Function(HttpResponse response, Map body);

class _Origins extends MapLoopback {
  _Origins(super.port, this.seen);

  final Set<String> seen;

  @override
  HttpClient createHttpClient(SecurityContext? context) => _Recording(super.createHttpClient(context), seen);
}

class _Recording implements HttpClient {
  _Recording(this._inner, this._seen);

  final HttpClient _inner;
  final Set<String> _seen;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) {
    _seen.add(url.origin);
    return _inner.openUrl(method, url);
  }

  @override
  set userAgent(String? value) {}

  @override
  void close({bool force = false}) => _inner.close(force: force);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final engine = RustEngine();
  late int map;
  late MapRegistry maps;
  late FakeCanvas canvas;
  late FakeRuntime runtime;
  late ExtensionHost host;
  late List<String> sent;
  late List<Map> posts;
  late Set<String> origins;
  late _Answer answer;

  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;
  List<String> headings() => [for (final topic in engine.mindMap(map, shown())!.topics) topic.heading];
  BigInt steps() => core.debugSessionStats().undoLen;
  Future<Uint8List> bytes() => core.saveDocument(canvasId: List.filled(16, 7));

  Future<void> untouched(FutureOr<void> Function() act) async {
    final document = await bytes();
    final history = (steps(), core.canUndo(), core.canRedo());
    await act();
    expect(await bytes(), document);
    expect((steps(), core.canUndo(), core.canRedo()), history);
  }

  int? rename(core.MindMapTurn turn, String heading) => engine.editMindMap(turn, [
    core.MapEditIn(kind: core.MapEditKind.heading, topic: 2, text: heading),
  ], const []);
  core.MindMapTurn manual() => engine.beginMindMapEdit(map, shown())!;

  MapTarget target() => MapTarget(maps, () => true, branch: canvas.branch, label: 'Branch');
  Stream<ChatEvent> chat(MapTurn turn, String question) => const AiClient().chat(
    ChatRequest(question, service: AiService.openRouter, model: openRouterModel, instructions: 'Be concise.'),
    key: 'dummy-local',
    tool: turn.request,
  );
  Future<MapTurn> propose() async {
    final turn = target().begin(MapGoal.edit, _edit);
    await chat(turn, _edit).single;
    return turn;
  }

  Future<ExtensionPackage> install(
    Script script, {
    Set<ExtensionPermission> permissions = const {ExtensionPermission.readMap, ExtensionPermission.editMap},
  }) async {
    runtime.folders['/study'] = FakePackage(
      permissions: permissions,
      contributions: const ExtensionContributions(commands: [ExtensionCommand(id: 'go', title: 'Go')]),
      commands: {'go': script},
    );
    final package = await host.add('/study');
    host.decidePermissions(package, package.undecided, allow: true);
    await host.enable(package);
    await pumpEventQueue();
    return package;
  }

  Future<void> addScript(Ask ask) async {
    final root = (await ask('map.branch')).value! as Map;
    await ask('map.add_topic', {'parent': root['id'], 'topic': {'heading': 'Script'}});
  }

  _Answer reply(String text) => (response, _) async {
    response.write(text);
    await response.close();
  };
  Future<void> addUnderBranch(HttpResponse response, Map body) => reply(openRouterMap([
    {'action': 'add', 'target': mapAlias(body), 'heading': 'Assistant'},
  ]))(response, body);
  Future<void> drop(HttpResponse response, Map body) async =>
      (await response.detachSocket(writeHeaders: false)).destroy();
  Future<void> until(bool Function() done) async {
    while (!done()) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
  }

  setUp(() async {
    core.newCanvas();
    map = engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _document)!;
    expect(engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _elsewhere), isNotNull);
    maps = MapRegistry(
      engine,
      CanvasController(engine),
      platform: MapPlatform.linux,
      shown: shown,
      room: () => (area: (0, 0, 1440, 900), panels: const []),
      selected: () => canvas.branch,
      changed: (_) {},
    );
    canvas = FakeCanvas(maps)..branch = (map: map, topic: 2);
    runtime = FakeRuntime({});
    host = ExtensionHost(runtime: runtime, store: MemoryExtensionStore());
    addTearDown(host.dispose);
    host.attach(canvas);

    sent = [];
    posts = [];
    origins = {};
    answer = addUnderBranch;
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((request) async {
      final body = await utf8.decoder.bind(request).join();
      sent.add('${request.method} ${request.uri}\n${request.headers}\n$body');
      if (request.method == 'GET') {
        request.response.write(jsonEncode({
          'data': [
            {'id': openRouterModel, 'supported_parameters': ['tools']},
          ],
        }));
        await request.response.close();
        return;
      }
      final decoded = jsonDecode(body) as Map;
      posts.add(decoded);
      await answer(request.response, decoded);
    });
    final previous = HttpOverrides.current;
    HttpOverrides.global = _Origins(server.port, origins);
    addTearDown(() async {
      HttpOverrides.global = previous;
      await server.close(force: true);
    });
  });

  test('script replies, every kind of assistant request and the saved canvas keep outside topics and the key apart', () async {
    final package = await install((ask) async {
      await ask('map.branch');
      await ask('map.selection');
    });
    await untouched(() async {
      await host.run(package, 'go');
      final replies = runtime.instances.single.replies;
      expect([for (final reply in replies) reply.status], ['ready', 'ready']);
      final told = jsonEncode([for (final reply in replies) reply.value]);
      expect(told, contains('Valves'));
      expect(told, contains('CHILD-SECRET'));
      for (final secret in [..._outside, 'dummy-local']) {
        expect(told, isNot(contains(secret)));
      }

      answer = drop;
      const question = 'Explain this map';
      final reading = target().begin(MapGoal.read, question);
      await expectLater(chat(reading, question), emitsError(AiFault.malformed));
      reading.close();

      answer = addUnderBranch;
      (await propose()).close();

      answer = reply(openRouterMap([
        {'action': 'root', 'target': 0, 'heading': 'Copy'},
        {'action': 'add', 'target': -1, 'heading': 'Leaf'},
      ]));
      const copy = 'Create a new mind map from this branch';
      final creating = target().begin(MapGoal.create, copy);
      await chat(creating, copy).single;
      expect(creating.native, isNotNull);
      creating.close();
    });
    expect(posts, hasLength(3));
    expect(jsonEncode(posts.last), contains('source'));
    for (final post in posts) {
      expect(jsonEncode(post), contains('Valves'));
      for (final secret in [..._hidden, 'dummy-local']) {
        expect(jsonEncode(post), isNot(contains(secret)));
      }
    }
    for (final secret in _hidden) {
      expect(sent.join(), isNot(contains(secret)));
    }
    expect(origins, {'https://openrouter.ai'});
    final saved = latin1.decode(await bytes());
    expect(saved, contains('Valves'));
    expect(saved, isNot(contains('dummy-local')));
    expect(canvas.notices, isEmpty);
  });

  test('a script without read permission learns nothing even when it may edit and create', () async {
    final package = await install(
      (ask) async {
        await ask('map.branch');
        await ask('map.selection');
        await ask('map.bounds', {'topic': 'guessed/0'});
        await ask('map.rename_topic', {'topic': 'guessed/0', 'heading': 'Guessed'});
      },
      permissions: const {ExtensionPermission.editMap, ExtensionPermission.createMap},
    );
    await untouched(() => host.run(package, 'go'));
    expect(
      [for (final reply in runtime.instances.single.replies) (reply.status, reply.value)],
      [('refused', null), ('refused', null), ('invalid', null), ('invalid', null)],
    );
  });

  for (final winner in ['manual', 'extension', 'assistant']) {
    test('when the $winner edit lands first, the other two waiting edits and every replay write nothing', () async {
      final package = await install(addScript);
      final decided = Completer<bool>();
      canvas.decide = (_) => decided.future;
      final running = host.run(package, 'go');
      await pumpEventQueue();
      expect(canvas.shown, hasLength(1));
      final assistant = await propose();
      final native = assistant.native!;
      final document = await bytes();
      final before = steps();
      final turn = manual();

      Future<void> script() async {
        decided.complete(true);
        await running;
      }

      switch (winner) {
        case 'manual':
          expect(rename(turn, 'Manual'), isNotNull);
        case 'extension':
          await script();
        case 'assistant':
          expect(assistant.apply(), isTrue);
      }
      await untouched(() async {
        if (winner != 'extension') await script();
        if (winner != 'assistant') {
          expect(assistant.apply(), isFalse);
          expect(maps.session.accept(native).status, MapStatus.stale);
        }
        if (winner != 'manual') expect(rename(turn, 'Manual'), isNull);
      });
      expect(
        [for (final reply in runtime.instances.single.replies) reply.status],
        ['ready', winner == 'extension' ? 'applied' : 'stale'],
      );
      expect(steps(), before + BigInt.one);
      expect(
        headings().where(const {'Manual', 'Script', 'Assistant'}.contains),
        [{'manual': 'Manual', 'extension': 'Script', 'assistant': 'Assistant'}[winner]],
      );

      void replay() {
        expect(assistant.apply(), isFalse);
        expect(maps.session.accept(native).status, winner == 'assistant' ? MapStatus.applied : MapStatus.stale);
        expect(
          maps.session.accept(canvas.shown.single).status,
          winner == 'extension' ? MapStatus.applied : MapStatus.stale,
        );
        expect(rename(turn, 'Manual'), isNull);
      }

      await untouched(replay);
      core.undo();
      expect(await bytes(), document);
      await untouched(replay);
      assistant.close();
      expect(rename(manual(), 'Continued'), isNotNull);
      expect(headings(), contains('Continued'));
      expect(steps(), before + BigInt.one);
    });
  }

  test('dropped, invented, replayed, late and cancelled requests write nothing', () async {
    Future<void> refused(_Answer server, int requests) async {
      answer = server;
      final before = posts.length;
      final turn = target().begin(MapGoal.edit, _edit);
      await untouched(() async {
        await expectLater(chat(turn, _edit), emitsError(AiFault.malformed));
        expect(turn.native, isNull);
        expect(turn.apply(), isFalse);
      });
      expect(posts.length - before, requests);
      turn.close();
    }

    await refused(drop, 1);
    await refused(
      reply(openRouterMap([
        {'action': 'add', 'target': 3, 'heading': 'Invented'},
      ])),
      2,
    );
    for (final correction in posts) {
      for (final secret in _hidden) {
        expect(jsonEncode(correction), isNot(contains(secret)));
      }
    }

    late String accepted;
    answer = (response, body) {
      accepted = openRouterMap([
        {'action': 'add', 'target': mapAlias(body), 'heading': 'Assistant'},
      ]);
      return reply(accepted)(response, body);
    };
    final first = await propose();
    expect(first.apply(), isTrue);
    await refused(reply(accepted), 2);

    final closed = target().begin(MapGoal.edit, _edit);
    answer = (response, body) async {
      closed.close();
      await addUnderBranch(response, body);
    };
    final sentBefore = posts.length;
    await untouched(() async {
      await expectLater(chat(closed, _edit), emitsError(AiFault.referenceChanged));
      expect(closed.native, isNull);
      expect(closed.apply(), isFalse);
    });
    expect(posts.length - sentBefore, 1);

    final cancelled = manual();
    await untouched(() {
      engine.cancelMindMapEdit(cancelled);
      expect(rename(cancelled, 'Cancelled'), isNull);
    });
    final before = steps();
    expect(rename(manual(), 'Continued'), isNotNull);
    expect(steps(), before + BigInt.one);
  });

  for (final end in ['Stop', 'account removal in flight', 'account removal while a preview waits']) {
    test('$end leaves no preview and writes nothing', () async {
      String? account = 'dummy-local';
      final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(_keys, (call) async {
        if (call.method == 'delete') account = null;
        return call.method == 'read' ? account : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(_keys, null));
      final waiting = end == 'account removal while a preview waits';
      final held = Completer<void>();
      final release = Completer<void>();
      final delivered = Completer<void>();
      if (!waiting) {
        answer = (response, body) async {
          held.complete();
          await release.future;
          try {
            await addUnderBranch(response, body);
          } on IOException {
            return;
          } finally {
            delivered.complete();
          }
        };
      }
      final assistant = AssistantChat();
      addTearDown(assistant.dispose);
      assistant.askMap(target());
      var accepted = 0;
      await untouched(() async {
        unawaited(assistant.send(
          const DeviceSettings(aiService: AiService.openRouter, aiModel: openRouterModel),
          _edit,
          null,
          () => accepted++,
        ));
        if (waiting) {
          await until(() => assistant.preview != null);
          await AiKeys().save(AiService.openRouter, null);
        } else {
          await held.future;
          if (end == 'Stop') {
            assistant.stop();
          } else {
            account = null;
          }
          release.complete();
          await delivered.future;
          await until(() => !assistant.busy);
          await pumpEventQueue();
        }
        expect(assistant.preview, isNull);
        expect(assistant.target, isNull);
        expect(assistant.confirmMap(), isFalse);
      });
      expect(accepted, waiting ? 1 : 0);
      expect(posts, hasLength(1));
    });
  }

  test('unloading a script ends only its own waiting edit', () async {
    final package = await install(addScript);
    canvas.decide = (_) => Completer<bool>().future;
    final running = host.run(package, 'go');
    await pumpEventQueue();
    final preview = canvas.shown.single;
    final assistant = await propose();
    await untouched(() async {
      host.disable(package);
      expect(maps.session.accept(preview).status, MapStatus.refused);
      expect(preview.topics, isEmpty);
      await running;
    });
    expect(runtime.instances.single.closed, isTrue);
    final before = steps();
    expect(assistant.apply(), isTrue);
    expect(rename(manual(), 'Continued'), isNotNull);
    expect(headings(), containsAll(['Assistant', 'Continued']));
    expect(headings(), isNot(contains('Script')));
    expect(steps(), before + BigInt.two);
  });

  for (final removed in ['map', 'topic']) {
    test('removing the granted $removed ends every waiting edit, even after Undo brings it back', () async {
      if (removed == 'topic') canvas.branch = (map: map, topic: 3);
      final gate = Completer<void>();
      final package = await install((ask) async {
        final root = (await ask('map.branch')).value! as Map;
        await gate.future;
        await ask('map.rename_topic', {'topic': root['id'], 'heading': 'Late'});
        await ask('map.branch');
      });
      final running = host.run(package, 'go');
      await pumpEventQueue();
      final waiting = await propose();
      final held = await propose();
      final unsent = target().begin(MapGoal.edit, _edit);
      final turn = manual();
      final document = await bytes();

      if (removed == 'map') {
        expect(core.deleteEmbed(id: map), isTrue);
      } else {
        final remover = maps.open({MapGrant.read, MapGrant.edit}, branch: (map: map, topic: 1));
        final leaf = remover.call(readBranch, ()).value!.children.last;
        expect(leaf.heading, 'SIBLING-SECRET');
        expect(maps.session.accept(remover.call(removeTopic, RemoveTopic(leaf)).value!).status, MapStatus.applied);
        remover.close();
      }

      Future<void> refusals() async {
        await expectLater(chat(unsent, _edit), emitsError(AiFault.referenceChanged));
        expect(waiting.apply(), isFalse);
        expect(maps.session.accept(waiting.native!).status, MapStatus.stale);
        expect(rename(turn, 'Late'), isNull);
      }

      await untouched(() async {
        await refusals();
        expect(() => target().begin(MapGoal.edit, _edit), throwsA(AiFault.referenceChanged));
        gate.complete();
        await running;
      });
      expect(
        [for (final reply in runtime.instances.single.replies) (reply.status, reply.value == null)],
        [('ready', false), ('stale', true), ('stale', true)],
      );
      core.undo();
      expect(await bytes(), document);
      await untouched(() async {
        expect(maps.session.accept(held.native!).status, MapStatus.stale);
        await refusals();
      });
      expect(posts, hasLength(2));

      waiting.close();
      held.close();
      unsent.close();
      final fresh = await propose();
      expect(fresh.apply(), isTrue);
      expect(rename(manual(), 'Continued'), isNotNull);
      expect(headings(), containsAll(['Assistant', 'Continued']));
    });
  }
}
