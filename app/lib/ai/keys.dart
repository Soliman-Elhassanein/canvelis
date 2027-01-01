import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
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

  static final _writes = <String, ValueNotifier<int>>{};

  ValueListenable<int> pendingWrites(AiService service, {String? address}) =>
      _writes.putIfAbsent(_name(service, address), () => ValueNotifier(0));

  String _name(AiService service, String? address) {
    if (!service.customAddress || service != AiService.other && (address == null || address == service.address)) {
      return 'ai.${service.name}';
    }
    if (address == null) throw AiFault.address;
    return 'ai.${service.name}.${sha256.convert(utf8.encode(address))}';
  }

  Future<StoredKey> read(AiService service, {String? address}) async {
    final name = _name(service, address);
    if ((_writes[name]?.value ?? 0) != 0) throw AiFault.storage;
    if (_session.containsKey(name)) return StoredKey(_session[name], memoryOnly: true);
    try {
      return StoredKey(await _storage.read(key: name), memoryOnly: false);
    } catch (_) {
      throw AiFault.storage;
    }
  }

  Future<void> _replace(String name, String? key) async {
    if (key == null) {
      await _storage.delete(key: name);
    } else {
      await _storage.write(key: name, value: key);
    }
  }

  Future<bool> save(AiService service, String? key, {String? address, Future<void> Function()? commit}) async {
    final name = _name(service, address);
    final writes = _writes.putIfAbsent(name, () => ValueNotifier(0));
    if (writes.value != 0) throw AiFault.storage;
    writes.value++;
    try {
      String? previous;
      var durable = true;
      try {
        if (commit != null) previous = await _storage.read(key: name);
        await _replace(name, key);
      } catch (_) {
        if (!Platform.isLinux || key == null && !_session.containsKey(name)) throw AiFault.storage;
        durable = false;
      }
      if (commit != null) {
        try {
          await commit();
        } catch (_) {
          if (durable) {
            try {
              await _replace(name, previous);
            } catch (_) {
              _session.putIfAbsent(name, () => previous);
              throw AiFault.storage;
            }
          }
          rethrow;
        }
      }
      if (durable) {
        _session.remove(name);
      } else {
        _session[name] = key;
      }
      return durable;
    } finally {
      writes.value--;
    }
  }
}
