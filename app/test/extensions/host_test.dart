import 'dart:async';

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/canvas/app/map_requests.dart';
import 'package:canvelis/extensions/chords.dart';
import 'package:canvelis/extensions/contract.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/keyboard_shortcuts.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart' show SingleActivator;
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';

const _tree = {
  'heading': 'Journey',
  'children': [
    {'heading': 'Tickets'},
  ],
};
const _heart = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"],["add",-2,"Mitral"]]';
const _journey = ExtensionCommand(id: 'journey', title: 'Create Journey map', shortcut: 'ctrl+alt+j');
const _layout = ExtensionChoice(
  label: 'Layout',
  preference: 'layout',
  options: {'vertical': 'Vertical', 'horizontal': 'Horizontal'},
  initial: 'vertical',
);

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  final engine = RustEngine();
  late FakePackage study;
  late FakeRuntime runtime;
  late MemoryExtensionStore store;
  late ExtensionHost host;
  late MapRegistry maps;
  late FakeCanvas canvas;

  BigInt shown() => engine.frame(1440, 900, 0).assistantRevision!;
  MapRegistry registry() => MapRegistry(
    engine,
    CanvasController(engine),
    platform: MapPlatform.linux,
    shown: shown,
    room: () => (area: (0, 0, 1440, 900), panels: const []),
    selected: () => canvas.branch,
    layout: () => host.newMapLayout,
    changed: (_) {},
  );
  List<String> headings() => [
    for (final embed in core.listEmbeds())
      for (final topic in core.mindMap(id: embed.id, revision: shown())!.topics) topic.heading,
  ];
  FakeInstance instance() => runtime.instances.last;
  ExtensionPackage package() => host.packages.single;

  Future<ExtensionPackage> add({bool allow = true}) async {
    final package = await host.add('/study');
    host.decidePermissions(package, package.undecided, allow: allow);
    await host.enable(package);
    await pumpEventQueue();
    return package;
  }

  setUp(() {
    core.newCanvas();
    shown();
    study = FakePackage(
      contributions: const ExtensionContributions(
        commands: [_journey],
        panels: [
          ExtensionPanel(id: 'study', title: 'Study Tools', controls: [_layout]),
        ],
      ),
      commands: {'journey': (ask) => ask('map.create', {'root': _tree})},
    );
    runtime = FakeRuntime({'/study': study});
    store = MemoryExtensionStore();
    host = ExtensionHost(runtime: runtime, store: store);
    maps = registry();
    canvas = FakeCanvas(maps);
    host.attach(canvas);
  });

  test('a package stays off until the user enables it and runs only what they approved', () async {
    final added = await host.add('/study');
    expect([added.enabled, added.phase, added.commands], [false, ExtensionPhase.off, isEmpty]);
    expect(added.undecided, {ExtensionPermission.createMap});
    expect(runtime.instances, isEmpty);
    host.decidePermissions(added, added.undecided, allow: true);
    await host.enable(added);
    expect([added.phase, added.commands], [ExtensionPhase.on, [_journey]]);
    await host.run(added, 'journey');
    expect(headings(), ['Journey', 'Tickets']);
    expect(canvas.shown, hasLength(1));
  });

  test('a denied permission refuses the request before any preview', () async {
    final added = await add(allow: false);
    await host.run(added, 'journey');
    expect(instance().replies.single.status, 'refused');
    expect([canvas.shown, headings()], [isEmpty, isEmpty]);
    host.decidePermissions(added, {ExtensionPermission.createMap}, allow: true);
    await host.run(added, 'journey');
    expect(headings(), ['Journey', 'Tickets']);
  });

  test('Cancel writes nothing and ends every later edit of the same call', () async {
    study.commands = {
      'journey': (ask) async {
        await ask('map.create', {'root': _tree});
        await ask('map.create', {'root': _tree});
      },
    };
    final added = await add();
    canvas.decide = (_) async => false;
    await host.run(added, 'journey');
    expect([for (final reply in instance().replies) reply.status], ['cancelled', 'cancelled']);
    expect([canvas.shown, headings()], [hasLength(1), isEmpty]);
  });

  for (final (name, end) in <(String, void Function(ExtensionHost, ExtensionPackage))>[
    ('disabling', (host, package) => host.disable(package)),
    ('removing', (host, package) => host.remove(package)),
    ('taking the permission back', (host, package) =>
        host.decidePermissions(package, {ExtensionPermission.createMap}, allow: false)),
    ('reloading', (host, package) => unawaited(host.refresh(package))),
  ]) {
    test('$name while a preview waits leaves the canvas alone', () async {
      final added = await add();
      final asked = Completer<bool>();
      canvas.decide = (_) => asked.future;
      final running = host.run(added, 'journey');
      await pumpEventQueue();
      final preview = canvas.shown.single;
      end(host, added);
      expect(preview.topics, isEmpty);
      asked.complete(true);
      await running;
      expect(maps.session.accept(preview).status, isNot(MapStatus.applied));
      expect(headings(), isEmpty);
      expect(added.busy, isFalse);
    });
  }

  test('another canvas ends the running call and its preview', () async {
    final added = await add();
    final asked = Completer<bool>();
    canvas.decide = (_) => asked.future;
    final running = host.run(added, 'journey');
    await pumpEventQueue();
    final preview = canvas.shown.single;
    maps.close();
    core.newCanvas();
    maps = registry();
    host.attach(FakeCanvas(maps, id: 'bb'));
    asked.complete(true);
    await running;
    expect(preview.topics, isEmpty);
    expect(headings(), isEmpty);
  });

  test('a retained instance cannot reuse a topic from another canvas after a fresh read', () async {
    int create() => engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _heart)!;
    canvas.branch = (map: create(), topic: 2);
    Object? previous;
    study
      ..permissions = {ExtensionPermission.readMap, ExtensionPermission.editMap}
      ..commands = {'journey': (ask) async {
        final topic = (await ask('map.branch')).value! as Map;
        if (previous != null) {
          await ask('map.rename_topic', {'topic': previous, 'heading': 'Wrong canvas'});
          await ask('map.rename_topic', {'topic': topic['id'], 'heading': 'New name'});
        }
        previous = topic['id'];
      }};
    final added = await add();
    await host.run(added, 'journey');
    final first = previous;
    maps.close();
    core.newCanvas();
    maps = registry();
    canvas = FakeCanvas(maps, id: 'bb')..branch = (map: create(), topic: 3);
    host.attach(canvas);
    await host.run(added, 'journey');
    expect(runtime.instances, hasLength(1));
    expect(previous, isNot(first));
    expect(instance().replies.map((reply) => reply.status), ['ready', 'ready', 'invalid', 'applied']);
    expect(canvas.shown, hasLength(1));
    expect(headings(), contains('New name'));
    expect(headings(), isNot(contains('Wrong canvas')));
  });

  for (final replace in [false, true]) {
    test('a delayed terminal fault after switching canvas retires only its instance, replace=$replace', () async {
      final blocked = Completer<void>();
      study.commands = {'journey': (_) => blocked.future};
      final added = await add();
      final original = instance()..pendingFault = const ExtensionFault(ExtensionProblem.time, 'Time limit.');
      final running = host.run(added, 'journey');
      await pumpEventQueue();
      final other = FakeCanvas(maps, id: 'bb');
      host.attach(other);
      if (replace) await host.start(added);
      await running;
      blocked.complete();
      expect(original.closed, isTrue);
      expect([canvas.notices, other.notices], [isEmpty, isEmpty]);
      if (replace) {
        expect(instance().closed, isFalse);
        expect(added.phase, ExtensionPhase.on);
        expect(added.commands, [_journey]);
      } else {
        expect(added.phase, ExtensionPhase.failed);
        expect(added.commands, isEmpty);
        expect(host.shortcuts(const {}), isEmpty);
      }
    });
  }

  test('startup restores one package at a time and skips ones disabled in the queue', () async {
    await add();
    for (var i = 0; i < 12; i++) {
      final path = '/other$i';
      runtime.folders[path] = FakePackage(id: 'other.tools$i');
      await host.enable(await host.add(path));
    }
    host.dispose();
    runtime = FakeRuntime(runtime.folders);
    study.loading = Completer();
    host = ExtensionHost(runtime: runtime, store: store);
    final opening = host.open();
    await pumpEventQueue();
    expect(host.packages.first.phase, ExtensionPhase.starting);
    expect(runtime.instances, isEmpty);
    host.disable(host.packages.last);
    study.loading!.complete();
    await opening;
    expect(runtime.instances, hasLength(12));
    expect(host.packages.last.phase, ExtensionPhase.off);
    expect(host.packages.where((p) => p.phase == ExtensionPhase.on), hasLength(12));
  });

  test('a late load never comes back after disable, and repeated reload leaves one instance', () async {
    study.loading = Completer();
    final added = await host.add('/study');
    final enabling = host.enable(added);
    await pumpEventQueue();
    host.disable(added);
    study.loading!.complete();
    await enabling;
    expect([added.phase, added.commands, runtime.instances.single.closed], [ExtensionPhase.off, isEmpty, true]);
    study.loading = null;
    await host.enable(added);
    for (var i = 0; i < 5; i++) {
      expect(await host.refresh(added), isTrue);
      await host.start(added);
    }
    expect(runtime.instances.where((instance) => !instance.closed), hasLength(1));
    expect(host.shortcuts(const {}), hasLength(1));
  });

  test('changed files wait for Reload, which asks again only for new permissions', () async {
    await add();
    host.dispose();
    study
      ..digest = 'two'
      ..permissions = {ExtensionPermission.createMap, ExtensionPermission.readMap};
    host = ExtensionHost(runtime: runtime, store: store);
    await host.open();
    expect([package().phase, package().commands], [ExtensionPhase.changed, isEmpty]);
    expect(await host.refresh(package()), isTrue);
    expect(package().undecided, {ExtensionPermission.readMap});
    await host.start(package());
    expect([package().phase, package().granted], [ExtensionPhase.on, {ExtensionPermission.createMap}]);
  });

  test('a matching digest cannot give stale or contradictory stored permissions', () async {
    store.saved = {
      'packages': [
        {
          'id': studyId, 'name': 'Study Tools', 'folder': '/study', 'version': '1.0.0',
          'digest': 'one', 'enabled': true,
          'requested': ['map.read', 'map.create'],
          'granted': ['map.read', 'map.create'],
          'denied': ['map.create'],
        },
      ],
    };
    await host.open();
    expect(package().requested, {ExtensionPermission.createMap});
    expect(package().granted, isEmpty);
    await host.run(package(), 'journey');
    expect(instance().replies.single.status, 'refused');
    expect(canvas.shown, isEmpty);
  });

  test('revocation retires the VM, pending callbacks and both queued events but keeps choices', () async {
    study
      ..permissions = ExtensionPermission.values.toSet()
      ..contributions = const ExtensionContributions(
        commands: [_journey],
        events: {ExtensionEvent.selectionChanged, ExtensionEvent.mapChanged},
      );
    final added = await add();
    host.choose(added, _layout, 'horizontal');
    final old = instance();
    canvas.decide = (_) => Completer<bool>().future;
    final running = host.run(added, 'journey');
    await pumpEventQueue();
    host
      ..tell(ExtensionEvent.selectionChanged)
      ..tell(ExtensionEvent.mapChanged)
      ..decidePermissions(added, {ExtensionPermission.readMap}, allow: false);
    expect(old.closed, isTrue);
    expect(canvas.shown.single.topics, isEmpty);
    await running;
    await pumpEventQueue();
    expect(instance(), isNot(same(old)));
    expect(host.chosen(added, _layout), 'horizontal');
    host.decidePermissions(added, {ExtensionPermission.readMap}, allow: true);
    canvas.decide = (_) async => false;
    await host.run(added, 'journey');
    await pumpEventQueue();
    expect(instance().calls, ['journey']);
    expect(headings(), isEmpty);
  });

  test('a folder that now holds another package does not run', () async {
    final added = await add();
    study.id = 'other.package';
    expect(await host.refresh(added), isFalse);
    expect([added.phase, added.commands], [ExtensionPhase.failed, isEmpty]);
  });

  test('a script error keeps the package, a runaway script ends it, and the next package still runs', () async {
    study.commands = {'journey': (_) async => throw const ExtensionFault(ExtensionProblem.script, 'Bad value.')};
    runtime.folders['/other'] = FakePackage(
      id: 'other.tools',
      name: 'Other',
      contributions: const ExtensionContributions(commands: [ExtensionCommand(id: 'go', title: 'Go')]),
      commands: {'go': (ask) => ask('map.create', {'root': _tree})},
    );
    final added = await add();
    await host.run(added, 'journey');
    expect((added.phase, added.problem, canvas.notices.single), (ExtensionPhase.on, 'Bad value.', 'Study Tools stopped. Bad value.'));
    study.commands = {'journey': (_) async => throw const ExtensionFault(ExtensionProblem.time, 'It ran too long.')};
    await host.run(added, 'journey');
    expect([added.phase, added.commands, instance().closed], [ExtensionPhase.failed, isEmpty, true]);
    expect(host.shortcuts(const {}), isEmpty);
    final other = await host.add('/other');
    host.decidePermissions(other, other.undecided, allow: true);
    await host.enable(other);
    await host.run(other, 'go');
    expect(headings(), ['Journey', 'Tickets']);
  });

  test('contributions that are not valid do not load', () async {
    study.contributions = const ExtensionContributions(
      panels: [
        ExtensionPanel(id: 'study', title: 'Study', controls: [ExtensionButton(label: 'Go', command: 'missing')]),
      ],
    );
    final added = await add();
    expect([added.phase, added.panels, instance().closed], [ExtensionPhase.failed, isEmpty, true]);
  });

  test('a call cannot keep reading a branch after selection moves away', () async {
    final id = engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _heart)!;
    canvas.branch = (map: id, topic: 2);
    study
      ..permissions = {ExtensionPermission.readMap}
      ..commands = {'journey': (ask) async {
        await ask('map.branch');
        canvas.branch = (map: id, topic: 3);
        await ask('map.branch');
        canvas.branch = (map: id, topic: 2);
        await ask('map.selection');
      }};
    final added = await add();
    await host.run(added, 'journey');
    expect(instance().replies.map((reply) => reply.status), ['ready', 'stale', 'stale']);
    expect(instance().replies.last.value, isNull);
  });

  test('duplicate bindings and protected recovery keys cannot replace app controls', () async {
    for (final keys in [['ctrl+alt+j', 'alt+ctrl+j'], ['ctrl+shift+0', 'meta+shift+0']]) {
      study.contributions = ExtensionContributions(commands: [
        ExtensionCommand(id: 'one', title: 'One', shortcut: keys.first),
        ExtensionCommand(id: 'two', title: 'Two', shortcut: keys.last),
      ]);
      final added = await add();
      expect(added.phase, ExtensionPhase.failed);
      expect(host.shortcuts(const {}), isEmpty);
      host.remove(added);
    }
  });

  test('events only read, arrive once while a call runs, and stop after disable', () async {
    study
      ..permissions = ExtensionPermission.values.toSet()
      ..contributions = const ExtensionContributions(commands: [_journey], events: {ExtensionEvent.mapChanged})
      ..events = {
        ExtensionEvent.mapChanged: (ask) async {
          await ask('map.selection');
          await ask('map.create', {'root': _tree});
          await ask('notice.show', {'text': 'hello'});
          await ask('preference.set', {'key': 'layout', 'value': 'horizontal'});
        },
      };
    final map = engine.applyMapProposal(shown(), 0, BigInt.zero, 0, _heart)!;
    canvas.branch = (map: map, topic: 2);
    final added = await add();
    host
      ..tell(ExtensionEvent.selectionChanged)
      ..tell(ExtensionEvent.mapChanged)
      ..tell(ExtensionEvent.mapChanged)
      ..tell(ExtensionEvent.mapChanged);
    await pumpEventQueue();
    expect(instance().calls, ['map.changed', 'map.changed']);
    expect([for (final reply in instance().replies.take(3)) reply.status], ['ready', 'refused', 'refused']);
    expect(instance().replies[3].status, 'refused');
    expect(host.chosen(added, _layout), 'vertical');
    expect([canvas.shown, canvas.notices], [isEmpty, isEmpty]);
    host
      ..disable(added)
      ..tell(ExtensionEvent.mapChanged);
    await pumpEventQueue();
    expect(instance().calls, hasLength(2));
  });

  test('a command takes over from a running event and a second command waits', () async {
    final asked = Completer<bool>();
    study
      ..contributions = const ExtensionContributions(commands: [_journey], events: {ExtensionEvent.canvasOpened})
      ..events = {ExtensionEvent.canvasOpened: (ask) => Completer<void>().future};
    final added = await add();
    expect(instance().calls, ['canvas.opened']);
    canvas.decide = (_) => asked.future;
    final running = host.run(added, 'journey');
    await pumpEventQueue();
    await host.run(added, 'journey');
    expect(canvas.notices, ['Study Tools is still working.']);
    asked.complete(true);
    await running;
    expect(headings(), ['Journey', 'Tickets']);
  });

  test('old shortcuts and document events cannot act after reload or loss of read access', () async {
    study
      ..permissions = {ExtensionPermission.readMap}
      ..contributions = const ExtensionContributions(
        commands: [_journey],
        events: {ExtensionEvent.selectionChanged, ExtensionEvent.mapChanged},
      );
    final added = await add();
    final before = host.shortcuts(const {}).values.single;
    await host.refresh(added);
    await host.start(added);
    before();
    host.decidePermissions(added, {ExtensionPermission.readMap}, allow: false);
    host.tell(ExtensionEvent.selectionChanged);
    host.tell(ExtensionEvent.mapChanged);
    await pumpEventQueue();
    expect(instance().calls, isEmpty);
  });

  test('a command waits for the edit the user is in', () async {
    final added = await add();
    canvas.editing = true;
    await host.run(added, 'journey');
    expect([instance().calls, canvas.notices], [isEmpty, ['Finish the current edit and try again.']]);
  });

  test('a taken shortcut stays with the app until the user gives it away, and returns on disable', () async {
    study.contributions = const ExtensionContributions(
      commands: [ExtensionCommand(id: 'journey', title: 'Create Journey map', shortcut: 'p')],
    );
    final added = await add();
    const key = SingleActivator(LogicalKeyboardKey.keyP);
    bool bound() => host.shortcuts(const {}).keys.any((used) => used.trigger == key.trigger);
    final claim = host.claims(added, const {}).single;
    expect((claim.owners[claim.owner], claim.settled, bound()), ('Pen', false, false));
    host.decide(claim, added.id);
    expect((host.claims(added, const {}).single.settled, bound()), (true, true));
    host.disable(added);
    expect(bound(), isFalse);
    await host.enable(added);
    expect(bound(), isTrue);
    host.remove(added);
    final again = await host.add('/study');
    await host.enable(again);
    expect((host.claims(again, const {}).single.settled, bound()), (false, false));
  });

  test('a key the user later gives to a built-in goes back to it', () async {
    final added = await add();
    expect(host.claims(added, const {}), isEmpty);
    expect(host.shortcuts(const {}), hasLength(1));
    final overrides = {'pen': [parseChord('ctrl+alt+j')!]};
    expect(host.shortcuts(overrides), isEmpty);
    expect(host.claims(added, overrides).single.settled, isFalse);
  });

  test('two packages on one key keep the first until the user chooses', () async {
    runtime.folders['/other'] = FakePackage(
      id: 'other.tools',
      name: 'Other',
      contributions: const ExtensionContributions(
        commands: [ExtensionCommand(id: 'go', title: 'Go', shortcut: 'ctrl+alt+j')],
      ),
      commands: {'go': (ask) => ask('preference.set', {'key': 'ran', 'value': true})},
    );
    await add();
    final previous = host.shortcuts(const {}).values.single;
    final other = await host.add('/other');
    await host.enable(other);
    final claim = host.claims(other, const {}).single;
    expect((claim.owner, claim.settled), (studyId, false));
    host
      ..decide(claim, other.id)
      ..shortcuts(const {}).values.single();
    await pumpEventQueue();
    previous();
    await pumpEventQueue();
    expect(runtime.instances.first.calls, isEmpty);
    expect(instance().calls, ['go']);
    expect([headings(), other.problem], [isEmpty, null]);
  });

  test('the new-map layout changes only new maps and only while the user keeps the package on', () async {
    study.contributions = const ExtensionContributions(
      commands: [_journey],
      defaults: {ExtensionDefault.newMapLayout: 'vertical'},
    );
    List<core.MapLayout> layouts() => [
      for (final id in [for (final embed in core.listEmbeds()) embed.id]..sort())
        core.mindMap(id: id, revision: shown())!.layout,
    ];
    void draw() => maps.session.start(shown());
    draw();
    final added = await add();
    draw();
    expect(layouts(), [core.MapLayout.twoSided, core.MapLayout.twoSided]);
    final claim = host.claims(added, const {}).single;
    expect(claim.owners[claim.owner], 'Canvelis');
    host.decide(claim, added.id);
    draw();
    await host.run(added, 'journey');
    host.disable(added);
    draw();
    expect(layouts(), [
      core.MapLayout.twoSided,
      core.MapLayout.twoSided,
      core.MapLayout.vertical,
      core.MapLayout.vertical,
      core.MapLayout.twoSided,
    ]);
  });

  test('choices, keys and permissions survive a restart, and removal forgets them', () async {
    final added = await add();
    host
      ..choose(added, _layout, 'horizontal')
      ..choose(added, _layout, 'sideways')
      ..setShortcut(added, _journey, parseChord('f9'));
    host.dispose();
    host = ExtensionHost(runtime: runtime, store: store);
    await host.open();
    expect([package().phase, package().granted], [ExtensionPhase.on, {ExtensionPermission.createMap}]);
    expect(host.chosen(package(), _layout), 'horizontal');
    expect(host.shortcuts(const {}).keys.single.trigger, LogicalKeyboardKey.f9);
    host.setShortcut(package(), _journey, null);
    expect(host.shortcuts(const {}), isEmpty);
    host.remove(package());
    await pumpEventQueue();
    expect(store.saved['packages'], isEmpty);
    await host.add('/study');
    expect(host.chosen(package(), _layout), 'vertical');
  });

  test('a choice kept per canvas follows the canvas', () async {
    const own = ExtensionChoice(
      label: 'Layout',
      preference: 'layout',
      options: {'vertical': 'Vertical', 'horizontal': 'Horizontal'},
      initial: 'vertical',
      scope: PreferenceScope.canvas,
    );
    study.contributions = const ExtensionContributions(
      commands: [_journey],
      panels: [
        ExtensionPanel(id: 'study', title: 'Study Tools', controls: [own]),
      ],
    );
    study.commands = {'journey': (ask) => ask('preference.get', {'key': 'layout', 'scope': 'canvas'})};
    final added = await add();
    host.choose(added, own, 'horizontal');
    await host.run(added, 'journey');
    host.attach(FakeCanvas(maps, id: 'bb'));
    await host.run(added, 'journey');
    host.attach(FakeCanvas(maps, id: null));
    expect(host.canChoose(own), isFalse);
    await host.run(added, 'journey');
    expect([for (final reply in instance().replies) (reply.status, reply.value)], [
      ('ready', 'horizontal'),
      ('ready', 'vertical'),
      ('unsupported', null),
    ]);
  });

  test('a save that fails is told and told again once it works', () async {
    store.full = true;
    final added = await add();
    expect(host.unsaved, isTrue);
    store.full = false;
    host.disable(added);
    await pumpEventQueue();
    expect(host.unsaved, isFalse);
  });

  test('a device without a runtime has no extensions', () async {
    host = ExtensionHost(runtime: null, store: store);
    await host.open();
    expect([host.supported, host.packages, host.newMapLayout], [false, isEmpty, NewMapLayout.twoSided]);
    expect(host.add('/study'), throwsA(isA<ExtensionFault>()));
  });

  test('every key the contract allows parses and nothing else does', () {
    for (final text in ['j', '0', 'f1', 'f12', 'ctrl+alt+j', 'shift+meta+f5']) {
      final key = parseChord(text)!;
      expect(extensionKeyAllowed(key.activator!.trigger), isTrue, reason: text);
    }
    for (final text in ['', 'ctrl+', 'escape', 'f0', 'f13', 'ctrl+ctrl+j', 'hyper+j', 'J', 'ctrl+space', 'enter']) {
      expect(parseChord(text), isNull, reason: text);
    }
    expect(builtInOn(parseChord('ctrl+k')!, const {}), AppShortcuts.commandBar);
  });
}
