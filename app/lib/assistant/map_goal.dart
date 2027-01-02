enum MapGoal { answer, clarify, read, create, edit, remove }

final _other = RegExp(r'\b(?:mermaid|visuals?|html|svg|flowcharts?|javascript|python|code)\b');
final _map = RegExp(r'\b(?:mind[ -]?map|concept map|native map|map)\b');
final _create = RegExp(r'^(?:make|create|build|draft|generate|draw|design|give|add|insert|start|produce|turn|convert)\b');
final _change = RegExp(r'^(?:add|insert|rename|simplify|expand|extend|grow|change|update|modify|edit|append)\b');
final _topic = RegExp(r'\b(?:branch(?:es)?|nodes?|topics?|child(?:ren)?|steps?|siblings?|leaves|leaf|root)\b');
final _context = RegExp(
  r'\b(?:this|that|my|the|our|selected|current|these) (?:mind[ -]?map|map|branch|nodes?|topics?|children|tree)\b',
);
final _intro = RegExp(
  r'^(?:(?:(?:can|could|would|will) you|please|now|then|i want(?: you to)?|i need) +)+',
  caseSensitive: false,
);
final _question = RegExp(
  r'^(?:explain|describe|what|how|when|why|which|who|where|tell|is|are|does|do|should|help|teach|show me how|summarize)\b',
);
final _quoted = RegExp(r'"[^"\r\n]*"|“[^“”\r\n]*”');
final _negative = RegExp(r"\b(?:leave out|instead of|without|not|never|don['’]t|avoid|exclude|excluding|ignore|omit|except|no)\b");
const _prior = r'\b(?:your|the|that|this|last|previous) (?:last |previous )?(?:answer|response|reply)\b';
final _priorMention = RegExp(_prior);
final _excludedPrior = RegExp(
  r"\b(?:leave out|(?:instead of|without)(?: using)?|exclude|excluding|ignore|omit|avoid|do not use|don['’]t use) "
  '$_prior[.?!]?\$',
);

const _focus = r'(?:(?:this|that|my|our) (?:(?:selected|current) )?|(?:the )?(?:selected|current) )'
    r'(?:mind[ -]?map|map|branch|topic|node|tree)';
final _ambiguousFocus = RegExp(r'\b(?:this|that|my|our) (?:topic|node)\b', caseSensitive: false);
const _newMap = r'(?:(?:a|another|the) )?(?:new )?(?:mind[ -]?map|concept map|native map|map)';
final _read = RegExp(
  '^(?:explain|describe|summarize|read|tell me about|what is in|what is on|what does) $_focus'
  r'(?: show| contain| cover| in brief| in detail)?[?!.]?$',
);

RegExp _sourceRequest(String source, {String suffix = ''}) => RegExp(
  '^(?:(?:make|create|build|draft|generate|draw|design|give|produce|add|insert) (?:me )?$_newMap (?:from|using|based on|of) $source'
  '|(?:turn|convert) $source (?:into|to) $_newMap)'
  r'(?: with (?:one|two|three|four|five|six|seven|eight|nine|ten|\d+) (?:children|child|branches|nodes?|topics?))?'
  '$suffix[?!.]?\$',
  caseSensitive: false,
);

final _mapSource = _sourceRequest(_focus);
final _answerSource = _sourceRequest(_prior, suffix: r'(?: (?:with no|without) (?:dates|names|numbers|examples|links))?');

String mapInstruction(String question) => question.replaceAll(_quoted, ' ');

bool asksForMapSource(String question) =>
    !_ambiguousFocus.hasMatch(question) && _mapSource.hasMatch(question.trim().replaceFirst(_intro, ''));

typedef MapAddition = ({String? literal, String? destination, bool single});

final _grow = RegExp('^(?:grow|extend|expand) $_focus' r'[?!.]?$', caseSensitive: false);
final _addition = RegExp(
  r'^(?:add|insert|append) '
  r'(?:(?:(a|an|the|one|two|three|four|five|six|seven|eight|nine|ten|\d+) )?'
  r'(?:(?:more|missing|new|direct) )?(nodes?|topics?|steps?|child(?:ren)?|branch(?:es)?)'
  r'(?: (?:called |named )?(?=["“]))?|(?=["“]))'
  r'(?:"([^"\r\n]+)"|“([^“”\r\n]+)”)?'
  r'(?: (?:to|under|below|beneath) (.+?))?[?!.]?$',
  caseSensitive: false,
);

MapAddition? mapAddition(String question) {
  final text = question.trim().replaceFirst(_intro, '');
  if (_grow.hasMatch(text) && !_ambiguousFocus.hasMatch(text)) return (literal: null, destination: null, single: false);
  final match = _addition.firstMatch(text);
  if (match == null) return null;
  final literal = match[3] ?? match[4];
  final quantity = match[1]?.toLowerCase();
  final noun = match[2]?.toLowerCase();
  final singular = const {'node', 'topic', 'step', 'child', 'branch'}.contains(noun);
  final one = const {'a', 'an', 'one', '1'}.contains(quantity);
  if (quantity != null && quantity != 'the' && one != singular) return null;
  if (literal != null && (literal.trim() != literal || match[5] == null || noun != null && !singular)) return null;
  return (literal: literal, destination: match[5], single: singular || literal != null);
}

bool asksForPriorAnswer(String question) => _answerSource.hasMatch(question.trim().replaceFirst(_intro, ''));

enum AnswerSource { unspecified, include, exclude, unclear }

AnswerSource answerSource(String question) {
  final text = mapInstruction(question).trim().toLowerCase().replaceAll(RegExp(r'\s+'), ' ');
  if (!_priorMention.hasMatch(text)) {
    return _negative.hasMatch(text) ? AnswerSource.exclude : AnswerSource.unspecified;
  }
  if (asksForPriorAnswer(question)) return AnswerSource.include;
  final exclusion = _excludedPrior.firstMatch(text);
  if (exclusion != null && !_priorMention.hasMatch(text.substring(0, exclusion.start)) &&
      !_negative.hasMatch(text.substring(0, exclusion.start))) {
    return AnswerSource.exclude;
  }
  return AnswerSource.unclear;
}

MapGoal _creation(String text) {
  if (asksForMapSource(text)) return MapGoal.create;
  if (RegExp(r'\bwithout using (?:this|the selected) (?:branch|map)[.!]?$').hasMatch(text) &&
      !RegExp(r'\b(?:from|using|based on)\b').hasMatch(text.split('without').first)) {
    return MapGoal.create;
  }
  if (RegExp('\\b$_focus\\b').hasMatch(text) ||
      RegExp(r'\b(?:from|using|based on) (?:the )?(?:branch|map|tree|topic|node)\b').hasMatch(text)) {
    return MapGoal.clarify;
  }
  return MapGoal.create;
}

MapGoal mapGoal(String question, {bool branch = false, bool newMap = false}) {
  final text = question.trim().toLowerCase().replaceFirst(_intro, '');
  final instruction = mapInstruction(text);
  if (_other.hasMatch(instruction) || RegExp(r"^(?:don['’]t|do not|never|no|hi|hello|hey|good (?:morning|afternoon|evening)|thank you|thanks|show me)\b").hasMatch(text)) {
    return MapGoal.answer;
  }
  if (_read.hasMatch(text)) {
    return branch && !_ambiguousFocus.hasMatch(text) ? MapGoal.read : MapGoal.clarify;
  }
  if (_question.hasMatch(text)) return MapGoal.answer;
  if (RegExp(r'^(?:delete|remove)\b').hasMatch(text)) {
    if (!_topic.hasMatch(text) && !text.contains(RegExp(r'["“]')) && !_context.hasMatch(text)) return MapGoal.answer;
    return branch ? MapGoal.remove : MapGoal.clarify;
  }
  if (RegExp(r'^(?:add|insert|append)\b').hasMatch(text)) {
    if (RegExp(r'^(?:add|insert) (?:a |new |another )?(?:new )?(?:mind[ -]?map|map)\b').hasMatch(text)) {
      return _creation(text);
    }
    if (RegExp(r'\b(?:child process|linked list)\b').hasMatch(instruction)) return MapGoal.answer;
    if (mapAddition(question) != null) return branch ? MapGoal.edit : MapGoal.clarify;
    return _topic.hasMatch(text) || _context.hasMatch(text) || text.contains(RegExp(r'["“]'))
        ? MapGoal.clarify
        : MapGoal.answer;
  }
  if (_create.hasMatch(text) && _map.hasMatch(text) ||
      RegExp(r'^(?:mind[ -]?map|concept map)\b').hasMatch(text) && !text.endsWith('?') ||
      text.startsWith('map ') && (newMap || RegExp(r'^map (?:this|these)\b').hasMatch(text))) {
    return _creation(text);
  }
  if (_grow.hasMatch(text)) {
    return branch && !_ambiguousFocus.hasMatch(text) ? MapGoal.edit : MapGoal.clarify;
  }
  if (_change.hasMatch(text)) {
    if (branch && (text.startsWith('rename ') || RegExp(r'^simplify just this branch[.!]?$').hasMatch(text))) {
      return MapGoal.edit;
    }
    if (_topic.hasMatch(text) || _context.hasMatch(text) || RegExp(r'\b(?:this|that|it)\b').hasMatch(text)) {
      return MapGoal.clarify;
    }
    return MapGoal.answer;
  }
  if (newMap && !text.endsWith('?') && !RegExp(r'^(?:write|translate|calculate|list|compare)\b').hasMatch(text)) {
    return _creation(text);
  }
  return MapGoal.answer;
}
