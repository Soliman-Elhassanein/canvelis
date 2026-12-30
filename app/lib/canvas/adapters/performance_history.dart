import 'dart:convert';

import '../../performance.dart';
import 'local_store_web.dart' if (dart.library.io) 'local_store_io.dart' as platform;

const _value = r'(?:unavailable|\d{1,12}\.\d)';
const _date = r'\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\.\d{3,6}Z';
final _summary = RegExp(
  r'^(?:unavailable|(?:mouse|pen|touch)(?:\+(?:mouse|pen|touch)){0,2}) · \d{1,4} samples\n'
  '(?:Enqueue to Flutter raster finish \\(ms\\) · median $_value · P95 $_value · worst $_value\n'
  'Mean \\(ms\\) · input wait $_value · processing $_value · draw $_value · raster wait $_value · raster $_value\n'
  'Active ink FPS $_value · Flutter FPS $_value · \\d{1,3} ink frames · \\d{1,3} active intervals · '
  'estimated missed ink slots (?:unavailable|\\d{1,12})|'
  'Input to raster finish \\(ms\\) · median $_value · P95 $_value · worst $_value\n'
  'Mean \\(ms\\) · processing $_value · draw $_value · queue $_value · raster $_value\n'
  'FPS $_value · estimated drops (?:unavailable|\\d{1,4})) · (?:unavailable|\\d{1,5}\\.\\d Hz) · '
  '(${InkRenderer.values.map((r) => r.name).join("|")})\$',
);
final _live = RegExp('^Live $_date\$');
const _version = r'(?:development|v?\d{1,6}(?:\.\d{1,6}){1,3}(?:-(?:alpha|beta|rc)(?:\.\d{1,6})?)?(?:\+\d{1,12})?)';
final _header = RegExp(r'^(\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d(?:\.\d{3,6})?Z) '
    '$_version (linux|windows|macos|android|ios) \\[redacted-v2\\]\$');

bool validLogHeader(String text) {
  final stamp = _header.firstMatch(text)?[1];
  if (stamp == null) return false;
  final date = DateTime.tryParse(stamp);
  return date != null && date.toIso8601String().startsWith(stamp.substring(0, 19));
}

bool validLive(List<String> lines, int start) {
  if (start >= lines.length || lines.length - start > 15) return false;
  for (var i = start; i < lines.length; i += 5) {
    if (i + 5 > lines.length || !_live.hasMatch(lines[i]) || !_summary.hasMatch(lines.sublist(i + 1, i + 5).join('\n'))) {
      return false;
    }
  }
  return true;
}

bool completeBenchmark(String entry) {
  if (entry.length > 8192 || !entry.startsWith('Benchmark ')) return false;
  final lines = entry.split('\n');
  if (!validLogHeader(lines.first.substring(10)) || lines.length != 1 + 5 * Workload.values.length) return false;
  for (final workload in Workload.values) {
    final i = 1 + workload.index * 5;
    if (lines[i] != workload.label ||
        lines[i + 1] != sampleLine([workload.device], benchmarkSamples) ||
        lines[i + 2].contains('unavailable') ||
        (lines[i + 4].startsWith('Active ink FPS ') &&
            !lines[i + 4].contains(' · $benchmarkSamples ink frames · ${benchmarkSamples - 1} active intervals · ')) ||
        !lines[i + 4].endsWith(' · ${InkRenderer.velloPreview.name}') ||
        !_summary.hasMatch(lines.sublist(i + 1, i + 5).join('\n'))) {
      return false;
    }
  }
  return true;
}

Future<String?> lastBenchmark() async {
  try {
    final folder = platform.dataDirectory();
    if (folder == null) return null;
    final bytes = await platform.readFile('$folder/benchmark.log');
    if (bytes == null || bytes.length > 8192) return null;
    final text = utf8.decode(bytes);
    return completeBenchmark(text) ? text : null;
  } catch (_) {
    return null;
  }
}

Future<bool> storeBenchmark(String report) async {
  try {
    final folder = platform.dataDirectory();
    if (folder == null || !completeBenchmark(report)) return false;
    await platform.writeFile('$folder/benchmark.log', utf8.encode(report));
    return true;
  } catch (_) {
    return false;
  }
}
