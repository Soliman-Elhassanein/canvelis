import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('the Android page client passes every plugin callback to the original client', () {
    final config = File('.dart_tool/package_config.json');
    final packages = jsonDecode(config.readAsStringSync())['packages'] as List;
    final plugin = packages.singleWhere((entry) => entry['name'] == 'webview_flutter_android');
    final root = config.absolute.uri.resolve("${plugin['rootUri']}/");
    final source = File.fromUri(root.resolve('android/src/main/java/io/flutter/plugins/webviewflutter/WebViewClientProxyApi.java'))
        .readAsStringSync();
    final client = source.split('class WebViewClientImpl extends WebViewClient {').last.split('\n  }').first;
    final ours = File('android/app/src/direct/java/com/canvelis/canvelis/PageClient.java').readAsStringSync();
    final callback = RegExp(r'@Override\s+public\s+\w+\s+(\w+)\(([^)]*)\)\s*\{');
    final methods = callback.allMatches(client);
    expect(methods, isNotEmpty);
    expect(methods.length, '@Override'.allMatches(client).length);
    for (final method in methods) {
      final name = method[1]!;
      final types = method[2]!.split(',').map((arg) => arg.trim().split(RegExp(r'\s+')).reversed.elementAt(1).split('.').last);
      final implementation = callback.allMatches(ours).singleWhere((m) => m[1] == name);
      final parameters = implementation[2]!.split(', ').map((arg) => arg.split(' '));
      expect(parameters.map((arg) => arg.first), types, reason: name);
      final body = ours.substring(implementation.end).split('\n    }').first;
      expect(body, contains('original.$name(${parameters.map((arg) => arg.last).join(', ')})'));
    }
  });
}
