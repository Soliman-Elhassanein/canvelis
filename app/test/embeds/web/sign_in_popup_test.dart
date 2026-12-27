import 'package:canvelis/embeds/sign_in_page.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart';
import '../../support/web_pages.dart';

void main() {
  testWidgets('narrow sign-in bars show the host suffix left to right', (tester) async {
    await tester.runAsync(loadTextFonts);
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 812);
    addTearDown(tester.view.reset);
    final parent = FakePage.at('https://accounts.google.com.evil.example');
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: Directionality(
        textDirection: TextDirection.rtl,
        child: SignInPage(address: parent.address, start: (_) => parent),
      ),
    ));

    void checkSuffix(String suffix) {
      final label = find.textContaining(RegExp('^….*${RegExp.escape(suffix)}\$'));
      expect(label, findsOneWidget);
      final text = tester.widget<Text>(label);
      expect(text.textDirection, TextDirection.ltr);
      final paragraph = tester.widget<RichText>(find.descendant(of: label, matching: find.byType(RichText)));
      final painter = TextPainter(text: paragraph.text, textDirection: TextDirection.ltr, textScaler: paragraph.textScaler)
        ..layout();
      expect(painter.width, lessThanOrEqualTo(tester.getSize(label).width));
      painter.dispose();
    }

    checkSuffix('evil.example');
    final child = FakePage.at('https://accounts.google.com.accounts.google.com.accounts.google.com.other.example');
    parent.onPopup!(child);
    await tester.pumpAndSettle();
    checkSuffix('other.example');
  });

  for (final width in [375.0, 800.0, 1280.0]) {
    testWidgets('the sign-in pop-up follows navigation and closes at $width', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 800);
      addTearDown(tester.view.reset);
      final parent = FakePage.at('https://fernbank.example');
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.dark(),
        home: SignInPage(address: parent.address, start: (_) => parent),
      ));
      final child = FakePage.at('about:blank');
      parent.onPopup!(child);
      await tester.pumpAndSettle();
      expect(find.textContaining('about:'), findsNothing);
      child.moveTo('https://id.example');
      await tester.pump();
      expect(find.text('id.example'), findsOneWidget);
      child.moveTo('https://next.example/path');
      await tester.pump();
      expect(find.text('next.example'), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();
      expect(child.disposed, isTrue);
      expect(parent.disposed, isFalse);

      final second = FakePage.at('https://id.example');
      parent.onPopup!(second);
      await tester.pumpAndSettle();
      (width == 800 ? parent : second).helper.hear({'event': 'crashed'});
      await tester.pumpAndSettle();
      expect(find.text('This website stopped working.'), findsOneWidget);
      expect(second.helper.closed, isTrue);
      expect(parent.helper.closed, isTrue);
      expect(find.byTooltip('Close'), findsNothing);
    });
  }
}
