import 'package:canvelis/assistant/map_goal.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('a focused branch is only a potential source', () {
    for (final question in [
      'Explain how I would create a map',
      'What is a mind map?',
      'Create a new Visual for neural networks',
      'Create a Visual from this branch',
      'Create a Mermaid mind map with two nodes',
      'Who are you?',
      'Do not delete "Water"',
      'Write a poem about trees',
      'Add two numbers',
      'Remove trailing whitespace',
      'Mind map examples?',
      'What does the map function do in Dart?',
      'How do I add a node to the map?',
      'Show me the map',
      'Please do not create a map',
      'Hello!',
      'Thanks',
      'Good morning',
      'What is a mind map? Do not read this branch.',
      'What does my current branch mean in Git?',
      'Explain this branch without reading it',
      'Add a child process in Linux',
      'Add a node to a linked list in Java',
    ]) {
      expect(mapGoal(question, branch: true), MapGoal.answer, reason: question);
      expect(mapGoal(question, newMap: true), MapGoal.answer, reason: question);
    }
    expect(asksForMapSource('Create a map of the tree of life'), isFalse);
    expect(asksForMapSource('Create a map from this selected branch'), isTrue);
    expect(mapGoal('Summarize this selected branch', branch: true), MapGoal.read);
    expect(asksForMapSource('Create a map of Spain without using this branch.'), isFalse);
    expect(asksForMapSource('Create a map from this branch or this tree'), isFalse);
    expect(asksForMapSource('Turn this branch into a mind map'), isTrue);
    expect(mapGoal('Add one child beside "Coach"', branch: true), MapGoal.clarify);
    expect(mapGoal('Add two steps to this map', branch: true), MapGoal.edit);
    expect(mapGoal('Add "Tickets" under "Coach"', branch: true), MapGoal.edit);
    expect(asksForPriorAnswer('Create a map of Spain without using the last answer.'), isFalse);
    expect(asksForPriorAnswer('Create a map from the last answer'), isTrue);
    expect(asksForPriorAnswer('Create a map from the last answer with no dates'), isTrue);
    expect(asksForPriorAnswer('Create a map of Spain. Leave out the last answer.'), isFalse);
    expect(asksForPriorAnswer('Create a map of Spain instead of using the last answer.'), isFalse);
    expect(answerSource('Create a map from the last answer. Leave out the last answer.'), AnswerSource.unclear);
    expect(answerSource('Create a map of Spain. Do not leave out the last answer.'), AnswerSource.unclear);
    expect(answerSource('Create a map titled "The last answer"'), AnswerSource.unspecified);
    expect(asksForMapSource('Create a map from this selected node with two children'), isTrue);
    for (final question in ['Turn this topic into a mind map', 'Create a map from this node with two children']) {
      expect(mapGoal(question, branch: true), MapGoal.clarify);
      expect(asksForMapSource(question), isFalse);
    }
    expect(asksForMapSource('Add a new mind map from this branch'), isTrue);
    expect(asksForMapSource('Create a map from this branch with two children'), isTrue);
    expect(mapGoal('Create a map from this branch or that map', branch: true), MapGoal.clarify);
    expect(mapGoal('Explain this topic', branch: true), MapGoal.clarify);
    expect(mapGoal('Add "Code" under "Coach"', branch: true), MapGoal.edit);
    expect(mapGoal('Add two children named "Tickets" under "Coach"', branch: true), MapGoal.clarify);
    expect(mapGoal('Explain this branch', branch: true), MapGoal.read);
    expect(mapGoal('Add a child'), MapGoal.clarify);
    expect(mapGoal('Can you modify this?', branch: true), MapGoal.clarify);
    expect(mapGoal('Add one missing step to the second branch', branch: true), MapGoal.edit);
    expect(mapGoal('Remove topic “Water”', branch: true), MapGoal.remove);
    for (final question in [
      'Create a mind map with two nodes as a test',
      'Can you make me a new mindmap with two children?',
      'Mind map of Europe',
      'Map these concepts',
    ]) {
      expect(mapGoal(question), MapGoal.create);
      expect(mapGoal(question, branch: true), MapGoal.create);
    }
  });
}
