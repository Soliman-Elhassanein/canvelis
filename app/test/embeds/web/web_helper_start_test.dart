import 'dart:io';

import 'package:canvelis/canvas/adapters/helper_page.dart';
import 'package:canvelis/canvas/adapters/web_helper.dart';
import 'package:canvelis/embeds/sign_in_page.dart';
import 'package:canvelis/theme/brand.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pump.dart';

void main() {
  testWidgets('the second app shows the startup notice after engine output', (tester) async {
    final folder = Directory.systemTemp.createTempSync();
    addTearDown(() => folder.delete(recursive: true));
    final program = File('${folder.path}/helper')..writeAsStringSync('''#!/bin/sh
echo 'Opening in existing browser session.'
echo '[]'
echo '{invalid}'
exit 24
''');
    expect(Process.runSync('chmod', ['700', program.path]).exitCode, 0);
    final helper = WebHelper(program: program.path, profile: folder.path);
    await tester.pumpWidget(MaterialApp(
      theme: CanvelisTheme.light(),
      home: SignInPage(
        address: 'https://fernbank.example',
        start: (address) => HelperPage(address, helper: helper),
      ),
    ));
    await pumpUntilFound(tester, find.textContaining('If another Canvelis has one open'));
    expect(find.text('Try again'), findsOneWidget);
  }, skip: !Platform.isLinux);
}
