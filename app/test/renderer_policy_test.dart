import 'dart:io';

import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' as frb show PlatformInt64Util;
import 'package:flutter_test/flutter_test.dart';

import 'support/frames.dart';

void main() {
  group('RendererPolicy.resolve', () {
    test('defaults all five native platforms to hardware-probed direct Vello with CPU readback fallback and GPU compose', () {
      const nativePlatforms = [
        TargetPlatform.linux,
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.android,
        TargetPlatform.iOS,
      ];
      for (final platform in nativePlatforms) {
        final policy = RendererPolicy.resolve(
          platform: platform,
          isWeb: false,
        );
        expect(policy.directMode, DirectMode.on, reason: '$platform native default');
        expect(policy.readbackPreferGpu, isFalse, reason: '$platform native default fallback');
        expect(policy.composeEnabled, isTrue, reason: '$platform native default compose');
        expect(policy.composePreferGpu, isTrue, reason: '$platform native default compose gpu');
        expect(policy.modeName, 'vello_direct', reason: '$platform native default mode');
      }
    });

    test('defaults web to Vello CPU readback and CPU compose even if direct or GPU defines are set', () {
      for (final platform in TargetPlatform.values) {
        final web = RendererPolicy.resolve(
          platform: platform,
          isWeb: true,
          directDefine: 'force',
          gpuDefine: true,
        );
        expect(web.directMode, DirectMode.off, reason: 'web on $platform');
        expect(web.readbackPreferGpu, isFalse, reason: 'web on $platform');
        expect(web.composeEnabled, isTrue, reason: 'web on $platform');
        expect(web.composePreferGpu, isFalse, reason: 'web on $platform');
        expect(web.modeName, 'vello_cpu', reason: 'web on $platform');
      }
    });

    test('defaults unsupported native platforms without direct transport to Vello readback', () {
      final fuchsia = RendererPolicy.resolve(
        platform: TargetPlatform.fuchsia,
        isWeb: false,
        directDefine: 'force',
      );
      expect(fuchsia.directMode, DirectMode.off);
      expect(fuchsia.readbackPreferGpu, isTrue);
      expect(fuchsia.composeEnabled, isTrue);
      expect(fuchsia.composePreferGpu, isTrue);
      expect(fuchsia.modeName, 'vello_gpu_readback');
    });

    test('CANVELIS_VELLO_DIRECT=off selects readback-only Vello on native platforms', () {
      for (final platform in [TargetPlatform.linux, TargetPlatform.windows, TargetPlatform.android]) {
        final gpuReadback = RendererPolicy.resolve(
          platform: platform,
          isWeb: false,
          directDefine: 'off',
        );
        expect(gpuReadback.directMode, DirectMode.off, reason: '$platform gpu readback');
        expect(gpuReadback.readbackPreferGpu, isTrue, reason: '$platform gpu readback');
        expect(gpuReadback.composeEnabled, isTrue, reason: '$platform gpu readback');
        expect(gpuReadback.composePreferGpu, isTrue, reason: '$platform gpu readback');
        expect(gpuReadback.modeName, 'vello_gpu_readback', reason: '$platform gpu readback');

        final cpuReadback = RendererPolicy.resolve(
          platform: platform,
          isWeb: false,
          directDefine: 'off',
          gpuDefine: false,
        );
        expect(cpuReadback.directMode, DirectMode.off, reason: '$platform cpu readback');
        expect(cpuReadback.readbackPreferGpu, isFalse, reason: '$platform cpu readback');
        expect(cpuReadback.composeEnabled, isTrue, reason: '$platform cpu readback');
        expect(cpuReadback.composePreferGpu, isFalse, reason: '$platform cpu readback');
        expect(cpuReadback.modeName, 'vello_cpu', reason: '$platform cpu readback');
      }
    });

    test('CANVELIS_VELLO_GPU=false without explicit direct define selects Vello CPU mode on native platforms', () {
      for (final platform in [TargetPlatform.linux, TargetPlatform.macOS, TargetPlatform.iOS]) {
        final policy = RendererPolicy.resolve(
          platform: platform,
          isWeb: false,
          gpuDefine: false,
        );
        expect(policy.directMode, DirectMode.off, reason: '$platform cpu');
        expect(policy.readbackPreferGpu, isFalse, reason: '$platform cpu');
        expect(policy.composeEnabled, isTrue, reason: '$platform cpu');
        expect(policy.composePreferGpu, isFalse, reason: '$platform cpu');
        expect(policy.modeName, 'vello_cpu', reason: '$platform cpu');
      }
    });

    test('preserves explicit force and on direct diagnostic controls across native platforms', () {
      for (final platform in [
        TargetPlatform.linux,
        TargetPlatform.windows,
        TargetPlatform.macOS,
        TargetPlatform.android,
        TargetPlatform.iOS,
      ]) {
        final forced = RendererPolicy.resolve(
          platform: platform,
          isWeb: false,
          directDefine: 'force',
        );
        expect(forced.directMode, DirectMode.force, reason: '$platform force');
        expect(forced.readbackPreferGpu, isFalse, reason: '$platform force');
        expect(forced.composeEnabled, isTrue, reason: '$platform force');
        expect(forced.composePreferGpu, isTrue, reason: '$platform force');
        expect(forced.modeName, 'vello_direct', reason: '$platform force');

        final on = RendererPolicy.resolve(
          platform: platform,
          isWeb: false,
          directDefine: 'on',
        );
        expect(on.directMode, DirectMode.on, reason: '$platform on');
        expect(on.readbackPreferGpu, isFalse, reason: '$platform on');
      }
    });

    test('CANVELIS_VELLO_COMPOSE=false disables composer without disabling Vello ink path', () {
      final nativePolicy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        composeDefine: false,
      );
      expect(nativePolicy.directMode, DirectMode.on);
      expect(nativePolicy.composeEnabled, isFalse);
      expect(nativePolicy.modeName, 'vello_direct');

      final webPolicy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: true,
        composeDefine: false,
      );
      expect(webPolicy.directMode, DirectMode.off);
      expect(webPolicy.readbackPreferGpu, isFalse);
      expect(webPolicy.composeEnabled, isFalse);
      expect(webPolicy.modeName, 'vello_cpu');
    });

    test('unknown direct define values normalize to DirectMode.off while keeping Vello active', () {
      final policy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        directDefine: 'invalid',
      );
      expect(policy.directMode, DirectMode.off);
      expect(policy.readbackPreferGpu, isTrue);
      expect(policy.modeName, 'vello_gpu_readback');
    });

    test('createPresenter always constructs Vello tiles across direct, readback, and web policies', () {
      final readback = RendererPolicy.resolve(
        platform: TargetPlatform.linux, isWeb: false, directDefine: 'off', gpuDefine: false,
      ).createPresenter(
        frames: Frames(),
      );
      addTearDown(readback.dispose);
      expect(readback.vello!.preferGpu, isFalse);
      expect(readback.vello, isNot(isA<DirectVelloTiles>()));
      expect(readback.composer, isNotNull);

      final presenter = RendererPolicy.resolve(
        platform: TargetPlatform.android, isWeb: false,
      ).createPresenter(
        frames: Frames(),
      );
      addTearDown(presenter.dispose);
      expect(presenter.vello, isA<DirectVelloTiles>());
      final direct = presenter.vello! as DirectVelloTiles;
      expect(direct.fallback!.preferGpu, isFalse);
      expect(direct.texture, isNotNull);
      expect(direct.texture!.mode, DirectMode.on);
      expect(presenter.composer, isNotNull);

      final web = RendererPolicy.resolve(
        platform: TargetPlatform.linux, isWeb: true,
      ).createPresenter(
        frames: Frames(),
      );
      addTearDown(web.dispose);
      expect(web.vello!.preferGpu, isFalse);
      expect(web.vello, isNot(isA<DirectVelloTiles>()));
      expect(web.composer, isNotNull);
    });

    test('resolveHostPlatform avoids dart:io on web and uses Vello CPU policy', () {
      expect(RendererPolicy.resolveHostPlatform(isWeb: true), defaultTargetPlatform);
      final webPolicy = RendererPolicy.fromEnvironment(isWeb: true);
      expect(webPolicy.directMode, DirectMode.off);
      expect(webPolicy.readbackPreferGpu, isFalse);
      expect(webPolicy.composeEnabled, isTrue);
      expect(webPolicy.composePreferGpu, isFalse);
      expect(webPolicy.modeName, 'vello_cpu');
    });

    test('obsolete CANVELIS_VELLO rollback flag cannot bypass Vello in production policy or source', () {
      final policy = RendererPolicy.fromEnvironment(platform: TargetPlatform.linux, isWeb: false);
      expect(policy.modeName, isNot('default'));
      final presenter = policy.createPresenter(frames: Frames());
      addTearDown(presenter.dispose);
      expect(presenter.vello, isNotNull);

      final legacyFlag = RegExp(r'''CANVELIS_VELLO(?![A-Z_])''');
      for (final file in Directory('lib').listSync(recursive: true).whereType<File>()) {
        if (!file.path.endsWith('.dart') || file.path.contains('/src/rust/')) continue;
        final text = file.readAsStringSync();
        expect(legacyFlag.hasMatch(text), isFalse, reason: '${file.path} must not read CANVELIS_VELLO rollback flag');
      }
    });

    test('uint64ListFromBigInts preserves full 64-bit unsigned values without high-bit loss', () {
      final values = <BigInt>[
        BigInt.zero,
        BigInt.one,
        BigInt.parse('9007199254740993'),
        BigInt.parse('9223372036854775807'),
        BigInt.parse('9223372036854775808'),
        BigInt.parse('16045690984833335023'),
        BigInt.parse('18446744073709551615'),
      ];
      final list = uint64ListFromBigInts(values);
      expect(list.length, values.length);
      for (var i = 0; i < values.length; i++) {
        expect(list[i], values[i], reason: 'index $i must preserve 64-bit value ${values[i]}');
      }
    });

    test('PlatformInt64Util preserves signed native integers across bridge boundary', () {
      for (final value in [0, 1, -1, 42, -9007199254740991, 9007199254740991]) {
        expect(frb.PlatformInt64Util.from(value).toInt(), value);
      }
    });
  });
}
