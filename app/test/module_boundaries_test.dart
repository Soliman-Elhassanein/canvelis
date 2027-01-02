import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

const legacyBridgeCallers = [
  'canvas_folder.dart',
  'embeds/add_images.dart',
  'main.dart',
  'settings.dart',
];

const legacyCeiling = 4;

const _runtime = 'extensions/runtime/runtime.dart';
final _luaImport = RegExp(r'^\s*as\s+core\s+show\s+([Ll]ua\w+\s*,\s*)*[Ll]ua\w+\s*$');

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
    } else if (file.startsWith('assistant/')) {
      if (!i.uri.startsWith('dart:') && !_under(i.target, 'assistant/') &&
          !_under(i.target, 'ai/') && !_under(i.target, 'canvas/app/')) {
        fail(i, 'assistant uses scoped canvas operations and provider contracts only.');
      }
    } else if (file.startsWith('ai/')) {
      if (_under(i.target, 'assistant/') || _under(i.target, 'screens/') ||
          _under(i.target, 'canvas_screen/') || _under(i.target, 'extensions/')) {
        fail(i, 'provider transport may not depend on assistant decisions, screens or extensions.');
      }
    } else if (file.startsWith('extensions/runtime/')) {
      final bridge = file == _runtime && i.target == 'src/rust/api.dart' && _luaImport.hasMatch(i.clause);
      if (!bridge && i.target != 'extensions/contract.dart' && i.uri != 'dart:convert' &&
          !(i.uri == 'package:flutter/foundation.dart' && i.clause.trim() == 'show kIsWeb')) {
        fail(i, 'the runtime uses the extension contract and Lua bridge only.');
      }
    } else if (file.startsWith('extensions/')) {
      if (i.bridge || _under(i.target, 'ai/') || _under(i.target, 'assistant/') ||
          _under(i.target, 'canvas_screen/') || i.target == 'canvas/adapters/rust_engine.dart' ||
          _under(i.target, 'extensions/runtime/')) {
        fail(i, 'extensions use the runtime contract and scoped map registry.');
      }
    } else if (file.startsWith('kit/') && _under(i.target, 'extensions/')) {
      fail(i, 'kit controls are independent of extensions.');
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

const _canvasScreen = 'canvas_screen/canvas_screen.dart';
const _canvasHost = 'canvas_screen/canvas_host.dart';

List<String> featureErrors(String file, String source) => [
  for (final i in _imports(file, source))
    if (_under(i.target, 'canvas_screen/'))
      if (file == _canvasScreen || (file == 'main.dart' && i.target == _canvasScreen))
        ...const <String>[]
      else if (!file.startsWith('canvas_screen/'))
        "lib/$file:${i.line}: imports '${i.uri}'; only main.dart opens the canvas screen, and only through "
            'canvas_screen.dart. Shared widgets belong in screens/ or embeds/.'
      else if (file == _canvasHost || i.target != _canvasHost)
        "lib/$file:${i.line}: imports '${i.uri}'; a canvas feature knows the host and no other feature. "
            'Take a callback and connect the two in canvas_screen.dart.',
];

const _frameOwner = 'canvas/render/frame_owner.dart';
const _collector = 'canvas/render/vello_texture.dart';
final _framesOfTheApp = RegExp(r'\b(schedule(Forced|WarmUp)?Frame(Callback)?|ensureVisualUpdate|endOfFrame|'
    r'addPersistentFrameCallback|createTicker|Ticker)\b');
final _redraws = RegExp(r'\b(setState|markNeeds(Build|Paint|Layout)|FrameOwner\()');

List<String> frameErrors(String file, String source) {
  final asks = _framesOfTheApp.allMatches(source).toList();
  final redraws = file.startsWith('canvas_screen/') || file == 'canvas_feed.dart'
      ? _redraws.allMatches(source).toList()
      : const <RegExpMatch>[];
  final wrong = switch (file) {
    _frameOwner => const <RegExpMatch>[],
    _collector => [...asks.skip(1), ...redraws],
    _canvasScreen => [...asks, ...redraws.where((m) => m[0] != 'setState').skip(1), ...redraws.where((m) => m[0] == 'setState').skip(1)],
    _ => [...asks, ...redraws],
  };
  return [
    for (final m in wrong)
      "lib/$file:${'\n'.allMatches(source.substring(0, m.start)).length + 1}: '${m[0]}'; only FrameOwner asks for a "
          'canvas frame. Tell it what changed: frames.changed(FrameReason.x).',
  ];
}

const _retainedInk = 'canvas/render/retained_ink.dart';
final _retention = RegExp(r'\b(RetainedTileAck|VelloInk\.split)\s*\(');

List<String> retentionErrors(String file, String source) => [
  if (file.startsWith('canvas/render/') && file != _retainedInk)
    for (final m in _retention.allMatches(source))
      "lib/$file:${'\n'.allMatches(source.substring(0, m.start)).length + 1}: '${m[1]}' belongs in RetainedInk "
          'so lifted pieces and acknowledged generations stay together.',
];

const _memory = 'canvas/render/picture_memory.dart';
const _files = {'embeds/pdf_rasters.dart', 'embeds/open_pdf.dart', 'embeds/pdf_windows.dart', 'embeds/web_windows.dart', 'screens/paper_images.dart'};
final _byteLimits = RegExp(r'\b\w*(bytes|budget|limit)\w*\s*(=|=>|:)[^;,]*?\b\d+\s*(<<\s*\d+|\*\s*1024\b)', caseSensitive: false);

List<String> limitErrors(String file, String source) => [
  if (file != _memory && (_files.contains(file) || file.startsWith('canvas/render/') || file.startsWith('canvas_screen/')))
    for (final m in _byteLimits.allMatches(source))
      "lib/$file:${'\n'.allMatches(source.substring(0, m.start)).length + 1}: '${m[0]}'; only PictureMemory limits kept "
          'pictures. Ask it for room.',
];

bool _mayCallBridge(String file) =>
    file == _runtime ||
    file.startsWith('src/rust/') ||
    file.startsWith('export/') ||
    file.startsWith('updates/') ||
    file.startsWith('canvas/adapters/') ||
    file.startsWith('canvas/render/') ||
    file.startsWith('canvas/app/');

Map<String, String> bridgeCallers(Map<String, String> sources) => {
  for (final MapEntry(key: file, value: source) in sources.entries)
    if (!_mayCallBridge(file))
      for (final i in _imports(file, source).where((i) => i.bridge && !i.typeOnly).take(1))
        file: "lib/$file:${i.line}: imports '${i.uri}'${i.clause.trimRight()}",
};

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

final _dependency = RegExp(r'''^\s*(?:import|export)\s+([^;]+);''', multiLine: true);
final _dartPath = RegExp(r'''['"]([^'"]+\.dart)['"]''');

Iterable<String> _dependencies(String file, String source) sync* {
  for (final directive in _dependency.allMatches(source)) {
    for (final path in _dartPath.allMatches(directive[1]!)) {
      final target = _resolve(file, path[1]!);
      if (target != null) yield target;
    }
  }
}

Iterable<String> suiteImports(String file, String source) => [
  for (final target in _dependencies(file, source))
    if (target.endsWith('_test.dart') && (_under(target, 'test/') || _under(target, 'integration_test/')))
      '$file imports or exports $target. Move shared helpers to a support file.',
];

List<String> dependencyCycles(Map<String, String> sources) {
  final done = <String>{};
  final path = <String>[];
  final cycles = <String>[];
  void visit(String file) {
    if (done.contains(file) || file.startsWith('src/rust/')) return;
    final start = path.indexOf(file);
    if (start >= 0) {
      cycles.add([...path.skip(start), file].join(' -> '));
      return;
    }
    path.add(file);
    for (final target in _dependencies(file, sources[file]!)) {
      if (sources.containsKey(target)) visit(target);
    }
    path.removeLast();
    done.add(file);
  }
  sources.keys.forEach(visit);
  return cycles;
}

void main() {
  test('handwritten libraries have no import or export cycles', () {
    expect(dependencyCycles(_libSources()), isEmpty,
        reason: 'Move shared code below its callers or keep a single owner for the state.');
  });

  test('cycles follow package imports and conditional exports but ignore parts and generated bindings', () {
    expect(dependencyCycles({
      'a.dart': "import 'package:canvelis/f/b.dart';",
      'f/b.dart': "export '../c.dart' if (dart.library.io) '../a.dart';",
      'c.dart': "part 'a.dart';",
      'src/rust/api.dart': "import 'api.dart';",
    }), ['a.dart -> f/b.dart -> a.dart']);
  });

  test('test suites never import or export another test entry point', () {
    final errors = [
      for (final root in ['test', 'integration_test'])
        for (final file in Directory(root).listSync(recursive: true).whereType<File>())
          if (file.path.endsWith('.dart'))
            ...suiteImports(file.path.replaceAll(r'\', '/'), file.readAsStringSync()),
    ];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('suite checks include conditional exports and ignore packages and parts', () {
    const source = '''
import 'package:flutter_test/flutter_test.dart';
import '../other_test.dart' as other;
export 'helpers.dart'
    if (dart.library.io) '../../integration_test/real_test.dart';
part of 'owner_test.dart';
''';
    expect(suiteImports('test/nested/one.dart', source), [
      contains('test/other_test.dart'),
      contains('integration_test/real_test.dart'),
    ]);
  });

  test('short messages use CanvasToasts so they share one dismissible slot', () {
    for (final MapEntry(key: file, value: source) in _libSources().entries) {
      expect(source.contains('SnackBar'), isFalse, reason: 'Use CanvasToasts instead of SnackBar in lib/$file');
    }
  });

  test('every file under lib/ follows its folder rules', () {
    final errors = [
      for (final MapEntry(key: file, value: source) in _libSources().entries) ...layerErrors(file, source),
    ];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('canvas features know the host and not each other', () {
    final sources = _libSources();
    expect(sources.keys, containsAll([_canvasScreen, _canvasHost]));
    expect(sources['main.dart'], isNot(contains('class _CanvasScreenState')));
    final errors = [for (final MapEntry(key: file, value: source) in sources.entries) ...featureErrors(file, source)];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('only the frame owner asks for a canvas frame', () {
    final sources = _libSources();
    expect(sources.keys, containsAll([_frameOwner, _collector]));
    expect(_redraws.allMatches(sources[_canvasScreen]!).map((m) => m[0]), unorderedEquals(['FrameOwner(', 'setState']));
    final errors = [for (final MapEntry(key: file, value: source) in sources.entries) ...frameErrors(file, source)];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('only retained ink splits selections and acknowledges generations', () {
    final errors = [for (final MapEntry(key: file, value: source) in _libSources().entries) ...retentionErrors(file, source)];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('only the picture memory limits kept pictures', () {
    final sources = _libSources();
    expect(sources.keys, containsAll([_memory, ..._files]));
    final errors = [for (final MapEntry(key: file, value: source) in sources.entries) ...limitErrors(file, source)];
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  test('only adapters and the legacy list call the bridge', () {
    final errors = legacyErrors(_libSources(), legacyBridgeCallers, legacyCeiling);
    expect(errors, isEmpty, reason: errors.join('\n'));
  });

  group('the checks', () {
    const caller = "import 'package:flutter/widgets.dart';\nimport '../src/rust/api.dart' as core;\n";
    const types = "import '../src/rust/api.dart'\n    show PaperSpecOut,\n        SkipReason;\n";

    test('fail on a second selection or acknowledgement owner', () {
      const moved = 'VelloInk.split(mesh, styles); RetainedTileAck(id: id, generation: generation);';
      expect(retentionErrors('canvas/render/flutter_presenter.dart', moved), hasLength(2));
      expect(retentionErrors(_retainedInk, moved), isEmpty);
    });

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

    test('fail when a canvas feature reaches another feature or an outsider reaches in', () {
      const minimap = "import '../screens/minimap.dart';\nimport 'canvas_host.dart';\nimport 'bookmarks.dart';\n";
      expect(featureErrors('canvas_screen/minimap.dart', minimap),
          [startsWith("lib/canvas_screen/minimap.dart:3: imports 'bookmarks.dart'; a canvas feature knows the host")]);
      expect(featureErrors('canvas_screen/canvas_host.dart', "import 'minimap.dart';"), hasLength(1));
      expect(featureErrors('canvas_screen/minimap.dart', "import 'canvas_screen.dart';"), hasLength(1));
      expect(featureErrors('screens/minimap.dart', "import '../canvas_screen/canvas_host.dart';"), hasLength(1));
      expect(featureErrors('main.dart', "import 'canvas_screen/minimap.dart';"), hasLength(1));
      expect(featureErrors('main.dart', "import 'canvas_screen/canvas_screen.dart';"), isEmpty);
      expect(featureErrors('canvas_screen/canvas_screen.dart', minimap), isEmpty);
    });

    test('fail when anything but the owner asks for a canvas frame', () {
      const ask = 'void a() {\n  WidgetsBinding.instance.scheduleFrame();\n}\n';
      expect(frameErrors('embeds/web_windows.dart', ask),
          [startsWith("lib/embeds/web_windows.dart:2: 'scheduleFrame'; only FrameOwner asks for a canvas frame")]);
      for (final call in ['scheduleFrameCallback((_) {});', 'scheduleForcedFrame();', 'scheduleWarmUpFrame();',
          'ensureVisualUpdate();', 'await WidgetsBinding.instance.endOfFrame;', 'createTicker((_) {});']) {
        expect(frameErrors('canvas/render/vello_tiles.dart', call), hasLength(1), reason: call);
      }
      expect(frameErrors('canvas_screen/minimap.dart', 'setState(() {});'), hasLength(1));
      expect(frameErrors('canvas_screen/minimap.dart', '(context as Element).markNeedsBuild();'), hasLength(1));
      expect(frameErrors('canvas_screen/minimap.dart', 'final frames = FrameOwner(redraw: () {});'), hasLength(1));
      const screen = 'final frames = FrameOwner(redraw: () => setState(() {}));\n';
      expect(frameErrors(_canvasScreen, screen), isEmpty);
      expect(frameErrors(_canvasScreen, '${screen}void open() => setState(() {});'), hasLength(1));
      expect(frameErrors(_frameOwner, ask), isEmpty);
      expect(frameErrors(_collector, ask), isEmpty);
      expect(frameErrors(_collector, '$ask$ask'), hasLength(1));
      expect(frameErrors('embeds/embed_title.dart', 'setState(() => _typing = true);'), isEmpty, reason: 'a widget of its own');
    });

    test('fail on a byte limit of its own', () {
      const old = ['this.byteBudget = 64 << 20,', 'static const _maxBytes = 256 << 20;', 'int _budgetBytes = 256 << 20;',
        'final limit = phone ? 96 << 20 : 256 << 20;', 'maxBytes: 64 * 1024 * 1024'];
      for (final line in old) {
        expect(limitErrors('canvas/render/x.dart', '\n$line'), [startsWith('lib/canvas/render/x.dart:2: ')], reason: line);
      }
      for (final file in _files) {
        expect(limitErrors(file, 'this.budget = 64 << 20'), hasLength(1));
      }
      expect(limitErrors(_memory, old.first), isEmpty);
      expect(limitErrors('canvas/render/x.dart', 'int maxPixels = 1 << 21; final bytes = width * 4;'), isEmpty);
    });

    test('extension runtime imports only the package contract and its own bridge functions', () {
      const runtime = 'extensions/runtime/runtime.dart';
      const bridge = "import '../../src/rust/api.dart' as core show LuaRequest, luaStart;";
      expect(layerErrors(runtime, bridge), isEmpty);
      expect(legacyErrors({runtime: bridge}, const [], 0), isEmpty);
      for (final bad in [
        "import '../../src/rust/api.dart' as core;",
        "import '../../src/rust/api.dart' as core show luaStart, addMindMap;",
        "import '../host.dart';",
        "import '../../canvas/app/map_registry.dart';",
        "import 'dart:io';",
      ]) {
        expect(layerErrors(runtime, bad), hasLength(1), reason: bad);
      }
      expect(layerErrors('extensions/host.dart', types), hasLength(1));
      expect(layerErrors('extensions/host.dart', "import '../canvas/app/map_registry.dart';"), isEmpty);
      expect(layerErrors('extensions/host.dart', "import '../canvas/adapters/rust_engine.dart';"), hasLength(1));
    });

    test('keep extension code separate from assistant, transport and kit', () {
      for (final folder in ['ai', 'assistant', 'kit']) {
        expect(layerErrors('$folder/a.dart', "import '../extensions/host.dart';"), hasLength(1));
      }
      for (final folder in ['ai', 'assistant', 'canvas_screen']) {
        expect(layerErrors('extensions/a.dart', "import '../$folder/a.dart';"), hasLength(1));
      }
      expect(layerErrors('assistant/a.dart', "import '../canvas/app/map_registry.dart';"), isEmpty);
      expect(layerErrors('assistant/a.dart', "import '../canvas/adapters/rust_engine.dart';"), hasLength(1));
      expect(layerErrors('ai/a.dart', "import '../assistant/a.dart';"), hasLength(1));
    });

    test('keep the other folders in their direction', () {
      expect(layerErrors('canvas/adapters/a.dart', "import 'package:flutter/material.dart';"), hasLength(1));
      expect(layerErrors('canvas/render/p.dart', "import 'package:canvelis/canvas/app/ports.dart';"), hasLength(1));
      expect(layerErrors('export/e.dart', "import '../canvas/app/ports.dart';"), isEmpty);
      expect(layerErrors('export/e.dart', "import '../canvas/app/controller.dart';"), hasLength(1));
    });
  });
}
