import 'dart:convert';
import 'dart:typed_data';

import 'package:canvelis/ai/reference_read.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, EmbedListItem, TextEmbed, TypedPageOut;
import 'package:flutter_test/flutter_test.dart';

class _Engine extends Fake implements RustEngine {
  _Engine(this.kind, this.text);

  final EmbedKind kind;
  String text;

  @override
  List<EmbedListItem> listEmbeds() => [
    for (final id in [25001, 25002])
      EmbedListItem(id: id, name: 'Pulse', floating: true, assetId: 33333, kind: kind, damaged: false, layerIndex: 0, layerCount: 2),
  ];

  @override
  (String, int, int)? visual(int id) => (id == 25001 ? text : 'Other Visual', 1, 1);

  @override
  TextEmbed? textEmbed(int id) => TextEmbed(text: text, color: 0, size: 14, wrap: 0, stamp: 1);

  @override
  TypedPageOut? typedPage(int id) => TypedPageOut(text: text, images: Uint32List.fromList([33333]), stamp: 1);
}

void main() {
  late ReferenceRequest request;
  late String id;

  void select(String text, {EmbedKind kind = EmbedKind.visual, int start = 0, int? end}) {
    final engine = _Engine(kind, text);
    final ref = NamedReference.capture(engine, 25001, 'Pulse', current: () => true, start: start, end: end);
    request = ReferenceRequest([ref], active: () => true);
    id = request.manifest.single['id']!;
  }

  Object search(String query) => request.invoke('search_reference', {'id': id, 'query': query})['offsets']!;
  Object read(int start, int length) => request.invoke('read_reference', {'id': id, 'start': start, 'length': length})['text']!;
  final capped = throwsA(ReferenceFailure.limit);
  final denied = throwsA(ReferenceFailure.denied);

  for (final kind in [EmbedKind.pdf, EmbedKind.image, EmbedKind.web, EmbedKind.mindMap, EmbedKind.sound]) {
    test('reject a named $kind even with a matching title', () {
      expect(() => select('Private content', kind: kind), denied);
    });
  }

  test('inline arithmetic and metadata stay searchable', () {
    const code = '<input max=120><script>let seconds=60/bpm</script>';
    select(code);
    expect(search('60/bpm'), [code.indexOf('60/bpm')]);
    expect(read(0, 15), '<input max=120>');
    select('Ratio 1/2 metadata: value', kind: EmbedKind.text);
    expect(search('1/2'), [6]);
    expect(read(10, 9), 'metadata:');
  });

  for (final quote in ['', '"', "'"]) {
    test('mask complete URI payloads before slicing with delimiter "$quote"', () {
      const data = 'data:text/plain;charset=UTF-8;base64,QUJD';
      const file = 'file:///home/me/key=private.pdf';
      final code = '<img src=$quote$data$quote><a href=$quote$file$quote>Visible surrounding words</a>';
      select(code);
      expect(search('QUJD'), isEmpty);
      expect(search('private.pdf'), isEmpty);
      expect(search('Visible'), [code.indexOf('Visible')]);
      expect(read(code.indexOf('QUJD'), 4), '    ');
      expect(read(code.indexOf('private.pdf'), 11), ' ' * 11);
      select(code, start: code.indexOf('QUJD'));
      expect(search('QUJD'), isEmpty);
      expect(search('private.pdf'), isEmpty);
      expect(read(0, 4), '    ');
      select(code, start: code.indexOf('private.pdf'));
      expect(read(0, 11), ' ' * 11);
    });
  }

  for (final path in [
    '"/home/me/key=private.pdf"',
    "'/home/My Notes/private.pdf'",
    r'"C:\My Notes\key=private.pdf"',
    r"'d:/My Notes/key=private.pdf'",
    r'"\\server\My Notes\private.pdf"',
    '`~/My Notes/key=private.pdf`',
    '/home/me/key=private.pdf',
    '“/home/My Notes/key=private.pdf”',
    '</home/me/key=private.pdf>',
    r'C:\Notes\key=private.pdf',
  ]) {
    test('mask full path and clipped suffix for $path', () {
      final source = '<img src=$path>Visible surrounding text';
      final suffix = source.indexOf('private.pdf');
      select(source);
      expect(search('private.pdf'), isEmpty);
      expect(search('Notes'), isEmpty);
      expect(search('Visible'), [source.indexOf('Visible')]);
      expect(read(suffix, 11), ' ' * 11);
      select(source, kind: EmbedKind.page, start: suffix);
      expect(search('private'), isEmpty);
      expect(read(0, 11), ' ' * 11);
      expect(search('Visible'), [source.indexOf('Visible') - suffix]);
      expect(() => select(source, kind: EmbedKind.text, start: suffix, end: suffix + 11), denied);
    });
  }

  for (final value in [
    'base /home/me/private.pdf',
    'base /home',
    'width/home/x',
    'base/home/me/key=private.pdf',
  ]) {
    test('mask unquoted script path after an identifier in $value', () {
      final source = '<script>const p = $value; let tail = 3; renderChart(3);</script>';
      final path = value.substring(value.indexOf('/'));
      final offset = source.indexOf(path);
      select(source);
      expect(search('home'), isEmpty);
      expect(search('private.pdf'), isEmpty);
      expect(read(offset, path.length), ' ' * path.length);
      select(source, start: offset + 1);
      expect(search('home'), isEmpty);
      expect(read(0, path.length - 1), ' ' * (path.length - 1));
      expect(search('tail'), [source.indexOf('tail') - offset - 1]);
    });
  }

  test('clipped masked path reads still count toward the whole-source limit', () {
    for (final path in ['/home/me/private.pdf', '/home/me/key=private.pdf']) {
      final source = '<script>const p = base$path; let tail = 3;</script>';
      select(source, start: source.indexOf(path) + 1);
      expect(search('home'), isEmpty);
      if (path.contains('=')) {
        expect(() => read(0, path.length - 1), capped);
      } else {
        expect(read(0, path.length - 1), ' ' * (path.length - 1));
        expect(() => search('tail'), capped);
      }
    }
  });

  test('standalone and compact divisions survive around an unquoted script path', () {
    const source = '<script>let a=60 / bpm; const p=base /home/me/private.pdf; let b=width/height/2;</script>';
    select(source);
    expect(search('private.pdf'), isEmpty);
    for (final expression in ['60 / bpm', 'width/height/2']) {
      final start = source.indexOf(expression);
      expect(search(expression), [start]);
      expect(read(start, expression.length), expression);
    }
  });

  test('chained script division remains available without exposing quoted paths', () {
    const source = '<script>let path="/home/My Notes/key=private.pdf";let ratio=width/height/2;</script>';
    select(source);
    final offset = source.indexOf('width');
    expect(search('private.pdf'), isEmpty);
    expect(search('width/height/2'), [offset]);
    expect(read(offset, 14), 'width/height/2');
  });

  test('keep arithmetic in scripts while hiding strings and path attributes', () {
    const code = '<img src="width/height"><script>let url="https://example.invalid";'
        'let seconds=60 / bpm;let ratio=width/height;'
        'let path="width/height";</script>';
    select(code);
    expect(search('60 / bpm'), [code.indexOf('60 / bpm')]);
    expect(search('width/height'), [code.indexOf('width/height;')]);
    expect(read(code.indexOf('60 / bpm'), 8), '60 / bpm');
    expect(read(code.indexOf('width/height;'), 12), 'width/height');
    select('Before width/height after', kind: EmbedKind.text);
    expect(search('width/height'), isEmpty);
  });

  test('quoted spaces and query separators do not end masking early', () {
    const code = """<a href="FiLe:///home/owner's notes/key=hidden.pdf?name=value">Visible</a>""";
    select(code);
    expect(search('hidden'), isEmpty);
    expect(search('value'), isEmpty);
    expect(search('Visible'), [code.indexOf('Visible')]);
  });

  for (final kind in [EmbedKind.text, EmbedKind.page]) {
    test('preserve surrounding $kind prose and hide path and asset offsets', () {
      const text = r'Before </private.txt> /home/me C:\folder\note asset:33333 after';
      select(text, kind: kind);
      expect(search('private'), isEmpty);
      expect(search('home'), isEmpty);
      expect(search('folder'), isEmpty);
      expect(search('33333'), isEmpty);
      expect(search('after'), [text.indexOf('after')]);
      expect(read(0, 6), 'Before');
      expect(read(9, 7), '       ');
      expect(read(text.indexOf('after'), 5), 'after');
    });
  }

  for (final first in [true, false]) {
    test('positive search and read never reveal the whole source, search first $first', () {
      select('<p>Hi</p>');
      if (first) {
        expect(search('>'), [2, 8]);
        expect(() => read(0, 8), capped);
      } else {
        expect(read(0, 8), '<p>Hi</p');
        expect(() => search('>'), capped);
      }
    });
  }

  test('overlap and repeats preserve useful reads inside UTF-16 selection bounds', () {
    select('out😀abcdout', kind: EmbedKind.page, start: 3, end: 9);
    expect(search('out'), isEmpty);
    expect(search('😀ab'), [0]);
    expect(search('😀ab'), [0]);
    expect(read(0, 5), '😀abc');
    expect(() => read(1, 1), denied);
    expect(() => read(0, 1), denied);
    expect(() => read(5, 2), denied);
    expect(() => search('cd'), capped);
    expect(() => read(5, 1), capped);
    expect(() => select('😀ab', start: 1), denied);
  });

  test('repeat search hits spend the same aggregate budget as reads', () {
    final token = 'x' * 128;
    select('${token * 8} safe tail');
    for (var i = 0; i < 4; i++) {
      expect(search(token), hasLength(8));
    }
    expect(() => read(0, 1), capped);
  });

  test('mask paths before clipping and reject whole-scope matches', () {
    select('pre /private.txt after', kind: EmbedKind.text, start: 5);
    expect(search('private'), isEmpty);
    expect(search('aft'), [12]);
    select('pre only post', start: 4, end: 8);
    expect(() => search('only'), capped);
    expect(() => read(0, 4), capped);
    expect(search('on'), [0]);
  });

  test('duplicate labels retain separate request IDs and stale or revoked chips invalidate the turn', () {
    final engine = _Engine(EmbedKind.visual, 'Secret Visual');
    final refs = [for (final local in [25001, 25002]) NamedReference.capture(engine, local, 'Pulse', current: () => true)];
    final a = ReferenceRequest(refs, active: () => true);
    final b = ReferenceRequest(refs, active: () => true);
    expect(a.manifest.map((m) => m['name']), ['Pulse', 'Pulse']);
    expect(jsonEncode(a.manifest), isNot(contains('Secret')));
    expect(a.manifest.map((m) => m['id']).toSet(), hasLength(2));
    final args = {'id': a.manifest.last['id']!, 'query': 'Other'};
    expect(a.invoke('search_reference', args)['offsets'], [0]);
    expect(() => b.invoke('search_reference', args), denied);
    a.cancel();
    expect(a.valid, isFalse);
    engine.text = 'Changed Visual';
    expect(b.valid, isFalse);
    engine.text = 'Secret Visual';
    expect(b.valid, isFalse);
    final c = ReferenceRequest(refs, active: () => true);
    refs.first.revoke();
    expect(c.valid, isFalse);
  });
}
