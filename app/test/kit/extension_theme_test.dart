import 'dart:io';

import 'package:canvelis/embeds/pdf_password.dart';
import 'package:canvelis/extensions/host.dart';
import 'package:canvelis/extensions/panel.dart';
import 'package:canvelis/extensions/runtime/runtime.dart';
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/extensions.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('PDF and Lua actions follow the same action fill at ${width.toInt()} px', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 720);
      addTearDown(tester.view.reset);
      final host = ExtensionHost(runtime: platformExtensionRuntime()!, store: MemoryExtensionStore());
      addTearDown(host.dispose);
      await tester.runAsync(() async {
        final package = await host.add(Directory('test/fixtures/map_author').absolute.path);
        await host.enable(package);
      });
      final package = host.packages.single;
      expect(package.phase, ExtensionPhase.on, reason: package.problem);
      final home = Scaffold(body: Column(children: [
        PdfPasswordField(wrong: false, onTyped: (_) {}),
        ExtensionPanelCard(host: host, package: package, panel: package.panels.single, selection: '', close: () {}),
      ]));

      Future<Color> checkFill(AppPalette palette) async {
        final theme = CanvelisTheme.forPalette(palette, Brightness.light);
        final fill = theme.extension<BrandTokens>()!.actionFill;
        await tester.pumpWidget(MaterialApp(theme: theme, home: home));
        await tester.pumpAndSettle();
        for (final label in ['Open', 'Plan practice sessions']) {
          final button = find.widgetWithText(FilledButton, label);
          final material = find.descendant(of: button, matching: find.byType(Material));
          expect(tester.widget<Material>(material).color, fill, reason: label);
        }
        return fill;
      }

      const base = AppPalette.canvelis;
      final before = await checkFill(base);
      final after = await checkFill(AppPalette('Blue', base.light.copyWith(accent: 0x214baf), base.dark));
      expect(after, isNot(before));
    });
  }
}
