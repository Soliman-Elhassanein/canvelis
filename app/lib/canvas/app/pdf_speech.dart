const _longestPart = 1000;

List<String> speechParts(String text) {
  final plain = text.replaceAll(RegExp(r'\s+'), ' ').trim();
  final parts = <String>[];
  for (var sentence in plain.split(RegExp(r'(?<=[.!?؟。！？])\s+'))) {
    while (sentence.length > _longestPart) {
      final space = sentence.lastIndexOf(' ', _longestPart);
      final cut = space > 0 ? space : _longestPart;
      parts.add(sentence.substring(0, cut));
      sentence = sentence.substring(cut).trimLeft();
    }
    if (_spoken.hasMatch(sentence)) parts.add(sentence);
  }
  return parts;
}

final _spoken = RegExp(r'[\p{L}\p{N}]', unicode: true);
final _arabic = RegExp(r'\p{Script=Arabic}', unicode: true);
final _letter = RegExp(r'\p{L}', unicode: true);

String? speechLanguage(String text) =>
    _arabic.allMatches(text).length * 2 > _letter.allMatches(text).length ? 'ar-SA' : null;
