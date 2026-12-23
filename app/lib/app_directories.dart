import 'package:flutter/services.dart';

import 'canvas/adapters/local_store_web.dart' if (dart.library.io) 'canvas/adapters/local_store_io.dart' as platform;

const appDirectoriesChannel = OptionalMethodChannel('canvelis/updates');

Future<void> locateAppDirectories() async {
  final directories = await appDirectoriesChannel.invokeMapMethod<String, String>('directories');
  platform.useAppDirectories(data: directories?['data'], cache: directories?['cache']);
}
