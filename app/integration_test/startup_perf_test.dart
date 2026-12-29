import 'dart:convert';
import 'dart:io';
import 'dart:ui' show PlatformDispatcher;

import 'package:canvelis/main.dart' as app;
import 'package:canvelis/updates/update_source.dart' show isDevelopmentBuild;
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

Future<void> _until(WidgetTester tester, Finder target) async {
  final wait = Stopwatch()..start();
  while (target.evaluate().isEmpty && wait.elapsed < const Duration(seconds: 30)) {
    await tester.pump();
  }
  expect(target, findsWidgets);
}

void main() {
  final binding = IntegrationTestWidgetsFlutterBinding.ensureInitialized();
  binding.framePolicy = LiveTestWidgetsFlutterBindingFramePolicy.fullyLive;
  final env = Platform.environment;
  final root = env['CANVELIS_STARTUP_ROOT'];
  if (root != null && env['CANVELIS_BENCH_EXIT'] == '1') {
    binding.allTestsPassed.future.then((passed) => exit(passed ? 0 : 1));
  }

  testWidgets('launch to usable Desk and first canvas', (tester) async {
    expect(isDevelopmentBuild, isTrue);
    expect(env['XDG_DATA_HOME'], '$root/data');
    expect(env['XDG_CACHE_HOME'], '$root/cache');
    final warm = env['CANVELIS_STARTUP_RUN'] == 'warm';
    final cache = Directory('$root/cache/canvelis/previews');
    final cached = cache.existsSync()
        ? cache.listSync().where((file) => file.path.endsWith('.meta')).length
        : 0;
    final count = Directory('$root/Canvases').listSync().length;
    expect(count, anyOf(0, 1000));
    expect(cached, warm && count > 0 ? isPositive : isZero);
    final sheets = find.byWidgetPredicate((widget) {
      final key = widget.key;
      return key is ValueKey<String> && key.value.startsWith('desk-sheet-');
    });
    final preview = find.descendant(
      of: sheets,
      matching: find.byWidgetPredicate((w) => w is RawImage && w.image != null),
    ).hitTestable();
    final useful = count == 0 ? find.text('No canvases here yet') : sheets.hitTestable();
    final dispatcher = PlatformDispatcher.instance;
    final flutterError = FlutterError.onError;
    final platformError = dispatcher.onError;
    try {
      final clock = Stopwatch()..start();
      await app.main(const []);
      final startup = clock.elapsedMicroseconds;
      await _until(tester, useful);
      final desk = clock.elapsedMicroseconds;
      expect(find.text('New canvas').hitTestable(), findsWidgets);
      int? decoded;
      int? open;
      if (count != 0) {
        await _until(tester, preview);
        decoded = clock.elapsedMicroseconds;
        final card = find.ancestor(of: preview.first, matching: sheets);
        final key = tester.widget(card).key! as ValueKey<String>;
        final path = key.value.substring('desk-sheet-'.length);
        final tap = clock.elapsedMicroseconds;
        await tester.tap(preview.first);
        await _until(tester, find.byTooltip('Back').hitTestable());
        open = clock.elapsedMicroseconds - tap;
        expect(tester.widget<app.CanvasScreen>(find.byType(app.CanvasScreen)).canvasPath, path);
      } else {
        expect(sheets, findsNothing);
      }
      final sample = {
        'cache': warm ? 'warm' : 'cold',
        'canvases': count,
        'cached_entries': cached,
        'main_return_us': startup,
        'useful_desk_us': desk,
        'first_preview_us': decoded,
        'tap_to_back_us': open,
      };
      binding.reportData = {'startup': sample};
      stdout.writeln('PERF startup ${jsonEncode(sample)}');
      await stdout.flush();
    } finally {
      FlutterError.onError = flutterError;
      dispatcher.onError = platformError;
    }
  }, skip: !Platform.isLinux || root == null);
}
