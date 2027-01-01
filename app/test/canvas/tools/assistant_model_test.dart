import 'package:canvelis/ai/service.dart';
import 'package:canvelis/ai/writing.dart';
import 'package:canvelis/screens/assistant_model.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/canvas_layout.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

class _Layout extends Fake implements CanvasChromeLayout {
  @override
  Rect get floatingArea => const Rect.fromLTWH(0, 0, 160, 300);

  @override
  bool get wide => false;
}

void main() {
  late GlobalKey<AssistantPanelState> panel;
  late List<String> notices;
  late int opens;

  setUp(() {
    panel = GlobalKey<AssistantPanelState>();
    notices = [];
    opens = 0;
  });

  Future<void> show(WidgetTester tester, AiService service, String model, {TextScaler scaler = TextScaler.noScaling}) async {
    await tester.pumpWidget(MaterialApp(
      home: Builder(
        builder: (context) => MediaQuery(
          data: MediaQuery.of(context).copyWith(textScaler: scaler),
          child: Scaffold(
            body: Stack(children: [
              AssistantPanel(
                key: panel,
                revision: BigInt.one,
                pin: null,
                changePin: (_, _, _, _) => false,
                addAnswer: (_, _, _) async {},
                skills: null,
                settings: DeviceSettings(aiService: service, aiModel: model),
                openSettings: () => opens++,
                clipboard: null,
                acceptsDrops: false,
                pick: (_) => false,
                cancelPick: () {},
                notice: notices.add,
                layout: _Layout(),
                hidden: false,
                focusCanvas: () {},
              ),
            ]),
          ),
        ),
      ),
    ));
    await tester.pump();
  }

  testWidgets('narrow row estimates locally and drops stale grants on provider change', (tester) async {
    const model = 'gpt-4.1-mini';
    final draft = find.byKey(const ValueKey('assistant-draft'));
    final circle = find.byKey(const ValueKey('assistant-usage'));
    await show(tester, AiService.openAI, model);
    panel.currentState!.toggle();
    await tester.pump();
    await tester.tap(find.text('OpenAI · $model'));
    expect(opens, 1);
    await tester.enterText(draft, 'Keep these words');
    await tester.pump();
    final progress = find.descendant(of: circle, matching: find.byType(CircularProgressIndicator));
    expect(tester.widget<CircularProgressIndicator>(progress).value, greaterThan(0));
    await tester.tap(circle);
    expect(notices.single, contains('1047576'));
    expect(panel.currentState!.startWriting(WritingTarget(
      name: 'Selection',
      source: 'words',
      start: 0,
      end: 5,
      current: () => true,
    )), isTrue);
    await tester.pump();
    expect(find.text('Selection'), findsOneWidget);
    await tester.tap(circle);
    expect(notices.last, contains('unavailable'));
    await show(tester, AiService.other, model);
    expect(find.text('Selection'), findsNothing);
    expect(tester.widget<TextField>(draft).controller!.text, 'Keep these words');
    expect(find.byTooltip('Context usage unknown'), findsOneWidget);
    await tester.tap(circle);
    expect(notices.last, contains('unknown'));
    expect(notices.last, isNot(contains('1047576')));
    await show(tester, AiService.other, 'long' * 100);
    expect(find.byKey(const ValueKey('assistant-model')).hitTestable(), findsOneWidget);
    await show(tester, AiService.other, '');
    expect(find.textContaining('Choose model'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('the model row grows with large text instead of clipping its label', (tester) async {
    const scaled = TextScaler.linear(2);
    await show(tester, AiService.other, 'long' * 100, scaler: scaled);
    panel.currentState!.toggle();
    await tester.pump();
    expect(tester.getSize(find.byType(AssistantModel)).height, AssistantModel.rowHeight(scaled));
    expect(AssistantModel.rowHeight(scaled), greaterThan(40));
    expect(tester.takeException(), isNull);
  });

  testWidgets('a panel shorter than its content never squashes the estimate circle', (tester) async {
    await show(tester, AiService.openAI, 'gpt-4.1-mini');
    final draft = find.byKey(const ValueKey('assistant-draft'));
    final circle = find.byKey(const ValueKey('assistant-usage'));
    panel.currentState!.toggle();
    await tester.pump();
    await tester.enterText(draft, 'Keep these words');
    await tester.pump();
    final progress = find.descendant(of: circle, matching: find.byType(CircularProgressIndicator));
    expect(tester.getRect(progress).width, tester.getRect(progress).height);
    await tester.drag(find.byKey(const ValueKey('assistant-resize')), const Offset(0, -300));
    await tester.pump();
    expect(tester.getRect(find.byKey(const ValueKey('assistant-frame'))).height, greaterThanOrEqualTo(204.0));
    expect(tester.getRect(progress).width, tester.getRect(progress).height);
    expect(tester.takeException(), isNull);
  });
}
