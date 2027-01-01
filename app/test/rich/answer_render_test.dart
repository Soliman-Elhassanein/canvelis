import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/rich/rich_image.dart';
import 'package:canvelis/screens/answer_render.dart';
import 'package:flutter_test/flutter_test.dart';

import '../support/rich_fonts.dart';

const pngSignature = [137, 80, 78, 71, 13, 10, 26, 10];

void expectPngBytes(Uint8List bytes, int width, int height) {
  expect(bytes.length, greaterThan(500));
  expect(bytes.sublist(0, 8), pngSignature);
  final header = ByteData.sublistView(bytes, 16, 24);
  expect(header.getUint32(0), width);
  expect(header.getUint32(4), height);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(loadRichFonts);

  test('canRenderAnswer accepts only answers with math or diagrams', () {
    expect(canRenderAnswer(r'The roots of $x^2+1$ are complex.'), isTrue);
    expect(canRenderAnswer(r'''Look:
```mermaid
flowchart LR
  A --> B
```'''), isTrue);
    expect(canRenderAnswer('Just plain words, no formulas.'), isFalse);
    expect(canRenderAnswer(r'It costs $5 and $10.'), isFalse);
    expect(canRenderAnswer('x' * 100001), isFalse);
  });

  test('renders a mixed answer with prose, formulas and a diagram', () async {
    const answer = r'''The quadratic formula:

$$x = \frac{-b \pm \sqrt{b^2-4ac}}{2a}$$

and the flow of the solver:

```mermaid
flowchart TD
  Solve --> Check
  Check -->|complex| Roots
```

The discriminant $\Delta = b^2-4ac$ decides.''';
    final image = await renderAnswer(answer);
    expect(image, isNotNull);
    expectPngBytes(image!.bytes, image.width, image.height);
    expect(image.width, lessThanOrEqualTo(2048));
    expect(image.height, lessThanOrEqualTo(2048));
    File('build/answer.png').writeAsBytesSync(image.bytes);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('bad syntax inside an answer falls back to literal text', () async {
    const answer = r'Broken $\notacommand$ stays readable.';
    final image = await renderAnswer(answer);
    expect(image, isNotNull);
    expectPngBytes(image!.bytes, image.width, image.height);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('a broken diagram falls back to its literal source', () async {
    const answer = 'Diagram:\n```mermaid\nnot a mermaid diagram\n```\nend';
    expect(canRenderAnswer(answer), isTrue);
    final image = await renderAnswer(answer);
    expect(image, isNotNull);
    expectPngBytes(image!.bytes, image.width, image.height);
  }, timeout: const Timeout(Duration(minutes: 3)));

  test('answers taller than the bounds render nothing', () async {
    final answer = StringBuffer('Start\n');
    for (var i = 0; i < 60; i++) {
      answer.writeln('Equation ${i + 1}:');
      answer.writeln(r'$$\int_0^1 f(x)\,dx = \sum_{n=1}^{\infty} \frac{1}{n^2}$$');
    }
    final image = await renderAnswer(
      answer.toString(),
      bounds: const RichImageBounds(maxHeight: 1024),
    );
    expect(image, isNull);
  }, timeout: const Timeout(Duration(minutes: 3)));
}
