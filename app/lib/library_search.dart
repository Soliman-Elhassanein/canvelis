part of 'canvas_folder.dart';

enum SearchKind {
  canvas, folder, bookmark, text, page, pdf, pdfName, image, web, visual;

  bool get itemName => switch (this) {
    pdfName || image || web || visual => true,
    _ => false,
  };
}

class LibraryHit {
  const LibraryHit(
    this.entry,
    this.kind,
    this.source,
    this.start,
    this.end, {
    this.pdf,
    this.canvasId,
    this.revision,
    this.id,
    this.position = const [],
  });

  final SearchMatch entry;
  final SearchKind kind;
  final String source;
  final int start;
  final int end;
  final ({String name, int page, String path, String revision, bool portable})? pdf;
  final String? canvasId;
  final String? revision;
  final int? id;
  final List<String> position;

  Future<bool> currentText() async {
    if (revision == 'active') return true;
    try {
      return revision == await _revision(entry.path, entry.path, verify: true);
    } on FileSystemException {
      return false;
    }
  }

  Future<bool> currentPdf() async {
    final page = pdf!;
    if (page.portable && !PdfLinks.regularFile(page.path)) return false;
    try {
      await for (final file in _pdfFile(page.path)) {
        final revision = await _revision(page.path, file, verify: true, portable: page.portable);
        return revision == page.revision && (!page.portable || PdfLinks.regularFile(page.path));
      }
      return false;
    } on FileSystemException {
      return false;
    }
  }

  Future<int?> resolveBookmark({required bool unsaved}) async {
    final sources = await core.activeSearchSources();
    final bookmarks = [
      for (final s in sources)
        if (s.position.isNotEmpty) (name: s.text, position: s.position),
    ];
    var unchanged = false;
    if (!unsaved) {
      try {
        unchanged = revision == await _revision(entry.path, entry.path, verify: true);
      } on FileSystemException {
        return null;
      }
    }
    return bookmarkIndex(bookmarks, unchanged: unchanged);
  }

  int? bookmarkIndex(List<({String name, List<String> position})> bookmarks, {required bool unchanged}) {
    if (unchanged && id! < bookmarks.length && bookmarks[id!].name == source) return id;
    final candidates = bookmarks.indexed.where((e) => e.$2.name == source).toList();
    if (candidates.length < 2) return candidates.firstOrNull?.$1;
    final samePage = candidates.where((e) => e.$2.position.first == position.first).toList();
    final choices = samePage.isEmpty ? candidates : samePage;
    final level = [position, for (final e in choices) e.$2.position].map((p) => int.parse(p[1])).reduce(math.max);
    BigInt axis(List<String> p, int i) {
      final fraction = BigInt.from(double.parse(p[4 + i]) * math.pow(2, 149));
      return ((BigInt.parse(p[2 + i]) << 149) + fraction) << (16 * (level - int.parse(p[1])));
    }

    BigInt distance(List<String> p) =>
        (axis(p, 0) - axis(position, 0)).pow(2) + (axis(p, 1) - axis(position, 1)).pow(2);
    return choices.reduce((a, b) => distance(a.$2.position) <= distance(b.$2.position) ? a : b).$1;
  }
}

String _digest(String text) => sha256.convert(utf8.encode(text)).toString();

Future<String> _fingerprint(String path) async => (await sha256.bind(File(path).openRead()).single).toString();

class _Source {
  final core.SearchPdf? pdf;
  final bool page;
  _Source(this.id, this.text, this.position, [this.pdf, this.page = false]) : folded = text.toLowerCase();
  _Source.read(List<dynamic> row)
    : id = row[0],
      text = row[1],
      position = List<String>.from(row[2]),
      folded = row[3],
      pdf = row[4] == null
          ? null
          : core.SearchPdf(
              link: row[4],
              original: row[5],
              pages: [for (final range in row[6]) (range[0] as int, range[1] as int)],
            ),
      page = row.length > 7 && row[7] == true;
  final int id;
  final String text;
  final List<String> position;
  final String folded;
  List<Object?> toJson() => [
    id,
    text,
    position,
    folded,
    pdf?.link,
    pdf?.original,
    if (pdf == null)
      null
    else
      [
        for (final (first, count) in pdf!.pages) [first, count],
      ],
    page,
  ];

  Iterable<LibraryHit> matches(
    SearchMatch entry,
    SearchKind kind,
    String needle,
    String? canvasId,
    String? revision, {
    int? embedId,
    ({String name, int page, String path, String revision, bool portable})? page,
  }) sync* {
    final at = folded.indexOf(needle);
    if (at >= 0) {
      var start = at;
      var end = at + needle.length;
      if (folded.length != text.length) {
        var offset = 0;
        var cursor = 0;
        for (final rune in text.runes) {
          final char = String.fromCharCode(rune);
          if (offset <= at) start = cursor;
          offset += char.toLowerCase().length;
          cursor += char.length;
          if (offset >= at + needle.length) {
            end = cursor;
            break;
          }
        }
      }
      yield LibraryHit(
        entry,
        kind,
        text,
        start,
        end,
        canvasId: canvasId,
        revision: revision,
        id: embedId ?? id,
        position: position,
        pdf: page,
      );
    }
  }
}

class _Shard {
  _Shard(this.canvasId, this.sources);
  final String? canvasId;
  final List<_Source> sources;

  static _Shard? read(File file, String revision) {
    try {
      final data = file.readAsStringSync();
      final body = data.substring(64);
      if (_digest(body) != data.substring(0, 64)) return null;
      final row = jsonDecode(body) as List;
      if (row.first != revision) return null;
      return _Shard(row[1], [for (final item in row[2]) _Source.read(item)]);
    } catch (_) {
      return null;
    }
  }

  static Future<void> _pending = Future.value();

  Future<void> write(File file, String revision, bool Function() wanted, String path) async {
    final previous = _pending;
    final done = Completer<void>();
    _pending = done.future;
    try {
      await previous;
      if (wanted()) await LibrarySearch._checkProvider(path);
      if (!wanted()) throw const _Cancelled();
      final stage = File('${file.path}.${CanvasFolder.randomToken()}.part');
      if (!await _stage(file, stage, revision)) return;
      try {
        if (wanted()) await LibrarySearch._checkProvider(path);
        if (!wanted()) throw const _Cancelled();
        stage.renameSync(file.path);
      } catch (_) {
        stage.deleteSync();
        rethrow;
      }
    } on FileSystemException {
      if (!wanted()) throw const _Cancelled();
    } finally {
      done.complete();
    }
  }

  Future<bool> _stage(File file, File stage, String revision) => Isolate.run(() {
    final body = jsonEncode([revision, canvasId, sources]);
    final bytes = utf8.encode('${_digest(body)}$body');
    file.parent.createSync(recursive: true);
    var remaining = 256 * 1024 * 1024;
    for (final other in file.parent.listSync(followLinks: false).whereType<File>()) {
      if (other.path != file.path) remaining -= other.lengthSync();
    }
    if (remaining < bytes.length) return false;
    stage.createSync(exclusive: true);
    try {
      stage.writeAsBytesSync(bytes);
      return true;
    } on FileSystemException {
      stage.deleteSync();
      rethrow;
    }
  });

  List<LibraryHit> find(SearchMatch entry, String needle, String revision, Set<SearchKind> kinds) {
    if (needle.isEmpty) return const [];
    final hits = <LibraryHit>[];
    for (final source in sources) {
      if (source.pdf != null) continue;
      final kind = source.position.isNotEmpty
          ? SearchKind.bookmark
          : source.page
          ? SearchKind.page
          : SearchKind.text;
      if (kinds.contains(kind)) hits.addAll(source.matches(entry, kind, needle, canvasId, revision));
    }
    return hits;
  }
}

Future<List<SearchMatch>> _listLibrary(String root, String scope) =>
    Isolate.run(() => CanvasFolder._entries(root, scope, '', false));

typedef _Stamp = (int, DateTime, DateTime);
final _known = <String, (_Stamp, Future<String>)>{};

Future<String> _revision(String path, String local, {bool verify = false, bool portable = false}) async {
  final stat = await FileStat.stat(local);
  if (stat.type != FileSystemEntityType.file) throw FileSystemException('Missing file', path);
  final stamp = (stat.size, stat.modified, stat.changed);
  final known = _known[path];
  if (!verify && known != null && known.$1 == stamp) return known.$2;
  final hash = _fileRevision(local, portable);
  _known[path] = (stamp, hash);
  try {
    return await hash;
  } catch (_) {
    if (_known[path]?.$2 == hash) _known.remove(path);
    rethrow;
  }
}

Future<_Shard?> _readShard(File file, String revision) => Isolate.run(() => _Shard.read(file, revision));

class _Cancelled implements Exception {
  const _Cancelled();
}

class LibrarySearch {
  LibrarySearch(this.root, {String? cache, this.activeLinks})
    : directory = root.isEmpty || (cache ?? platform.cacheDirectory()) == null
          ? null
          : Directory('${cache ?? platform.cacheDirectory()}/library-v5/${_digest(root)}');
  final String root;
  final PdfLinks? activeLinks;
  final Directory? directory;

  final _loaded = <String, (String, Future<_Shard>)>{};
  static bool _penDown = false;
  static Completer<void>? _resume;
  static Timer? _pause;

  static bool get drawing => _penDown || _pause != null;

  static set drawing(bool down) {
    if (_penDown == down) return;
    _penDown = down;
    _pause?.cancel();
    _pause = down ? null : Timer(const Duration(seconds: 2), endDrawing);
  }

  static void endDrawing() {
    _penDown = false;
    _pause?.cancel();
    _pause = null;
    _resume?.complete();
    _resume = null;
  }

  Future<_Shard> _load(String path, String local, String revision, File? file, bool pdf, bool Function() wanted, bool portable) async {
    if (file != null) {
      final cached = await _readShard(file, revision);
      if (cached != null) return cached;
    }
    await _ready(wanted, path: path);
    final _Shard shard;
    if (pdf) {
      final pages = <_Source>[];
      await for (final text in PdfFinder.libraryPages(local, portable: portable)) {
        pages.add(_Source(pages.length, text, []));
        await _ready(wanted, path: path);
      }
      shard = _Shard('', pages);
    } else {
      final doc = await core.searchDocument(path: local);
      shard = _Shard(doc.canvasId.map((b) => b.toRadixString(16).padLeft(2, '0')).join(), [
        for (final source in doc.sources) _Source(source.id, source.text, source.position, source.pdf, source.page),
      ]);
    }
    if (!wanted()) throw const _Cancelled();
    if (await _revision(path, local, portable: portable) != revision) throw FileSystemException('File changed', path);
    if (!wanted()) throw const _Cancelled();
    if (file != null) await shard.write(file, revision, wanted, path);
    return shard;
  }

  static Future<void> _ready(bool Function() wanted, {String? path}) async {
    while (drawing && wanted()) {
      await (_resume ??= Completer<void>()).future;
      if (wanted() && path != null) await _checkProvider(path);
    }
    if (!wanted()) throw const _Cancelled();
  }

  static Future<void> _checkProvider(String path) async {
    if (path.startsWith('content://') && await _pdfFile(path).isEmpty) throw const _Cancelled();
  }

  Future<(String, _Shard)> _read(String path, String local, String name, bool pdf, bool Function() wanted,
      {bool portable = false}) async {
    if (!wanted()) throw const _Cancelled();
    final revision = await _revision(path, local, portable: portable);
    if (!wanted()) throw const _Cancelled();
    final existing = _loaded[name];
    if (existing != null && existing.$1 == revision) {
      try {
        return (revision, await existing.$2);
      } on _Cancelled {
        if (!wanted()) rethrow;
      }
    }
    final file = directory == null ? null : File('${directory!.path}/$name');
    final load = _load(path, local, revision, file, pdf, wanted, portable);
    _loaded[name] = (revision, load);
    try {
      return (revision, await load);
    } catch (_) {
      if (_loaded[name]?.$2 == load) _loaded.remove(name);
      rethrow;
    }
  }

  final _walks = <String, Future<List<SearchMatch>>>{};

  Future<List<SearchMatch>> _entries(String scope) => _walks.putIfAbsent(scope, () {
    late final Future<List<SearchMatch>> walk;
    walk = Future.microtask(() {
      if (identical(_walks[scope], walk)) _walks.remove(scope);
      return _listLibrary(root, scope);
    });
    return walk;
  });

  StreamSubscription<FileSystemEvent>? _watch;
  Timer? _refresh;
  int _generation = 0;
  bool _closed = false;

  void start() {
    refresh();
    try {
      _watch = Directory(root).watch(recursive: true).listen((_) => refresh(), onError: (Object _) => refresh());
    } on FileSystemException {
      refresh();
    }
  }

  void refresh() {
    if (_closed) return;
    _walks.clear();
    _refresh?.cancel();
    _refresh = Timer(const Duration(seconds: 1), () => unawaited(reconcile()));
  }

  Future<void> reconcile() async {
    _walks.clear();
    final gen = ++_generation;
    try {
      await _scan('', background: true, wanted: () => gen == _generation && !_closed).drain<void>();
    } on FileSystemException {
      return;
    } finally {
      if (gen == _generation) _loaded.clear();
    }
  }

  void dispose() {
    _closed = true;
    _walks.clear();
    _refresh?.cancel();
    _loaded.clear();
    unawaited(_watch?.cancel());
  }

  Stream<List<LibraryHit>> query(
    String query, {
    String? scope,
    Set<SearchKind>? include,
    bool Function()? wanted,
    bool canvasOnly = false,
    String? activePath,
    String? activeId,
  }) => _scan(query, canvasOnly: canvasOnly, scope: scope, include: include, wanted: wanted, activePath: activePath, activeId: activeId);

  Stream<List<LibraryHit>> _scan(
    String query, {
    bool canvasOnly = false,
    String? activePath,
    String? activeId,
    bool background = false,
    String? scope,
    Set<SearchKind>? include,
    bool Function()? wanted,
  }) async* {
    final trimmed = query.trim();
    final needle = trimmed.toLowerCase();
    if (!background && needle.isEmpty) return;
    if (activeLinks != null && (activeLinks!.root ?? '') != root) return;
    final revisionAtStart = activeLinks?.revision;
    bool current() => !_closed && revisionAtStart == activeLinks?.revision && (wanted?.call() ?? true);
    if (!background && wanted != null) await Future<void>.delayed(PdfFinder.typingPause);
    if (!current()) return;
    final kinds = (include ?? SearchKind.values).toSet();
    if (!background && trimmed.runes.length < 2) {
      kinds.removeAll({SearchKind.pdf, SearchKind.text, SearchKind.page});
    }
    final entries = canvasOnly
        ? [SearchMatch(name: '', path: activePath ?? '', relativeParent: '', isFolder: false, modified: DateTime.now())]
        : await _entries(scope ?? root);
    if (!current()) return;
    final live = <String>{};
    final names = <LibraryHit>[];
    for (final entry in entries) {
      final kind = entry.isFolder ? SearchKind.folder : SearchKind.canvas;
      if (!canvasOnly && !background && kinds.contains(kind)) {
        names.addAll(_Source(0, entry.name, []).matches(entry, kind, needle, null, null));
      }
    }
    if (names.isNotEmpty) yield names;
    if (!canvasOnly &&
        !kinds.contains(SearchKind.text) &&
        !kinds.contains(SearchKind.page) &&
        !kinds.contains(SearchKind.bookmark) &&
        !kinds.contains(SearchKind.pdf)) {
      return;
    }
    for (final entry in entries) {
      if (!current()) return;
      if (entry.isFolder) continue;
      try {
        final _Shard shard;
        final activeCanvas = canvasOnly || activePath != null && LibraryPaths.equals(activePath, entry.path);
        if (activeCanvas) {
          final sources = await core.activeSearchSources();
          shard = _Shard(activeId, [for (final s in sources) _Source(s.id, s.text, s.position, s.pdf, s.page)]);
          final hits = shard.find(entry, needle, 'active', kinds);
          if (canvasOnly) {
            for (final item in core.listEmbeds()) {
              final kind = switch (item.kind) {
                core.EmbedKind.pdf => SearchKind.pdfName,
                core.EmbedKind.image => SearchKind.image,
                core.EmbedKind.visual => SearchKind.visual,
                core.EmbedKind.web => SearchKind.web,
                core.EmbedKind.text || core.EmbedKind.page || core.EmbedKind.sound || core.EmbedKind.mindMap => null,
              };
              if (kind == null || !kinds.contains(kind)) continue;
              hits.addAll(_Source(item.id, item.name, []).matches(entry, kind, needle, activeId, 'active'));
            }
          }
          if (hits.isNotEmpty && wanted?.call() != false) yield hits;
        } else {
          final name = _digest(entry.path);
          live.add(name);
          await _ready(current);
          final loaded = await _read(entry.path, entry.path, name, false, current);
          shard = loaded.$2;
          if (background) _loaded.remove(name);
          if (!current()) return;
          if (!background) {
            final hits = shard.find(entry, needle, loaded.$1, kinds);
            if (hits.isNotEmpty) yield hits;
          }
        }
        if (!kinds.contains(SearchKind.pdf)) continue;
        final links = switch (activeLinks) {
          final active? when activeCanvas && active.canvas == activePath => active,
          _ => PdfLinks(root, entry.path),
        };
        for (final source in shard.sources) {
          final pdf = source.pdf;
          if (pdf == null || !pdf.original && root.isEmpty) continue;
          try {
            final path = pdf.original ? links.resolve(pdf.link) : '${CanvasFolder.pdfFolder(root)}/${pdf.link}';
            if (path == null) continue;
            final portable = links.isPortable(path);
            bool permitted() => current() && (!portable || PdfLinks.regularFile(path));
            if (!current()) return;
            await _ready(permitted);
            final name = 'pdf-${_digest(path)}';
            if (!live.add(name) && background) continue;
            await for (final local in _pdfFile(path)) {
              if (permitted() && !drawing) await _checkProvider(path);
              await _ready(permitted, path: path);
              final (revision, book) = await _read(path, local, name, true, permitted, portable: portable);
              if (!permitted()) continue;
              if (background) {
                _loaded.remove(name);
                continue;
              }
              final hits = <LibraryHit>[];
              for (final indexed in book.sources) {
                final page = indexed.id;
                if (pdf.pages.isNotEmpty && !pdf.pages.any((r) => page >= r.$1 && page < r.$1 + r.$2)) continue;
                if (!current()) return;
                hits.addAll(
                  indexed.matches(
                    entry,
                    SearchKind.pdf,
                    needle,
                    shard.canvasId,
                    revision,
                    embedId: source.id,
                    page: (name: source.text, page: page, path: path, revision: revision, portable: portable),
                  ),
                );
                if (hits.length == 32) {
                  await _checkProvider(path);
                  await _ready(permitted, path: path);
                  yield hits.toList();
                  hits.clear();
                }
              }
              if (hits.isNotEmpty) {
                await _checkProvider(path);
                await _ready(permitted, path: path);
                yield hits;
              }
            }
          } catch (_) {
            continue;
          }
        }
      } catch (_) {
        continue;
      }
    }
    final cache = directory;
    if (background && cache != null && wanted?.call() != false && await cache.exists()) {
      await for (final file in cache.list(followLinks: false)) {
        final name = LibraryPaths.basename(file.path);
        if (file is File && !live.contains(name)) await file.delete();
      }
    }
  }
}

Stream<String> _pdfFile(String path) async* {
  if (!path.startsWith('content://')) {
    yield path;
    return;
  }
  final file = await storageAccessChannel.invokeMethod<String>('openPdf', path);
  if (file == null) return;
  try {
    yield file;
  } finally {
    await storageAccessChannel.invokeMethod<void>('closePdf', file);
  }
}

Future<String> _fileRevision(String path, bool portable) => Isolate.run(() {
  if (portable && !PdfLinks.regularFile(path)) throw FileSystemException('Missing file', path);
  return _fingerprint(path);
});
