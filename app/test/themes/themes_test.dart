import 'dart:convert';
import 'dart:io';

import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/screens/themes.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/app_scale.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:canvelis/theme/palette.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/pump.dart';

void main() {
  test('old presets move and colliding saved themes stay selected under free names', () {
    for (final (old, next) in [('Harbour', 'Arctic'), ('Pine', 'Matcha'), ('Plum', 'Lavender')]) {
      final data = [
        for (final name in [next, '$next 2']) AppPalette(name, AppPalette.canvelis.light, AppPalette.canvelis.dark).toJson(),
      ];
      final library = ThemeLibrary.read({'selected': old, 'saved': data});
      expect(library.current.name, next);
      expect(library.custom, isFalse);
      final custom = ThemeLibrary.read({'selected': next, 'saved': data});
      expect(custom.current.name, '$next 3');
      expect(custom.saved.last.name, '$next 2');
      expect(custom.current.light, AppPalette.canvelis.light);
      expect(custom.current.dark, AppPalette.canvelis.dark);
      expect(ThemeLibrary.read(custom.toJson()).toJson(), custom.toJson());
    }
  });

  for (final preset in AppPalette.presets) {
    for (final mode in Brightness.values) {
      final name = '${preset.name} ${mode.name} preset';
      test('$name resolves without adjustments', () {
        final colors = mode == Brightness.light ? preset.light : preset.dark;
        final tokens = BrandTokens.resolve(preset, mode);
        expect([tokens.surface, tokens.desk, tokens.ink, tokens.penTip],
            [for (final rgb in [colors.bars, colors.desk, colors.text, colors.accent]) Color(0xff000000 | rgb)]);
      });

      testWidgets('$name opens Customize without a contrast note', (tester) async {
        final settings = DeviceSettings(themes: ThemeLibrary(selected: preset.name));
        await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.forPalette(preset, mode),
          home: Scaffold(body: SingleChildScrollView(child: Themes(
            settings: settings, save: (_) => fail('unexpected save'), onError: fail,
          ))),
        ));
        await tester.ensureVisible(find.text('Customize'));
        await tester.tap(find.text('Customize'));
        await tester.pumpAndSettle();
        expect(find.text('Customize theme'), findsOneWidget);
        expect(find.textContaining('to keep text readable'), findsNothing);
      });
    }
  }

  test('a theme file carries both palettes and rejects incomplete or invalid values', () {
    for (final item in AppPalette.presets) {
      final imported = AppPalette.decode(jsonEncode(item))!;
      expect(imported.toJson(), item.toJson());
      for (final mode in Brightness.values) {
        final original = BrandTokens.resolve(item, mode);
        final restored = BrandTokens.resolve(imported, mode);
        expect([restored.surface, restored.desk, restored.ink, restored.penTip],
            [original.surface, original.desk, original.ink, original.penTip]);
      }
    }
    final json = AppPalette.canvelis.toJson();
    expect(AppPalette.decode('{'), isNull);
    for (final invalid in [
      null, [], {...json, 'name': ''}, {...json, 'version': 2}, {...json, 'file': 'data'},
      {...json, 'dark': {}}, {...json, 'light': {...json['light'] as Map, 'accent': '#00000000'}},
    ]) {
      expect(AppPalette.read(invalid), isNull);
    }
  });

  test('customizing and removing a theme never change presets or other saved themes', () {
    final matcha = const ThemeLibrary().select('Matcha');
    final library = matcha.customize(matcha.current);
    final carbon = library.select('Carbon');
    final second = carbon.customize(carbon.current);
    expect(second.current.name, 'My theme 2');
    expect(second.current.dark.bars, 0);
    final changed = second.customize(AppPalette('Carbon', second.current.light.copyWith(accent: 0xffffff), second.current.dark));
    expect(changed.saved, hasLength(2));
    expect(changed.current.light.accent, 0xffffff);
    final settings = DeviceSettings(themes: changed, themeChoice: ThemeChoice.dark);
    final loaded = DeviceSettings.fromJson(jsonDecode(jsonEncode(settings.toJson())));
    expect(loaded.themes.current.toJson(), changed.current.toJson());
    expect(loaded.restoreTheme().themes.saved, hasLength(2));
    expect(loaded.restoreTheme().themeChoice, ThemeChoice.system);
    final remaining = loaded.themes.remove();
    expect(remaining.current, AppPalette.canvelis);
    expect(remaining.saved.single.toJson(), library.current.toJson());
    expect(remaining.add(AppPalette.canvelis).current.name, 'Canvelis 2');
    expect(ThemeLibrary.read({'selected': 'gone', 'saved': [false]}).current, AppPalette.canvelis);
  });

  testWidgets('file menu exports both modes, accepts a copy and leaves the theme alone on bad input or cancel', (tester) async {
    final root = Directory.systemTemp.createTempSync('canvelis-theme-');
    addTearDown(() => root.deleteSync(recursive: true));
    final file = File('${root.path}/theme.json');
    var cancel = false;
    final messenger = tester.binding.defaultBinaryMessenger;
    const channel = MethodChannel('plugins.flutter.io/file_selector');
    messenger.setMockMethodCallHandler(channel, (call) async {
      if (cancel) return null;
      return call.method == 'getSavePath' ? file.path : [file.path];
    });
    addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
    final matcha = const ThemeLibrary().select('Matcha').current;
    final draft = AppPalette('Matcha', matcha.light.copyWith(bars: 0), matcha.dark.copyWith(text: 0));
    var settings = DeviceSettings(themes: const ThemeLibrary().customize(draft));
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: SettingsSheetContent(
      initialSettings: settings, viewportWidth: 800, initialSection: SettingsSection.themes,
      onSettingsChanged: (next) async => settings = next,
      onPickFolder: () async => null, onClose: () {},
    ))));
    Future<void> choose(String label) async {
      await tester.tap(find.byTooltip('Theme options'));
      await tester.pumpAndSettle();
      await tester.tap(find.text(label));
      await tester.pumpAndSettle();
    }
    await choose('Export…');
    await pumpUntil(tester, file.existsSync);
    final exported = AppPalette.decode(file.readAsStringSync())!;
    expect(exported.toJson(), settings.themes.current.toJson());
    await choose('Import…');
    await pumpUntil(tester, () => settings.themes.saved.length == 2);
    expect(settings.themes.selected, 'My theme 2');
    expect(settings.themes.current.light, draft.light);
    expect(settings.themes.current.dark, draft.dark);
    final previous = settings;
    cancel = true;
    await choose('Import…');
    expect(settings, same(previous));
    cancel = false;
    file.writeAsStringSync('{}');
    await choose('Import…');
    await pumpUntilFound(tester, find.textContaining("Couldn't open this theme"));
    expect(settings, same(previous));
  });

  for (final mode in Brightness.values) {
    testWidgets('each ${mode.name} colour reaches the app alone', (tester) async {
      var settings = const DeviceSettings(themes: ThemeLibrary(selected: 'Espresso'));
      await tester.pumpWidget(StatefulBuilder(builder: (_, update) => MaterialApp(
        theme: CanvelisTheme.forPalette(settings.themes.current, mode),
        home: Scaffold(body: SingleChildScrollView(child: Themes(settings: settings,
          save: (next) => update(() => settings = next), onError: fail))),
      )));
      final dark = mode == Brightness.dark;
      for (final (label, field, rgb) in [
        ('Bars and menus', 'bars', dark ? '101010' : 'FFFFFF'),
        ('Background', 'desk', dark ? '151515' : 'EEEEEE'),
        ('Text and icons', 'text', dark ? 'FAFAFA' : '090909'),
        ('Accent', 'accent', dark ? 'FFFF00' : '0000FF'),
      ]) {
        final expected = settings.themes.current.toJson();
        expected['name'] = 'My theme';
        (expected[mode.name] as Map)[field] = '#${rgb.toLowerCase()}';
        await tester.ensureVisible(find.text('Customize'));
        await tester.tap(find.text('Customize'));
        await tester.pumpAndSettle();
        await tester.ensureVisible(find.text(label));
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
        expect(find.byType(Dialog), findsOneWidget);
        await tester.enterText(find.byType(TextField), rgb);
        await tester.pumpAndSettle();
        expect(find.text('#$rgb'), findsOneWidget);
        await tester.tap(find.text('Save'));
        await tester.pumpAndSettle();
        expect(settings.themes.current.toJson(), expected);
        final t = BrandTokens.of(tester.element(find.byType(Themes)));
        expect({'bars': t.surface, 'desk': t.desk, 'text': t.ink, 'accent': t.penTip}[field],
            Color(int.parse('ff$rgb', radix: 16)));
      }
    });
  }

  testWidgets('adjustments are visible during editing and all dismissals discard the draft', (tester) async {
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: SingleChildScrollView(
      child: Themes(settings: const DeviceSettings(), save: (_) => fail('unexpected save'), onError: fail),
    ))));
    for (final action in ['Cancel', 'Escape', 'Outside']) {
      await tester.ensureVisible(find.text('Customize'));
      await tester.tap(find.text('Customize'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Bars and menus'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '000000');
      await tester.pumpAndSettle();
      expect(find.text('Made lighter to keep text readable'), findsOneWidget);
      expect(find.text('Made darker to keep text readable'), findsOneWidget);
      switch (action) {
        case 'Cancel': await tester.tap(find.text('Cancel'));
        case 'Escape': await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        case 'Outside': await tester.tapAt(const Offset(5, 5));
      }
      await tester.pumpAndSettle();
      expect(find.byType(Dialog), findsNothing);
    }
  });

  testWidgets('keyboard editing spans modes and exposes labelled touch targets', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 600);
    addTearDown(tester.view.reset);
    var settings = const DeviceSettings();
    await tester.pumpWidget(MaterialApp(theme: CanvelisTheme.light(), home: Scaffold(body: SingleChildScrollView(
      child: Themes(settings: settings, save: (next) => settings = next, onError: fail),
    ))));
    await tester.ensureVisible(find.text('Customize'));
    await tester.tap(find.text('Customize'));
    await tester.pumpAndSettle();
    Future<void> activate(Finder label) async {
      for (var i = 0; i < 12 && !Focus.of(tester.element(label)).hasFocus; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pumpAndSettle();
      }
      expect(Focus.of(tester.element(label)).hasFocus, isTrue);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pumpAndSettle();
    }
    await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await activate(find.text('Text and icons'));
    await tester.enterText(find.byType(TextField), '010203');
    await tester.pumpAndSettle();
    await expectLater(tester, meetsGuideline(iOSTapTargetGuideline));
    await expectLater(tester, meetsGuideline(labeledTapTargetGuideline));
    await tester.tap(find.byTooltip('Back'));
    await tester.pumpAndSettle();
    await activate(find.descendant(of: find.byType(Dialog), matching: find.text('Dark')));
    await activate(find.text('Accent'));
    await tester.enterText(find.byType(TextField), 'FFFF00');
    await tester.pumpAndSettle();
    await activate(find.text('Save'));
    expect(settings.themes.current.light.text, 0x010203);
    expect(settings.themes.current.dark.accent, 0xffff00);
  });

  for (final (width, scale) in [for (final width in [375.0, 820.0, 1280.0]) ...[(width, 1.0), (width, .5)]]) {
    testWidgets('Themes at $width and scale $scale follows mode, edits a copy and restores Canvelis', (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 812);
      addTearDown(tester.view.reset);
      var settings = const DeviceSettings();
      await tester.pumpWidget(StatefulBuilder(builder: (context, update) => MaterialApp(
        theme: CanvelisTheme.forPalette(settings.themes.current,
            settings.themeChoice == ThemeChoice.dark ? Brightness.dark : Brightness.light),
        themeAnimationDuration: Duration.zero,
        builder: (_, child) => AppScaleWrapper(scale: scale, child: child!),
        home: Scaffold(body: SettingsSheetContent(
          initialSettings: settings, viewportWidth: width / scale,
          onSettingsChanged: (next) async {
            update(() => settings = next);
            return next;
          },
          onPickFolder: () async => null, onClose: () {},
        )),
      )));
      Future<void> tap(String label) async {
        final item = find.text(label);
        await tester.ensureVisible(item);
        await tester.tap(item);
        await tester.pumpAndSettle();
      }
      await tap('Themes');
      await tap('Dark');
      await tap('Carbon');
      expect(settings.themes.selected, 'Carbon');
      expect(BrandTokens.of(tester.element(find.text('Dark'))).surface, Colors.black);
      await tap('Customize');
      expect(find.byKey(const ValueKey('color-picker-hex')), findsNothing);
      await tap('Cancel');
      expect(settings.themes.saved, isEmpty);
      await tap('Customize');
      await tap('Accent');
      await tester.tap(find.byKey(const ValueKey('color-picker-shade')));
      await tester.pumpAndSettle();
      await tester.tap(find.descendant(of: find.byType(Dialog), matching: find.byTooltip('Back')));
      await tester.pumpAndSettle();
      await tap('Save');
      expect(settings.themes.custom, isTrue);
      expect(find.text('My theme'), findsOneWidget);
      await tester.ensureVisible(find.byTooltip('Theme options'));
      await tester.tap(find.byTooltip('Theme options'));
      await tester.pumpAndSettle();
      await tap('Remove theme');
      expect(settings.themes.saved, isEmpty);
      await tap('Lavender');
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit0);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(settings.themes.selected, 'Canvelis');
      expect(settings.themeChoice, ThemeChoice.system);
    });
  }
}
