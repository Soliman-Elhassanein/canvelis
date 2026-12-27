import 'dart:math' as math;
import 'dart:typed_data';

import 'pdf_marks.dart';

typedef ReadBytes = Uint8List Function(int start, int end);
typedef Inflate = List<int> Function(Uint8List packed);

class PdfCannotAppend implements Exception {
  const PdfCannotAppend(this.reason);

  final String reason;

  @override
  String toString() => 'PdfCannotAppend: $reason';
}

Uint8List pdfAppendix({
  required int originalLength,
  required ReadBytes readOriginal,
  required Inflate inflate,
  required Uint8List before,
  required Uint8List after,
  required List<PdfChange> changes,
}) {
  final old = _Revision.parse(before, originalLength);
  final fresh = _Revision.parse(after, originalLength);
  final detached = <int>{};
  for (final change in changes) {
    if (change.mark.origin case final origin?) {
      final annots = fresh.fields(origin.page)['/Annots'];
      if (annots != null && annots.first != 0x5B) detached.add(_Lexer(annots, 0).number());
      fresh.changeReferences(change);
    }
  }
  for (final number in detached) {
    if (old.objects[number] case final array?) fresh.objects[number] = array;
  }
  final same = fresh.trailer.containsKey('/Encrypt') ? _sameShape : _sameBytes;
  final changed = [
    for (final number in fresh.objects.keys.toList()..sort())
      if (!same(old.objects[number], fresh.objects[number]!)) number,
  ];
  if (changed.isEmpty) return Uint8List(0);

  final previous = _lastSection(originalLength, readOriginal);
  final generations = _generations(previous.offset, originalLength, readOriginal, inflate);
  final out = BytesBuilder(copy: false)..addByte(_lf);
  final offsets = <int, int>{};
  for (final number in changed) {
    final object = fresh.objects[number]!;
    _refuseReused([number, ..._references(_shape(object))], generations);
    offsets[number] = originalLength + out.length;
    out
      ..add(object)
      ..addByte(_lf);
  }
  final section = originalLength + out.length;
  final size = _int(fresh.trailer, '/Size');
  final kept = [
    for (final MapEntry(:key, :value) in fresh.trailer.entries)
      if (!_sectionKeys.contains(key)) '$key ${String.fromCharCodes(value)}',
  ].join(' ');
  _refuseReused(_references(kept), generations);
  if (previous.isTable) {
    out.add(_ascii('${_table(offsets)}trailer\n<<$kept /Size $size /Prev ${previous.offset}>>\n'));
  } else {
    final number = math.max(size, changed.last + 1);
    offsets[number] = section;
    final rows = _rows(offsets);
    out
      ..add(_ascii('$number 0 obj\n<</Type /XRef /W [1 8 2] /Index [${_runs(offsets).map((r) => '${r.first} ${r.length}').join(' ')}] '
          '$kept /Size ${number + 1} /Prev ${previous.offset} /Length ${rows.length}>>\nstream\n'))
      ..add(rows)
      ..add(_ascii('\nendstream\nendobj\n'));
  }
  out.add(_ascii('startxref\n$section\n%%EOF\n'));
  return out.takeBytes();
}

const _lf = 0x0A;
const _sectionKeys = {
  '/Size', '/Prev', '/W', '/Index', '/Type', '/Length', '/Filter', '/DecodeParms', '/XRefStm',
};

Uint8List _ascii(String text) => Uint8List.fromList(text.codeUnits);

bool _sameShape(Uint8List? a, Uint8List b) => a != null && _shape(a) == _shape(b);

String _shape(Uint8List object) {
  final lexer = _Lexer(object, 0);
  final shape = StringBuffer();
  while (lexer.at < object.length) {
    final start = lexer.at;
    switch (object[start]) {
      case 0x28:
        shape.write('(${lexer.literal()})');
      case 0x3C when object.elementAtOrNull(start + 1) != 0x3C:
        lexer.hex();
        shape.write('(${(lexer.at - start - 1) ~/ 2})');
      case final c when _isSpace(c) || _isDelimiter(c) && c != 0x2F && c != 0x3C:
        lexer.at++;
        shape.writeCharCode(c);
      case 0x3C:
        lexer.at += 2;
        shape.write('<<');
      case 0x2F:
        lexer.at++;
        shape.write('/${lexer.word()}');
      default:
        final word = lexer.word();
        shape.write(word);
        if (word == 'stream') {
          shape.write(object.length - lexer.at);
          return shape.toString();
        }
    }
  }
  return shape.toString();
}

Iterable<int> _references(String shape) => _reference.allMatches(shape).map((match) => int.parse(match[1]!));

final _reference = RegExp(r'(\d+)\s+0\s+R\b');

void _refuseReused(Iterable<int> numbers, Map<int, int> generations) {
  for (final number in numbers) {
    if ((generations[number] ?? 0) > 0) throw PdfCannotAppend('object $number has a generation the engine drops');
  }
}

bool _sameBytes(Uint8List? a, Uint8List b) {
  if (a == null || a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

int _int(Map<String, Uint8List> trailer, String key) {
  final value = trailer[key];
  if (value == null) throw PdfCannotAppend('no $key');
  return _Lexer(value, 0).number();
}

List<List<int>> _runs(Map<int, int> offsets) {
  final runs = <List<int>>[];
  for (final number in offsets.keys.toList()..sort()) {
    if (runs.isNotEmpty && runs.last.last + 1 == number) {
      runs.last.add(number);
    } else {
      runs.add([number]);
    }
  }
  return runs;
}

String _table(Map<int, int> offsets) {
  final out = StringBuffer('xref\n');
  for (final run in _runs(offsets)) {
    out.write('${run.first} ${run.length}\n');
    for (final number in run) {
      out.write('${'${offsets[number]}'.padLeft(10, '0')} 00000 n \n');
    }
  }
  return out.toString();
}

Uint8List _rows(Map<int, int> offsets) {
  final numbers = offsets.keys.toList()..sort();
  final rows = ByteData(numbers.length * 11);
  for (final (i, number) in numbers.indexed) {
    final offset = offsets[number]!;
    rows
      ..setUint8(i * 11, 1)
      ..setUint32(i * 11 + 1, offset ~/ 0x100000000)
      ..setUint32(i * 11 + 5, offset % 0x100000000);
  }
  return rows.buffer.asUint8List();
}

({int offset, bool isTable}) _lastSection(int length, ReadBytes read) {
  for (var window = 4096; ; window *= 8) {
    final start = math.max(0, length - window);
    final text = String.fromCharCodes(read(start, length));
    for (final match in _sectionEnd.allMatches(text).toList().reversed) {
      final offset = int.parse(match[1]!);
      if (offset >= start + match.start) continue;
      final head = String.fromCharCodes(read(offset, math.min(length, offset + 32)));
      if (head.startsWith('xref')) return (offset: offset, isTable: true);
      if (_objectHead.hasMatch(head)) return (offset: offset, isTable: false);
    }
    if (start == 0) throw const PdfCannotAppend('no usable cross-reference section');
  }
}

final _sectionEnd = RegExp(r'startxref\s+(\d{1,15})\s+%%EOF');
final _objectHead = RegExp(r'^\d+\s+\d+\s+obj');

typedef _Entry = ({int number, bool inUse, int offset, int generation});
typedef _Section = ({List<_Entry> entries, Map<String, Uint8List> trailer});

Map<int, int> _generations(int last, int length, ReadBytes read, Inflate inflate) {
  final generations = <int, int>{};
  final waiting = [last];
  final seen = <int>{};
  while (waiting.isNotEmpty) {
    final offset = waiting.removeLast();
    if (offset >= length || !seen.add(offset)) throw const PdfCannotAppend('the cross-reference sections do not link up');
    final (:entries, :trailer) = _readSection(offset, length, read, inflate);
    for (final entry in entries) {
      generations.putIfAbsent(entry.number, () => entry.inUse ? entry.generation : 0);
    }
    for (final key in ['/Prev', '/XRefStm']) {
      if (trailer.containsKey(key)) waiting.add(_int(trailer, key));
    }
  }
  return generations;
}

_Section _readSection(int offset, int length, ReadBytes read, Inflate inflate) {
  for (var window = 65536; ; window *= 8) {
    final end = math.min(length, offset + window);
    final lexer = _Lexer(read(offset, end), 0);
    bool cutShort() => lexer.at >= lexer.bytes.length && end < length;
    try {
      final section = _section(lexer, inflate);
      if (!cutShort()) return section;
    } on PdfCannotAppend {
      if (!cutShort()) rethrow;
    }
  }
}

List<int> _noInflate(Uint8List _) => throw const PdfCannotAppend('the engine packed its cross-reference section');

_Section _section(_Lexer lexer, Inflate inflate) {
  final entries = <_Entry>[];
  if (lexer.skipWord('xref')) {
    while (!lexer.skipWord('trailer')) {
      final first = lexer.number();
      final count = lexer.number();
      for (var i = 0; i < count; i++) {
        final offset = lexer.number();
        final generation = lexer.number();
        entries.add((number: first + i, inUse: lexer.word() == 'n', offset: offset, generation: generation));
      }
    }
    return (entries: entries, trailer: lexer.dictionary());
  }
  lexer
    ..number()
    ..number()
    ..word();
  final trailer = lexer.dictionary();
  final widths = _numbers(trailer, '/W');
  if (widths.length != 3) throw const PdfCannotAppend('unknown cross-reference widths');
  final width = widths[0] + widths[1] + widths[2];
  final rows = _unpacked(lexer.stream(_int(trailer, '/Length')), trailer, width, inflate);
  final runs = trailer.containsKey('/Index') ? _numbers(trailer, '/Index') : [0, _int(trailer, '/Size')];
  var at = 0;
  int field(int width) {
    var value = 0;
    for (var i = 0; i < width; i++) {
      value = value * 256 + rows[at++];
    }
    return value;
  }

  for (var run = 0; run + 1 < runs.length; run += 2) {
    for (var i = 0; i < runs[run + 1] && at + width <= rows.length; i++) {
      final type = widths[0] == 0 ? 1 : field(widths[0]);
      final offset = field(widths[1]);
      entries.add((number: runs[run] + i, inUse: type == 1, offset: offset, generation: field(widths[2])));
    }
  }
  return (entries: entries, trailer: trailer);
}

Uint8List _unpacked(Uint8List data, Map<String, Uint8List> trailer, int width, Inflate inflate) {
  final filter = trailer['/Filter'];
  if (filter == null) return data;
  if (!_onlyFlate.hasMatch(String.fromCharCodes(filter))) throw const PdfCannotAppend('unknown cross-reference packing');
  final flat = Uint8List.fromList(inflate(data));
  final how = String.fromCharCodes(trailer['/DecodeParms'] ?? Uint8List(0));
  final predictor = int.parse(_predictor.firstMatch(how)?[1] ?? '1');
  if (predictor == 1) return flat;
  if (predictor < 10) throw const PdfCannotAppend('unknown cross-reference packing');
  final rows = Uint8List(flat.length ~/ (width + 1) * width);
  for (var row = 0; row < rows.length ~/ width; row++) {
    final from = row * (width + 1);
    final to = row * width;
    for (var i = 0; i < width; i++) {
      final left = i > 0 ? rows[to + i - 1] : 0;
      final up = row > 0 ? rows[to + i - width] : 0;
      rows[to + i] = flat[from + 1 + i] + switch (flat[from]) {
        0 => 0,
        1 => left,
        2 => up,
        3 => (left + up) ~/ 2,
        _ => throw const PdfCannotAppend('unknown cross-reference packing'),
      };
    }
  }
  return rows;
}

final _onlyFlate = RegExp(r'^\s*\[?\s*/FlateDecode\s*\]?\s*$');
final _predictor = RegExp(r'/Predictor\s+(\d+)');

List<int> _numbers(Map<String, Uint8List> trailer, String key) =>
    _Lexer(trailer[key] ?? (throw PdfCannotAppend('no $key')), 0).numbers();

class PdfReferences {
  PdfReferences(Uint8List bytes, int base) : _revision = _Revision.parse(bytes, base);

  final _Revision _revision;

  bool contains(int page, int ref) => _revision.annotations(page).contains(ref);

  List<PdfOrigin> origins(int page) {
    final number = _revision.page(page);
    final order = _revision.annotations(number);
    final related = <int, int>{};
    for (final item in order) {
      final fields = _revision.fields(item);
      final type = String.fromCharCodes(fields['/Subtype'] ?? []).trim();
      if (const {'/Popup', '/Text', '/Highlight', '/Underline', '/StrikeOut', '/Squiggly', '/Ink'}.contains(type)) {
        final parent = fields[type == '/Popup' ? '/Parent' : '/IRT'];
        if (parent != null) related[item] = _Lexer(parent, 0).number();
      }
      if (fields['/Popup'] case final popup?) {
        final child = _Lexer(popup, 0).number();
        if (order.contains(child) && String.fromCharCodes(_revision.fields(child)['/Subtype'] ?? []).trim() == '/Popup') {
          related[child] = item;
        }
      }
    }
    final children = <int, List<int>>{};
    for (final MapEntry(key: child, value: parent) in related.entries) {
      (children[parent] ??= []).add(child);
    }
    Set<int> thread(int root) {
      final group = <int>{};
      final waiting = [root];
      while (waiting.isNotEmpty) {
        final item = waiting.removeLast();
        if (group.add(item)) waiting.addAll(children[item] ?? const []);
      }
      return group;
    }
    return [for (final item in order) (page: number, order: order, group: thread(item))];
  }
}

class _Revision {
  _Revision(this.objects, this.trailer);

  factory _Revision.parse(Uint8List tail, int base) {
    final end = String.fromCharCodes(tail, math.max(0, tail.length - 64));
    final match = _sectionEnd.allMatches(end).lastOrNull;
    if (match == null) throw const PdfCannotAppend('the engine wrote no cross-reference section');
    final section = int.parse(match[1]!) - base;
    if (section < 0 || section >= tail.length) {
      throw const PdfCannotAppend('the engine rewrote the whole file');
    }
    final (:entries, :trailer) = _section(_Lexer(tail, section), _noInflate);
    final own = [
      for (final (:number, :inUse, :offset, generation: _) in entries)
        if (inUse && offset >= base && offset - base != section) (number: number, start: offset - base),
    ]..sort((a, b) => a.start.compareTo(b.start));
    final objects = <int, Uint8List>{};
    for (final (i, object) in own.indexed) {
      var end = i + 1 < own.length ? own[i + 1].start : section;
      while (end > object.start && _isSpace(tail[end - 1])) {
        end--;
      }
      objects[object.number] = Uint8List.sublistView(tail, object.start, end);
    }
    return _Revision(objects, trailer);
  }

  _Lexer body(int number) {
    final bytes = objects[number] ?? (throw PdfCannotAppend('missing object $number'));
    final reader = _Lexer(bytes, 0)..number()..number();
    if (!reader.skipWord('obj')) throw const PdfCannotAppend('expected an object');
    reader._space();
    return reader;
  }

  Map<String, Uint8List> fields(int number) => body(number).dictionary();

  List<int> array(Uint8List bytes) {
    var lexer = _Lexer(bytes, 0).._space();
    if (lexer._here != 0x5B) lexer = body(lexer.number());
    if (lexer._here != 0x5B) throw const PdfCannotAppend('expected an array');
    lexer.at++;
    final refs = <int>[];
    for (lexer._space(); lexer._here != 0x5D; lexer._space()) {
      refs.add(lexer.number());
      if (lexer.number() != 0 || !lexer.skipWord('R')) throw const PdfCannotAppend('expected a reference');
    }
    return refs;
  }

  int page(int index) {
    var node = _int(fields(_int(trailer, '/Root')), '/Pages');
    final seen = <int>{};
    while (seen.add(node)) {
      final kids = fields(node)['/Kids'];
      if (kids == null && index == 0) return node;
      if (kids == null) break;
      for (final child in array(kids)) {
        final count = objects.containsKey(child) ? fields(child)['/Count'] : null;
        final pages = count == null ? 1 : _Lexer(count, 0).number();
        if (index < pages) {
          node = child;
          break;
        }
        index -= pages;
      }
    }
    throw const PdfCannotAppend('missing page');
  }

  List<int> annotations(int page) => array(fields(page)['/Annots'] ?? _ascii('[]'));

  void changeReferences(PdfChange change) {
    final origin = change.mark.origin!;
    final number = origin.page;
    final page = fields(number);
    final refs = annotations(number);
    if (change is RemovePdfMark) {
      refs.removeWhere(origin.group.contains);
    } else {
      var insert = refs.length;
      for (final ref in origin.order.reversed) {
        final index = refs.indexOf(ref);
        if (index >= 0) {
          insert = index;
        } else if (origin.group.contains(ref)) {
          refs.insert(insert, ref);
        }
      }
    }
    page['/Annots'] = _ascii('[${refs.map((ref) => '$ref 0 R').join(' ')}]');
    final entries = page.entries.map((e) => '${e.key} ${String.fromCharCodes(e.value)}').join(' ');
    objects[number] = _ascii('$number 0 obj\n<<$entries>>\nendobj');
  }

  final Map<int, Uint8List> objects;
  final Map<String, Uint8List> trailer;
}

bool _isSpace(int c) => c == 0x20 || (c >= 0x09 && c <= 0x0D) || c == 0;
bool _isDelimiter(int c) => '()<>[]{}/%'.codeUnits.contains(c);

class _Lexer {
  _Lexer(this.bytes, this.at);

  final Uint8List bytes;
  int at;

  int get _here => at < bytes.length ? bytes[at] : throw const PdfCannotAppend('unexpected end');

  void _space() {
    while (at < bytes.length && _isSpace(bytes[at])) {
      at++;
    }
  }

  String word() {
    _space();
    final start = at;
    while (at < bytes.length && !_isSpace(bytes[at]) && !_isDelimiter(bytes[at])) {
      at++;
    }
    return String.fromCharCodes(bytes, start, at);
  }

  bool skipWord(String expected) {
    final start = at;
    if (word() == expected) return true;
    at = start;
    return false;
  }

  int number() {
    final text = word();
    return int.tryParse(text) ?? (throw PdfCannotAppend('expected a number, found "$text"'));
  }

  List<int> numbers() {
    _space();
    at++;
    final values = <int>[];
    for (_space(); _here != 0x5D; _space()) {
      values.add(number());
    }
    return values;
  }

  Map<String, Uint8List> dictionary() {
    _space();
    _open();
    final entries = <String, Uint8List>{};
    for (_space(); _here != 0x3E; _space()) {
      if (_here != 0x2F) throw const PdfCannotAppend('expected a name');
      at++;
      final key = '/${word()}';
      _space();
      final start = at;
      do {
        _value();
        _space();
      } while (_here != 0x2F && _here != 0x3E);
      entries[key] = Uint8List.sublistView(bytes, start, at);
    }
    at += 2;
    return entries;
  }

  Uint8List stream(int length) {
    if (!skipWord('stream')) throw const PdfCannotAppend('expected a stream');
    if (_here == 0x0D) at++;
    final start = ++at;
    at += length;
    if (at > bytes.length) throw const PdfCannotAppend('unexpected end');
    return Uint8List.sublistView(bytes, start, at);
  }

  void _open() {
    if (_here != 0x3C || at + 1 >= bytes.length || bytes[at + 1] != 0x3C) {
      throw const PdfCannotAppend('expected a dictionary');
    }
    at += 2;
  }

  void _value() {
    _space();
    switch (_here) {
      case 0x3C when at + 1 < bytes.length && bytes[at + 1] == 0x3C:
        dictionary();
      case 0x3C:
        hex();
      case 0x28:
        literal();
      case 0x5B:
        at++;
        for (_space(); _here != 0x5D; _space()) {
          _value();
        }
        at++;
      case 0x2F:
        at++;
        word();
      default:
        if (word().isEmpty) throw const PdfCannotAppend('unexpected character');
    }
  }

  void hex() {
    while (_here != 0x3E) {
      at++;
    }
    at++;
  }

  int literal() {
    var depth = 0;
    var length = -2;
    do {
      switch (_here) {
        case 0x5C:
          at++;
        case 0x28:
          depth++;
        case 0x29:
          depth--;
      }
      at++;
      length++;
    } while (depth > 0);
    return length;
  }
}
