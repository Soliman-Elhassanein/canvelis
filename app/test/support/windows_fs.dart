import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/library_paths.dart';
import 'package:path/path.dart' as p;

class WindowsTestFs {
  WindowsTestFs._(this._backing, this._outer);

  final Directory _backing;
  final _WinIoOverrides _outer;
  final Map<String, String> _uncCasing = {};

  static Future<WindowsTestFs> create() async {
    final backing = await Directory.systemTemp.createTemp('canvelis-winfs-');
    final drives = Directory('${backing.path}/drives')..createSync(recursive: true);
    Directory('${drives.path}/c').createSync(recursive: true);
    return WindowsTestFs._(backing, _WinIoOverrides());
  }

  Future<void> dispose() async {
    if (_backing.existsSync()) {
      await _backing.delete(recursive: true);
    }
  }

  Future<T> run<T>(Future<T> Function() body) async {
    final previous = LibraryPaths.context;
    LibraryPaths.context = p.windows;
    try {
      return await IOOverrides.runWithIOOverrides(body, _ScopedWinOverrides(this));
    } finally {
      LibraryPaths.context = previous;
    }
  }

  ({bool isUnc, bool verbatim}) _rootFlags(String input) {
    final prefix = p.windows.rootPrefix(p.windows.normalize(input));
    if (prefix.toUpperCase() == r'\\?\UNC') return (isUnc: true, verbatim: true);
    if (prefix.startsWith(r'\\?\')) return (isUnc: false, verbatim: true);
    if (prefix.startsWith(r'\\')) return (isUnc: true, verbatim: false);
    return (isUnc: false, verbatim: false);
  }

  String _rawBackingPath(String path) {
    if (path.isEmpty || path.contains('\x00')) return '${_backing.path}/invalid/empty';
    if (path.startsWith(_backing.path)) return path;

    final norm = p.windows.normalize(path);
    if (!p.windows.isAbsolute(norm)) {
      return '${_backing.path}/invalid/${Uri.encodeComponent(path)}';
    }

    final parts = p.windows.split(norm);
    final root = parts.first;
    final String base;
    final List<String> segments;

    if (p.windows.isRootRelative(norm)) {
      base = '${_backing.path}/drives/c';
      segments = parts.sublist(1);
    } else if (root.toUpperCase() == r'\\?\UNC') {
      if (parts.length < 3 || parts[1].isEmpty || parts[2].isEmpty) {
        return '${_backing.path}/invalid/${Uri.encodeComponent(path)}';
      }
      final serverLower = parts[1].toLowerCase();
      final shareLower = parts[2].toLowerCase();
      _uncCasing.putIfAbsent('$serverLower/$shareLower', () => '${parts[1]}\\${parts[2]}');
      base = '${_backing.path}/unc/$serverLower/$shareLower';
      segments = parts.sublist(3);
    } else if (root.startsWith(r'\\?\')) {
      if (root.length < 6 || root[5] != ':') {
        return '${_backing.path}/invalid/${Uri.encodeComponent(path)}';
      }
      base = '${_backing.path}/drives/${root[4].toLowerCase()}';
      segments = parts.sublist(1);
    } else if (root.startsWith(r'\\.') || root.startsWith(r'\\')) {
      if (root.startsWith(r'\\.')) {
        return '${_backing.path}/invalid/${Uri.encodeComponent(path)}';
      }
      final uncParts = root.substring(2).split(r'\').where((s) => s.isNotEmpty).toList();
      if (uncParts.length < 2) {
        return '${_backing.path}/invalid/${Uri.encodeComponent(path)}';
      }
      final serverLower = uncParts[0].toLowerCase();
      final shareLower = uncParts[1].toLowerCase();
      _uncCasing.putIfAbsent('$serverLower/$shareLower', () => '${uncParts[0]}\\${uncParts[1]}');
      base = '${_backing.path}/unc/$serverLower/$shareLower';
      segments = parts.sublist(1);
    } else {
      base = '${_backing.path}/drives/${root[0].toLowerCase()}';
      segments = parts.sublist(1);
    }

    var current = base;
    for (final segment in segments) {
      final matched = _matchChildCaseInsensitive(current, segment);
      current = '$current/$matched';
    }
    return current;
  }

  String _matchChildCaseInsensitive(String dirPath, String wanted) {
    final dir = _outer.rawDirectory(dirPath);
    if (!dir.existsSync()) return wanted;
    final lower = wanted.toLowerCase();
    for (final entity in dir.listSync(followLinks: false)) {
      final idx = entity.path.lastIndexOf('/');
      final name = idx < 0 ? entity.path : entity.path.substring(idx + 1);
      if (name.toLowerCase() == lower) return name;
    }
    return wanted;
  }

  String _toWindowsPath(String realPath, {bool verbatimDrive = false, bool verbatimUnc = false}) {
    final prefix = _backing.path;
    if (!realPath.startsWith(prefix)) return realPath;
    final rel = realPath.substring(prefix.length).replaceAll(RegExp(r'^/+'), '');
    final parts = rel.isEmpty ? <String>[] : rel.split('/');
    if (parts.length >= 2 && parts[0] == 'drives') {
      final drive = parts[1].toUpperCase();
      final rest = parts.sublist(2);
      final root = verbatimDrive ? '\\\\?\\$drive:\\' : '$drive:\\';
      return rest.isEmpty ? root : '$root${rest.join(r'\')}';
    }
    if (parts.length >= 3 && parts[0] == 'unc') {
      final key = '${parts[1]}/${parts[2]}';
      final display = _uncCasing[key] ?? '${parts[1]}\\${parts[2]}';
      final rest = parts.sublist(3);
      final root = verbatimUnc ? '\\\\?\\UNC\\$display' : '\\\\$display';
      return rest.isEmpty ? root : '$root\\${rest.join(r'\')}';
    }
    return realPath;
  }

  String _resolveWindows(String realPath, String sourceInput) {
    final flags = _rootFlags(sourceInput);
    return _toWindowsPath(
      realPath,
      verbatimDrive: !flags.isUnc && flags.verbatim,
      verbatimUnc: flags.isUnc && flags.verbatim,
    );
  }

  String _winParent(String path) => p.windows.dirname(path);

  FileSystemEntity _wrapEntity(FileSystemEntity raw, {String? sourceInput}) {
    final winPath = sourceInput == null ? _toWindowsPath(raw.path) : _resolveWindows(raw.path, sourceInput);
    if (raw is Link) return _WinLink(this, winPath, raw);
    if (raw is Directory) return _WinDirectory(this, winPath, raw);
    return _WinFile(this, winPath, raw as File);
  }
}

base class _WinIoOverrides extends IOOverrides {
  Directory rawDirectory(String path) => super.createDirectory(path);
  File rawFile(String path) => super.createFile(path);
  Link rawLink(String path) => super.createLink(path);
  Future<FileStat> rawStat(String path) => super.stat(path);
  FileStat rawStatSync(String path) => super.statSync(path);
  Future<FileSystemEntityType> rawType(String path, bool followLinks) => super.fseGetType(path, followLinks);
  FileSystemEntityType rawTypeSync(String path, bool followLinks) => super.fseGetTypeSync(path, followLinks);
  Future<bool> rawIdentical(String a, String b) => super.fseIdentical(a, b);
  bool rawIdenticalSync(String a, String b) => super.fseIdenticalSync(a, b);
}

base class _ScopedWinOverrides extends IOOverrides {
  _ScopedWinOverrides(this.fs);

  final WindowsTestFs fs;

  @override
  Directory createDirectory(String path) => _WinDirectory(fs, path, fs._outer.rawDirectory(fs._rawBackingPath(path)));

  @override
  File createFile(String path) => _WinFile(fs, path, fs._outer.rawFile(fs._rawBackingPath(path)));

  @override
  Link createLink(String path) => _WinLink(fs, path, fs._outer.rawLink(fs._rawBackingPath(path)));

  @override
  Future<FileStat> stat(String path) => fs._outer.rawStat(fs._rawBackingPath(path));

  @override
  FileStat statSync(String path) => fs._outer.rawStatSync(fs._rawBackingPath(path));

  @override
  Future<FileSystemEntityType> fseGetType(String path, bool followLinks) =>
      fs._outer.rawType(fs._rawBackingPath(path), followLinks);

  @override
  FileSystemEntityType fseGetTypeSync(String path, bool followLinks) =>
      fs._outer.rawTypeSync(fs._rawBackingPath(path), followLinks);

  @override
  Future<bool> fseIdentical(String path1, String path2) =>
      fs._outer.rawIdentical(fs._rawBackingPath(path1), fs._rawBackingPath(path2));

  @override
  bool fseIdenticalSync(String path1, String path2) =>
      fs._outer.rawIdenticalSync(fs._rawBackingPath(path1), fs._rawBackingPath(path2));
}

class _WinDirectory implements Directory {
  _WinDirectory(this.fs, this.path, this._raw);

  final WindowsTestFs fs;
  @override
  final String path;
  final Directory _raw;

  @override
  Directory get absolute => this;

  @override
  bool get isAbsolute => true;

  @override
  Directory get parent {
    final parentPath = fs._winParent(path);
    return _WinDirectory(fs, parentPath, fs._outer.rawDirectory(fs._rawBackingPath(parentPath)));
  }

  @override
  Uri get uri => Uri.directory(path, windows: true);

  @override
  Future<Directory> create({bool recursive = false}) async {
    await _raw.create(recursive: recursive);
    return this;
  }

  @override
  void createSync({bool recursive = false}) => _raw.createSync(recursive: recursive);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await _raw.delete(recursive: recursive);
    return this;
  }

  @override
  void deleteSync({bool recursive = false}) => _raw.deleteSync(recursive: recursive);

  @override
  Future<bool> exists() => _raw.exists();

  @override
  bool existsSync() => _raw.existsSync();

  @override
  Stream<FileSystemEntity> list({bool recursive = false, bool followLinks = true}) =>
      _raw.list(recursive: recursive, followLinks: followLinks).map((e) => fs._wrapEntity(e, sourceInput: path));

  @override
  List<FileSystemEntity> listSync({bool recursive = false, bool followLinks = true}) =>
      _raw.listSync(recursive: recursive, followLinks: followLinks).map((e) => fs._wrapEntity(e, sourceInput: path)).toList();

  @override
  Future<Directory> rename(String newPath) async {
    final rawDest = fs._rawBackingPath(newPath);
    final moved = await _raw.rename(rawDest);
    return fs._wrapEntity(moved, sourceInput: newPath) as Directory;
  }

  @override
  Directory renameSync(String newPath) {
    final rawDest = fs._rawBackingPath(newPath);
    final moved = _raw.renameSync(rawDest);
    return fs._wrapEntity(moved, sourceInput: newPath) as Directory;
  }

  @override
  Future<String> resolveSymbolicLinks() async => fs._resolveWindows(await _raw.resolveSymbolicLinks(), path);

  @override
  String resolveSymbolicLinksSync() => fs._resolveWindows(_raw.resolveSymbolicLinksSync(), path);

  @override
  Future<FileStat> stat() => _raw.stat();

  @override
  FileStat statSync() => _raw.statSync();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WinFile implements File {
  _WinFile(this.fs, this.path, this._raw);

  final WindowsTestFs fs;
  @override
  final String path;
  final File _raw;

  @override
  File get absolute => this;

  @override
  bool get isAbsolute => true;

  @override
  Directory get parent {
    final parentPath = fs._winParent(path);
    return _WinDirectory(fs, parentPath, fs._outer.rawDirectory(fs._rawBackingPath(parentPath)));
  }

  @override
  Uri get uri => Uri.file(path, windows: true);

  @override
  Future<File> create({bool recursive = false, bool exclusive = false}) async {
    await _raw.create(recursive: recursive, exclusive: exclusive);
    return this;
  }

  @override
  void createSync({bool recursive = false, bool exclusive = false}) =>
      _raw.createSync(recursive: recursive, exclusive: exclusive);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await _raw.delete(recursive: recursive);
    return this;
  }

  @override
  void deleteSync({bool recursive = false}) => _raw.deleteSync(recursive: recursive);

  @override
  Future<bool> exists() => _raw.exists();

  @override
  bool existsSync() => _raw.existsSync();

  @override
  Future<Uint8List> readAsBytes() => _raw.readAsBytes();

  @override
  Uint8List readAsBytesSync() => _raw.readAsBytesSync();

  @override
  Future<String> readAsString({Encoding encoding = utf8}) => _raw.readAsString(encoding: encoding);

  @override
  String readAsStringSync({Encoding encoding = utf8}) => _raw.readAsStringSync(encoding: encoding);

  @override
  Future<File> rename(String newPath) async {
    final rawDest = fs._rawBackingPath(newPath);
    final moved = await _raw.rename(rawDest);
    return fs._wrapEntity(moved, sourceInput: newPath) as File;
  }

  @override
  File renameSync(String newPath) {
    final rawDest = fs._rawBackingPath(newPath);
    final moved = _raw.renameSync(rawDest);
    return fs._wrapEntity(moved, sourceInput: newPath) as File;
  }

  @override
  Future<String> resolveSymbolicLinks() async => fs._resolveWindows(await _raw.resolveSymbolicLinks(), path);

  @override
  String resolveSymbolicLinksSync() => fs._resolveWindows(_raw.resolveSymbolicLinksSync(), path);

  @override
  Future<dynamic> setLastModified(DateTime time) => _raw.setLastModified(time);

  @override
  void setLastModifiedSync(DateTime time) => _raw.setLastModifiedSync(time);

  @override
  Future<FileStat> stat() => _raw.stat();

  @override
  FileStat statSync() => _raw.statSync();

  @override
  Future<File> writeAsBytes(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) async {
    await _raw.writeAsBytes(bytes, mode: mode, flush: flush);
    return this;
  }

  @override
  void writeAsBytesSync(List<int> bytes, {FileMode mode = FileMode.write, bool flush = false}) =>
      _raw.writeAsBytesSync(bytes, mode: mode, flush: flush);

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) async {
    await _raw.writeAsString(contents, mode: mode, encoding: encoding, flush: flush);
    return this;
  }

  @override
  void writeAsStringSync(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => _raw.writeAsStringSync(contents, mode: mode, encoding: encoding, flush: flush);

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _WinLink implements Link {
  _WinLink(this.fs, this.path, this._raw);

  final WindowsTestFs fs;
  @override
  final String path;
  final Link _raw;

  @override
  Link get absolute => this;

  @override
  bool get isAbsolute => true;

  @override
  Directory get parent {
    final parentPath = fs._winParent(path);
    return _WinDirectory(fs, parentPath, fs._outer.rawDirectory(fs._rawBackingPath(parentPath)));
  }

  @override
  Uri get uri => Uri.file(path, windows: true);

  @override
  Future<Link> create(String target, {bool recursive = false}) async {
    await _raw.create(fs._rawBackingPath(target), recursive: recursive);
    return this;
  }

  @override
  void createSync(String target, {bool recursive = false}) =>
      _raw.createSync(fs._rawBackingPath(target), recursive: recursive);

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) async {
    await _raw.delete(recursive: recursive);
    return this;
  }

  @override
  void deleteSync({bool recursive = false}) => _raw.deleteSync(recursive: recursive);

  @override
  Future<bool> exists() => _raw.exists();

  @override
  bool existsSync() => _raw.existsSync();

  @override
  Future<String> resolveSymbolicLinks() async => fs._resolveWindows(await _raw.resolveSymbolicLinks(), path);

  @override
  String resolveSymbolicLinksSync() => fs._resolveWindows(_raw.resolveSymbolicLinksSync(), path);

  @override
  Future<FileStat> stat() => _raw.stat();

  @override
  FileStat statSync() => _raw.statSync();

  @override
  Future<String> target() async => fs._toWindowsPath(await _raw.target());

  @override
  String targetSync() => fs._toWindowsPath(_raw.targetSync());

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}
