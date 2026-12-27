import 'dart:typed_data';

import 'package:canvelis/canvas/app/pdf_pages.dart';
import 'package:canvelis/embeds/pdf_sheet.dart';
import 'package:canvelis/export/export_choice.dart';
import 'package:canvelis/export/export_runner.dart';
import 'package:canvelis/export/export_sheet.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

const _sizes = [Size(375, 740), Size(820, 1180), Size(1440, 900)];
const PdfBook _book = (pageCount: 236, signed: false, headings: []);

void _expectSingleBorder(WidgetTester tester, String keyName, {required bool focused}) {
  final fieldFinder = find.byKey(ValueKey(keyName));
  expect(fieldFinder, findsOneWidget);
  final decoratorFinder = find.descendant(of: fieldFinder, matching: find.byType(InputDecorator));
  expect(decoratorFinder, findsOneWidget);
  final decorator = tester.widget<InputDecorator>(decoratorFinder);
  final element = tester.element(decoratorFinder);
  final effective = decorator.decoration.applyDefaults(Theme.of(element).inputDecorationTheme);
  final state = focused ? 'while typing' : 'at rest';
  expect(decorator.isFocused, focused, reason: '$keyName focus state $state');
  expect(effective.filled, isFalse, reason: '$keyName fill $state');
  expect(effective.border, InputBorder.none, reason: '$keyName border $state');
  expect(effective.enabledBorder, InputBorder.none, reason: '$keyName enabledBorder $state');
  expect(effective.focusedBorder, InputBorder.none, reason: '$keyName focusedBorder $state');
  expect(effective.disabledBorder, InputBorder.none, reason: '$keyName disabledBorder $state');
  expect(effective.errorBorder, InputBorder.none, reason: '$keyName errorBorder $state');
  expect(effective.focusedErrorBorder, InputBorder.none, reason: '$keyName focusedErrorBorder $state');

  final box = tester.widget<Container>(
    find.ancestor(of: fieldFinder, matching: find.byType(Container)).first,
  );
  final decoration = box.decoration as BoxDecoration?;
  expect(decoration?.border, isNotNull, reason: '$keyName outer box border $state');
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  Future<void> open(
    WidgetTester tester,
    Size size,
    Future<void> Function(BuildContext context) show, {
    required bool dark,
  }) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = size;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(MaterialApp(
      theme: dark ? CanvelisTheme.dark() : CanvelisTheme.light(),
      home: Scaffold(body: Builder(
        builder: (context) => TextButton(onPressed: () => show(context), child: const Text('open')),
      )),
    ));
    await tester.tap(find.text('open'));
    await tester.pumpAndSettle();
  }

  for (final size in _sizes) {
    for (final dark in [false, true]) {
      final label = '${size.width.toInt()}x${size.height.toInt()} ${dark ? 'dark' : 'light'}';

      testWidgets('export page number fields show one border and matching wrapper at $label', (tester) async {
        await open(
          tester,
          size,
          (context) => showExportSheet(
            onToast: (message, {actionLabel, onAction}) => fail(message),
            context: context,
            viewportWidth: size.width,
            canvasName: 'Diagram',
            pages: true,
            pageCount: 8,
            initialChoice: const ExportChoice(ExportFormat.pdf, ExportRange.pageRange, pageFrom: 2, pageTo: 5),
            summary: (_) async => const ExportSummary(hasInk: true),
            start: (choice) => ExportJob(choice.format, choice.suggestedName('Diagram'), Future.value(Uint8List(0))),
            pickLocation: (_, _, {initialDirectory}) async => null,
          ),
          dark: dark,
        );
        if (size.width < 600) {
          expect(find.byType(Dialog), findsNothing);
          expect(tester.getSize(find.byType(ExportSheet)).width, size.width);
          expect(find.byTooltip('Close'), findsOneWidget);
        } else {
          expect(find.byType(Dialog), findsOneWidget);
          expect(tester.getSize(find.byType(ExportSheet)).width, lessThanOrEqualTo(410));
          expect(find.byTooltip('Close'), findsNothing);
        }
        for (final key in ['export-page-from', 'export-page-to']) {
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
          _expectSingleBorder(tester, key, focused: false);
          await tester.tap(find.byKey(ValueKey(key)));
          await tester.pumpAndSettle();
          _expectSingleBorder(tester, key, focused: true);
        }
      });

      testWidgets('pdf page number fields show one border and matching wrapper at $label', (tester) async {
        await open(
          tester,
          size,
          (context) => showPdfSheet(
            context: context,
            fileName: 'How storage works.pdf',
            bytes: 18 << 20,
            book: _book,
            mayEdit: true,
            onAdd: (_) async {},
          ),
          dark: dark,
        );
        if (size.width < 600) {
          expect(find.byType(Dialog), findsNothing);
          expect(tester.getSize(find.byType(PdfSheet)).width, size.width);
          expect(find.byTooltip('Close'), findsOneWidget);
        } else {
          expect(find.byType(Dialog), findsOneWidget);
          expect(tester.getSize(find.byType(PdfSheet)).width, 430);
          expect(find.byTooltip('Close'), findsNothing);
        }
        await tester.tap(find.text('Page range'));
        await tester.pumpAndSettle();
        for (final key in ['pdf-page-from', 'pdf-page-to']) {
          FocusManager.instance.primaryFocus?.unfocus();
          await tester.pumpAndSettle();
          _expectSingleBorder(tester, key, focused: false);
          await tester.tap(find.byKey(ValueKey(key)));
          await tester.pumpAndSettle();
          _expectSingleBorder(tester, key, focused: true);
        }
      });
    }
  }
}
