import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/assistant/map_request.dart';
import 'package:canvelis/assistant/map_target.dart';
import 'package:canvelis/canvas/app/canvas_controller.dart';
import 'package:canvelis/canvas/app/map_registry.dart';
import 'package:canvelis/embeds/native_map_preview.dart';
import 'package:canvelis/ai/reference_read.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/screens/answer_body.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/embeds/add_images.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/canvas_layout.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/fake_map_target.dart';
import '../../support/map_loopback.dart';
import '../../support/openrouter_reply.dart';
import '../../support/pump.dart';

class _Diagram extends Fake implements RustEngine {
  @override
  List<core.EmbedListItem> listEmbeds() => [
    core.EmbedListItem(id: 7, name: 'Diagram', floating: true, assetId: 0, kind: core.EmbedKind.visual, damaged: false,
        layerIndex: 0, layerCount: 1),
  ];

  @override
  (String, int, int) visual(int id) => ('<html>Hidden diagram data</html>', 1, 1);
}

class _Layout extends Fake implements CanvasChromeLayout {
  @override
  double get titleBottom => 0;
  @override
  Size get viewport => const Size(375, 600);
  @override
  Rect get floatingArea => const Rect.fromLTWH(0, 0, 375, 600);
  @override
  bool get wide => true;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() async => RustLib.init());
  final target = FakeMapTarget(
    'Branch · Valves',
    MapRequest('[[7,null,"Valves",false],[9,7,"Leaflets /home/student/private.png",true]]', () => true),
    (_) => null,
    (_) => false,
  );
  final draft = find.byKey(const ValueKey('assistant-draft'));
  late GlobalKey<AssistantPanelState> panel;
  setUp(() => panel = GlobalKey<AssistantPanelState>());

  late AssistantPick picker;
  Future<void> show(WidgetTester tester, {
    bool offscreen = false,
    bool narrow = false,
    NamedReference? reference,
    DeviceSettings settings = const DeviceSettings(aiService: AiService.openAI, aiModel: 'gpt-4.1-mini'),
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Stack(children: [
          AssistantPanel(
            key: panel,
            revision: BigInt.one,
            pin: narrow
                ? (rect: const Rect.fromLTWH(0, 0, 160, 520), width: 160.0)
                : offscreen ? (rect: null, width: 375.0) : null,
            changePin: (_, _, _, _) => false,
            addAnswer: (_, _, _) async {},
            skills: null,
            settings: settings,
            openSettings: () {},
            clipboard: null,
            acceptsDrops: false,
            capture: reference == null ? null : (_, _) => reference,
            pick: (request) {
              picker = request;
              return reference != null;
            },
            cancelPick: () {},
            notice: (_) {},
            layout: _Layout(),
            hidden: false,
            focusCanvas: () {},
          ),
        ]),
      ),
    ));
  }

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('narrow map title has room apart from placement controls at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await show(tester, narrow: true);
      for (final id in [1, 2]) {
        final label = 'Branch · Valves · Heart #$id/7';
        panel.currentState!.askMap(FakeMapTarget(label, target.request, target.preview, target.apply));
        await tester.pumpAndSettle();
        expect(tester.getSize(find.text(label)).width, greaterThan(120));
        expect(find.byTooltip(label), findsOneWidget);
        expect(find.byTooltip('Dock assistant').hitTestable(), findsOneWidget);
      }
    });
  }

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('OpenRouter answers a plain question, then retries a new map from the kept draft at $width', (tester) async {
      await tester.binding.setSurfaceSize(Size(width, 720));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => 'local-key',
      );
      final bodies = <Map>[];
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          if (request.method == 'GET') {
            request.response.write(jsonEncode({'data': [{'id': openRouterModel, 'supported_parameters': ['tools']}]}));
            await request.response.close();
            return;
          }
          bodies.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
          final response = request.response..persistentConnection = false;
          switch (bodies.length) {
            case 1:
              response.write(openRouterStream('Plain answer'));
            case 2:
              response.statusCode = 503;
            default:
              response.write(openRouterMap([
                {'action': 'root', 'target': 0, 'heading': 'Heart'},
              ]));
          }
          await response.close();
        });
        return server;
      }))!;
      final previous = HttpOverrides.current;
      HttpOverrides.global = MapLoopback(server.port);
      addTearDown(() async {
        HttpOverrides.global = previous;
        await server.close(force: true);
      });
      await show(tester, settings: const DeviceSettings(aiService: AiService.openRouter, aiModel: openRouterModel));
      panel.currentState!.toggle();
      await tester.pump();
      await tester.enterText(draft, 'hello');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntil(tester, () => find.text('Plain answer').evaluate().isNotEmpty);

      final applied = <String>[];
      panel.currentState!.askMap(FakeMapTarget('New mind map', MapRequest(null, () => true), (_) => 'Map preview', (changes) {
        applied.add(changes);
        return true;
      }));
      await tester.pumpAndSettle();
      final withAnswer = width == 820;
      if (withAnswer) {
        await tester.tap(find.text('Use last answer'));
        await tester.pumpAndSettle();
      }
      await tester.enterText(draft, 'Map the heart');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntil(tester, () => find.byTooltip('Retry').evaluate().isNotEmpty);
      expect(tester.widget<TextField>(draft).controller!.text, 'Map the heart');
      expect(find.text('New mind map'), findsOneWidget);
      await tester.tap(find.byTooltip('Retry'));
      await pumpUntil(tester, () => find.text('Map preview').evaluate().isNotEmpty);
      expect(applied, isEmpty);
      expect(bodies, hasLength(3));
      expect(bodies.first.containsKey('tools'), isFalse);
      expect(bodies[2], bodies[1]);
      expect(jsonEncode(bodies.last), withAnswer ? contains(r'Last answer\nPlain answer') : isNot(contains('Plain answer')));
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      expect(applied, ['[["root",0,"Heart"]]']);
      expect(tester.widget<TextField>(draft).controller!.text, isEmpty);
      expect(tester.takeException(), isNull);
    });
  }

  for (final phase in ['lookup', 'reply']) {
    testWidgets('editing a text-only removal during $phase revokes even after edit-back', (tester) async {
      final key = Completer<String>();
      final release = Completer<void>();
      var reads = 0;
      var requests = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          if (call.method != 'read') return null;
          if (++reads == 1 && phase == 'lookup') return key.future;
          return 'local-key';
        },
      );
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          final alias = jsonDecode(body['messages'].last['content'] as String)['branch'][1][0];
          requests++;
          await release.future;
          final response = request.response..persistentConnection = false;
          response.write(jsonEncode({
            'choices': [
              {
                'index': 0,
                'finish_reason': 'tool_calls',
                'message': {
                  'role': 'assistant',
                  'content': null,
                  'tool_calls': [
                    {
                      'type': 'function',
                      'id': 'one',
                      'function': {
                        'name': 'propose_map',
                        'arguments': jsonEncode({
                          'changes': [
                            {'action': 'delete', 'target': alias, 'heading': 'Mitral'},
                          ],
                        }),
                      },
                    },
                  ],
                },
              },
            ],
            'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
          }));
          await response.close();
        });
        return server;
      }))!;
      final previous = HttpOverrides.current;
      HttpOverrides.global = MapLoopback(server.port);
      addTearDown(() async {
        HttpOverrides.global = previous;
        await server.close(force: true);
      });
      await show(tester, narrow: true);
      const label = 'Branch · Valves · Heart #2/7';
      var applied = 0;
      panel.currentState!.askMap(FakeMapTarget(
        label,
        MapRequest('[[7,null,"Valves",false],[8,7,"Mitral",false]]', () => true),
        (_) => 'Remove Mitral',
        (_) => ++applied == 1,
      ));
      await tester.pumpAndSettle();
      const command = 'Delete topic "Mitral"';
      await tester.enterText(draft, command);
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntil(tester, () => phase == 'lookup' ? reads > 0 : requests > 0);
      await tester.enterText(draft, 'Keep Mitral');
      await tester.pump();
      await tester.enterText(draft, command);
      key.complete('local-key');
      release.complete();
      await settle(tester);
      expect(find.byTooltip('Stop'), findsNothing);
      expect(find.text(command), findsOneWidget);
      expect(find.text('Apply'), findsNothing);
      expect(requests, phase == 'lookup' ? 0 : 1);
      final controller = tester.widget<TextField>(draft).controller!;
      await tester.tap(find.byTooltip('Send'));
      await pumpUntilFound(tester, find.text('Review map changes'));
      expect(find.descendant(of: find.byType(ListView), matching: find.text(label)), findsOneWidget);
      final apply = tester.widget<FilledButton>(find.widgetWithText(FilledButton, 'Apply')).onPressed!;
      controller.text = 'Keep Mitral';
      apply();
      await tester.pump();
      expect(applied, 0);
      expect(find.text('Apply'), findsNothing);
      expect(find.text('Keep Mitral'), findsOneWidget);
    });
  }

  testWidgets('failed reveal cannot install a map in an open offscreen panel', (tester) async {
    await show(tester);
    panel.currentState!.toggle();
    await tester.pump();
    expect(draft, findsOneWidget);
    await show(tester, offscreen: true);
    expect(draft, findsNothing);
    panel.currentState!.askMap(target);
    await tester.pump();
    await show(tester);
    expect(draft, findsOneWidget);
    expect(find.text(target.label), findsNothing);
    expect(find.byTooltip('Cancel map request'), findsNothing);
  });

  testWidgets('map inspector shows the masked branch headings without internal IDs', (tester) async {
    await show(tester);
    panel.currentState!.askMap(target);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Inspect context'));
    await tester.pumpAndSettle();
    expect(find.text('Valves'), findsOneWidget);
    expect(find.textContaining('Leaflets'), findsOneWidget);
    expect(find.textContaining('private.png'), findsNothing);
    expect(find.textContaining('[7,'), findsNothing);
    expect(find.text('No references selected.'), findsNothing);
  });

  for (final mode in [
    'leave out', 'leave out without chip', 'instead', 'instead without chip',
    'no dates', 'no dates without chip', 'unclear', 'unclear without chip',
    'selected', 'excluded', 'excluded without chip', 'positive', 'untouched', 'removed', 'retargeted', 'account', 'stale',
    'comparison', 'comparison cancel', 'comparison revoked', 'comparison PDF', 'comparison account']) {
    testWidgets('map sends only an explicitly selected completed answer, $mode', (tester) async {
      var account = 'local-key';
      final comparison = mode.startsWith('comparison');
      var fresh = true;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => account,
      );
      const exact = 'First point\n\n- Second point';
      final bodies = <Map>[];
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          bodies.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
          final response = request.response..persistentConnection = false;
          if (bodies.length == 1 && comparison) {
            response.write(jsonEncode({
              'choices': [
                {'index': 0, 'message': {'role': 'assistant', 'content': exact}, 'finish_reason': 'stop'},
              ],
              'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
            }));
          } else if (bodies.length == 1) {
            final chunk = jsonEncode({
              'choices': [
                {
                  'delta': {'content': exact},
                  'finish_reason': 'stop',
                },
              ],
            });
            response.write('data: $chunk\n\ndata: [DONE]\n\n');
          } else {
            response.statusCode = 400;
          }
          await response.close();
        });
        return server;
      }))!;
      final previous = HttpOverrides.current;
      HttpOverrides.global = MapLoopback(server.port);
      addTearDown(() async {
        HttpOverrides.global = previous;
        await server.close(force: true);
      });
      final grant = NamedReference.capture(_Diagram(), 7, 'Diagram', current: () => true);
      await show(tester, reference: comparison ? grant : null);
      panel.currentState!.toggle();
      await tester.pump();
      if (comparison) {
        await tester.tap(find.byTooltip('Pick from canvas'));
        await tester.pump();
        picker.add(7, 'Diagram');
        picker.pdfText!('Page one', 'Hidden source words', () async => fresh);
        await pumpUntil(tester, () => find.byType(InputChip).evaluate().length == 2);
        picker.done();
        await tester.pump();
      }
      await tester.enterText(draft, 'Private original question');
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntil(tester, () => bodies.isNotEmpty && find.byTooltip('Stop').evaluate().isEmpty);
      final choose = find.text('Use last answer');
      expect(choose, findsNothing);
      var current = true;
      panel.currentState!.askMap(FakeMapTarget('New mind map', MapRequest(null, () => current), (_) => null, (_) => false));
      await tester.pumpAndSettle();
      expect(choose.hitTestable(), findsOneWidget);
      if (mode != 'untouched' && !mode.endsWith('without chip')) {
        await tester.tap(choose);
        await tester.pumpAndSettle();
        if (comparison) {
          expect(find.descendant(of: find.byType(AlertDialog), matching: find.text(exact)), findsOneWidget);
          expect(bodies, hasLength(1));
          await tester.tap(find.text(mode == 'comparison cancel' ? 'Cancel' : 'Add answer'));
          await tester.pumpAndSettle();
          if (mode == 'comparison cancel') {
            expect(find.byType(InputChip), findsNothing);
            expect(bodies, hasLength(1));
            return;
          }
        }
        await tester.tap(find.byType(InputChip));
        await tester.pumpAndSettle();
        expect(find.descendant(of: find.byType(AlertDialog), matching: find.text(exact)), findsOneWidget);
        await tester.tap(find.text(mode == 'removed' ? 'Remove' : 'Close'));
        await tester.pumpAndSettle();
      }
      if (mode == 'retargeted') {
        panel.currentState!.askMap(target);
        await tester.pumpAndSettle();
      }
      if (mode == 'comparison revoked') panel.currentState!.revoke(7);
      if (mode == 'comparison PDF') fresh = false;
      if (mode == 'account' || mode == 'comparison account') account = 'new-key';
      if (mode == 'stale') current = false;
      final command = switch (mode) {
        'excluded' || 'excluded without chip' => 'Create a map of Spain without using the last answer.',
        'leave out' || 'leave out without chip' => 'Create a map of Spain. Leave out the last answer.',
        'instead' || 'instead without chip' => 'Create a map of Spain instead of using the last answer.',
        'no dates' || 'no dates without chip' => 'Create a map from the last answer with no dates',
        'unclear' || 'unclear without chip' => 'Create a map of Spain. What about the last answer?',
        'positive' => 'Create a map from the last answer',
        _ => 'Map these concepts',
      };
      await tester.enterText(draft, command);
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      if (mode == 'no dates without chip') {
        await settle(tester);
        expect(bodies, hasLength(1));
        expect(choose.hitTestable(), findsOneWidget);
        return;
      }
      await pumpUntil(tester, () => find.byTooltip('Stop').evaluate().isEmpty && (bodies.length == 2 || find.byTooltip('Retry').evaluate().isNotEmpty));
      if (mode == 'excluded' || mode == 'leave out' || mode == 'instead' || mode.startsWith('unclear') ||
          mode == 'account' || mode == 'stale' || mode.startsWith('comparison ')) {
        expect(bodies, hasLength(1));
        return;
      }
      expect(bodies, hasLength(2));
      final body = bodies.last;
      expect(jsonEncode(body), isNot(contains('Private original question')));
      expect(body['messages'], hasLength(2));
      final content = body['messages'].last['content'];
      if (mode == 'selected' || mode == 'positive' || mode == 'no dates' || comparison) {
        expect(jsonEncode(body), isNot(contains('Hidden source words')));
        expect(jsonEncode(body), isNot(contains('Diagram')));
        expect(jsonEncode(body), isNot(contains('Page one')));
        expect(jsonEncode(body), isNot(contains('read_reference')));
        expect(content, hasLength(2));
        expect(jsonDecode(content.first['text'])['question'], command);
        expect(content.last['text'], 'Last answer\n$exact');
      } else {
        expect(jsonDecode(content)['question'], command);
        expect(jsonEncode(body), isNot(contains('First point')));
      }
    });
  }

  for (final source in ['current', 'revoked', 'changed PDF', 'cancel while checking']) {
    testWidgets('a reviewed Visual and PDF comparison checks sources at Apply, $source', (tester) async {
      var pdfCurrent = true;
      Completer<bool>? checking;
      var pending = false;
      core.loadScene(seed: BigInt.zero, strokes: 0);
      final engine = RustEngine();
      BigInt revision() => engine.frame(1440, 900, 0).assistantRevision!;
      const html = '<!doctype html><html><body>DiagramPulse and other private details</body></html>';
      final visual = engine.addVisual([340, 220, 360, 240]);
      expect(engine.saveVisual(visual, html, first: true), isTrue);
      expect(core.renameEmbed(id: visual, name: 'Diagram'), isTrue);
      const initial = '[["root",0,"Heart"],["add",-1,"Valves"],["add",-1,"Muscle"]]';
      final map = engine.applyMapProposal(revision(), 0, BigInt.zero, 0, initial)!;
      final stamp = engine.sourceRevision(visual)!;
      final grant = NamedReference.capture(engine, visual, 'Diagram', current: () => engine.sourceRevision(visual) == stamp);
      final before = core.debugSessionStats().undoLen;
      final bodies = <Map>[];
      const answer = 'The missing step is Leaflets.';
      const question = 'Compare this diagram to the selected words.';
      const words = 'Private PDF selection';
      const command = 'Add the missing step';
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async => 'local-key',
      );
      final server = (await tester.runAsync(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((request) async {
          final body = jsonDecode(await utf8.decoder.bind(request).join()) as Map;
          bodies.add(body);
          final response = request.response..persistentConnection = false;
          final reading = bodies.length == 1;
          final comparing = bodies.length == 2;
          final message = <String, Object?>{'role': 'assistant', 'content': comparing ? answer : null};
          if (!comparing) {
            final data = jsonDecode(body['messages'].last['content'].first['text'] as String);
            final arguments = reading
                ? {'id': data['references'].single['id'], 'start': html.indexOf('DiagramPulse'), 'length': 12}
                : {'changes': [
                    {'action': 'add', 'target': data['branch'].first[0], 'heading': 'Leaflets'},
                  ]};
            message['tool_calls'] = [
              {
                'id': reading ? 'read' : 'add',
                'type': 'function',
                'function': {'name': reading ? 'read_reference' : 'propose_map', 'arguments': jsonEncode(arguments)},
              },
            ];
          }
          response.write(jsonEncode({
            'choices': [
              {'index': 0, 'finish_reason': comparing ? 'stop' : 'tool_calls', 'message': message},
            ],
            'usage': {'prompt_tokens': 10, 'completion_tokens': 5, 'total_tokens': 15},
          }));
          await response.close();
        });
        return server;
      }))!;
      final previous = HttpOverrides.current;
      HttpOverrides.global = MapLoopback(server.port);
      addTearDown(() async {
        HttpOverrides.global = previous;
        await server.close(force: true);
      });
      await show(tester, reference: grant);
      panel.currentState!.toggle();
      await tester.pump();
      await tester.tap(find.byTooltip('Pick from canvas'));
      await tester.pump();
      picker.add(visual, 'Diagram');
      picker.pdfText!('Page one', words, () async {
        if (checking case final wait?) {
          pending = true;
          return wait.future;
        }
        return pdfCurrent;
      });
      await pumpUntil(tester, () => find.byType(InputChip).evaluate().length == 2);
      picker.done();
      await tester.pump();
      await tester.enterText(draft, question);
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntil(tester, () => bodies.length == 2 && find.byTooltip('Stop').evaluate().isEmpty);
      expect(jsonEncode(bodies.first), contains(words));
      expect(jsonEncode(bodies.first), isNot(contains('DiagramPulse')));
      expect(bodies.last['messages'].last['role'], 'tool');
      expect(bodies.last['messages'].last['content'], contains('DiagramPulse'));
      expect(jsonEncode(bodies.last), isNot(contains('other private details')));
      final maps = MapRegistry(
        engine,
        CanvasController(engine),
        platform: MapPlatform.linux,
        shown: revision,
        changed: (_) {},
      );
      panel.currentState!.askMap(MapTarget(maps, () => true, branch: (map: map, topic: 2), label: 'Branch · Valves'));
      await tester.pumpAndSettle();
      expect(find.byType(InputChip), findsNothing);
      await tester.tap(find.text('Use last answer'));
      await tester.pumpAndSettle();
      expect(find.descendant(of: find.byType(AlertDialog), matching: find.text(answer)), findsOneWidget);
      await tester.tap(find.text('Add answer'));
      await tester.pumpAndSettle();
      expect(find.byType(InputChip), findsOneWidget);
      expect(bodies, hasLength(2));
      await tester.enterText(draft, command);
      await tester.pump();
      await tester.tap(find.byTooltip('Send'));
      await pumpUntilFound(tester, find.text('Review map changes'));
      expect(bodies, hasLength(3));
      final outgoing = bodies.last;
      expect(outgoing['messages'], hasLength(2));
      final parts = outgoing['messages'].last['content'] as List;
      expect(parts, hasLength(2));
      final context = jsonDecode(parts.first['text'] as String);
      expect(context['question'], command);
      expect(context['branch'].single[2], 'Valves');
      expect(parts.last['text'], 'Last answer\n$answer');
      for (final secret in [question, words, 'Diagram', 'read_reference', 'Muscle', 'Page one']) {
        expect(jsonEncode(outgoing), isNot(contains(secret)));
      }
      expect(core.debugSessionStats().undoLen, before);
      expect(engine.mindMap(map, revision())!.topics, hasLength(3));
      final preview = tester.widget<NativeMapPreview>(find.byType(NativeMapPreview)).preview;
      expect(preview.topics.map((topic) => topic.heading), ['Valves', 'Leaflets']);
      if (source == 'revoked') panel.currentState!.revoke(visual);
      if (source == 'changed PDF') pdfCurrent = false;
      if (source == 'cancel while checking') checking = Completer<bool>();
      await tester.ensureVisible(find.text('Apply'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Apply'));
      await tester.pumpAndSettle();
      if (checking case final wait?) {
        expect(pending, isTrue);
        await tester.tap(find.text('Cancel'));
        await tester.pump();
        wait.complete(true);
        await tester.pumpAndSettle();
        expect(preview.topics, isEmpty);
        expect(core.debugSessionStats().undoLen, before);
        expect(engine.mindMap(map, revision())!.topics, hasLength(3));
        expect(bodies, hasLength(3));
        return;
      }
      if (source != 'current') {
        expect(find.text('Review map changes'), findsNothing);
        expect(preview.topics, isEmpty);
        expect(core.debugSessionStats().undoLen, before);
        expect(engine.mindMap(map, revision())!.topics, hasLength(3));
        expect(bodies, hasLength(3));
        await tester.tap(find.text('Use last answer'));
        await tester.pumpAndSettle();
        expect(find.text('Add answer'), findsNothing);
        expect(find.byType(InputChip), findsNothing);
        expect(bodies, hasLength(3));
        return;
      }
      expect(find.text('Branch · Valves #$map/2'), findsOneWidget);
      expect(tester.widgetList<AnswerBody>(find.byType(AnswerBody)).map((body) => body.source),
          contains('Applied changes to Branch · Valves #$map/2.'));
      final topics = engine.mindMap(map, revision())!.topics;
      expect(topics, hasLength(4));
      expect(topics.singleWhere((t) => t.heading == 'Valves').children, [topics.singleWhere((t) => t.heading == 'Leaflets').id]);
      expect(core.debugSessionStats().undoLen, before + BigInt.one);
      core.undo();
      expect(engine.mindMap(map, revision())!.topics.map((t) => t.heading), unorderedEquals(['Heart', 'Valves', 'Muscle']));
      expect(core.debugSessionStats().undoLen, before);
      expect(engine.visual(visual)!.$1, html);
      expect(bodies, hasLength(3));
    });
  }

  testWidgets('removing a photo cancels lookup and retries the same branch with one image', (tester) async {
    final png = File('test/fixtures/embeds/intake/corners.png').readAsBytesSync();
    final first = Completer<String?>();
    var reads = 0;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        if (call.method != 'read') return null;
        if (++reads == 1) return first.future;
        return 'local-key';
      },
    );
    final bodies = <Map>[];
    final server = (await tester.runAsync(() async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      server.listen((request) async {
        bodies.add(jsonDecode(await utf8.decoder.bind(request).join()) as Map);
        request.response.statusCode = 400;
        await request.response.close();
      });
      return server;
    }))!;
    final previous = HttpOverrides.current;
    HttpOverrides.global = MapLoopback(server.port);
    addTearDown(() async {
      HttpOverrides.global = previous;
      if (!first.isCompleted) first.complete(null);
      await server.close(force: true);
    });
    await show(tester);
    panel.currentState!.askMap(target);
    await tester.pumpAndSettle();
    await tester.enterText(draft, 'Add a topic');
    unawaited(panel.currentState!.dropImages(Offset.zero, () async => [ImageBytes(png), ImageBytes(png)]));
    await pumpUntil(tester, () => find.byType(InputChip).evaluate().length == 2);
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Send'));
    await pumpUntil(tester, () => reads == 1);
    await tester.pump();
    expect(find.byTooltip('Stop'), findsOneWidget);
    await tester.tap(find.byTooltip('Remove Image 2'));
    await tester.pump();
    expect(find.byType(InputChip), findsOneWidget);
    expect(find.byTooltip('Stop'), findsNothing);
    first.complete('local-key');
    await tester.pumpAndSettle();
    expect(bodies, isEmpty);
    expect(find.text(target.label), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'Add a topic');
    await tester.tap(find.byType(InputChip));
    await tester.pumpAndSettle();
    await tester.tap(find.text('View full context (3)'));
    await tester.pumpAndSettle();
    expect(find.text('Valves'), findsOneWidget);
    expect(find.textContaining('Leaflets'), findsOneWidget);
    expect(find.textContaining('private.png'), findsNothing);
    await tester.tap(find.text('Close'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Send'));
    await pumpUntil(tester, () => bodies.isNotEmpty);
    final body = bodies.single;
    expect(jsonEncode(body['tool_choice']), contains('propose_map'));
    final parts = body['messages'].last['content'] as List;
    expect(parts.first['text'], contains('Leaflets'));
    expect(parts.first['text'], isNot(contains('private.png')));
    expect(parts[1]['text'], 'Image 1');
    expect(parts.where((part) => part['type'] == 'image_url'), hasLength(1));
    expect(jsonEncode(body), isNot(contains('Image 2')));
  });
}
