import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform, VoidCallback, defaultTargetPlatform, kIsWeb;

import 'vello_compose.dart';
import 'vello_texture.dart';
import 'vello_tiles.dart';

class RendererPolicy {
  const RendererPolicy({
    required this.velloEnabled,
    required this.directMode,
    required this.readbackEnabled,
    required this.readbackPreferGpu,
    required this.composeEnabled,
    required this.composePreferGpu,
  });

  final bool velloEnabled;
  final DirectMode directMode;
  final bool readbackEnabled;
  final bool readbackPreferGpu;
  final bool composeEnabled;
  final bool composePreferGpu;

  String get modeName {
    if (directMode != DirectMode.off) return 'vello_direct';
    if (!velloEnabled) return 'default';
    return readbackPreferGpu ? 'vello_gpu_readback' : 'vello_cpu';
  }

  static const bool? _envVello =
      bool.hasEnvironment('CANVELIS_VELLO') ? bool.fromEnvironment('CANVELIS_VELLO') : null;
  static const String? _envDirect =
      bool.hasEnvironment('CANVELIS_VELLO_DIRECT') ? String.fromEnvironment('CANVELIS_VELLO_DIRECT') : null;
  static const bool? _envGpu =
      bool.hasEnvironment('CANVELIS_VELLO_GPU') ? bool.fromEnvironment('CANVELIS_VELLO_GPU') : null;
  static const bool? _envCompose =
      bool.hasEnvironment('CANVELIS_VELLO_COMPOSE') ? bool.fromEnvironment('CANVELIS_VELLO_COMPOSE') : null;

  static TargetPlatform resolveHostPlatform({required bool isWeb}) {
    if (isWeb) return defaultTargetPlatform;
    if (Platform.isLinux) return TargetPlatform.linux;
    if (Platform.isAndroid) return TargetPlatform.android;
    if (Platform.isIOS) return TargetPlatform.iOS;
    if (Platform.isMacOS) return TargetPlatform.macOS;
    if (Platform.isWindows) return TargetPlatform.windows;
    return TargetPlatform.fuchsia;
  }

  static TargetPlatform get hostPlatform => resolveHostPlatform(isWeb: kIsWeb);

  static RendererPolicy fromEnvironment({TargetPlatform? platform, bool? isWeb}) {
    final web = isWeb ?? kIsWeb;
    return resolve(
      platform: platform ?? resolveHostPlatform(isWeb: web),
      isWeb: web,
      velloDefine: _envVello,
      directDefine: _envDirect,
      gpuDefine: _envGpu,
      composeDefine: _envCompose,
    );
  }

  static RendererPolicy resolve({
    required TargetPlatform platform,
    required bool isWeb,
    bool? velloDefine,
    String? directDefine,
    bool? gpuDefine,
    bool? composeDefine,
  }) {
    if (velloDefine == false) {
      return const RendererPolicy(
        velloEnabled: false,
        directMode: DirectMode.off,
        readbackEnabled: false,
        readbackPreferGpu: false,
        composeEnabled: false,
        composePreferGpu: false,
      );
    }

    final linuxDefault = !isWeb && platform == TargetPlatform.linux;
    final velloEnabled = velloDefine ?? linuxDefault;
    final preferGpu = gpuDefine ?? true;
    final composeEnabled = velloEnabled && (composeDefine ?? true);
    final explicitDirect = directDefine != null && directDefine.isNotEmpty;
    final directMode = explicitDirect
        ? DirectMode.fromDefine(directDefine)
        : (linuxDefault && preferGpu ? DirectMode.on : DirectMode.off);

    return RendererPolicy(
      velloEnabled: velloEnabled,
      directMode: directMode,
      readbackEnabled: velloEnabled,
      readbackPreferGpu: directMode == DirectMode.off && preferGpu,
      composeEnabled: composeEnabled,
      composePreferGpu: preferGpu,
    );
  }
}

class CanvasRendererWiring {
  CanvasRendererWiring._({
    required this.policy,
    required this.readback,
    required this.direct,
    required this.composer,
  });

  factory CanvasRendererWiring.create(RendererPolicy policy, {required VoidCallback onChange}) {
    final readback = policy.readbackEnabled
        ? VelloTiles(onChange, preferGpu: policy.readbackPreferGpu)
        : null;
    final direct = policy.directMode == DirectMode.off
        ? null
        : (DirectVelloTiles(onChange, fallback: readback)
          ..texture = VelloTexture(onChange: onChange, mode: policy.directMode));
    final composer = policy.composeEnabled
        ? VelloComposer(onChange, preferGpu: policy.composePreferGpu)
        : null;
    return CanvasRendererWiring._(
      policy: policy,
      readback: readback,
      direct: direct,
      composer: composer,
    );
  }

  final RendererPolicy policy;
  final VelloTiles? readback;
  final DirectVelloTiles? direct;
  final VelloComposer? composer;

  VelloTiles? get vello => direct ?? readback;

  void relieve() {
    vello?.relieve();
    composer?.relieve();
  }

  void dispose() {
    vello?.dispose();
    composer?.dispose();
  }
}
