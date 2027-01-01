import 'package:canvelis/rich/rich_source.dart';
import 'package:flutter_test/flutter_test.dart';

void expectTiles(List<RichSpan> spans, String text) {
  expect(spans.first.start, 0, reason: 'first span starts at the beginning');
  expect(spans.last.end, text.length, reason: 'last span ends at the end');
  for (var i = 1; i < spans.length; i++) {
    expect(spans[i - 1].end, spans[i].start, reason: 'spans tile without gaps at ${spans[i].start}');
  }
}

void main() {
  test('CRLF and tab-terminated fences preserve offsets and following math', () {
    const source = '~~~mermaid\r\nflowchart LR\r\nA --> B\r\n~~~\t\r\nThen ' r'$x$';
    final spans = scanRichSpans(source);
    expectTiles(spans, source);
    expect(spans.whereType<RichDiagram>().single.source, 'flowchart LR\r\nA --> B\r\n');
    expect(spans.whereType<RichMath>().single.tex, 'x');
  });

  test('splits inline and display math out of prose', () {
    const text = r'''Mix $x^2+1$ with

$$x = \frac{-b}{2a}$$

and see \[a+b\].''';
    final spans = scanRichSpans(text);
    expectTiles(spans, text);
    expect(spans, hasLength(7));
    expect(spans[0], isA<RichText>());
    expect(spans[1], isA<RichMath>());
    final inline = spans[1] as RichMath;
    expect(inline.tex, 'x^2+1');
    expect(inline.display, isFalse);
    final display = spans[3] as RichMath;
    expect(display.tex, r'x = \frac{-b}{2a}');
    expect(display.display, isTrue);
    final bracketed = spans[5] as RichMath;
    expect(bracketed.tex, 'a+b');
    expect(bracketed.display, isTrue);
  });

  test('prices and escaped dollars stay prose', () {
    const text = r'''It costs $5 and $10, or \$x raised.''';
    final spans = scanRichSpans(text);
    expectTiles(spans, text);
    expect(spans, hasLength(1));
    expect(spans.single, isA<RichText>());
    expect((spans.single as RichText).text, 'It costs \$5 and \$10, or \$x raised.');
  });

  test('bare math environments are display math', () {
    const text = r'''\begin{align}
a &= b \\
\end{align}''';
    final spans = scanRichSpans(text);
    expect(spans, hasLength(1));
    final math = spans.single as RichMath;
    expect(math.display, isTrue);
    expect(math.tex, text);
  });

  test('backtick and tilde mermaid fences become diagrams', () {
    const text = r'''Before
```mermaid
flowchart TD
  A --> B
```
Middle $y$
~~~mermaid
stateDiagram-v2
  s1 --> s2
~~~
After''';
    final spans = scanRichSpans(text);
    expectTiles(spans, text);
    final diagrams = spans.whereType<RichDiagram>().toList();
    expect(diagrams, hasLength(2));
    expect(diagrams[0].source, 'flowchart TD\n  A --> B\n');
    expect(diagrams[1].source, 'stateDiagram-v2\n  s1 --> s2\n');
    expect(spans.whereType<RichMath>(), hasLength(1));
  });

  test('non-mermaid code fences stay literal text', () {
    const text = r'''Look
```dart
$x$
```
Done $z$''';
    final spans = scanRichSpans(text);
    expectTiles(spans, text);
    final fence = spans[1] as RichText;
    expect(fence.text, '```dart\n\$x\$\n```\n');
    final math = spans.whereType<RichMath>().single;
    expect(math.tex, 'z');
  });

  test('an unclosed mermaid fence runs to the end', () {
    const text = r'''Intro
~~~mermaid
flowchart LR
  A --> B''';
    final spans = scanRichSpans(text);
    expect(spans, hasLength(2));
    final diagram = spans[1] as RichDiagram;
    expect(diagram.start, 'Intro\n'.length);
    expect(diagram.end, text.length);
    expect(diagram.source, 'flowchart LR\n  A --> B');
  });

  test('code spans and indented code keep their dollars', () {
    const text = r'''Use `$x$` here.

    pay $5

End $y$.''';
    final spans = scanRichSpans(text);
    expect(spans.whereType<RichMath>().single.tex, 'y');
    expect(spans.whereType<RichText>().length, greaterThanOrEqualTo(2));
  });

  test('oversized input falls back to one literal span', () {
    final text = 'x' * 100001;
    final spans = scanRichSpans(text);
    expect(spans, hasLength(1));
    expect(spans.single, isA<RichText>());
    expect((spans.single as RichText).text, text);
  });

  test('an empty string scans to nothing', () {
    expect(scanRichSpans(''), isEmpty);
  });
}
