import 'dart:async';

import 'package:canvelis/ai/reference_read.dart';
import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/screens/assistant_chat.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' show EmbedKind, EmbedListItem, TextEmbed;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

class _Engine extends Fake implements RustEngine {
  @override
  List<EmbedListItem> listEmbeds() => [
    EmbedListItem(id: 7, name: 'Topic', floating: true, assetId: 0, kind: EmbedKind.text, damaged: false,
        layerIndex: 0, layerCount: 1),
  ];

  @override
  TextEmbed? textEmbed(int id) => TextEmbed(text: 'Original words', color: 0, size: 14, wrap: 0, stamp: 1);
}

void main() {
  for (final when in ['before lookup', 'during lookup', 'removed', 'stopped']) {
    testWidgets('named source lifetime ends $when', (tester) async {
      var generation = 1;
      final ref = NamedReference.capture(_Engine(), 7, 'Topic', current: () => generation == 1);
      final chat = AssistantChat();
      addTearDown(chat.dispose);
      final lookup = Completer<String?>();
      var reads = 0;
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) {
          reads++;
          return lookup.future;
        },
      );
      if (when == 'before lookup') generation++;
      var accepted = false;
      final result = chat.send(const DeviceSettings(), 'Question', null, () => accepted = true, selected: [ref]);
      await tester.pump();
      expect(reads, when == 'before lookup' ? 0 : 1);
      if (when == 'removed') {
        ref.revoke();
        chat.cancelReferences();
      } else if (when == 'stopped') {
        chat.stop();
      } else {
        generation++;
      }
      lookup.complete(null);
      await result;
      expect(chat.busy, isFalse);
      expect(accepted, isFalse);
      if (when.endsWith('lookup')) {
        expect(chat.error, contains('reference changed'));
      } else {
        expect(chat.error, isNull);
      }
    });
  }
}
