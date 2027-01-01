import 'dart:convert';
import 'dart:io';

import 'package:canvelis/ai/reference_read.dart';
import 'package:canvelis/ai/visual_proposal.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, EmbedListItem;
import 'package:flutter_test/flutter_test.dart';

const slider = 'max="120"';
const clamp = 'Math.min(rate,120)';
const opening = ' \n<!doctype html>\r\n<html data-example="x>y">';
const closing = '</html> \n';
final code = '$opening<body><input type="range" $slider><p>🫀 manual timing: 120</p>'
    '<style>p{color:blue}</style>${' ' * 600}<script>let pulse=$clamp;</script></body>$closing';

class _Engine extends Fake implements RustEngine {
  String source = code;
  int index = 0;

  @override
  List<EmbedListItem> listEmbeds() => [
    const EmbedListItem(id: 9, name: 'Pulse', floating: true, assetId: 0, kind: EmbedKind.visual,
        damaged: false, layerIndex: 0, layerCount: 1),
  ];

  @override
  (String, int, int) visual(int id) => (source, index, 2);
}

void main() {
  late _Engine engine;
  late NamedReference chip;
  late VisualTransaction tx;
  late String id;
  var active = true;

  void start([String? source]) {
    active = true;
    engine = _Engine()..source = source ?? code;
    chip = NamedReference.capture(engine, 9, 'Pulse', current: () => active);
    final refs = ReferenceRequest([chip], active: () => active);
    id = refs.manifest.single['id']!;
    tx = VisualTransaction(
      id: id, name: 'Pulse', source: engine.source, read: refs.invoke, current: () => active && refs.valid,
    );
  }

  setUp(() => start());

  Map<String, Object> call(String name, Map<String, Object> args) =>
      tx.invoke(name, jsonEncode({'id': id, ...args}));
  Map<String, Object> read(String text) =>
      call('read_reference', {'start': engine.source.indexOf(text), 'length': text.length});
  Map<String, String> change(String before, String after) => {'before': before, 'after': after};
  Map<String, Object> propose(List<Map<String, String>> spans) => call('propose_visual', {'changes': spans});
  List<Map<String, String>> pair(int max) => [
    change(clamp, 'Math.min(rate,$max)'),
    change(slider, 'max="$max"'),
  ];
  VisualProposal preview() {
    read(slider);
    read(clamp);
    expect(propose(pair(180)), {'proposed': true});
    return tx.proposal!;
  }

  final denied = throwsA(ReferenceFailure.denied);
  final stale = throwsA(ReferenceFailure.stale);
  final limit = throwsA(ReferenceFailure.limit);

  Map<String, Object> exact(String query) => call('find_read_reference', {'query': query});

  test('explicit literal reads only the exact match and still requires review', () {
    expect(exact(slider), {'text': slider});
    expect(tx.proposal, isNull);
    propose([change(slider, 'max="180"')]);
    expect(tx.confirm(tx.proposal!), code.replaceFirst(slider, 'max="180"'));
    start();
    exact(slider);
    expect(() => propose([change('$slider>', 'other')]), denied);
  });

  test('missing, masked, duplicate and overlapping literals give no read grant', () {
    for (final (extra, query) in [('aaaa', 'aaa'), (slider, slider), ('/archive/secret', 'secret'), ('', 'absent')]) {
      start(code.replaceFirst('manual', extra));
      expect(exact(query), isNot(contains('text')));
      expect(() => propose([change(slider, 'other')]), denied);
    }
    start();
    expect(exact('120'), isNot(contains('text')));
    expect(() => exact(slider), denied);
    start();
    expect(exact('absent'), {'offsets': <int>[], 'length': code.length});
    expect(() => propose([change(slider, 'other')]), denied);
    start();
    expect(exact('120'), isNot(contains('text')));
    read(slider);
    expect(propose([change(slider, 'other')]), {'proposed': true});
  });

  test('literal reads obey exact arguments, freshness, repair and both call charges', () {
    expect(() => call('find_read_reference', {'query': slider, 'length': 32}), denied);
    start();
    expect(() => exact('a' * 129), denied);
    start();
    expect(() => call('find_read_reference', {'id': 'y' * 24, 'query': slider}), denied);
    start();
    chip.revoke();
    expect(() => exact(slider), stale);
    start();
    tx.repair(preview());
    expect(() => exact(slider), denied);
  });

  test('forged late lookups fail before inspecting the source', () {
    for (final prior in [6, 7]) {
      var inspections = 0;
      final refs = ReferenceRequest([chip], active: () => active);
      id = refs.manifest.single['id']!;
      tx = VisualTransaction(
        id: id, name: 'Pulse', source: code, current: () => refs.valid,
        read: (operation, args) {
          inspections++;
          return refs.invoke(operation, args);
        },
      );
      for (var i = 0; i < prior; i++) {
        read(clamp);
      }
      expect(() => exact(slider), limit);
      expect(inspections, prior);
      expect(tx.valid, isFalse);
    }
    start();
    for (var i = 0; i < 7; i++) {
      read(clamp);
    }
    expect(() => read(slider), limit);
  });

  test('both halves count against the cumulative disclosure limit', () {
    final query = 'a' * 128;
    start(code.replaceFirst('manual', 'b' * 1024 + query));
    for (var i = 0; i < 3; i++) {
      call('search_reference', {'query': 'b' * 128});
    }
    read('b' * 512);
    read('b' * 300);
    expect(() => exact(query), limit);
    expect(tx.valid, isFalse);
  });

  test('revocation after search blocks the read and its proposal', () {
    final refs = ReferenceRequest([chip], active: () => active);
    id = refs.manifest.single['id']!;
    final calls = <String>[];
    tx = VisualTransaction(
      id: id, name: 'Pulse', source: code, current: () => refs.valid,
      read: (operation, args) {
        calls.add(operation);
        final result = refs.invoke(operation, args);
        chip.revoke();
        return result;
      },
    );
    expect(() => exact(slider), stale);
    expect(calls, ['search_reference']);
    expect(tx.valid, isFalse);
  });

  test('review contains only accepted changes and retires them on cancellation', () {
    String fixture(String name) => File('test/fixtures/visual/edit/$name.html').readAsStringSync();
    for (final (file, before) in [('slider', slider), ('volume', 'max="100"')]) {
      start(fixture(file));
      read(before);
      propose([change(before, 'max="180"')]);
      expect(tx.changes, [(before, 'max="180"')]);
      expect(tx.proposal!.code, fixture(file).replaceFirst(before, 'max="180"'));
      tx.cancel();
      expect(tx.changes, isEmpty);
    }
    start(fixture('twin-sliders'));
    read(slider);
    expect(() => propose([change(slider, 'max="180"')]), denied);
    expect(tx.changes, isEmpty);
  });

  test('search, two distant reads and one local confirmation preserve unrelated bytes', () {
    expect(tx.manifest, [{'id': id, 'name': 'Pulse', 'type': 'visual'}]);
    expect(VisualTransaction.tools.map((tool) => tool['name']),
        ['search_reference', 'read_reference', 'find_read_reference', 'propose_visual']);
    expect(call('search_reference', {'query': slider})['offsets'], [code.indexOf(slider)]);
    final reviewed = preview();
    final expected = code.replaceFirst(slider, 'max="180"').replaceFirst(clamp, 'Math.min(rate,180)');
    expect(utf8.encode(reviewed.code), utf8.encode(expected));
    expect(tx.confirm(reviewed), expected);
    expect(engine.source, code);
    expect(() => tx.confirm(reviewed), stale);
  });

  test('repair uses original spans in either order and retires the failed preview', () {
    final failed = preview();
    tx.repair(failed);
    expect(tx.proposal, isNull);
    propose(pair(200).reversed.toList());
    final repaired = tx.proposal!;
    expect(repaired.code, contains('max="200"'));
    expect(repaired.code, contains('Math.min(rate,200)'));
    expect(() => tx.confirm(failed), stale);
  });

  test('one repaired candidate can be confirmed', () {
    tx.repair(preview());
    propose(pair(200));
    final reviewed = tx.proposal!;
    expect(tx.confirm(reviewed), reviewed.code);
  });

  test('no additional reads, shifted targets or second repair', () {
    tx.repair(preview());
    expect(() => read('manual'), denied);
    start();
    read('manual');
    tx.repair(preview());
    expect(() => propose([change('manual', 'gone')]), denied);
    start();
    tx.repair(preview());
    propose(pair(200));
    expect(() => tx.repair(tx.proposal!), limit);
  });

  test('cancel after preview and during repair prevents late results', () {
    final reviewed = preview();
    tx.cancel();
    expect(() => tx.confirm(reviewed), stale);
    start();
    tx.repair(preview());
    tx.cancel();
    expect(() => propose(pair(200)), stale);
  });

  test('manual change, version change, revocation and transient loss latch', () {
    for (final invalidate in [
      () => engine.source = '$code ',
      () => engine.index++,
      () => chip.revoke(),
      () => active = false,
    ]) {
      start();
      final reviewed = preview();
      invalidate();
      expect(tx.valid, isFalse);
      active = true;
      engine.source = code;
      engine.index = 0;
      expect(() => tx.confirm(reviewed), stale);
    }
  });

  test('confirmation and repair acceptance recheck without polling', () {
    final reviewed = preview();
    engine.source = '$code ';
    expect(() => tx.confirm(reviewed), stale);
    start();
    tx.repair(preview());
    chip.revoke();
    expect(() => propose(pair(200)), stale);
  });

  test('a match, a partial read or a masked read cannot authorize a replacement', () {
    call('search_reference', {'query': slider});
    read(clamp);
    expect(() => propose(pair(180)), denied);
    start();
    read('max=');
    expect(() => propose([change(slider, 'max="180"')]), denied);
    start(code.replaceFirst('manual', '/archive/document'));
    expect(read('/archive/document')['text'], ' ' * '/archive/document'.length);
    expect(() => propose([change('/archive/document', 'published')]), denied);
  });

  test('ambiguous or overlapping spans fail as a batch', () {
    start(code.replaceFirst(slider, '$slider><input type="range" $slider'));
    read(slider);
    read(clamp);
    expect(() => propose(pair(180)), denied);
    start();
    read(slider);
    expect(() => propose([change(slider, 'max="180"'), change('max=', 'min=')]), denied);
  });

  test('reject foreign IDs, duplicate decoded keys and surplus fields', () {
    expect(() => call('read_reference', {'id': 'x' * 24, 'start': 1, 'length': 1}), denied);
    start();
    read(slider);
    final raw = '{"id":"$id","changes":[{"before":"max=","befor\\u0065":"max=","after":"min="}]}';
    expect(() => tx.invoke('propose_visual', raw), denied);
    start();
    read(slider);
    expect(() => propose([{'before': slider, 'after': 'x', 'offset': '0'}]), denied);
    start();
    read(slider);
    expect(() => call('propose_visual', {'id': 'y' * 24, 'changes': [change(slider, 'x')]}), denied);
  });

  test('wrapper, reconstructed wrapper and full replacements are refused', () {
    read('data-example');
    expect(() => propose([change('data-example', 'lang')]), denied);
    start();
    read(slider);
    expect(() => propose([change(slider, '<html>rewrite</html>')]), denied);
    start('<html><p>blue</p></html>');
    read('<p>blue</p>');
    expect(() => propose([change('<p>blue</p>', '<p>red</p>')]), denied);
    start('<html><p>blue</p><htX> tail unchanged</html>');
    read('X');
    expect(() => propose([change('X', 'ml')]), denied);
  });

  test('call and byte ceilings include retries', () {
    for (var i = 0; i < 5; i++) {
      call('search_reference', {'query': 'unknown'});
    }
    final reviewed = preview();
    expect(() => tx.repair(reviewed), limit);
    start();
    read(slider);
    expect(() => propose([change(slider, 'é' * 513)]), limit);
    start();
    expect(() => tx.invoke('read_reference', ' ' * 16385), limit);
  });
}
