import 'dart:developer';
import 'dart:io';

import 'package:flutter/foundation.dart';

int nowUs() => Timeline.now;
const void Function(void Function(int))? frameHandoff = null;

int? residentBytes() => ProcessInfo.currentRss;
String? operatingSystem() => Platform.operatingSystemVersion;

Future<String?> writeRecords(String lines) async {
  final directory = await Directory.systemTemp.createTemp('canvas-run-');
  final file = File('${directory.path}/records.jsonl');
  await file.writeAsString(lines, flush: true);
  debugPrint(file.path);
  return file.path;
}
