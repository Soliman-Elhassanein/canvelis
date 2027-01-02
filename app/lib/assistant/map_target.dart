import 'dart:convert';

import '../ai/service.dart';
import '../canvas/app/canvas_session.dart';
import '../canvas/app/map_registry.dart';
import '../canvas/app/map_requests.dart';
import 'map_goal.dart';
import 'map_request.dart';

abstract interface class MapTarget {
  factory MapTarget(MapRegistry registry, bool Function() current, {MapSelection? branch, String? label, String? Function()? mapTitle}) = _Focus;

  String get label;
  bool get hasBranch;
  bool current();
  List<String>? get headings;
  MapTurn begin(MapGoal goal, String question);
}

abstract interface class MapTurn {
  MapRequest get request;
  MapPreview? get native;
  MapStatus? get refusal;
  String preview(String changes);
  bool apply();
  MapTarget? get followUp;
  void close();
}

final class _Focus implements MapTarget {
  _Focus(this.registry, this.active, {this.branch, String? label, this.mapTitle}) : _initialLabel = label;

  final MapRegistry registry;
  final bool Function() active;
  final MapSelection? branch;
  final String? _initialLabel;
  final String? Function()? mapTitle;

  @override
  String get label {
    final selected = branch;
    if (selected == null) return _initialLabel ?? 'New mind map';
    final initial = _initialLabel;
    if (!current()) return initial ?? 'Mind map';
    final client = registry.open({MapGrant.read}, branch: selected);
    try {
      final heading = client.call(readBranch, ()).value?.heading;
      if (heading == null) return initial ?? 'Mind map';
      final title = heading.isEmpty ? '#${selected.topic}' : heading;
      if (selected.topic == 1) return 'Map · $title #${selected.map}';
      final root = mapTitle?.call();
      if (root != null) return 'Branch · $title · $root #${selected.map}/${selected.topic}';
      return 'Branch · $title #${selected.map}/${selected.topic}';
    } finally {
      client.close();
    }
  }

  @override
  bool get hasBranch => branch != null;

  @override
  bool current() => registry.session.open && active();

  @override
  List<String>? get headings {
    if (!hasBranch || !current()) return null;
    MapTurn? turn;
    try {
      turn = begin(MapGoal.read, '');
      return turn.request.headings;
    } on AiFault {
      return null;
    } finally {
      turn?.close();
    }
  }

  @override
  MapTurn begin(MapGoal goal, String question) {
    if (!current()) throw AiFault.referenceChanged;
    final operation = switch (goal) {
      MapGoal.create => createMap,
      MapGoal.edit => changeTopics,
      MapGoal.remove => removeTopic,
      MapGoal.read => readBranch,
      _ => throw AiFault.referenceUnavailable,
    };
    final useSource = goal == MapGoal.create && asksForMapSource(question);
    if (useSource && branch == null) throw AiFault.referenceChanged;
    final client = registry.open(
      {...operation.needs, if (useSource) MapGrant.read},
      branch: goal == MapGoal.create && !useSource ? null : branch,
    );
    try {
      final available = client.discover();
      if (!available.contains(operation)) {
        if (goal != MapGoal.create && !available.contains(readBranch)) throw AiFault.referenceChanged;
        throw AiFault.referenceUnavailable;
      }
      return _Turn(this, client, goal, question, operation, useSource);
    } catch (_) {
      client.close();
      rethrow;
    }
  }
}

final class _Turn implements MapTurn {
  _Turn(this.focus, this.client, this.goal, this.question, MapOperation operation, bool useSource) {
    final rows = <List<Object?>>[];
    void visit(MapBranch branch, int? parent) {
      final id = topics.length + 1;
      topics[id] = branch;
      rows.add([id, parent, branch.heading, branch.collapsed]);
      for (final child in branch.children) {
        visit(child, id);
      }
    }

    if (goal != MapGoal.create || useSource) {
      final root = client.call(readBranch, ()).value;
      if (root == null) throw AiFault.referenceChanged;
      visit(root, null);
    }
    final branch = goal == MapGoal.create ? null : jsonEncode(rows);
    if (useSource) topics.clear();
    bool current() => focus.current() && client.find(operation.id, operation.version).value == operation &&
        (!useSource || client.find(readBranch.id, readBranch.version).value == readBranch);
    intent = MapRequest(branch, current).intent(question);
    if (goal == MapGoal.edit && RegExp(r'\brename\b', caseSensitive: false).hasMatch(mapInstruction(question)) &&
        !intent.actions.contains('rename')) {
      throw AiFault.malformed;
    }
    if ((goal == MapGoal.remove) != intent.actions.contains('delete')) throw AiFault.malformed;
    if (goal == MapGoal.edit && intent.actions.length == 1 && intent.actions.first == 'add') {
      final addition = mapAddition(question);
      if (addition == null) throw AiFault.referenceChanged;
      parent = _parent(addition.destination, topics);
      literal = addition.literal;
      single = addition.single;
    }
    request = MapRequest(
      branch,
      current,
      readOnly: goal == MapGoal.read,
      source: useSource ? jsonEncode(rows) : null,
      review: goal == MapGoal.read ? null : preview,
      onlyTopic: intent.exact?.$1 ?? parent,
    );
  }

  final _Focus focus;
  final MapClient client;
  final MapGoal goal;
  final String question;
  final topics = <int, MapBranch>{};
  late final MapIntent intent;
  int? parent;
  String? literal;
  bool single = false;
  @override
  late final MapRequest request;
  @override
  MapPreview? native;
  @override
  MapStatus? refusal;
  @override
  MapTarget? followUp;

  @override
  String preview(String changes) {
    if (!request.current()) throw AiFault.referenceChanged;
    final rows = jsonDecode(changes) as List;
    if (rows.isEmpty || rows.length > mostDraftTopics || goal == MapGoal.read) throw AiFault.malformed;
    if (single && rows.length != 1 || literal != null && rows.single[2] != literal) throw AiFault.malformed;
    final count = intent.exact == null && literal == null ? _count(mapInstruction(question)) : null;
    final creating = goal == MapGoal.create;
    final direct = count?.children == true;
    if (count != null && rows.length != count.number + (creating && direct ? 1 : 0)) throw AiFault.malformed;
    final steps = <TopicChange>[];
    final children = <int, List<int>>{};
    for (final (index, row) in rows.indexed) {
      final action = row[0] as String;
      final target = row[1] as int;
      final heading = row[2] as String;
      if (!intent.actions.contains(action) || heading.trim().isEmpty || utf8.encode(heading).length > 256 ||
          intent.exact != null && (rows.length != 1 || (target, heading) != intent.exact)) {
        throw AiFault.malformed;
      }
      if (creating && index == 0) {
        if (action != 'root' || target != 0) throw AiFault.malformed;
      } else if (target < 0) {
        if (action != 'add' || -target > index || direct && (!creating || target != -1) ||
            rows[-target - 1][0] == 'rename') {
          throw AiFault.malformed;
        }
        (children[-target - 1] ??= []).add(index);
        if (!creating) steps.add(TopicChange.addUnder(-target, heading));
      } else {
        final topic = topics[target];
        if (topic == null || action == 'root' || parent != null && target != parent) throw AiFault.malformed;
        if (action == 'add') steps.add(TopicChange.add(topic, heading));
        if (action == 'rename') steps.add(TopicChange.rename(topic, heading));
      }
    }

    MapDraft draft(int index) => MapDraft(rows[index][2] as String, [
      for (final child in children[index] ?? const <int>[]) draft(child),
    ]);
    final result = switch (goal) {
      MapGoal.create => client.call(createMap, CreateMap(draft(0))),
      MapGoal.remove => client.call(removeTopic, RemoveTopic(topics[intent.exact!.$1]!)),
      MapGoal.edit => client.call(changeTopics, ChangeTopics(steps)),
      _ => throw AiFault.malformed,
    };
    if (result.status == MapStatus.invalid) throw AiFault.malformed;
    if (result.value == null) {
      refusal = result.status;
      throw AiFault.referenceChanged;
    }
    native = result.value;
    return switch (goal) {
      MapGoal.create => 'New mind map · ${rows.first[2]}',
      MapGoal.remove => 'Remove “${native!.removed!.heading}”',
      _ => 'Change ${rows.length} ${rows.length == 1 ? 'topic' : 'topics'}',
    };
  }

  @override
  bool apply() {
    final checked = native;
    if (checked == null || !request.current()) return false;
    final root = checked.topics.first.heading;
    final result = focus.registry.session.accept(checked);
    final applied = result.value;
    if (result.status != MapStatus.applied || applied == null) {
      refusal = result.status;
      return false;
    }
    final prior = goal == MapGoal.create ? null : focus.branch;
    followUp = _Focus(
      focus.registry,
      focus.active,
      branch: (map: applied.map, topic: prior?.topic ?? applied.topic),
      mapTitle: prior == null ? null : focus.mapTitle,
      label: prior != null && prior.topic != 1
          ? 'Branch · $root #${applied.map}/${prior.topic}'
          : 'Map · $root #${applied.map}',
    );
    close();
    return true;
  }

  @override
  void close() {
    native?.cancel();
    native = null;
    client.close();
    topics.clear();
  }
}

final _number = RegExp(
  r'\b(a|an|one|two|three|four|five|six|seven|eight|nine|ten|\d+) (?:more |missing |new |direct )?'
  r'(nodes?|topics?|steps?|child(?:ren)?|branch(?:es)?)\b',
);

({int number, bool children})? _count(String question) {
  final match = _number.firstMatch(question.toLowerCase());
  if (match == null) {
    return RegExp(r'\bthe missing step\b', caseSensitive: false).hasMatch(question)
        ? (number: 1, children: false)
        : null;
  }
  const words = ['', 'one', 'two', 'three', 'four', 'five', 'six', 'seven', 'eight', 'nine', 'ten'];
  final token = match[1]!;
  final value = token == 'a' || token == 'an' ? 1 : int.tryParse(token) ?? words.indexOf(token);
  return (number: value, children: match[2]!.startsWith('child') || match[2]!.startsWith('branch'));
}

int _parent(String? destination, Map<int, MapBranch> topics) {
  if (destination == null) return 1;
  final text = destination.trim().toLowerCase();
  if (const {'this', 'it', 'this branch', 'this map', 'this mind map', 'this topic', 'root', 'the root'}.contains(text)) {
    return 1;
  }
  final ordinal = RegExp(r'^(?:the )?(first|second|third|last) (?:branch|child|topic)$').firstMatch(text);
  if (ordinal != null) {
    final children = topics[1]!.children;
    final index = ordinal[1] == 'last' ? children.length - 1 : ['first', 'second', 'third'].indexOf(ordinal[1]!);
    if (index < 0 || index >= children.length) throw AiFault.referenceChanged;
    return topics.keys.singleWhere((id) => topics[id] == children[index]);
  }
  final named = RegExp(r'^(?:(?:the )?(?:branch|topic) )?(?:"([^"]+)"|“([^“”]+)”|([^\s"“”]+))$').firstMatch(text);
  if (named == null) throw AiFault.referenceChanged;
  final name = named[1] ?? named[2] ?? named[3]!;
  final matches = topics.keys.where((id) => topics[id]!.heading.trim().toLowerCase() == name);
  if (matches.length != 1) throw AiFault.referenceChanged;
  return matches.single;
}
