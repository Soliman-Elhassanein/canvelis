import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// Files outside the bridge adapters that import the Rust bridge for more than types (no
/// type-only `show` clause). The list only shrinks: when a file stops, delete its entry and lower
/// [legacyCeiling] to the new length.
const legacyBridgeCallers = [
  'canvas_folder.dart',
  'embeds/add_images.dart',
  'main.dart',
  'settings.dart',
];

const legacyCeiling = 4;

const _appImports = {'dart:async', 'dart:math', 'dart:typed_data', 'dart:collection'};
const _widgetLibraries = {
  'package:flutter/widgets.dart',
  'package:flutter/material.dart',
  'package:flutter/cupertino.dart',
};

final _import = RegExp(r'''^import\s+(['"])([^'"]+)\1([^;]*);''', multiLine: true);
final _typeOnlyShow = RegExp(r'^\s*show\s+[A-Z][A-Za-z0-9]*(\s*,\s*[A-Z][A-Za-z0-9]*)*\s*$');

class _Import {
  _Import(this.uri, this.target, this.clause, this.line);

  final String uri;

  /// The imported file relative to `lib/`, or null for SDK and other packages.
  final String? target;
  final String clause;
  final int line;

  bool get bridge => target?.startsWith('src/rust/') ?? false;
  bool get typeOnly => _typeOnlyShow.hasMatch(clause);
}

String? _resolve(String file, String uri) {
  if (uri.startsWith('package:canvelis/')) return uri.substring('package:canvelis/'.length);
  if (uri.contains(':')) return null;
  final parts = file.split('/')..removeLast();
  for (final part in uri.split('/')) {
    if (part == '..') {
      if (parts.isEmpty) return null;
      parts.removeLast();
    } else if (part != '.') {
      parts.add(part);
    }
  }
  return parts.join('/');
}

List<_Import> _imports(String file, String source) => [
  for (final m in _import.allMatches(source))
    _Import(m[2]!, _resolve(file, m[2]!), m[3]!, '\n'.allMatches(source.substring(0, m.start)).length + 1),
];

bool _under(String? target, String folder) => target != null && target.startsWith(folder);

/// Breaks of the folder rules in one file under `lib/`, named by file and line.
List<String> layerErrors(String file, String source) {
  final errors = <String>[];
  void fail(_Import i, String rule) => errors.add("lib/$file:${i.line}: imports '${i.uri}'; $rule");
  for (final i in _imports(file, source)) {
    if (file.startsWith('canvas/app/')) {
      if (!_appImports.contains(i.uri) && !_under(i.target, 'canvas/app/')) {
        fail(i, 'canvas/app/ is plain Dart and may import only dart:async, dart:math, dart:typed_data, '
            'dart:collection and other canvas/app/ files. Flutter, file and bridge code belongs in '
            'canvas/adapters/ or canvas/render/ behind a port.');
      }
    } else if (file.startsWith('canvas/adapters/')) {
      if (_widgetLibraries.contains(i.uri) || _under(i.target, 'screens/')) {
        fail(i, 'adapters hold no widgets; widget code belongs in screens/ or canvas/render/.');
      }
    } else if (file.startsWith('canvas/render/')) {
      if (_under(i.target, 'canvas/app/') || _under(i.target, 'canvas/adapters/') || _under(i.target, 'screens/')) {
        fail(i, 'the presenter draws frames only; app, adapter and screen code calls it, not the other way round.');
      }
    } else if (file.startsWith('export/') || file.startsWith('updates/')) {
      if (_under(i.target, 'canvas/app/') && i.target != 'canvas/app/ports.dart') {
        fail(i, 'feature adapters reach the canvas application layer only through canvas/app/ports.dart.');
      }
    }
  }
  return errors;
}

bool _mayCallBridge(String file) =>
    file.startsWith('src/rust/') ||
    file.startsWith('export/') ||
    file.startsWith('updates/') ||
    file.startsWith('canvas/adapters/') ||
    file.startsWith('canvas/render/') ||
    file.startsWith('canvas/app/');

/// Files that import the bridge without a type-only `show` clause where only adapters may, each
/// with its first such import.
Map<String, String> bridgeCallers(Map<String, String> sources) => {
  for (final MapEntry(key: file, value: source) in sources.entries)
    if (!_mayCallBridge(file))
      for (final i in _imports(file, source).where((i) => i.bridge && !i.typeOnly).take(1))
        file: "lib/$file:${i.line}: imports '${i.uri}'${i.clause.trimRight()}",
};

/// Breaks of the shrinking legacy list for [sources] (file under `lib/` to its text).
List<String> legacyErrors(Map<String, String> sources, List<String> allowed, int ceiling) {
  final callers = bridgeCallers(sources);
  return [
    for (final MapEntry(key: file, value: where) in callers.entries)
      if (!allowed.contains(file))
        '$where. Widgets import bridge types only (`show TypeA, TypeB`); bridge calls belong in '
            'canvas/adapters/ behind a canvas/app/ port.',
    for (final file in allowed)
      if (!callers.containsKey(file))
        'lib/$file is on the legacy bridge list but no longer calls the bridge; delete its entry and '
            'lower legacyCeiling.',
    if (allowed.length > ceiling)
      'The legacy bridge list has ${allowed.length} entries, more than its ceiling of $ceiling; it may only shrink.',
    if (allowed.length < ceiling)
      'The legacy bridge list has ${allowed.length} entries; lower legacyCeiling from $ceiling to '
          '${allowed.length} so it cannot grow back.',
    if (!_sorted(allowed)) 'Keep the legacy bridge list sorted.',
  ];
}

bool _sorted(List<String> list) {
  for (var i = 1; i < list.length; i++) {
    if (list[i - 1].compareTo(list[i]) >= 0) return false;
  }
  return true;
}

Map<String, String> _libSources() => {
  for (final file in Directory('lib').listSync(recursive: true).whereType<File>())
    if (file.path.endsWith('.dart'))
      file.path.substring('lib/'.length).replaceAll(r'\', '/'): file.readAsStringSync(),
};

void main() {
  test('every file under lib/ follows its folder rules', () {
    final errors = [
      for (final MapEntry(key: file, value: source) in _libSources().entries) ...layerErrors(file, source),
    ];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('only adapters and the legacy list call the bridge', () {
    final errors = legacyErrors(_libSources(), legacyBridgeCallers, legacyCeiling);
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  group('the checks', () {
    const caller = "import 'package:flutter/widgets.dart';\nimport '../src/rust/api.dart' as core;\n";
    const types = "import '../src/rust/api.dart'\n    show PaperSpecOut,\n        SkipReason;\n";

    test('fail on a new bridge caller and name file and line', () {
      expect(legacyErrors({'screens/a.dart': caller}, const [], 0), [
        startsWith("lib/screens/a.dart:2: imports '../src/rust/api.dart' as core. Widgets import bridge types only"),
      ]);
    });

    test('pass type-only imports, multi-line ones included, and adapters', () {
      expect(legacyErrors({'screens/a.dart': types, 'export/b.dart': caller, 'canvas/adapters/c.dart': caller}, const [], 0),
          isEmpty);
    });

    test('fail on a stale entry', () {
      expect(legacyErrors({'screens/a.dart': types}, const ['screens/a.dart'], 1),
          [contains('lib/screens/a.dart is on the legacy bridge list but no longer calls the bridge')]);
    });

    test('fail when the list grows past its ceiling or the ceiling stays above it', () {
      final sources = {'a.dart': caller.replaceAll('../', ''), 'b.dart': caller.replaceAll('../', '')};
      expect(legacyErrors(sources, const ['a.dart', 'b.dart'], 1), [contains('more than its ceiling of 1')]);
      expect(legacyErrors(sources, const ['a.dart', 'b.dart'], 3), [contains('lower legacyCeiling from 3 to 2')]);
      expect(legacyErrors(sources, const ['b.dart', 'a.dart'], 2), ['Keep the legacy bridge list sorted.']);
    });

    test('keep Flutter, files and the bridge out of the application layer', () {
      const source = "import 'dart:async';\nimport 'ports.dart';\nimport 'package:flutter/widgets.dart';\n"
          "import 'dart:io';\nimport '../../src/rust/api.dart' show Tool;\nimport '../render/x.dart';\n";
      final errors = layerErrors('canvas/app/controller.dart', source);
      expect(errors.map((e) => e.split(';').first), [
        "lib/canvas/app/controller.dart:3: imports 'package:flutter/widgets.dart'",
        "lib/canvas/app/controller.dart:4: imports 'dart:io'",
        "lib/canvas/app/controller.dart:5: imports '../../src/rust/api.dart'",
        "lib/canvas/app/controller.dart:6: imports '../render/x.dart'",
      ]);
    });

    test('keep the other folders in their direction', () {
      expect(layerErrors('canvas/adapters/a.dart', "import 'package:flutter/material.dart';"), hasLength(1));
      expect(layerErrors('canvas/render/p.dart', "import 'package:canvelis/canvas/app/ports.dart';"), hasLength(1));
      expect(layerErrors('export/e.dart', "import '../canvas/app/ports.dart';"), isEmpty);
      expect(layerErrors('export/e.dart', "import '../canvas/app/controller.dart';"), hasLength(1));
    });
  });
}
