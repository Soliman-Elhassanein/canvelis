import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_secure_storage/flutter_secure_storage.dart';

import 'service.dart';

class StoredKey {
  const StoredKey(this.key, {required this.memoryOnly});
  final String? key;
  final bool memoryOnly;
}

class AiKeys {
  static const _storage = FlutterSecureStorage();
  static final _session = <String, String?>{};

  String _name(AiService service, String? address) {
    if (service != AiService.other) return 'ai.${service.name}';
    if (address == null) throw AiFault.address;
    return 'ai.other.${sha256.convert(utf8.encode(address))}';
  }

  Future<StoredKey> read(AiService service, {String? address}) async {
    final name = _name(service, address);
    if (_session.containsKey(name)) return StoredKey(_session[name], memoryOnly: true);
    try {
      return StoredKey(await _storage.read(key: name), memoryOnly: false);
    } catch (_) {
      if (!Platform.isLinux) throw AiFault.storage;
      return StoredKey(null, memoryOnly: true);
    }
  }

  Future<bool> save(AiService service, String? key, {String? address}) async {
    final name = _name(service, address);
    try {
      if (key == null) {
        await _storage.delete(key: name);
      } else {
        await _storage.write(key: name, value: key);
      }
      _session.remove(name);
      return true;
    } catch (_) {
      if (!Platform.isLinux) throw AiFault.storage;
      _session[name] = key;
      return false;
    }
  }
}
