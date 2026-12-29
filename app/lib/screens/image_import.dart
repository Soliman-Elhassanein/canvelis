import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:file_selector/file_selector.dart';

class ImportedImageAsset {
  const ImportedImageAsset({
    required this.bytes,
    required this.widthPx,
    required this.heightPx,
    required this.mimeIsJpeg,
    this.fileName,
  });

  final Uint8List bytes;
  final int widthPx;
  final int heightPx;
  final bool mimeIsJpeg;
  final String? fileName;
}

const int _maxRawFileBytes = 25 * 1024 * 1024;
const int maxStoredAssetBytes = 4 * 1024 * 1024;

bool _isPng(Uint8List bytes) =>
    bytes.length >= 8 &&
    bytes[0] == 0x89 &&
    bytes[1] == 0x50 &&
    bytes[2] == 0x4E &&
    bytes[3] == 0x47 &&
    bytes[4] == 0x0D &&
    bytes[5] == 0x0A &&
    bytes[6] == 0x1A &&
    bytes[7] == 0x0A;

bool _isJpeg(Uint8List bytes) =>
    bytes.length >= 3 && bytes[0] == 0xFF && bytes[1] == 0xD8 && bytes[2] == 0xFF;

Future<ui.Image?> decodeUiImage(Uint8List bytes, {int? targetWidth}) async {
  ui.Codec? codec;
  try {
    if (targetWidth == null) {
      codec = await ui.instantiateImageCodec(bytes);
    } else {
      final buffer = await ui.ImmutableBuffer.fromUint8List(bytes);
      codec = await ui.instantiateImageCodecWithSize(
        buffer,
        getTargetSize: (width, height) => width >= height
            ? ui.TargetImageSize(width: math.min(width, targetWidth))
            : ui.TargetImageSize(height: math.min(height, targetWidth)),
      );
    }
    final frame = await codec.getNextFrame();
    return frame.image;
  } catch (_) {
    return null;
  } finally {
    codec?.dispose();
  }
}

Future<Uint8List?> _encodeScaledPng(
  Uint8List rawBytes, {
  required int targetWidth,
  required int targetHeight,
}) async {
  ui.Codec? codec;
  ui.Image? image;
  try {
    codec = await ui.instantiateImageCodec(
      rawBytes,
      targetWidth: targetWidth,
      targetHeight: targetHeight,
    );
    final frame = await codec.getNextFrame();
    image = frame.image;
    final data = await image.toByteData(format: ui.ImageByteFormat.png);
    return data?.buffer.asUint8List();
  } catch (_) {
    return null;
  } finally {
    image?.dispose();
    codec?.dispose();
  }
}

Future<({Uint8List? bytes, String? fileName, String? error})> pickImageBytes({
  Future<String?> Function()? pickImagePath,
}) async {
  final String? path;
  if (pickImagePath != null) {
    path = await pickImagePath();
  } else {
    const group = XTypeGroup(
      label: 'Images',
      extensions: ['png', 'jpg', 'jpeg'],
      uniformTypeIdentifiers: ['public.png', 'public.jpeg'],
    );
    final picked = await openFile(acceptedTypeGroups: [group]);
    path = picked?.path;
  }
  if (path == null || path.isEmpty) {
    return (bytes: null, fileName: null, error: null);
  }

  final Uint8List rawBytes;
  try {
    final file = File(path);
    final length = await file.length();
    if (length > _maxRawFileBytes) {
      return (bytes: null, fileName: null, error: 'That image is too large. Choose a smaller PNG or JPEG.');
    }
    rawBytes = await file.readAsBytes();
  } catch (_) {
    return (bytes: null, fileName: null, error: 'Could not read that image file.');
  }

  if (!_isPng(rawBytes) && !_isJpeg(rawBytes)) {
    return (bytes: null, fileName: null, error: 'Choose a PNG or JPEG image.');
  }
  return (bytes: rawBytes, fileName: path.split(Platform.pathSeparator).last, error: null);
}

Future<({ImportedImageAsset? asset, String? error})> pickAndPrepareImage({
  required int maxDimensionPx,
  Future<String?> Function()? pickImagePath,
}) async {
  final picked = await pickImageBytes(pickImagePath: pickImagePath);
  final rawBytes = picked.bytes;
  if (rawBytes == null) return (asset: null, error: picked.error);
  final isJpeg = _isJpeg(rawBytes);
  final probed = await decodeUiImage(rawBytes);
  if (probed == null) {
    return (asset: null, error: 'Choose a valid PNG or JPEG image.');
  }
  final widthPx = probed.width;
  final heightPx = probed.height;
  probed.dispose();

  if (widthPx < 1 || heightPx < 1) {
    return (asset: null, error: 'Choose a valid PNG or JPEG image.');
  }

  final longest = math.max(widthPx, heightPx);
  final fileName = picked.fileName;
  if (longest <= maxDimensionPx && rawBytes.length <= maxStoredAssetBytes) {
    return (
      asset: ImportedImageAsset(
        bytes: rawBytes,
        widthPx: widthPx,
        heightPx: heightPx,
        mimeIsJpeg: isJpeg,
        fileName: fileName,
      ),
      error: null,
    );
  }

  final initialScale = longest > maxDimensionPx ? maxDimensionPx / longest : 1.0;
  var targetW = math.max(1, (widthPx * initialScale).round());
  var targetH = math.max(1, (heightPx * initialScale).round());
  var scaledBytes = await _encodeScaledPng(
    rawBytes,
    targetWidth: targetW,
    targetHeight: targetH,
  );
  if (scaledBytes != null && scaledBytes.length > maxStoredAssetBytes) {
    targetW = math.max(1, (targetW * 0.65).round());
    targetH = math.max(1, (targetH * 0.65).round());
    scaledBytes = await _encodeScaledPng(
      rawBytes,
      targetWidth: targetW,
      targetHeight: targetH,
    );
  }

  if (scaledBytes == null || scaledBytes.length > maxStoredAssetBytes) {
    return (asset: null, error: 'That image is too large. Choose a smaller PNG or JPEG.');
  }

  return (
    asset: ImportedImageAsset(
      bytes: scaledBytes,
      widthPx: targetW,
      heightPx: targetH,
      mimeIsJpeg: false,
      fileName: fileName,
    ),
    error: null,
  );
}
