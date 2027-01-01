import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/rich/rich_image.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/rich_fonts.dart';

const pngSignature = [137, 80, 78, 71, 13, 10, 26, 10];

void expectPng(RichImage image) {
  expect(image.bytes.length, greaterThan(500));
  expect(image.bytes.sublist(0, 8), pngSignature);
  final header = ByteData.sublistView(image.bytes, 16, 24);
  expect(header.getUint32(0), image.width);
  expect(header.getUint32(4), image.height);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRichFonts);

  test('renders a formula to a png', () async {
    final image = await renderMathImage(r'x = \frac{-b \pm \sqrt{b^2-4ac}}{2a}');
    expect(image, isNotNull);
    expectPng(image!);
    expect(image.width, greaterThan(20));
    expect(image.height, greaterThan(20));
    File('build/rich-math.png').writeAsBytesSync(image.bytes);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('renders a display environment with a tag', () async {
    final image = await renderMathImage(r'\begin{equation}\tag{3} a^2 + b^2 = c^2\end{equation}');
    expect(image, isNotNull);
    expectPng(image!);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('shrinks a wide formula to fit the bounds', () async {
    final wide = 'x = \\mathtt{${'a' * 50}}';
    final image = await renderMathImage(wide, bounds: const RichImageBounds(maxWidth: 512, maxHeight: 256));
    expect(image, isNotNull);
    expectPng(image!);
    expect(image.width, lessThanOrEqualTo(512));
    expect(image.height, lessThanOrEqualTo(256));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('renders a mermaid flowchart to a png', () async {
    final image = await renderMermaidImage(r'''
flowchart TD
  A[Start] --> B{Choice}
  B -->|yes| C[Done]
  B -->|no| A
''');
    expect(image, isNotNull);
    expectPng(image!);
    expect(image.width, greaterThan(20));
    expect(image.height, greaterThan(20));
    File('build/rich-mermaid.png').writeAsBytesSync(image.bytes);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('bounds a wide mermaid diagram', () async {
    final chain = StringBuffer('flowchart LR\n  n0 --> n1');
    for (var i = 1; i < 40; i++) {
      chain.write(' --> n${i + 1}');
    }
    final image = await renderMermaidImage(chain.toString());
    expect(image, isNotNull);
    expectPng(image!);
    expect(image.width, lessThanOrEqualTo(2048));
    expect(image.height, lessThanOrEqualTo(2048));
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('broken sources fall back to nothing', () async {
    expect(await renderMathImage(r'\frac{'), isNull);
    expect(await renderMathImage('   '), isNull);
    expect(await renderMermaidImage('this is not a diagram at all;'), isNull);
    expect(await renderMermaidImage(''), isNull);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('an oversized mermaid source refuses rather than render tiny', () async {
    final chain = StringBuffer('flowchart LR\n  n0 --> n1');
    for (var i = 1; i < 600; i++) {
      chain.write(' --> n${i + 1}');
    }
    expect(await renderMermaidImage(chain.toString()), isNull);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
