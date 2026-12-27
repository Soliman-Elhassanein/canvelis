import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/wordmark.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('reads as "Canvelis" and never exposes the dotless i', (tester) async {
    final handle = tester.ensureSemantics();
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: const Center(child: Wordmark(size: 40))));
    expect(find.bySemanticsLabel('Canvelis'), findsOneWidget);
    expect(find.bySemanticsLabel(RegExp('ı')), findsNothing);
    handle.dispose();
  });
}
