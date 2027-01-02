import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/chat.dart';
import 'package:canvelis/ai/service.dart';
import 'package:canvelis/ai/keys.dart';
import 'package:canvelis/ai/writing.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/assistant_writing.dart';
import 'package:canvelis/screens/skills_menu.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/main.dart' show CanvasScreen;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';
import '../../support/text_boxes.dart';

class _LocalHttp extends HttpOverrides {}

void main() {
  setUpAll(() async {
    await RustLib.init();
    await loadTextFonts();
  });

  final draft = find.byKey(const ValueKey('assistant-draft'));
  final send = find.byTooltip('Send');
  final stop = find.byTooltip('Stop');
  late DeviceSettings settings;
  late List<Map> requests;
  late List<String> keys;
  late Completer<void> paused;
  late Completer<void> lookup;
  String? account;
  late bool locked;

  Future<void> tap(WidgetTester tester, Finder target) async {
    await tester.tap(target);
    await frames(tester);
  }

  Future<void> open(WidgetTester tester, double width, {bool delayKey = false, bool validTranslation = false}) async {
    final previous = HttpOverrides.current;
    HttpOverrides.global = _LocalHttp();
    addTearDown(() => HttpOverrides.global = previous);
    requests = [];
    keys = [];
    paused = Completer<void>();
    lookup = Completer<void>();
    locked = false;
    account = 'loopback-key';
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        keys.add(call.arguments['key']);
        if (locked) throw PlatformException(code: 'locked');
        if (delayKey) await lookup.future;
        if (call.method == 'delete') account = null;
        if (call.method == 'write') {
          account = call.arguments['value'];
          return null;
        }
        return account;
      },
    );
    final server = (await tester.runAsync(() async {
      final local = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      local.listen((req) async {
        if (req.method == 'GET') {
          if (req.headers.value('authorization') != null) req.response.statusCode = 401;
          req.response.write('{"data":[]}');
          await req.response.close();
          return;
        }
        final body = jsonDecode(await utf8.decoder.bind(req).join()) as Map;
        requests.add(body);
        final input = body['messages'].last['content'];
        final response = req.response..persistentConnection = false;
        try {
          if (req.headers.value('authorization') != (account == null ? null : 'Bearer $account') ||
              input.contains('fail') && requests.length == 1) {
            response.statusCode = 503;
          } else {
            response.bufferOutput = false;
            void chunk(String value, String? end) => response.write(
              'data: ${jsonEncode({
                'choices': [
                  {
                    'delta': {'content': value},
                    'finish_reason': end,
                  },
                ],
              })}\n\n',
            );
            final translating = validTranslation && input.startsWith('Translate this text');
            final writing = translating || input.startsWith('Shorten this text');
            chunk(writing ? '{' : 'Answer ', null);
            await response.flush();
            if (input == 'wait' || input.contains('hold')) await paused.future;
            final answer = input == 'echo'
                ? (body['messages'].first['content'] as String).replaceFirst('${ChatRequest.identity}\n', '')
                : input;
            final proposal = jsonEncode({'action': translating ? 'translate' : 'shorten', 'text': 'Answer $input'});
            chunk(writing ? proposal.substring(1) : answer, 'stop');
            response.write('data: [DONE]\n\n');
          }
          await response.close();
        } on SocketException {
          return;
        }
      });
      return local;
    }))!;
    addTearDown(() => server.close(force: true));
    settings = DeviceSettings(
      aiService: AiService.other,
      aiModel: 'local-test',
      aiAddress: 'http://127.0.0.1:${server.port}/v1',
    );
    await openCanvas(tester, size: Size(width, 800), settings: settings);
    await tap(tester, find.byTooltip('Assistant'));
  }

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('two plain turns at $width with a skill selected through the menu', (tester) async {
      await open(tester, width);
      final skills = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
      await skills.save('Explain', 'One line');
      await tap(tester, find.byTooltip('Skills'));
      await tap(tester, find.text('Explain'));
      await tester.enterText(draft, 'first');
      await tester.pump();
      await tap(tester, send);
      await pumpUntilFound(tester, find.text('Answer first'));
      await pumpUntilGone(tester, stop);
      expect(tester.widget<TextField>(draft).controller!.text, isEmpty);
      expect(tester.widget<TextField>(draft).focusNode!.hasFocus, isTrue);
      expect(keys, isNotEmpty);
      expect(keys, everyElement(startsWith('ai.other.')));
      expect(requests.single['messages'], [
        {'role': 'system', 'content': ChatRequest.answerPrompt('One line')},
        {'role': 'user', 'content': 'first'},
      ]);
      expect(requests.single['model'], 'local-test');
      expect(find.textContaining('local-test'), findsOneWidget);
      expect(find.byTooltip('Context usage unknown'), findsOneWidget);
      await tap(tester, find.byTooltip('Minimize assistant'));
      await tap(tester, find.byTooltip('Assistant'));
      await tester.enterText(draft, 'second');
      await tester.pump();
      await tap(tester, send);
      await pumpUntilFound(tester, find.text('Answer second'));
      expect(requests.last['messages'], [
        {'role': 'system', 'content': ChatRequest.answerPrompt('One line')},
        {'role': 'user', 'content': 'first'},
        {'role': 'assistant', 'content': 'Answer first'},
        {'role': 'user', 'content': 'second'},
      ]);
      await keep(tester, 'chat-$width');
    });
  }

  Future<void> ask(WidgetTester tester, String input, String answer) async {
    await tester.enterText(draft, input);
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.text('Answer $answer'));
    if (answer.isNotEmpty) await pumpUntilGone(tester, stop);
  }

  for (final action in ['clear', 'edit', 'delete', 'switch']) {
    testWidgets('skill $action drops echoed instructions and rejects late answers', (tester) async {
      await open(tester, 375);
      final skills = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
      await skills.save('Explain', 'old wording');
      await skills.save('Other', 'different');
      await tap(tester, find.byTooltip('Skills'));
      await tap(tester, find.text('Explain'));
      await ask(tester, 'echo', 'old wording');
      expect(requests.single['messages'].first['content'], ChatRequest.answerPrompt('old wording'));
      await ask(tester, 'wait', '');
      if (action == 'edit') {
        await skills.save('Explain', 'revised', replacing: 'Explain');
      } else if (action == 'delete') {
        await skills.delete('Explain');
      } else {
        await tap(tester, find.byTooltip('Skills'));
        await tap(tester, find.text(action == 'clear' ? 'Clear skill' : 'Other'));
      }
      paused.complete();
      await settle(tester);
      expect(stop, findsNothing);
      expect(tester.widget<TextField>(draft).controller!.text, 'wait');
      expect(find.text('Answer old wording'), findsOneWidget);
      await ask(tester, 'next', 'next');
      expect(jsonEncode(requests.last), isNot(contains('old wording')));
      expect(requests.last['messages'], [
        {'role': 'system', 'content': ChatRequest.answerPrompt(skills.instructions)},
        {'role': 'user', 'content': 'next'},
      ]);
    });
  }

  testWidgets('an external account change between turns requires a fresh Send', (tester) async {
    await open(tester, 820);
    await ask(tester, 'first', 'first');
    account = 'second-key';
    await tester.enterText(draft, 'review');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.textContaining('The account changed'));
    expect(requests, hasLength(1));
    expect(tester.widget<TextField>(draft).controller!.text, 'review');
    await tap(tester, find.byTooltip('Retry'));
    await pumpUntilFound(tester, find.text('Answer review'));
    expect(requests.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'review'},
    ]);
  });

  testWidgets('a skill change between turns still catches an external account swap', (tester) async {
    await open(tester, 820);
    final skills = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    await skills.save('Explain', 'old wording');
    await skills.save('Other', 'different');
    await tap(tester, find.byTooltip('Skills'));
    await tap(tester, find.text('Explain'));
    await ask(tester, 'first', 'first');
    await tap(tester, find.byTooltip('Skills'));
    await tap(tester, find.text('Other'));
    account = 'second-key';
    await tester.enterText(draft, 'review');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.textContaining('The account changed'));
    expect(requests, hasLength(1));
    expect(tester.widget<TextField>(draft).controller!.text, 'review');
  });

  testWidgets('key writes revoke the picker before the first request without reading a key', (tester) async {
    await open(tester, 820);
    await tester.enterText(draft, 'Keep draft');
    await tap(tester, find.byTooltip('Pick from canvas'));
    final request = tester.widget<AssistantPickSurface>(find.byType(AssistantPickSurface)).request;
    request.add(91, 'Previous account');
    await frames(tester);
    expect(find.text('Previous account'), findsOneWidget);
    expect(keys, isEmpty);
    await AiKeys().save(AiService.other, 'second-key', address: settings.aiAddress);
    await frames(tester);
    request.add(92, 'Late');
    await frames(tester);
    expect(find.byType(AssistantPickSurface), findsNothing);
    expect(find.byType(InputChip), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'Keep draft');
    expect(requests, isEmpty);
  });

  testWidgets('failed key lookup never sends a question anonymously', (tester) async {
    await open(tester, 820);
    await ask(tester, 'first', 'first');
    locked = true;
    await tester.enterText(draft, 'private');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.text('Unlock your key store and try again.'));
    expect(requests, hasLength(1));
    expect(tester.widget<TextField>(draft).controller!.text, 'private');
  });

  testWidgets('clearing the optional key through settings starts anonymous chat without replay', (tester) async {
    await open(tester, 820);
    await ask(tester, 'first', 'first');
    await tap(tester, find.textContaining('local-test'));
    await pumpUntilFound(tester, find.text('Change'));
    for (final label in ['Change', 'Check and save']) {
      await tester.ensureVisible(find.text(label));
      await tap(tester, find.text(label));
    }
    await pumpUntilGone(tester, find.byType(LinearProgressIndicator));
    expect(account, isNull);
    await tap(tester, find.byTooltip('Close').last);
    await pumpUntilGone(tester, find.text('Check and save'));
    await ask(tester, 'next', 'next');
    expect(requests.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'next'},
    ]);
  });

  for (final throughApp in [true, false]) {
    testWidgets('same destination account change through app $throughApp isolates history', (tester) async {
      await open(tester, 820);
      await ask(tester, 'first', 'first');
      await ask(tester, 'wait', '');
      if (throughApp) {
        await AiKeys().save(AiService.other, 'second-key', address: settings.aiAddress);
        await frames(tester);
        expect(stop, findsNothing);
      } else {
        account = 'second-key';
      }
      paused.complete();
      await settle(tester);
      expect(find.text('Answer wait'), findsNothing);
      expect(find.text('Answer first'), findsOneWidget);
      expect(tester.widget<TextField>(draft).controller!.text, 'wait');
      await ask(tester, 'next', 'next');
      expect(requests.last['messages'], [
        {'role': 'system', 'content': ChatRequest.answerInstructions},
        {'role': 'user', 'content': 'next'},
      ]);
    });
  }

  testWidgets('a stopped partial answer cannot replace a retry or the newer draft', (tester) async {
    await open(tester, 820);
    await tester.enterText(draft, 'wait');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.text('Answer '));
    await tap(tester, find.byTooltip('Minimize assistant'));
    await tap(tester, find.byTooltip('Assistant'));
    expect(find.text('Answer '), findsOneWidget);
    await tap(tester, stop);
    expect(find.text('Answer '), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'wait');
    await tester.enterText(draft, 'next');
    await tester.pump();
    await tap(tester, send);
    await tester.enterText(draft, 'edited');
    await tester.pump();
    paused.complete();
    await pumpUntilFound(tester, find.text('Answer next'));
    expect(requests.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'next'},
    ]);
    expect(find.text('Answer wait'), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'edited');
  });

  testWidgets('a failed turn retains text and retries only on request', (tester) async {
    await open(tester, 375);
    await tester.enterText(draft, 'fail');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.byTooltip('Retry'));
    expect(requests, hasLength(1));
    expect(tester.widget<TextField>(draft).controller!.text, 'fail');
    await tap(tester, find.byTooltip('Retry'));
    await pumpUntilFound(tester, find.text('Answer fail'));
    expect(requests, hasLength(2));
  });

  testWidgets('Stop before key lookup completes sends nothing', (tester) async {
    await open(tester, 820, delayKey: true);
    await tester.enterText(draft, 'wait');
    await tester.pump();
    await tap(tester, send);
    await tap(tester, stop);
    lookup.complete();
    await settle(tester);
    expect(requests, isEmpty);
    expect(tester.widget<TextField>(draft).controller!.text, 'wait');
  });

  testWidgets('switching models even briefly resets history and invalidates a pending answer', (tester) async {
    await open(tester, 820);
    Future<void> configure(String model, {String id = 'one'}) async {
      await tester.pumpWidget(
        MaterialApp(
          home: CanvasScreen(
            settings: settings.copyWith(aiModel: model),
            canvasIdHex: id,
            inkLayer: false,
          ),
        ),
      );
      await frames(tester);
    }

    await configure('a');
    await tap(tester, find.byTooltip('Assistant'));
    await tester.enterText(draft, 'first');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.text('Answer first'));
    await configure('b');
    expect(find.text('Answer first'), findsNothing);
    expect(find.textContaining('Other · b'), findsOneWidget);
    await configure('a');
    await tester.enterText(draft, 'wait');
    await tester.pump();
    await tap(tester, send);
    await pumpUntilFound(tester, find.text('Answer '));
    expect(requests.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'wait'},
    ]);
    await configure('b');
    paused.complete();
    await settle(tester);
    expect(stop, findsNothing);
    expect(find.text('Answer wait'), findsNothing);
    expect(find.text('Answer first'), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'wait');
    await configure('b', id: 'two');
    await tap(tester, find.byTooltip('Assistant'));
    expect(find.text('Answer first'), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, isEmpty);
  });

  testWidgets('unsupported references block even key lookup', (tester) async {
    await open(tester, 375);
    await tester.enterText(draft, 'compare');
    await tester.pump();
    await tap(tester, find.byTooltip('Pick from canvas'));
    final request = tester.widget<AssistantPickSurface>(find.byType(AssistantPickSurface)).request;
    request.add(91, 'Private notes');
    await frames(tester);
    await tap(tester, send);
    expect(find.textContaining('Remove references'), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'compare');
    expect(find.byType(InputChip), findsOneWidget);
    expect(keys, isEmpty);
    expect(requests, isEmpty);
  });

  AssistantPanelState panelOf(WidgetTester tester) =>
      (tester.widget<AssistantPanel>(find.byType(AssistantPanel)).key! as GlobalKey<AssistantPanelState>).currentState!;

  WritingTarget heart(bool Function() fresh) => WritingTarget(
        name: 'Text box · selection',
        source: 'the heart has four chambers',
        start: 4,
        end: 9,
        current: fresh,
      );

  Future<void> reveal(WidgetTester tester, Finder target) async {
    await tester.scrollUntilVisible(
      target,
      160,
      scrollable: find
          .descendant(
            of: find.byType(AssistantWriting),
            matching: find.byType(Scrollable),
          )
          .first,
    );
    await frames(tester);
  }

  Future<AssistantPanelState> startWriting(WidgetTester tester, bool Function() fresh) async {
    final panel = panelOf(tester);
    expect(panel.startWriting(heart(fresh)), isTrue);
    await frames(tester);
    return panel;
  }

  testWidgets('a writing turn stays local and leaves the next request once the chip is removed', (tester) async {
    await open(tester, 820);
    var fresh = true;
    await startWriting(tester, () => fresh);
    await reveal(tester, find.byKey(const ValueKey('writing-Shorten')));
    await tap(tester, find.byKey(const ValueKey('writing-Shorten')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('writing-replace')));
    await pumpUntilGone(tester, stop);
    expect(requests.single['messages'].first['content'], contains('shorten'));
    expect(requests.single['messages'].last, {'role': 'user', 'content': 'Shorten this text.\n\nheart'});
    await tap(tester, find.byTooltip('Remove Text box · selection'));
    await ask(tester, 'next', 'next');
    expect(requests.last['messages'], [
      {'role': 'system', 'content': ChatRequest.answerInstructions},
      {'role': 'user', 'content': 'next'},
    ]);
    expect(jsonEncode(requests.last), isNot(contains('heart')));
  });

  testWidgets('a writing selection that goes stale during key lookup never leaves the device', (tester) async {
    await open(tester, 820, delayKey: true);
    var fresh = true;
    await startWriting(tester, () => fresh);
    await tester.enterText(draft, 'in simple words');
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Explain')));
    await tap(tester, find.byKey(const ValueKey('writing-Explain')));
    fresh = false;
    lookup.complete();
    await settle(tester);
    expect(requests, isEmpty);
    expect(find.text('The text changed while you waited. Select it again.'), findsOneWidget);
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'in simple words');
  });

  testWidgets('a stale selection discards a late writing answer and keeps the draft', (tester) async {
    await open(tester, 820);
    var fresh = true;
    await startWriting(tester, () => fresh);
    await tester.enterText(draft, 'hold');
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Explain')));
    await tap(tester, find.byKey(const ValueKey('writing-Explain')));
    await pumpUntilFound(tester, find.text('Answer '));
    fresh = false;
    paused.complete();
    await settle(tester);
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    expect(find.text('The text changed while you waited. Select it again.'), findsOneWidget);
    expect(tester.widget<TextField>(draft).controller!.text, 'hold');
  });

  for (final explain in [true, false]) {
    testWidgets('ordinary answers never become edits, explain=$explain', (tester) async {
      await open(tester, 820);
      await startWriting(tester, () => true);
      await tester.enterText(draft, 'help');
      await frames(tester);
      final button = explain ? find.byKey(const ValueKey('writing-Explain')) : send;
      if (explain) await reveal(tester, button);
      await tap(tester, button);
      await pumpUntilFound(tester, find.textContaining('Answer '));
      await pumpUntilGone(tester, stop);
      expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
      expect(find.byKey(const ValueKey('writing-insert')), findsNothing);
    });
  }

  testWidgets('a skill change while looking up the key keeps the action available for explicit retry', (tester) async {
    await open(tester, 820, delayKey: true);
    await startWriting(tester, () => true);
    final skills = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    await skills.save('Brief', 'One line');
    final shorten = find.byKey(const ValueKey('writing-Shorten'));
    await reveal(tester, shorten);
    await tap(tester, shorten);
    expect(stop, findsOneWidget);
    skills.select('Brief');
    lookup.complete();
    await settle(tester);
    expect(requests, isEmpty);
    await tap(tester, find.byTooltip('Retry'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('writing-replace')));
    expect(requests.single['messages'].first['content'], contains('One line'));
    expect(requests.single['messages'].last['content'], startsWith('Shorten this text.'));
  });

  testWidgets('correcting a failed direction forgets the old retry and requires a new action', (tester) async {
    await open(tester, 820);
    await startWriting(tester, () => true);
    await tester.enterText(draft, 'fail PRIVATE');
    await tester.pump();
    final translate = find.byKey(const ValueKey('writing-Translate'));
    await reveal(tester, translate);
    await tap(tester, translate);
    await pumpUntilFound(tester, find.byTooltip('Retry'));
    final skills = tester.widget<SkillsMenu>(find.byType(SkillsMenu)).skills;
    await skills.save('Brief', 'One line');
    skills.select('Brief');
    await tester.enterText(draft, 'to Spanish');
    await frames(tester);
    expect(find.byTooltip('Retry'), findsNothing);
    expect(requests, hasLength(1));
    expect(requests.single['messages'].last['content'], 'Translate this text, fail PRIVATE.\n\nheart');
    await tap(tester, translate);
    await pumpUntil(tester, () => requests.length == 2);
    await settle(tester);
    expect(requests, hasLength(2));
    expect(requests.last['messages'].last['content'], 'Translate this text, to Spanish.\n\nheart');
    expect(jsonEncode(requests.last), isNot(contains('PRIVATE')));
    expect(jsonEncode(requests.last), contains('to Spanish'));
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'to Spanish');
  });

  for (final page in [false, true]) {
    testWidgets('dirty selection survives focus transfer but not Undo then Redo, page=$page', (tester) async {
      await open(tester, 1280);
      await tap(tester, find.byTooltip('Assistant'));
      final id = page
          ? core.addTypedPage(name: 'Notes', text: 'Original note', images: const [], rect: [180, 140, 360, 240])!
          : addText('Original note', at: const Offset(180, 140));
      String? stored() => page ? core.typedPage(id: id)?.text : core.textEmbed(id: id)?.text;
      coreChanged(tester);
      await frames(tester);
      await key(tester, LogicalKeyboardKey.keyT);
      await press(tester, page ? const Offset(240, 190) : const Offset(220, 160));
      tester.testTextInput.updateEditingValue(const TextEditingValue(
        text: 'Updated note',
        selection: TextSelection(baseOffset: 0, extentOffset: 7),
      ));
      await frames(tester);
      tester.state<EditableTextState>(find.byType(EditableText)).showToolbar();
      await frames(tester);
      await tap(tester, find.text('Ask AI'));
      expect(stored(), 'Updated note');
      final shorten = find.byKey(const ValueKey('writing-Shorten'));
      await reveal(tester, shorten);
      await tap(tester, shorten);
      await pumpUntilFound(tester, find.byKey(const ValueKey('writing-replace')));
      expect(requests.single['messages'].last['content'], endsWith('Updated'));
      await tap(tester, find.byTooltip('Undo'));
      expect(stored(), 'Original note');
      await tap(tester, find.byTooltip('Redo'));
      expect(stored(), 'Updated note');
      expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
      await tap(tester, shorten);
      expect(requests, hasLength(1));
    });
  }

  testWidgets('a completed translation leaves no chat deadline at teardown', (tester) async {
    await open(tester, 820, validTranslation: true);
    await startWriting(tester, () => true);
    await tester.enterText(draft, 'to French');
    await tester.pump();
    final translate = find.byKey(const ValueKey('writing-Translate'));
    await reveal(tester, translate);
    await tap(tester, translate);
    await pumpUntilFound(tester, find.byKey(const ValueKey('writing-replace')));
    expect(requests.single['messages'].last['content'], 'Translate this text, to French.\n\nheart');
    expect(find.byTooltip('Stop'), findsNothing);
  });

  testWidgets('a failed writing turn retries with the same selection and action', (tester) async {
    await open(tester, 820);
    var fresh = true;
    await startWriting(tester, () => fresh);
    await tester.enterText(draft, 'fail please');
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Shorten')));
    await tap(tester, find.byKey(const ValueKey('writing-Shorten')));
    await pumpUntilFound(tester, find.byTooltip('Retry'));
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(find.ancestor(of: find.byTooltip('Retry'), matching: find.byType(IconButton)))
          .onPressed,
      isNotNull,
    );
    await tap(tester, find.byTooltip('Retry'));
    await pumpUntilFound(tester, find.byKey(const ValueKey('writing-replace')));
    expect(requests, hasLength(2));
    expect(requests.last['messages'], requests.first['messages']);
    expect(requests.last['messages'].last['content'], 'Shorten this text, fail please.\n\nheart');
    await pumpUntilGone(tester, stop);
  });

  testWidgets('a writing answer confirms the exact resulting edit before anything applies', (tester) async {
    await open(tester, 820);
    var fresh = true;
    await startWriting(tester, () => fresh);
    await reveal(tester, find.byKey(const ValueKey('writing-Shorten')));
    await tap(tester, find.byKey(const ValueKey('writing-Shorten')));
    await pumpUntilFound(tester, find.byKey(const ValueKey('writing-replace')));
    await pumpUntilGone(tester, stop);
    final question = requests.single['messages'].last['content'] as String;
    expect(find.text('the Answer $question has four chambers'), findsOneWidget);
    expect(find.byKey(const ValueKey('writing-insert')), findsOneWidget);
    expect(find.textContaining('Use this answer?'), findsOneWidget);
  });
}
