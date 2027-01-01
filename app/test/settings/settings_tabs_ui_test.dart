import 'package:canvelis/ai/service.dart';
import 'package:canvelis/screens/settings_sheet.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart' show RenderParagraph;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  Future<void> open(WidgetTester tester, Size size, ThemeData theme, {ValueChanged<DeviceSettings>? onSaved, DeviceSettings? settings}) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: theme,
      home: Builder(builder: (context) => Scaffold(body: Center(child: TextButton(
        onPressed: () => showSettingsSheet(
          context: context,
          initialSettings: settings ?? const DeviceSettings(canvasFolder: '/notes'),
          viewportWidth: size.width,
          onSettingsChanged: (settings) async {
            onSaved?.call(settings);
            return settings;
          },
          onPickFolder: () async => null,
        ),
        child: const Text('Open Settings'),
      )))),
    ));
    await tester.tap(find.text('Open Settings'));
    await tester.pumpAndSettle();
  }

  Finder tab(SettingsSection section) => find.byKey(ValueKey('settings-tab-${section.name}'));

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('Check and save is fully visible before scrolling at $width', (tester) async {
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => 'saved',
      );
      await open(tester, Size(width, 812), CanvelisTheme.light(),
          settings: const DeviceSettings(aiService: AiService.other, aiAddress: 'https://example.invalid', aiModel: 'one'));
      await tester.ensureVisible(tab(SettingsSection.ai));
      await tester.tap(tab(SettingsSection.ai));
      await tester.pumpAndSettle();
      final button = find.widgetWithText(FilledButton, 'Check and save');
      final page = find.byKey(const ValueKey('settings-page-ai'));
      expect(tester.getBottomRight(button).dy, lessThanOrEqualTo(tester.getBottomRight(page).dy));
      expect(button.hitTestable(), findsOneWidget);
    });
  }

  testWidgets('Performance label fits one line in the 720×680 dialog', (tester) async {
    await tester.runAsync(() async {
      final font = FontLoader('InstrumentSans');
      for (final weight in ['Medium', 'Bold']) {
        font.addFont(rootBundle.load('assets/fonts/InstrumentSans-$weight.ttf'));
      }
      await font.load();
    });
    await open(tester, const Size(1280, 800), CanvelisTheme.light());
    expect(tester.getSize(find.byType(SettingsSheetContent)), const Size(720, 680));
    final performance = tab(SettingsSection.performance);
    void expectOneLine() {
      final label = find.descendant(of: performance, matching: find.text('Performance'));
      final paragraph = tester.renderObject<RenderParagraph>(label);
      final boxes = paragraph.getBoxesForSelection(TextSelection(baseOffset: 0, extentOffset: 'Performance'.length));
      expect(boxes, hasLength(1));
      expect(boxes.single.right, lessThanOrEqualTo(paragraph.size.width));
    }

    expectOneLine();
    await tester.tap(performance);
    await tester.pumpAndSettle();
    expectOneLine();
  });

  for (final width in [375.0, 820.0, 1280.0]) {
    testWidgets('Performance saves collection independently from visibility at $width', (tester) async {
      var saved = const DeviceSettings();
      await open(tester, Size(width, 800), CanvelisTheme.light(), onSaved: (next) => saved = next);
      await tester.tap(tab(SettingsSection.performance));
      await tester.pumpAndSettle();
      expect(find.text('Run benchmark'), findsOneWidget);
      expect(find.text('View last results'), findsOneWidget);
      for (final label in ['Collect diagnostics', 'Show overlay', 'FPS', 'Show overlay']) {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(saved.performance.collect, isTrue);
      expect(saved.performance.overlay, isFalse);
      expect(saved.performance.metrics.length, 3);
      for (final label in ['Rendering time', 'Missed ink slots']) {
        await tester.ensureVisible(find.text(label));
        await tester.pumpAndSettle();
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }
      expect(saved.performance.metrics.single.name, 'latency');
      final last = find.ancestor(of: find.text('Input latency'), matching: find.byType(CheckboxListTile));
      expect(tester.widget<CheckboxListTile>(last).onChanged, isNull);
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets('About opens Licences', (tester) async {
    for (final width in [375.0, 820.0, 1280.0]) {
      await open(tester, Size(width, 800), CanvelisTheme.light());
      await tester.tap(tab(SettingsSection.about));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Licences'));
      await tester.pumpAndSettle();
      expect(find.byType(LicensePage), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets('website switches at each size and brightness', (tester) async {
    for (final width in [375.0, 820.0, 1280.0]) {
      for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
        await open(tester, Size(width, 800), theme);
        await tester.tap(tab(SettingsSection.websites));
        await tester.pumpAndSettle();
        for (final title in ['Block ads', 'Block known third-party trackers', 'Hide YouTube Shorts']) {
          final label = find.text(title);
          if (const bool.fromEnvironment('GOOGLE_PLAY')) {
            expect(label, findsNothing);
            continue;
          }
          final control = find.byType(Switch).first;
          final box = tester.renderObject<RenderBox>(control);
          final bounds = Rect.fromPoints(box.localToGlobal(Offset.zero), box.localToGlobal(box.size.bottomRight(Offset.zero)));
          expect(bounds.height, lessThanOrEqualTo(28.01));
          expect(bounds.width, lessThanOrEqualTo(36.01));
          await tester.tap(label);
          await tester.pumpAndSettle();
          expect(tester.widgetList<Switch>(find.byType(Switch)).where((tile) => tile.value), hasLength(1));
          await tester.tap(label);
          await tester.pumpAndSettle();
        }
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      }
    }
  }, variant: TargetPlatformVariant({TargetPlatform.linux, TargetPlatform.android}));

  testWidgets('wide screens list the sections on the left, open on General and switch pages', (tester) async {
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'), (_) async => null,
    );
    for (final size in const [Size(820, 1180), Size(1180, 820), Size(1440, 900)]) {
      for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
        await open(tester, size, theme);
        for (final section in SettingsSection.values) {
          expect(tab(section), findsOneWidget, reason: '$size');
          expect(tester.getSize(tab(section)).height, greaterThanOrEqualTo(48));
        }
        expect(find.text('Canvas folder'), findsOneWidget, reason: 'opens on General at $size');
        expect(find.text('Palm rejection'), findsNothing);
        await tester.tap(tab(SettingsSection.drawing));
        await tester.pumpAndSettle();
        expect(find.text('Palm rejection'), findsOneWidget);
        expect(find.text('Canvas folder'), findsNothing);
        await tester.tap(tab(SettingsSection.websites));
        await tester.pumpAndSettle();
        expect(find.text('Sign in to a website'), findsOneWidget);
        expect(tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus, isFalse);
        await tester.tap(find.text('AI'));
        await tester.pumpAndSettle();
        expect(find.text('Check and save'), findsOneWidget);
        expect(find.text('Not now'), findsNothing);
        await tester.tap(tab(SettingsSection.about));
        await tester.pumpAndSettle();
        expect(find.text('Every page has room around it, and every canvas goes deeper.'), findsOneWidget);
        expect(tester.takeException(), isNull, reason: '$size ${theme.brightness}');
        expect(find.byTooltip('Back'), findsNothing);
        await tester.tap(find.byTooltip('Close'));
        await tester.pumpAndSettle();
        expect(find.byType(SettingsSheetContent), findsNothing);
      }
    }
  });

  testWidgets('phones list the sections with what each holds; a page has Back, and system back returns to the list',
    (tester) async {
    for (final theme in [CanvelisTheme.light(), CanvelisTheme.dark()]) {
      await open(tester, const Size(375, 740), theme);
      for (final section in SettingsSection.values) {
        expect(find.text(section.summary), findsOneWidget);
        expect(tester.getSize(tab(section)).height, greaterThanOrEqualTo(48));
      }
      expect(find.text('Canvas folder'), findsNothing, reason: 'phones open on the list');
      await tester.tap(tab(SettingsSection.drawing));
      await tester.pumpAndSettle();
      expect(find.text('Palm rejection'), findsOneWidget);
      expect(find.text('Drawing'), findsOneWidget, reason: 'the page title names the section');
      expect(find.byTooltip('Close'), findsNothing);
      expect(tester.takeException(), isNull);

      await tester.tap(find.byTooltip('Back'));
      await tester.pumpAndSettle();
      expect(find.text(SettingsSection.general.summary), findsOneWidget);

      await tester.tap(tab(SettingsSection.general));
      await tester.pumpAndSettle();
      final navigator = tester.state<NavigatorState>(find.byType(Navigator).last);
      await navigator.maybePop();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsSheetContent), findsOneWidget, reason: 'system back leaves the page, not Settings');
      expect(find.text(SettingsSection.general.summary), findsOneWidget);
      await navigator.maybePop();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsSheetContent), findsNothing, reason: 'back on the list closes Settings');
    }
  });

  testWidgets('the default PDF tool starts as Select and is saved when another is picked', (tester) async {
    for (final size in const [Size(375, 740), Size(820, 1180)]) {
      final saved = <PdfTool>[];
      await open(tester, size, CanvelisTheme.light(), onSaved: (settings) => saved.add(settings.defaultPdfTool));
      await tester.tap(tab(SettingsSection.drawing));
      await tester.pumpAndSettle();
      final choice = find.byType(ChoiceDropdown<PdfTool>);
      Finder shown(PdfTool tool) => find.descendant(of: choice, matching: find.text(tool.label));
      expect(shown(PdfTool.select), findsOneWidget);
      await tester.tap(shown(PdfTool.select));
      await tester.pumpAndSettle();
      await tester.tap(find.text(PdfTool.canvas.label));
      await tester.pumpAndSettle();
      expect(saved, [PdfTool.canvas]);
      expect(shown(PdfTool.canvas), findsOneWidget);
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    }
  });
}
