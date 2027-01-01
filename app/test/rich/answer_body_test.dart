import 'package:canvelis/screens/answer_body.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

void main() {
  Widget answer(String source) => MaterialApp(
    home: Scaffold(body: SizedBox(width: 160, child: AnswerBody(source))),
  );

  testWidgets('five diagrams remain literal before transcript layout', (tester) async {
    final source = '~~~mermaid\nflowchart LR\nA --> B\n~~~\n' * 5;
    await tester.pumpWidget(answer(source));
    await tester.pumpAndSettle();
    expect(find.text(source, findRichText: true), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('broken formula keeps its original selectable source', (tester) async {
    const source = r'Before $$\frac{$$ after';
    await tester.pumpWidget(answer(source));
    await tester.pumpAndSettle();
    expect(find.byType(SelectionArea), findsOneWidget);
    expect(find.text(source, findRichText: true), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('a replacement answer cannot display late pixels from an earlier answer', (tester) async {
    await tester.pumpWidget(answer(r'Old $x^2$'));
    await tester.pumpWidget(answer('New'));
    await settle(tester);
    expect(find.text('New', findRichText: true), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });
}
