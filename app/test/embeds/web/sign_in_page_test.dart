import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/text_boxes.dart';
import '../../support/web_pages.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadTextFonts);

  for (final size in const [Size(375, 812), Size(800, 1100), Size(1280, 800)]) {
    testWidgets('open a website, retry and return to Settings at ${size.width}', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = size;
      addTearDown(tester.view.reset);
      late FakePage page;
      await tester.pumpWidget(MaterialApp(
        theme: CanvelisTheme.light(),
        home: const Scaffold(),
      ));
      showSettingsSheet(
        context: tester.element(find.byType(Scaffold)),
        initialSettings: const DeviceSettings(),
        viewportWidth: size.width,
        onSettingsChanged: (settings) async => settings,
        onPickFolder: () async => null,
        openWebsite: (address) => page = FakePage.at(address),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Websites'));
      await tester.pumpAndSettle();
      expect(tester.testTextInput.isVisible, isFalse);
      expect(find.textContaining('Passkeys'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'fernbank.example');
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      expect(page.address, 'https://fernbank.example');
      expect(find.text('fernbank.example'), findsOneWidget);
      expect(find.text('Sign in to websites'), size.width < 600 ? findsNothing : findsOneWidget);
      for (final label in ['Back', 'Forward', 'Reload']) {
        expect(find.byTooltip(label), findsOneWidget);
      }
      page.helper.hear({'event': 'failed'});
      await tester.pumpAndSettle();
      expect(find.text("Canvelis can't reach fernbank.example. Check the address and your internet connection."), findsOneWidget);
      await tester.tap(find.text('Try again'));
      expect(page.told, contains('go'));
      page.helper.hear({'event': 'started'});
      page.moveTo('https://www.id.example/login');
      await tester.pumpAndSettle();
      expect(find.text('www.id.example'), findsOneWidget);
      page.go('https://other.example');
      await tester.pump();
      expect(find.text('www.id.example'), findsOneWidget);
      page.helper.hear({'event': 'crashed'});
      await tester.pumpAndSettle();
      expect(find.text('This website stopped working.'), findsOneWidget);
      await tester.tap(find.text('Done'));
      await tester.pumpAndSettle();
      expect(page.disposed, isTrue);
      expect(find.text('Open'), findsOneWidget);
    });
  }
}
