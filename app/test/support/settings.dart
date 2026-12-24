import 'dart:async';

import 'package:canvelis/settings.dart';
import 'package:flutter_test/flutter_test.dart';

Future<DeviceSettings> loadSettings(WidgetTester tester, SettingsStore store) async {
  DeviceSettings? loaded;
  unawaited(store.load().then((settings) => loaded = settings));
  for (var i = 0; i < 1000 && loaded == null; i++) {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 20)));
    await tester.pump();
  }
  return loaded!;
}
