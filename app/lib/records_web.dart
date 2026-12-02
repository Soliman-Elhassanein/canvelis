import 'dart:js_interop';

import 'package:flutter/foundation.dart';
import 'package:flutter/scheduler.dart';

@JS('performance.now')
external double _performanceNow();

@JS('requestAnimationFrame')
external int _requestAnimationFrame(JSFunction callback);

int nowUs() => (_performanceNow() * 1000).round();

void frameHandoff(void Function(int) callback) {
  SchedulerBinding.instance.addPostFrameCallback((_) {
    _requestAnimationFrame(((JSNumber _) {
      callback(nowUs());
    }).toJS);
  });
}

int? residentBytes() => null;
String? operatingSystem() => null;

Future<String?> writeRecords(String lines) async {
  for (final line in lines.split('\n')) {
    if (line.isNotEmpty) debugPrintSynchronously(line, wrapWidth: null);
  }
  return null;
}
