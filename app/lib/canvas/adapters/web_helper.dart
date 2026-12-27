import 'dart:async';
import 'dart:convert';
import 'dart:developer' show log;
import 'dart:io';

import 'local_store_io.dart';
import 'web_page.dart';
import 'web_blocking.dart';

typedef WebEvent = Map<String, Object?>;

class WebHelper {
  WebHelper({String? program, String? profile})
      : _program = program ?? '${File(Platform.resolvedExecutable).parent.path}/web/canvelis_web',
        _profile = profile ?? '${dataDirectory()}/web';

  WebHelper.visual({String? program})
      : _program = program ?? '${File(Platform.resolvedExecutable).parent.path}/web/canvelis_web',
        _profile = null;

  bool get visual => _profile == null;

  static final shared = WebHelper().._followSettings();

  void _followSettings() {
    if (includesBlocking && supportsBlocking) {
      webBlocking.addListener(() => tell(0, 'blocking', webBlocking.configuration));
    }
  }

  static const _startTries = 6;
  static const _tryAgainAfter = Duration(seconds: 1);

  final String _program;
  final String? _profile;
  final _pages = <int, void Function(WebEvent event)>{};
  Future<void> _turn = Future.value();
  Process? _process;
  int _lastId = 0;

  Future<void> get idle => _turn;

  Future<void> _inTurn(Future<void> Function() work) => _turn = _turn.then((_) => work()).catchError((Object error) {
    log('Talking to the web helper failed', error: error);
  });

  int open(void Function(WebEvent event) hear, Map<String, Object?> page) {
    final id = ++_lastId;
    _pages[id] = hear;
    unawaited(_inTurn(() async {
      if (!_pages.containsKey(id)) return;
      if (_process == null) {
        if (await _start() case final trouble?) {
          _pages.remove(id)?.call({'event': 'broken', 'trouble': trouble});
          return;
        }
      }
      if (_pages.containsKey(id)) _write(id, 'open', page);
    }));
    return id;
  }

  void attach(int id, void Function(WebEvent event) hear) => _pages[id] = hear;

  void tell(int id, String what, [Map<String, Object?> values = const {}]) =>
      unawaited(_inTurn(() async => _write(id, what, values)));

  void close(int id) {
    _pages.remove(id);
    unawaited(_inTurn(() async {
      _write(id, 'close', const {});
      if (_pages.isEmpty) await _stop();
    }));
  }

  void _write(int id, String what, Map<String, Object?> values) =>
      _process?.stdin.writeln(jsonEncode({'do': what, 'id': id, ...values}));

  Future<WebTrouble?> _start() async {
    for (var attempt = 1; ; attempt++) {
      final trouble = await _startOnce();
      if (visual || trouble != WebTrouble.cannotStart || attempt == _startTries || !File(_program).existsSync()) return trouble;
      await Future<void>.delayed(_tryAgainAfter);
    }
  }

  Future<WebTrouble?> _startOnce() async {
    final Process process;
    try {
      if (_profile case final profile?) {
        await Directory(profile).create(recursive: true);
        process = await Process.start(_program, [profile, _languages]);
      } else {
        if (!Platform.isLinux || !File(_program).existsSync()) return WebTrouble.cannotStart;
        process = await Process.start('/usr/bin/systemd-run', [
          '--user', '--pipe', '--wait', '--collect', '--quiet',
          '--property=RuntimeDirectory=canvelis-visual-$pid-${DateTime.now().microsecondsSinceEpoch}',
          '--property=RuntimeDirectoryMode=0700',
          '--property=MemoryMax=1G', '--property=MemorySwapMax=0', '--property=OOMPolicy=kill',
          '--property=KillMode=control-group', '--property=TimeoutStopSec=250ms',
          _program, '', _languages, '--visual',
        ]);
      }
    } on IOException catch (error) {
      log('Starting the web helper failed', error: error);
      return WebTrouble.cannotStart;
    }
    final ready = Completer<WebTrouble?>();
    process.stdin.done.ignore();
    process.stderr.drain<void>().ignore();
    process.stdout.transform(utf8.decoder).transform(const LineSplitter()).listen((line) {
      final Object? event;
      try {
        event = jsonDecode(line);
      } on FormatException {
        return;
      }
      if (event is! WebEvent) return;
      switch (event['event']) {
        case 'ready':
          ready.complete(null);
        case 'unsafe':
          ready.complete(WebTrouble.unsafe);
        default:
          final hear = _pages[event['id']];
          if (hear == null && event['event'] == 'popup') {
            close(event['child'] as int);
          } else {
            hear?.call(event);
          }
      }
    }, onDone: () {
      if (!ready.isCompleted) ready.complete(WebTrouble.cannotStart);
      if (_process != process) return;
      _process = null;
      final listeners = _pages.values.toList();
      _pages.clear();
      for (final hear in listeners) {
        hear({'event': 'broken', 'trouble': WebTrouble.crashed});
      }
    });
    final trouble = visual
        ? await ready.future.timeout(const Duration(seconds: 3), onTimeout: () => WebTrouble.unsafe)
        : await ready.future;
    if (visual && trouble != null) unawaited(process.stdin.close());
    if (trouble == null) {
      _process = process;
      if (!visual && includesBlocking && supportsBlocking && webBlocking.enabled) {
        _write(0, 'blocking', webBlocking.configuration);
      }
    }
    return trouble;
  }

  static String get _languages {
    final tag = Platform.localeName.split('.').first.replaceAll('_', '-');
    if (!RegExp(r'^[a-z]{2,3}(-[A-Za-z]+)*$').hasMatch(tag)) return 'en-US,en';
    return {tag, tag.split('-').first, 'en-US', 'en'}.join(',');
  }

  Future<void> _stop() async {
    final process = _process;
    if (process == null) return;
    _process = null;
    await process.stdin.close();
    await process.exitCode;
  }
}
