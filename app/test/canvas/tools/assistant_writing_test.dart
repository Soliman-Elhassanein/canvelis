import 'package:canvelis/ai/writing.dart';
import 'package:canvelis/screens/assistant_panel.dart';
import 'package:canvelis/screens/assistant_pick.dart';
import 'package:canvelis/screens/assistant_writing.dart';
import 'package:canvelis/screens/canvas_layout.dart';
import 'package:canvelis/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Layout extends Fake implements CanvasChromeLayout {
  @override
  Rect get floatingArea => const Rect.fromLTWH(0, 0, 720, 600);

  @override
  bool get wide => true;
}

WritingTarget selection({required bool fresh}) => WritingTarget(
      name: 'Text box · selection',
      source: 'the heart has four chambers',
      start: 4,
      end: 9,
      current: () => fresh,
    );

void main() {
  late List<String> notices;

  Future<GlobalKey<AssistantPanelState>> open(WidgetTester tester, {void Function(AssistantPick)? onPick}) async {
    notices = [];
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        await Future<void>.delayed(const Duration(milliseconds: 300));
        throw PlatformException(code: 'locked');
      },
    );
    final panel = GlobalKey<AssistantPanelState>();
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              AssistantPanel(
                key: panel,
                skills: null,
                settings: const DeviceSettings(),
                openSettings: () {},
                revision: BigInt.one,
                addAnswer: (_, _, _) async {},
                pin: null,
                changePin: (_, _, _, _) => false,
                clipboard: null,
                acceptsDrops: false,
                pick: onPick == null ? (_) => false : (request) {
                  onPick(request);
                  return true;
                },
                cancelPick: () {},
                notice: notices.add,
                layout: _Layout(),
                hidden: false,
                focusCanvas: () {},
              ),
            ],
          ),
        ),
      ),
    );
    return panel;
  }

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
    await tester.pump();
  }

  testWidgets('asking about a selection offers the writing actions beside its chip', (tester) async {
    final panel = await open(tester);
    expect(panel.currentState!.startWriting(selection(fresh: true)), isTrue);
    await tester.pump();
    expect(find.text('Text box · selection'), findsOneWidget);
    expect(find.byKey(const ValueKey('writing-Explain')), findsOneWidget);
    expect(find.byKey(const ValueKey('writing-Shorten')), findsOneWidget);
    expect(find.byKey(const ValueKey('writing-Translate')), findsOneWidget);
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    await tester.tap(find.byTooltip('Remove Text box · selection'));
    await tester.pump();
    expect(find.byKey(const ValueKey('writing-Explain')), findsNothing);
  });

  testWidgets('a writing action asks about the selected excerpt with the draft as direction', (tester) async {
    final panel = await open(tester);
    panel.currentState!.startWriting(selection(fresh: true));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('assistant-draft')), 'to French');
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Translate')));
    await tester.tap(find.byKey(const ValueKey('writing-Translate')));
    await tester.pump();
    expect(
      find.textContaining('Translate this text, to French.\n\nheart'),
      findsOneWidget,
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('key store'), findsOneWidget);
  });

  testWidgets('a stale selection refuses to ask and drops the target', (tester) async {
    final panel = await open(tester);
    panel.currentState!.startWriting(selection(fresh: false));
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Explain')));
    await tester.tap(find.byKey(const ValueKey('writing-Explain')));
    await tester.pump();
    expect(notices, contains('The text changed while you waited. Select it again.'));
    expect(find.byKey(const ValueKey('writing-Explain')), findsNothing);
  });

  testWidgets('translate without a named direction refuses through the notice and sends nothing', (tester) async {
    final panel = await open(tester);
    panel.currentState!.startWriting(selection(fresh: true));
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Translate')));
    await tester.tap(find.byKey(const ValueKey('writing-Translate')));
    await tester.pump();
    expect(notices, contains('Name the language in the draft, then press Translate.'));
    expect(find.textContaining('Translate this text'), findsNothing);
    expect(find.byKey(const ValueKey('writing-Translate')), findsOneWidget);
    await tester.enterText(find.byKey(const ValueKey('assistant-draft')), ' . ');
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Translate')));
    await tester.tap(find.byKey(const ValueKey('writing-Translate')));
    await tester.pump();
    expect(
      notices.where((notice) => notice == 'Name the language in the draft, then press Translate.'),
      hasLength(2),
    );
    expect(find.textContaining('Translate this text'), findsNothing);
  });

  testWidgets('retry resends a failed writing question with its selection and action', (tester) async {
    final panel = await open(tester);
    panel.currentState!.startWriting(selection(fresh: true));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('assistant-draft')), 'to French');
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Translate')));
    await tester.tap(find.byKey(const ValueKey('writing-Translate')));
    await tester.pumpAndSettle();
    expect(find.textContaining('key store'), findsOneWidget);
    await tester.pump();
    expect(
      tester
          .widget<IconButton>(find.ancestor(of: find.byTooltip('Retry'), matching: find.byType(IconButton)))
          .onPressed,
      isNotNull,
    );
    await tester.tap(find.byTooltip('Retry'));
    await tester.pump();
    expect(find.textContaining('Translate this text, to French.\n\nheart'), findsOneWidget);
    await tester.pumpAndSettle();
  });

  testWidgets('selection review has only the excerpt and excludes later picks and imports', (tester) async {
    final panel = await open(tester, onPick: (_) => fail('mixed selection'));
    panel.currentState!.startWriting(selection(fresh: true));
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-pick')));
    await tester.tap(find.byTooltip('Attach images'));
    await tester.pump();
    expect(notices, hasLength(2));
    await tester.tap(find.byTooltip('Inspect context'));
    await tester.pumpAndSettle();
    expect(find.text('heart'), findsOneWidget);
    expect(find.text('No references selected.'), findsNothing);
    expect(find.textContaining('four chambers'), findsNothing);
  });

  testWidgets('a stale chip cannot fall through to a plain question', (tester) async {
    final panel = await open(tester);
    panel.currentState!.startWriting(selection(fresh: false));
    await tester.pump();
    await tester.enterText(find.byKey(const ValueKey('assistant-draft')), 'ask');
    await tester.pump();
    await tester.tap(find.byTooltip('Send'));
    await tester.pumpAndSettle();
    expect(notices, contains('The text changed while you waited. Select it again.'));
    expect(find.textContaining('key store'), findsNothing);
  });

  testWidgets('a writing selection refuses to inherit other references', (tester) async {
    AssistantPick? picked;
    final panel = await open(tester, onPick: (request) => picked = request);
    panel.currentState!.toggle();
    await tester.pump();
    await tester.tap(find.byKey(const ValueKey('assistant-pick')));
    await tester.pump();
    picked!.add(91, 'Private notes');
    await tester.pump();
    expect(find.byType(InputChip), findsOneWidget);
    expect(panel.currentState!.startWriting(selection(fresh: true)), isFalse);
    expect(notices, contains('Remove the other references to work on this selection.'));
    expect(find.byKey(const ValueKey('writing-Explain')), findsNothing);
  });

  testWidgets('a writing selection containing a file path is never shared', (tester) async {
    final panel = await open(tester);
    panel.currentState!.startWriting(WritingTarget(
      name: 'Text box · selection',
      source: 'see /home/alice/private.txt now',
      start: 4,
      end: 26,
      current: () => true,
    ));
    await tester.pump();
    await reveal(tester, find.byKey(const ValueKey('writing-Explain')));
    await tester.tap(find.byKey(const ValueKey('writing-Explain')));
    await tester.pump();
    expect(notices, contains('The selected text contains a file path or address and cannot be shared.'));
    expect(find.textContaining('/home/alice'), findsNothing);
    await tester.pumpAndSettle();
  });

  testWidgets('the panel confirms a replace or an insert before anything changes', (tester) async {
    final applied = <WritingApply>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssistantWriting(
            name: 'Text box · selection',
            onRemove: () {},
            onAsk: (_) {},
            answered: true,
            onApply: applied.add,
          ),
        ),
      ),
    );
    await tester.tap(find.byKey(const ValueKey('writing-replace')));
    await tester.tap(find.byKey(const ValueKey('writing-insert')));
    expect(applied, [WritingApply.replaceRange, WritingApply.insertBelow]);
  });

  testWidgets('a validated proposal offers only its available actions beside the exact result', (tester) async {
    final applied = <WritingApply>[];
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssistantWriting(
            name: 'Text box · selection',
            onRemove: () {},
            onAsk: (_) {},
            answered: true,
            onApply: applied.add,
            proposals: const {WritingApply.insertBelow: 'one\nnew\nthree'},
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    expect(find.byKey(const ValueKey('writing-insert')), findsOneWidget);
    expect(find.text('one\nnew\nthree'), findsOneWidget);
    await tester.tap(find.byKey(const ValueKey('writing-insert')));
    expect(applied, [WritingApply.insertBelow]);
  });

  testWidgets('an answer no valid action can use offers no edit at all', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssistantWriting(
            name: 'Text box · selection',
            onRemove: () {},
            onAsk: (_) {},
            answered: true,
            onApply: (_) {},
            proposals: const {},
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    expect(find.byKey(const ValueKey('writing-insert')), findsNothing);
    expect(find.text('Use this answer?'), findsNothing);
  });

  testWidgets('a target without edit rights shows no confirmation even once answered', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssistantWriting(
            name: 'Heart.pdf · p. 4 · text',
            onRemove: () {},
            onAsk: (_) {},
            answered: true,
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
    expect(find.byKey(const ValueKey('writing-insert')), findsNothing);
  });

  testWidgets('an unanswered target offers no confirmation', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: AssistantWriting(
            name: 'Text box · selection',
            onRemove: () {},
            onAsk: (_) {},
            answered: false,
            onApply: (_) {},
          ),
        ),
      ),
    );
    expect(find.byKey(const ValueKey('writing-replace')), findsNothing);
  });
}
