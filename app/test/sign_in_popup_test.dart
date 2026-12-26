import 'package:canvelis/embeds/sign_in_page.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'support/web_pages.dart';

void main() {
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
      final child = FakePage.at('https://id.example');
      parent.onPopup!(child);
      await tester.pumpAndSettle();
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
