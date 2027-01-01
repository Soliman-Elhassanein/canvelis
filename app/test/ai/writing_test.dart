import 'package:canvelis/ai/writing.dart';
import 'package:canvelis/canvas/render/text_marks.dart' show parseImageLine, referencedAssetIds;
import 'package:test/test.dart';

WritingTarget target(String source, int start, int end, {bool current = true}) => WritingTarget(
      name: 'Text box · selection',
      source: source,
      start: start,
      end: end,
      current: () => current,
    );

void main() {
  test('writing cannot hide, expose or duplicate a picture', () {
    for (final apply in WritingApply.values) {
      for (final answer in ['~~~', '![alt](asset:3)', '~~~\n![alt](asset:3)\n~~~']) {
        const source = 'before\n![alt](asset:3)\nafter';
        expect(writingProposal(target: target(source, 0, 6), apply: apply, answer: answer, most: 200),
            isA<WritingRefused>());
      }
      const hidden = 'before\n~~~\n![alt](asset:3)\n~~~';
      expect(writingProposal(target: target(hidden, 0, 6), apply: apply, answer: '~~~', most: 200),
          isA<WritingRefused>());
    }
  });

  test('a question offers one writing action around the selected excerpt', () {
    expect(
      writingQuestion(WritingAction.explain, '', excerpt: 'the heart has four chambers'),
      'Explain this text.\n\nthe heart has four chambers',
    );
    expect(
      writingQuestion(WritingAction.shorten, 'Keep three points.', excerpt: 'long text'),
      'Shorten this text, Keep three points.\n\nlong text',
    );
    expect(writingQuestion(WritingAction.translate, '.', excerpt: 'bonjour'), 'Translate this text.\n\nbonjour');
  });

  test('a direction keeps its words and drops only trailing marks', () {
    expect(writingDirection(' to French. '), 'to French');
    expect(writingDirection('into German'), 'into German');
    expect(writingDirection('.'), '');
    expect(writingDirection(' 。 '), '');
  });

  test('a question names a reference instead of sending its text', () {
    final question = writingQuestion(WritingAction.explain, '', reference: 'Heart.pdf · p. 4 · text');
    expect(question, 'Explain the “Heart.pdf · p. 4 · text” reference.');
    expect(question.contains('Heart'), isTrue);
  });

  test('a target only exposes a range that lies inside its source', () {
    expect(target('abc def', 4, 7).excerpt, 'def');
    expect(target('abc def', 0, 3).fault, isNull);
    expect(target('abc def', 4, 4).fault, WritingFault.empty);
    expect(target('abc   ', 3, 6).fault, WritingFault.empty);
    expect(target('abc def', 0, 99).fault, WritingFault.outside);
    expect(target('abc def', -1, 2).fault, WritingFault.outside);
    expect(target('', 0, 0).fault, WritingFault.outside);
  });

  test('replacing a range swaps only the confirmed selection', () {
    final result = writingEdit(
      captured: 'abc def ghi',
      current: 'abc def ghi',
      start: 4,
      end: 7,
      answer: 'DELT',
      apply: WritingApply.replaceRange,
      most: 100,
    );
    expect((result as WritingChanged).text, 'abc DELT ghi');
  });

  test('inserting below puts the answer on its own line under the selection', () {
    final middle = writingEdit(
      captured: 'one two\nthree',
      current: 'one two\nthree',
      start: 4,
      end: 7,
      answer: 'TWO',
      apply: WritingApply.insertBelow,
      most: 100,
    ) as WritingChanged;
    expect(middle.text, 'one two\nTWO\nthree');

    final trailing = writingEdit(
      captured: 'one\ntwo',
      current: 'one\ntwo',
      start: 4,
      end: 7,
      answer: 'THREE',
      apply: WritingApply.insertBelow,
      most: 100,
    ) as WritingChanged;
    expect(trailing.text, 'one\ntwo\nTHREE');
  });

  test('a changed source, empty range or empty answer is refused as stale', () {
    WritingResult edit(String captured, String current, int start, int end, String answer) => writingEdit(
          captured: captured,
          current: current,
          start: start,
          end: end,
          answer: answer,
          apply: WritingApply.replaceRange,
          most: 100,
        );

    expect(edit('abc', 'abd', 0, 3, 'x'), isA<WritingRefused>());
    expect((edit('abc', 'abd', 0, 3, 'x') as WritingRefused).refusal, WritingRefusal.stale);
    expect(edit('abc', 'abc', 1, 1, 'x'), isA<WritingRefused>());
    expect(edit('abc', 'abc', 0, 3, '  '), isA<WritingRefused>());
    expect(edit('abc', 'abc', 0, 4, 'x'), isA<WritingRefused>());
  });

  test('a replacement that cuts a protected picture line is refused, whole lines are not', () {
    const source = 'before\n![alt](asset:3)\nafter';
    WritingResult edit(int start, int end) => writingEdit(
          captured: source,
          current: source,
          start: start,
          end: end,
          answer: 'x',
          apply: WritingApply.replaceRange,
          most: 100,
          protected: const [(7, 22)],
        );

    expect(edit(7, 22), isA<WritingChanged>());
    expect((edit(7, 15) as WritingRefused).refusal, WritingRefusal.cut);
    expect((edit(12, 24) as WritingRefused).refusal, WritingRefusal.cut);
  });

  test('inserting below never cuts a protected line even when the range touches it', () {
    const source = 'before\n![alt](asset:3)\nafter';
    final result = writingEdit(
      captured: source,
      current: source,
      start: 8,
      end: 12,
      answer: 'note',
      apply: WritingApply.insertBelow,
      most: 100,
      protected: const [(7, 22)],
    ) as WritingChanged;
    expect(result.text, 'before\n![alt](asset:3)\nnote\nafter');
  });

  test('inserting below anchors to the final selected line', () {
    final first = writingEdit(
      captured: 'one\ntwo\nthree',
      current: 'one\ntwo\nthree',
      start: 0,
      end: 4,
      answer: 'note',
      apply: WritingApply.insertBelow,
      most: 100,
    ) as WritingChanged;
    expect(first.text, 'one\nnote\ntwo\nthree');
  });

  test('a replacement that detaches an outside picture line is refused, whole anchors are kept', () {
    const source = 'before\n![alt](asset:3)\nafter';
    final cut = writingEdit(
      captured: source,
      current: source,
      start: 0,
      end: 7,
      answer: 'x',
      apply: WritingApply.replaceRange,
      most: 100,
    ) as WritingRefused;
    expect(cut.refusal, WritingRefusal.cut);
    final kept = writingEdit(
      captured: source,
      current: source,
      start: 0,
      end: 7,
      answer: 'x\n',
      apply: WritingApply.replaceRange,
      most: 100,
    ) as WritingChanged;
    expect(kept.text, 'x\n![alt](asset:3)\nafter');
    expect(parseImageLine(kept.text.split('\n')[1])?.assetId, 3);
    expect(referencedAssetIds(kept.text, owned: const [3]), [3]);
  });

  test('a replacement keeps the separator before an untouched picture line', () {
    const source = '![a](asset:1)\nbefore';
    final cut = writingEdit(
      captured: source,
      current: source,
      start: 13,
      end: 20,
      answer: 'x',
      apply: WritingApply.replaceRange,
      most: 100,
    ) as WritingRefused;
    expect(cut.refusal, WritingRefusal.cut);
  });

  test('an answer that changes nothing is refused before confirmation', () {
    final same = writingEdit(
      captured: 'abc def',
      current: 'abc def',
      start: 4,
      end: 7,
      answer: 'def',
      apply: WritingApply.replaceRange,
      most: 100,
    ) as WritingRefused;
    expect(same.refusal, WritingRefusal.same);
  });

  test('a question may carry a draft against the selected excerpt', () {
    expect(writingDraftQuestion('What does this mean? ', 'heart'), 'What does this mean?\n\nheart');
  });

  test('an answer that would overflow the target is refused as full', () {
    final result = writingEdit(
      captured: 'abc',
      current: 'abc',
      start: 0,
      end: 3,
      answer: 'abcdef',
      apply: WritingApply.replaceRange,
      most: 5,
    );
    expect((result as WritingRefused).refusal, WritingRefusal.full);
  });

  test('refusals explain themselves beside the noun they name', () {
    expect(writingRefusalMessage(WritingRefusal.stale, 'page'), contains('changed'));
    expect(writingRefusalMessage(WritingRefusal.full, 'page'), contains('full'));
    expect(writingRefusalMessage(WritingRefusal.cut, 'page'), contains('whole'));
    expect(writingRefusalMessage(WritingRefusal.same, 'page'), contains('unchanged'));
  });
}
