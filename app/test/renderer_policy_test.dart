import 'package:canvelis/canvas/render/renderer_policy.dart';
import 'package:canvelis/canvas/render/vello_texture.dart';
import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform;
import 'package:flutter_rust_bridge/flutter_rust_bridge_for_generated.dart' as frb show PlatformInt64Util;
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('RendererPolicy.resolve', () {
    test('enables Vello direct with CPU readback fallback and GPU compose by default on Linux', () {
      final policy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
      );

      expect(policy.velloEnabled, isTrue);
      expect(policy.directMode, DirectMode.on);
      expect(policy.readbackEnabled, isTrue);
      expect(policy.readbackPreferGpu, isFalse);
      expect(policy.composeEnabled, isTrue);
      expect(policy.composePreferGpu, isTrue);
      expect(policy.modeName, 'vello_direct');
    });

    test('keeps pre-Vello legacy default on every non-Linux platform and web', () {
      for (final platform in TargetPlatform.values) {
        if (platform == TargetPlatform.linux) continue;
        final native = RendererPolicy.resolve(platform: platform, isWeb: false);
        expect(native.velloEnabled, isFalse, reason: '$platform native must stay gated');
        expect(native.directMode, DirectMode.off, reason: '$platform native direct must stay off');
        expect(native.readbackEnabled, isFalse);
        expect(native.composeEnabled, isFalse);
        expect(native.modeName, 'default');
      }

      for (final platform in TargetPlatform.values) {
        final web = RendererPolicy.resolve(platform: platform, isWeb: true);
        expect(web.velloEnabled, isFalse, reason: 'web on $platform must stay gated');
        expect(web.directMode, DirectMode.off);
        expect(web.readbackEnabled, isFalse);
        expect(web.composeEnabled, isFalse);
        expect(web.modeName, 'default');
      }
    });

    test('CANVELIS_VELLO=false rolls back Linux default to pre-Vello legacy regardless of direct define', () {
      for (final direct in [null, '', 'off', 'on', 'force']) {
        final policy = RendererPolicy.resolve(
          platform: TargetPlatform.linux,
          isWeb: false,
          velloDefine: false,
          directDefine: direct,
        );
        expect(policy.velloEnabled, isFalse, reason: 'direct=$direct');
        expect(policy.directMode, DirectMode.off, reason: 'direct=$direct');
        expect(policy.readbackEnabled, isFalse, reason: 'direct=$direct');
        expect(policy.composeEnabled, isFalse, reason: 'direct=$direct');
        expect(policy.modeName, 'default', reason: 'direct=$direct');
      }
    });

    test('CANVELIS_VELLO_DIRECT=off selects readback-only on Linux default', () {
      final gpuReadback = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        directDefine: 'off',
      );
      expect(gpuReadback.velloEnabled, isTrue);
      expect(gpuReadback.directMode, DirectMode.off);
      expect(gpuReadback.readbackEnabled, isTrue);
      expect(gpuReadback.readbackPreferGpu, isTrue);
      expect(gpuReadback.composeEnabled, isTrue);
      expect(gpuReadback.composePreferGpu, isTrue);
      expect(gpuReadback.modeName, 'vello_gpu_readback');

      final cpuReadback = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        directDefine: 'off',
        gpuDefine: false,
      );
      expect(cpuReadback.velloEnabled, isTrue);
      expect(cpuReadback.directMode, DirectMode.off);
      expect(cpuReadback.readbackEnabled, isTrue);
      expect(cpuReadback.readbackPreferGpu, isFalse);
      expect(cpuReadback.composeEnabled, isTrue);
      expect(cpuReadback.composePreferGpu, isFalse);
      expect(cpuReadback.modeName, 'vello_cpu');
    });

    test('CANVELIS_VELLO_GPU=false without explicit direct define selects CPU mode on Linux', () {
      final policy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        gpuDefine: false,
      );
      expect(policy.velloEnabled, isTrue);
      expect(policy.directMode, DirectMode.off);
      expect(policy.readbackEnabled, isTrue);
      expect(policy.readbackPreferGpu, isFalse);
      expect(policy.composeEnabled, isTrue);
      expect(policy.composePreferGpu, isFalse);
      expect(policy.modeName, 'vello_cpu');
    });

    test('preserves explicit force and on direct semantics on Linux and non-Linux', () {
      final linuxForce = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        directDefine: 'force',
      );
      expect(linuxForce.velloEnabled, isTrue);
      expect(linuxForce.directMode, DirectMode.force);
      expect(linuxForce.readbackEnabled, isTrue);
      expect(linuxForce.readbackPreferGpu, isFalse);
      expect(linuxForce.composeEnabled, isTrue);
      expect(linuxForce.composePreferGpu, isTrue);

      final linuxOn = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        directDefine: 'on',
      );
      expect(linuxOn.directMode, DirectMode.on);
      expect(linuxOn.readbackEnabled, isTrue);
      expect(linuxOn.readbackPreferGpu, isFalse);

      final androidDirectOnly = RendererPolicy.resolve(
        platform: TargetPlatform.android,
        isWeb: false,
        directDefine: 'force',
      );
      expect(androidDirectOnly.velloEnabled, isFalse);
      expect(androidDirectOnly.directMode, DirectMode.force);
      expect(androidDirectOnly.readbackEnabled, isFalse);
      expect(androidDirectOnly.composeEnabled, isFalse);
      expect(androidDirectOnly.modeName, 'vello_direct');

      final androidOptIn = RendererPolicy.resolve(
        platform: TargetPlatform.android,
        isWeb: false,
        velloDefine: true,
        directDefine: 'on',
      );
      expect(androidOptIn.velloEnabled, isTrue);
      expect(androidOptIn.directMode, DirectMode.on);
      expect(androidOptIn.readbackEnabled, isTrue);
      expect(androidOptIn.readbackPreferGpu, isFalse);
      expect(androidOptIn.composeEnabled, isTrue);
      expect(androidOptIn.composePreferGpu, isTrue);
    });

    test('preserves explicit opt-in readback and CPU modes on non-Linux platforms', () {
      final windowsReadback = RendererPolicy.resolve(
        platform: TargetPlatform.windows,
        isWeb: false,
        velloDefine: true,
      );
      expect(windowsReadback.velloEnabled, isTrue);
      expect(windowsReadback.directMode, DirectMode.off);
      expect(windowsReadback.readbackEnabled, isTrue);
      expect(windowsReadback.readbackPreferGpu, isTrue);
      expect(windowsReadback.composeEnabled, isTrue);
      expect(windowsReadback.composePreferGpu, isTrue);
      expect(windowsReadback.modeName, 'vello_gpu_readback');

      final macCpu = RendererPolicy.resolve(
        platform: TargetPlatform.macOS,
        isWeb: false,
        velloDefine: true,
        gpuDefine: false,
      );
      expect(macCpu.velloEnabled, isTrue);
      expect(macCpu.directMode, DirectMode.off);
      expect(macCpu.readbackEnabled, isTrue);
      expect(macCpu.readbackPreferGpu, isFalse);
      expect(macCpu.composeEnabled, isTrue);
      expect(macCpu.composePreferGpu, isFalse);
      expect(macCpu.modeName, 'vello_cpu');
    });

    test('CANVELIS_VELLO_COMPOSE=false disables composer without disabling ink path', () {
      final policy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        composeDefine: false,
      );
      expect(policy.velloEnabled, isTrue);
      expect(policy.directMode, DirectMode.on);
      expect(policy.readbackEnabled, isTrue);
      expect(policy.composeEnabled, isFalse);
    });

    test('unknown direct define values normalize to DirectMode.off', () {
      final policy = RendererPolicy.resolve(
        platform: TargetPlatform.linux,
        isWeb: false,
        directDefine: 'invalid',
      );
      expect(policy.directMode, DirectMode.off);
      expect(policy.readbackEnabled, isTrue);
      expect(policy.readbackPreferGpu, isTrue);
    });

    test('CanvasRendererWiring builds matching components for legacy, readback, and direct policies', () {
      final legacy = CanvasRendererWiring.create(
        RendererPolicy.resolve(platform: TargetPlatform.linux, isWeb: false, velloDefine: false),
        onChange: () {},
      );
      expect(legacy.readback, isNull);
      expect(legacy.direct, isNull);
      expect(legacy.composer, isNull);
      expect(legacy.vello, isNull);
      legacy.dispose();

      final readback = CanvasRendererWiring.create(
        RendererPolicy.resolve(platform: TargetPlatform.linux, isWeb: false, directDefine: 'off', gpuDefine: false),
        onChange: () {},
      );
      expect(readback.readback, isNotNull);
      expect(readback.readback!.preferGpu, isFalse);
      expect(readback.direct, isNull);
      expect(readback.composer, isNotNull);
      expect(readback.vello, same(readback.readback));
      readback.dispose();

      final direct = CanvasRendererWiring.create(
        RendererPolicy.resolve(platform: TargetPlatform.linux, isWeb: false),
        onChange: () {},
      );
      expect(direct.readback, isNotNull);
      expect(direct.readback!.preferGpu, isFalse);
      expect(direct.direct, isNotNull);
      expect(direct.direct!.texture, isNotNull);
      expect(direct.direct!.texture!.mode, DirectMode.on);
      expect(direct.composer, isNotNull);
      expect(direct.vello, same(direct.direct));
      direct.dispose();
    });

    test('resolveHostPlatform avoids dart:io on web and preserves default legacy policy', () {
      expect(RendererPolicy.resolveHostPlatform(isWeb: true), defaultTargetPlatform);
      final webPolicy = RendererPolicy.fromEnvironment(isWeb: true);
      expect(webPolicy.velloEnabled, isFalse);
      expect(webPolicy.directMode, DirectMode.off);
      expect(webPolicy.readbackEnabled, isFalse);
      expect(webPolicy.composeEnabled, isFalse);
      expect(webPolicy.modeName, 'default');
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
