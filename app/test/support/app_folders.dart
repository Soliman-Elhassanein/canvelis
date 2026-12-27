import 'dart:io';

import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter_test/flutter_test.dart';

class AppFolders {
  late Directory root, canvases, settings, cache, journal;
}

AppFolders useAppFolders() {
  final folders = AppFolders();
  setUp(() async {
    folders.root = await Directory.systemTemp.createTemp('canvelis-app-');
    Directory make(String name) => Directory('${folders.root.path}/$name')..createSync();
    folders
      ..canvases = make('Canvases')
      ..settings = make('settings')
      ..cache = make('cache')
      ..journal = make('journal');
    core.loadScene(seed: BigInt.zero, strokes: 0);
  });
  tearDown(() => folders.root.delete(recursive: true));
  return folders;
}
