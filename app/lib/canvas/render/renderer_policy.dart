import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show TargetPlatform, defaultTargetPlatform, kIsWeb;

import '../../src/rust/api.dart' show RetainedTileAck;
import 'embed_images.dart';
import 'flutter_presenter.dart';
import 'frame_owner.dart';
import 'picture_memory.dart';
import 'vello_compose.dart';
import 'vello_screen_upload.dart';
import 'vello_texture.dart';
import 'vello_tiles.dart';

class RendererPolicy {
  const RendererPolicy({
    required this.directMode,
    required this.readbackPreferGpu,
    required this.composeEnabled,
    required this.composePreferGpu,
  });

  final DirectMode directMode;
  final bool readbackPreferGpu;
  final bool composeEnabled;
  final bool composePreferGpu;

  String get modeName {
    if (directMode != DirectMode.off) return 'vello_direct';
    return readbackPreferGpu ? 'vello_gpu_readback' : 'vello_cpu';
  }

  static const String? _envDirect =
      bool.hasEnvironment('CANVELIS_VELLO_DIRECT') ? String.fromEnvironment('CANVELIS_VELLO_DIRECT') : null;
  static const bool? _envGpu =
      bool.hasEnvironment('CANVELIS_VELLO_GPU') ? bool.fromEnvironment('CANVELIS_VELLO_GPU') : null;
  static const bool? _envCompose =
      bool.hasEnvironment('CANVELIS_VELLO_COMPOSE') ? bool.fromEnvironment('CANVELIS_VELLO_COMPOSE') : null;

  static bool _supportsDirect(TargetPlatform platform) => switch (platform) {
    TargetPlatform.linux ||
    TargetPlatform.windows ||
    TargetPlatform.macOS ||
    TargetPlatform.android ||
    TargetPlatform.iOS => true,
    TargetPlatform.fuchsia => false,
  };

  static TargetPlatform resolveHostPlatform({required bool isWeb}) {
    if (isWeb) return defaultTargetPlatform;
    if (Platform.isLinux) return TargetPlatform.linux;
    if (Platform.isAndroid) return TargetPlatform.android;
    if (Platform.isIOS) return TargetPlatform.iOS;
    if (Platform.isMacOS) return TargetPlatform.macOS;
    if (Platform.isWindows) return TargetPlatform.windows;
    return TargetPlatform.fuchsia;
  }

  static RendererPolicy fromEnvironment({TargetPlatform? platform, bool? isWeb}) {
    final web = isWeb ?? kIsWeb;
    return resolve(
      platform: platform ?? resolveHostPlatform(isWeb: web),
      isWeb: web,
      directDefine: _envDirect,
      gpuDefine: _envGpu,
      composeDefine: _envCompose,
    );
  }

  static RendererPolicy resolve({
    required TargetPlatform platform,
    required bool isWeb,
    String? directDefine,
    bool? gpuDefine,
    bool? composeDefine,
  }) {
    final composeEnabled = composeDefine ?? true;
    if (isWeb) {
      return RendererPolicy(
        directMode: DirectMode.off,
        readbackPreferGpu: false,
        composeEnabled: composeEnabled,
        composePreferGpu: false,
      );
    }

    final preferGpu = gpuDefine ?? true;
    final directSupported = _supportsDirect(platform);
    final explicitDirect = directDefine != null && directDefine.isNotEmpty;
    final directMode = directSupported
        ? (explicitDirect
            ? DirectMode.fromDefine(directDefine)
            : (preferGpu ? DirectMode.on : DirectMode.off))
        : DirectMode.off;

    return RendererPolicy(
      directMode: directMode,
      readbackPreferGpu: directMode == DirectMode.off && preferGpu,
      composeEnabled: composeEnabled,
      composePreferGpu: preferGpu,
    );
  }

  TilePictures createPresenter({
    required FrameOwner frames,
    EmbedImages? embeds,
    void Function(List<RetainedTileAck>)? onRetainedAcks,
  }) {
    final memory = embeds?.memory ?? PictureMemory();
    final readback = VelloTiles(frames, preferGpu: readbackPreferGpu, memory: memory);
    final tiles = directMode == DirectMode.off
        ? readback
        : (DirectVelloTiles(frames, fallback: readback)
          ..texture = VelloTexture(frames: frames, mode: directMode, memory: memory));
    final composer = composeEnabled ? VelloComposer(frames, preferGpu: composePreferGpu, memory: memory) : null;
    return TilePictures(
      embeds: embeds,
      vello: tiles,
      composer: composer,
      screenRasterOnMiss: true,
      screenUpload: ScreenUpload(
        composer?.compositor ?? const BridgeCompositor(preferGpu: false),
        frames: frames,
        infiniteCompositor: readbackPreferGpu ? null : const BridgeCompositor(preferGpu: false),
      ),
      onRetainedAcks: onRetainedAcks,
    );
  }
}
