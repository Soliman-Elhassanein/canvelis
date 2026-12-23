import 'dart:io';

import 'package:canvelis/canvas/adapters/failure_log.dart';
import 'package:canvelis/canvas/adapters/local_store_io.dart' as platform;
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void startTestLog(String data) {
  final present = FlutterError.onError;
  final unhandled = PlatformDispatcher.instance.onError;
  platform.useAppDirectories(data: data, cache: null);
  startFailureLog();
  addTearDown(() {
    FlutterError.onError = present;
    PlatformDispatcher.instance.onError = unhandled;
    platform.useAppDirectories(data: null, cache: null);
  });
}

List<String> loggedNow(String data) {
  final file = File('$data/failures.log');
  if (!file.existsSync()) return const [];
  return [
    for (final entry in file.readAsStringSync().split('\n\n'))
      if (entry.isNotEmpty) entry.split('\n')[1],
  ];
}

Future<List<String>> logged(String data) async {
  await failuresWritten();
  return loggedNow(data);
}
