import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/reference_read.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/ai/visual_proposal.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/embeds/embed_clipboard.dart';
import 'package:canvelis/screens/assistant_chat.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/canvas_layout.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, EmbedListItem;
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart' show pumpUntilFound;
import '../../support/text_boxes.dart' show key, loadTextFonts;

const _settings = DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini');
const _channel = MethodChannel('plugins.it_nomads.com/flutter_secure_storage');

String _fixture(String name) => File('test/fixtures/visual/edit/$name').readAsStringSync();

class _PanelArea extends Fake implements CanvasChromeLayout {
  _PanelArea(this.width);
  final double width;

  @override
  Rect get floatingArea => Rect.fromLTWH(8, 0, width - 16, 780);

  @override
  bool get wide => width >= 720;
}

class _Photos extends Fake implements EmbedClipboard {
  _Photos(this.image);
  final ImageInput image;

  @override
  Future<List<ImageInput>?> readPaste({required bool internal, void Function(String)? onText, bool images = true}) async =>
      [image];
}

class _Engine extends Fake implements RustEngine {
  _Engine(this.source);

  String source;
  int stamp = 4;

  @override
  List<EmbedListItem> listEmbeds() => [
    const EmbedListItem(
      id: 9,
      name: 'Heart rate',
      floating: true,
      assetId: 0,
      kind: EmbedKind.visual,
      damaged: false,
      layerIndex: 0,
      layerCount: 1,
    ),
  ];

  @override
  (String, int, int) visual(int id) => (source, stamp, 1);
}

class _Provider extends HttpOverrides {
  _Provider(this._origin);

  final Uri _origin;
  HttpClient? _direct;

  @override
  HttpClient createHttpClient(SecurityContext? context) {
    if (_direct == null) {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      _direct = HttpClient();
      HttpOverrides.global = previous;
    }
    return _Client(_direct!, _origin);
  }
}

class _Client implements HttpClient {
  _Client(this._direct, this._origin);

  final HttpClient _direct;
  final Uri _origin;

  @override
  Future<HttpClientRequest> openUrl(String method, Uri url) =>
      _direct.openUrl(method, url.replace(scheme: _origin.scheme, host: _origin.host, port: _origin.port));

  @override
  void close({bool force = false}) => _direct.close(force: force);

  @override
  String? get userAgent => null;

  @override
  set userAgent(String? value) {}

  @override
  dynamic noSuchMethod(Invocation invocation) => throw UnsupportedError('${invocation.memberName}');
}

String _envelope({String? arguments, String id = 'one', int output = 5, String name = 'read_reference'}) {
  final tool = arguments != null;
  return jsonEncode({
    'choices': [
      {
        'index': 0,
        'finish_reason': tool ? 'tool_calls' : 'stop',
        'message': {
          'role': 'assistant',
          'content': tool ? null : 'Scoped answer',
          if (tool)
            'tool_calls': [
              {
                'type': 'function',
                'id': id,
                'function': {'name': name, 'arguments': arguments},
              },
            ],
        },
      },
    ],
    'usage': {
      'prompt_tokens': 10,
      'prompt_tokens_details': {'cached_tokens': 2},
      'completion_tokens': output,
      'total_tokens': 10 + output,
    },
  });
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTextFonts);

  late HttpServer server;
  late FutureOr<String> Function(int) reply;
  late List<Map> bodies;
  late _Engine engine;
  late NamedReference chip;
  late VisualTransaction tx;
  late VisualEditRequest target;
  late String source;
  late String expected;
  var ready = true;
  var fresh = true;
  var released = false;
  final validated = <String>[];
  final saves = <String>[];

  setUp(() async {
    bodies = [];
    released = false;
    ready = true;
    validated.clear();
    saves.clear();
    reply = (_) => _envelope();
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((http) async {
      bodies.add(jsonDecode(await utf8.decoder.bind(http).join()) as Map);
      final response = await reply(bodies.length);
      try {
        http.response.write(response);
        await http.response.close();
      } on SocketException {
        return;
      }
    });
    final previous = HttpOverrides.current;
    HttpOverrides.global = _Provider(Uri.parse('http://127.0.0.1:${server.port}'));
    addTearDown(() => HttpOverrides.global = previous);
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(
      _channel,
      (call) async => call.method == 'read' ? 'fake-provider-key' : null,
    );
    addTearDown(
      () => TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger.setMockMethodCallHandler(_channel, null),
    );
  });
  tearDown(() => server.close(force: true));

  void start(String name) {
    fresh = true;
    source = _fixture(name);
    expected = source;
    engine = _Engine(source);
    chip = NamedReference.capture(engine, 9, 'Heart rate', current: () => fresh);
    final refs = ReferenceRequest([chip], active: () => fresh);
    tx = VisualTransaction(
      id: refs.manifest.single['id']!,
      name: 'Heart rate',
      source: source,
      read: refs.invoke,
      current: () => fresh && refs.valid,
    );
    target = VisualEditRequest(
      id: 9,
      name: 'Heart rate',
      transaction: tx,
      ready: () => ready,
      validate: (code) async {
        validated.add(code);
        return code == expected;
      },
      apply: (proposal) async {
        saves.add(tx.confirm(proposal));
        return true;
      },
      release: () => released = true,
    );
  }

  AssistantChat chat() {
    final conversation = AssistantChat();
    addTearDown(conversation.dispose);
    return conversation;
  }

  Future<void> settle(AssistantChat conversation) async {
    for (var i = 0; i < 500 && conversation.busy && conversation.error == null; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
  }

  String token() {
    final parts = (bodies.first['messages'] as List).last['content'];
    final content = jsonDecode(parts is List ? parts.first['text'] : parts) as Map;
    return ((content['references'] as List).single as Map)['id'] as String;
  }

  String read(String span) => _envelope(
    id: 'read${bodies.length}',
    arguments: jsonEncode({'id': token(), 'start': source.indexOf(span), 'length': span.length}),
  );

  String search(String query) =>
      _envelope(name: 'search_reference', arguments: jsonEncode({'id': token(), 'query': query}));

  String propose(List<(String, String)> spans) => _envelope(
    id: 'propose',
    name: 'propose_visual',
    arguments: jsonEncode({
      'id': token(),
      'changes': [
        for (final (before, after) in spans) {'before': before, 'after': after},
      ],
    }),
  );

  Future<void> edit(AssistantChat conversation) =>
      conversation.send(_settings, 'Raise the maximum to 180', null, () {}, edit: target);

  const path = 'test/fixtures/embeds/intake/corners.png';
  final png = File(path).readAsBytesSync();

  Future<AssistantPanelState> openPanel(
    WidgetTester tester,
    double width,
    List<String> notices, {
    bool available = true,
  }) async {
    tester.view.physicalSize = Size(width, 800);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final panel = GlobalKey<AssistantPanelState>();
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Scaffold(
        body: Stack(children: [
          AssistantPanel(
            key: panel,
            revision: BigInt.one,
            pin: null,
            changePin: (_, _, _, _) => false,
            addAnswer: (_, _, _) async {},
            skills: null,
            settings: _settings,
            openSettings: () {},
            clipboard: _Photos(ImageBytes(png)),
            acceptsDrops: false,
            pick: (_) => false,
            cancelPick: () {},
            notice: notices.add,
            layout: _PanelArea(width),
            hidden: false,
            focusCanvas: () {},
            editTarget: available ? (_, _) => target : null,
          ),
        ]),
      ),
    ));
    final state = panel.currentState!..toggle();
    await tester.pump();
    return state;
  }

  testWidgets('unavailable Visual editing explains platform support without starting a turn', (tester) async {
    start('volume.html');
    final notices = <String>[];
    final panel = await openPanel(tester, 375, notices, available: false);
    expect(panel.changeVisual(9, 'Heart rate', chip), isFalse);
    expect(notices.single, contains('Linux'));
    expect(chip.current, isFalse);
    expect(bodies, isEmpty);
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('one Visual keeps three removable photos through review and Apply at $width', (tester) async {
      start('volume.html');
      final span = ('value="35"', 'value="50"');
      expected = source.replaceFirst(span.$1, span.$2);
      reply = (i) => i == 1 ? read(span.$1) : propose([span]);
      final notices = <String>[];
      final state = await openPanel(tester, width, notices);
      final draft = find.byKey(const ValueKey('assistant-draft'));
      await tester.enterText(draft, 'Raise the volume');
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      await pumpUntilFound(tester, find.text('Image 1'));
      expect(state.changeVisual(9, 'Heart rate', chip), isTrue);
      await tester.pump();
      await tester.tap(draft);
      await tester.pump();
      await key(tester, LogicalKeyboardKey.keyV, control: true);
      await pumpUntilFound(tester, find.text('Image 2'));
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/file_selector'),
        (_) async => [path],
      );
      await tester.ensureVisible(find.byTooltip('Attach images'));
      await tester.pump();
      await tester.tap(find.byTooltip('Attach images'));
      await pumpUntilFound(tester, find.text('Image 3'));
      final removed = File('test/fixtures/embeds/intake/corners.jpg').readAsBytesSync();
      unawaited(state.dropImages(Offset.zero, () async => [ImageBytes(removed)]));
      await pumpUntilFound(tester, find.text('Image 4'));
      expect(find.text('Editing Heart rate'), findsOneWidget);
      expect(bodies, isEmpty);
      await tester.tap(find.byTooltip('Remove Image 4').hitTestable());
      await tester.pump();
      expect(find.byType(InputChip), findsNWidgets(4));
      await tester.tap(find.byTooltip('Send'));
      await pumpUntilFound(tester, find.text('Apply'));
      expect(notices, isEmpty);
      expect(bodies, hasLength(2));
      for (final body in bodies) {
        final parts = body['messages'].firstWhere((m) => m['role'] == 'user')['content'] as List;
        final urls = parts.where((p) => p['type'] == 'image_url').map((p) => p['image_url']['url']);
        expect(urls, hasLength(3));
        expect(urls.toSet(), hasLength(1));
        expect(parts.where((p) => p['type'] == 'text').skip(1).map((p) => p['text']), ['Image 1', 'Image 2', 'Image 3']);
        expect(jsonDecode(parts.first['text'])['references'], hasLength(1));
        expect(jsonEncode(body), isNot(contains('Image 4')));
        expect(jsonEncode(body), isNot(contains('<!doctype')));
        expect(jsonEncode(body['tools']), contains('propose_visual'));
      }
      expect(find.byKey(const ValueKey('assistant-resize')).hitTestable(), findsOneWidget);
      expect(saves, isEmpty);
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(saves, [expected]);
      expect(find.byType(InputChip), findsNothing);
    });
  }

  for (final action in ['remove', 'stop']) {
    test('$action revokes a pending picture edit without turning retry into Ask', () async {
      start('volume.html');
      final started = Completer<void>();
      final pending = Completer<String>();
      reply = (_) {
        started.complete();
        return pending.future;
      };
      final conversation = chat();
      await conversation.send(
        _settings, 'Raise the volume', null, () => fail('late answer'),
        edit: target,
        attachments: [(label: 'Image 1', image: png, text: null)],
        validate: (current, handoff) async {
          if (!current()) return false;
          handoff();
          return true;
        },
      );
      await started.future.timeout(const Duration(seconds: 5));
      if (action == 'remove') {
        conversation.cancelMedia();
      } else {
        conversation.stop();
      }
      expect(tx.valid, isFalse);
      expect(released, isTrue);
      expect(conversation.retryVisual, (id: 9, name: 'Heart rate'));
      pending.complete(read('value="35"'));
      await Future<void>.delayed(const Duration(milliseconds: 20));
      expect(bodies, hasLength(1));
      expect(conversation.proposal, isNull);
      expect(validated, isEmpty);
      expect(saves, isEmpty);
    });
  }

  test('one authorized target previews its spans without exposing the rest of the file', () async {
    start('slider.html');
    final spans = [('max="120"', 'max="180"'), ('const limit = 120;', 'const limit = 180;')];
    expected = source.replaceFirst(spans.first.$1, spans.first.$2).replaceFirst(spans.last.$1, spans.last.$2);
    reply = (i) => switch (i) {
      1 => read(spans.first.$1),
      2 => read(spans.last.$1),
      _ => propose(spans),
    };
    final conversation = chat();
    final done = edit(conversation);
    await settle(conversation);
    await done;
    expect(conversation.error, isNull);
    expect(bodies, hasLength(3));
    final content = jsonDecode((bodies.first['messages'] as List).last['content'] as String) as Map;
    expect(content['references'], [
      {'id': tx.manifest.single['id']!, 'name': 'Heart rate', 'type': 'visual'},
    ]);
    expect((bodies.first['tools'] as List).map((tool) => tool['function']['name']), [
      'search_reference',
      'read_reference',
      'find_read_reference',
      'propose_visual',
    ]);
    expect(validated, [expected]);
    expect(conversation.proposal!.code, expected);
    expect(tx.changes, spans);
    for (final hidden in ['Resting rate', 'Recovery', '<!doctype', 'trained helper']) {
      expect(jsonEncode(bodies), isNot(contains(hidden)));
    }
  });

  test('a plain Ask turn keeps the same Visual read-only and the transaction untouched', () async {
    start('slider.html');
    final conversation = chat();
    final done = conversation.send(_settings, 'What does the animation show?', null, () {}, selected: [chip]);
    await settle(conversation);
    await done;
    expect(conversation.error, isNull);
    expect(bodies, hasLength(1));
    expect(bodies.first['tools'], hasLength(2));
    expect(conversation.proposal, isNull);
    expect(validated, isEmpty);
    expect(saves, isEmpty);
    expect(tx.valid, isTrue);
  });

  test('confirmation writes one version, refuses a second and one Undo restores it', () async {
    start('volume.html');
    final span = ('value="35"', 'value="50"');
    expected = source.replaceFirst(span.$1, span.$2);
    reply = (i) => i == 1 ? read(span.$1) : propose([span]);
    final conversation = chat();
    final done = edit(conversation);
    await settle(conversation);
    await done;
    expect(conversation.error, isNull);
    final proposal = conversation.proposal!;
    ready = false;
    expect(await conversation.applyEdit(), isFalse);
    expect(conversation.proposal, same(proposal));
    expect(tx.valid, isTrue);
    expect(saves, isEmpty);
    ready = true;
    expect(await conversation.applyEdit(), isTrue);
    expect(saves, [expected]);
    expect(conversation.proposal, isNull);
    expect(conversation.editing, isNull);
    expect(released, isTrue);
    expect(tx.valid, isFalse);
    expect(() => tx.confirm(proposal), throwsA(ReferenceFailure.stale));
    expect(await conversation.applyEdit(), isFalse);
    expect(saves, hasLength(1));
  });

  test('canceling the review releases the transaction without writing anything', () async {
    start('volume.html');
    final span = ('value="35"', 'value="50"');
    expected = source.replaceFirst(span.$1, span.$2);
    reply = (i) => i == 1 ? read(span.$1) : propose([span]);
    final conversation = chat();
    final done = edit(conversation);
    await settle(conversation);
    await done;
    expect(conversation.proposal, isNotNull);
    conversation.discardEdit();
    expect(conversation.proposal, isNull);
    expect(conversation.editing, isNull);
    expect(tx.valid, isFalse);
    expect(released, isTrue);
    expect(await conversation.applyEdit(), isFalse);
    expect(saves, isEmpty);
  });

  test('Stop during the turn discards the authorization and ignores a late proposal', () async {
    start('volume.html');
    final span = ('value="35"', 'value="50"');
    final sent = Completer<void>();
    final pending = Completer<String>();
    reply = (i) {
      if (i == 1) return read(span.$1);
      sent.complete();
      return pending.future;
    };
    final conversation = chat();
    final done = edit(conversation);
    await sent.future;
    conversation.stop();
    expect(conversation.busy, isFalse);
    expect(conversation.editing, isNull);
    expect(conversation.proposal, isNull);
    expect(conversation.error, isNull);
    expect(tx.valid, isFalse);
    expect(released, isTrue);
    pending.complete(propose([span]));
    await done;
    expect(bodies, hasLength(2));
    expect(conversation.proposal, isNull);
    expect(validated, isEmpty);
  });

  test('a Visual that changed mid-flight faults the whole turn without a proposal', () async {
    start('volume.html');
    final span = ('value="35"', 'value="50"');
    reply = (i) {
      if (i == 1) return read(span.$1);
      engine.stamp++;
      return propose([span]);
    };
    final conversation = chat();
    final done = edit(conversation);
    await settle(conversation);
    await done;
    expect(conversation.error, contains('reference changed'));
    expect(conversation.retryVisual, (id: 9, name: 'Heart rate'));
    expect(conversation.proposal, isNull);
    expect(conversation.editing, isNull);
    expect(conversation.busy, isFalse);
    expect(tx.valid, isFalse);
    expect(released, isTrue);
    expect(validated, isEmpty);
    expect(saves, isEmpty);
  });

  test('an ambiguous match on twin sliders is refused and the notes stay private', () async {
    start('twin-sliders.html');
    const span = 'max="120"';
    reply = (i) => switch (i) {
      1 => search(span),
      2 => read(span),
      _ => propose([(span, 'max="180"')]),
    };
    final conversation = chat();
    final done = edit(conversation);
    await settle(conversation);
    await done;
    expect(bodies, hasLength(3));
    expect(conversation.error, isNotNull);
    expect(conversation.proposal, isNull);
    expect(tx.valid, isFalse);
    expect(validated, isEmpty);
    expect(jsonEncode(bodies), isNot(contains('Recovery')));
    expect(jsonEncode(bodies), isNot(contains('ceiling')));
  });
}
