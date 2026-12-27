import 'dart:convert';

typedef ThemeColors = ({int bars, int desk, int text, int accent});

extension ThemeColorChanges on ThemeColors {
  ThemeColors copyWith({int? bars, int? desk, int? text, int? accent}) => (
    bars: bars ?? this.bars, desk: desk ?? this.desk, text: text ?? this.text, accent: accent ?? this.accent,
  );
}

class AppPalette {
  const AppPalette(this.name, this.light, this.dark);

  final String name;
  final ThemeColors light;
  final ThemeColors dark;

  static const canvelis = AppPalette('Canvelis',
    (bars: 0xf6f2e9, desk: 0xe9e4d8, text: 0x1b2340, accent: 0xe4532f),
    (bars: 0x1c1e26, desk: 0x121318, text: 0xf6f2e9, accent: 0xe4532f));
  static const presets = [
    canvelis,
    AppPalette('Arctic',
      (bars: 0xffffff, desk: 0xf1f5f9, text: 0x172b49, accent: 0x3866cc),
      (bars: 0x202b3d, desk: 0x131c2b, text: 0xedf3ff, accent: 0x9ebffe)),
    AppPalette('Matcha',
      (bars: 0xfafbf6, desk: 0xe8eddf, text: 0x263a2d, accent: 0x548263),
      (bars: 0x1e2b24, desk: 0x121d17, text: 0xeaf6eb, accent: 0x9dceaa)),
    AppPalette('Espresso',
      (bars: 0xfffaf3, desk: 0xefe6da, text: 0x392d27, accent: 0xa45c39),
      (bars: 0x30251f, desk: 0x201713, text: 0xfff1e6, accent: 0xf1b08c)),
    AppPalette('Lavender',
      (bars: 0xfdfcff, desk: 0xefecf8, text: 0x302b46, accent: 0x7957c5),
      (bars: 0x2a2539, desk: 0x1b1728, text: 0xf5efff, accent: 0xc9b3ff)),
    AppPalette('Carbon',
      (bars: 0xffffff, desk: 0xe3e3e3, text: 0x161616, accent: 0x303030),
      (bars: 0x000000, desk: 0x171717, text: 0xffffff, accent: 0xffe364)),
  ];

  Map<String, Object> toJson() {
    String hex(int value) => '#${value.toRadixString(16).padLeft(6, '0')}';
    Map<String, String> mode(ThemeColors colors) => {
      'bars': hex(colors.bars), 'desk': hex(colors.desk), 'text': hex(colors.text), 'accent': hex(colors.accent),
    };
    return {'version': 1, 'name': name, 'light': mode(light), 'dark': mode(dark)};
  }

  static AppPalette? read(Object? data) {
    if (data is! Map || data.length != 4 || data['version'] != 1) return null;
    final name = data['name'];
    if (name is! String || name.trim().isEmpty || name.length > 64 || name.contains(RegExp(r'[\x00-\x1f]'))) return null;
    ThemeColors? mode(Object? values) {
      if (values is! Map || values.length != 4) return null;
      final colors = [for (final key in ['bars', 'desk', 'text', 'accent']) values[key]];
      if (!colors.every((value) => value is String && RegExp(r'^#[0-9a-fA-F]{6}$').hasMatch(value))) return null;
      int at(int i) => int.parse((colors[i] as String).substring(1), radix: 16);
      return (bars: at(0), desk: at(1), text: at(2), accent: at(3));
    }
    final light = mode(data['light']), dark = mode(data['dark']);
    return light == null || dark == null ? null : AppPalette(name.trim(), light, dark);
  }

  static AppPalette? decode(String source) {
    try {
      return read(jsonDecode(source));
    } on FormatException {
      return null;
    }
  }
}

class ThemeLibrary {
  const ThemeLibrary({this.selected = 'Canvelis', this.saved = const []});

  final String selected;
  final List<AppPalette> saved;

  Iterable<AppPalette> get all => AppPalette.presets.followedBy(saved);
  AppPalette get current => all.firstWhere((item) => item.name == selected, orElse: () => AppPalette.canvelis);
  bool get custom => saved.any((item) => item.name == selected);

  ThemeLibrary select(String name) => ThemeLibrary(selected: name, saved: saved);

  ThemeLibrary remove() => ThemeLibrary(saved: saved.where((item) => item.name != selected).toList());

  String _available(String name) {
    var candidate = name;
    for (var i = 2; all.any((item) => item.name == candidate); i++) {
      candidate = '${name.length > 55 ? 'My theme' : name} $i';
    }
    return candidate;
  }

  ThemeLibrary add(AppPalette palette) {
    final name = _available(palette.name);
    return ThemeLibrary(selected: name, saved: [...saved, AppPalette(name, palette.light, palette.dark)]);
  }

  ThemeLibrary customize(AppPalette draft) {
    if (!custom) return add(AppPalette('My theme', draft.light, draft.dark));
    return ThemeLibrary(selected: selected, saved: [
      for (final item in saved) item.name == selected ? AppPalette(selected, draft.light, draft.dark) : item,
    ]);
  }

  Map<String, Object> toJson() => {'selected': selected, 'saved': [for (final theme in saved) theme.toJson()]};

  static ThemeLibrary read(Object? data) {
    if (data is! Map || data['saved'] is! List) return const ThemeLibrary();
    final presets = AppPalette.presets.map((item) => item.name).toSet();
    final entries = <String, AppPalette>{};
    for (final raw in data['saved']) {
      if (AppPalette.read(raw) case final palette?) entries.putIfAbsent(palette.name, () => palette);
    }
    final names = {...presets, ...entries.keys};
    const replacements = {'Harbour': 'Arctic', 'Pine': 'Matcha', 'Plum': 'Lavender'};
    final requested = data['selected'];
    var selected = replacements[requested] ?? (requested is String && presets.contains(requested) ? requested : 'Canvelis');
    final saved = <AppPalette>[];
    for (final item in entries.values) {
      var name = item.name;
      if (presets.contains(name)) {
        var suffix = 2;
        while (!names.add('${item.name} $suffix')) {
          suffix++;
        }
        name = '${item.name} $suffix';
      }
      saved.add(AppPalette(name, item.light, item.dark));
      if (requested == item.name) selected = name;
    }
    return ThemeLibrary(selected: selected, saved: saved);
  }
}
