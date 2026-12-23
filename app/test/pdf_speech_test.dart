import 'package:canvelis/canvas/app/pdf_speech.dart';
import 'package:test/test.dart';

void main() {
  test('text is read a sentence at a time, and long ones break between words', () {
    expect(speechParts('One line\nand  more. Is it?\n\n*** Yes!'), ['One line and more.', 'Is it?', '*** Yes!']);
    expect(speechParts(' \n… '), isEmpty);
    final long = speechParts('${'word ' * 450}end.');
    expect(long.every((part) => part.length <= 1000 && !part.startsWith(' ')), isTrue);
    expect(long.join(' '), '${'word ' * 450}end.');
    expect(speechParts('x' * 2500).map((part) => part.length), [1000, 1000, 500]);
  });

  test('Arabic text asks for an Arabic voice, and other text for the device voice', () {
    expect(speechLanguage('هذا كتاب عن Linux.'), 'ar-SA');
    expect(speechLanguage('The word كتاب means book.'), isNull);
    expect(speechLanguage('1984.'), isNull);
  });
}
