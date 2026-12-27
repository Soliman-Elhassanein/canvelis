import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:canvelis/canvas/adapters/sealed_page.dart';
import 'package:canvelis/canvas/adapters/web_page.dart';
import 'package:flutter_test/flutter_test.dart';

Future<void> _until(bool Function() done) async {
  final elapsed = Stopwatch()..start();
  while (!done()) {
    if (elapsed.elapsed > const Duration(seconds: 6)) fail('No response from the visual helper');
    await Future<void>.delayed(const Duration(milliseconds: 25));
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final program = Platform.environment['CANVELIS_VISUAL_HELPER'];
  final skip = !Platform.isLinux || program == null
      ? 'Run manually on Linux with a systemd user session, memory controller, user namespaces and CANVELIS_VISUAL_HELPER set to the built canvelis_web.'
      : false;

  SealedPage open(String code) {
    final page = SealedPage(code, program: program);
    addTearDown(() {
      if (!page.disposed) page.dispose();
    });
    page.resize(240, 180, 1);
    return page;
  }

  Future<void> green(SealedPage page) async {
    await _until(() => page.trouble != null || !page.loading && page.picture.value != null);
    expect(page.trouble, isNull);
    final bytes = await page.picture.value!.toByteData(format: ImageByteFormat.rawRgba);
    expect(bytes!.getUint32(0), 0x008000ff);
  }

  test('first layout measures padded content once and ignores unused viewport height', () async {
    final page = open('<body style="margin:0;padding:10px"><div style="width:350px;height:170px"></div>');
    final sizes = <Size>[];
    page.fit(680, (w, h) => sizes.add(Size(w, h)));
    await _until(() => sizes.isNotEmpty || page.trouble != null);
    expect(page.trouble, isNull);
    expect(sizes, [const Size(370, 190)]);
    page.resize(600, 400, 1);
    await _until(() => page.picture.value?.width == 600);
    expect(sizes, hasLength(1));
  }, skip: skip);

  test('viewport filling page asks for the default size', () async {
    final page = open('<body style="margin:0;height:100vh">');
    Size? measured;
    page.fit(680, (w, h) => measured = Size(w, h));
    await _until(() => measured != null || page.trouble != null);
    expect(page.trouble, isNull);
    expect(measured, Size.zero);
  }, skip: skip);

  test('a missing engine refuses to open', () async {
    final page = SealedPage('hello', program: '/missing/canvelis_web');
    addTearDown(page.dispose);
    page.resize(240, 180, 1);
    await _until(() => page.trouble != null);
    expect(page.trouble, WebTrouble.cannotStart);
  });

  test('the visual helper refuses a launch outside its limited service', () async {
    final result = await Process.run(program!, ['', 'en-US', '--visual'], environment: {'RUNTIME_DIRECTORY': ''});
    expect(result.exitCode, 3);
    expect(jsonDecode(result.stdout as String), {'event': 'unsafe', 'id': 0});
  }, skip: skip);

  test('the isolated renderer draws the document and bounds its plain error text', () async {
    final page = open('<body style="background:green"><img src="https://example.invalid/font"><script>console.error("Uncaught fake");throw new Error("x".repeat(400))</script>');
    await green(page);
    await _until(() => page.error != null);
    expect(page.error, contains('x' * 170));
    expect(page.error, hasLength(200));
  }, skip: skip);

  test('an unresponsive renderer is closed within four seconds', () async {
    final base = Directory(Platform.environment['XDG_RUNTIME_DIR']!);
    final prefix = '${base.path}/canvelis-visual-$pid-';
    bool running() => base.listSync().any((entry) => entry.path.startsWith(prefix));
    final elapsed = Stopwatch()..start();
    final page = open('<script>while(true){}</script>');
    await _until(running);
    await _until(() => page.trouble != null);
    expect(page.trouble, WebTrouble.crashed);
    await _until(() => !running());
    expect(elapsed.elapsed, lessThan(const Duration(seconds: 4)));
  }, skip: skip);

  test('memory pressure in one helper leaves the app and another helper alive', () async {
    final other = open('<body style="background:green">');
    await green(other);
    final page = open('<script>const pages=[];for(let i=0;i<72;i++)pages.push(new Uint8Array(16777216).fill(1))</script>');
    await _until(() => page.trouble != null);
    expect(page.trouble, WebTrouble.crashed);
    other.resize(300, 200, 1);
    await _until(() => other.picture.value?.width == 300);
    await green(other);
  }, skip: skip);
}
