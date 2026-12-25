import 'dart:ui' as ui;

import 'package:flutter/foundation.dart' show VoidCallback;

import 'image_import.dart';

class ImagePickSlot {
  ImagePickSlot({required this.maxDimensionPx, this.decodePreview = true});

  final int maxDimensionPx;
  final bool decodePreview;

  bool picking = false;
  String? error;
  ImportedImageAsset? asset;
  ui.Image? preview;
  int _seq = 0;

  void supersede() => _seq++;

  void clearPreview() {
    preview?.dispose();
    preview = null;
  }

  void dispose() => clearPreview();

  Future<bool> pick({
    required bool Function() mounted,
    required void Function(VoidCallback fn) setState,
    Future<String?> Function()? pickImagePath,
    required String? Function(ImportedImageAsset asset) apply,
    VoidCallback? onAccepted,
  }) async {
    if (picking) return false;
    final seq = ++_seq;
    setState(() {
      picking = true;
      error = null;
    });

    final ({ImportedImageAsset? asset, String? error}) res;
    try {
      res = await pickAndPrepareImage(
        maxDimensionPx: maxDimensionPx,
        pickImagePath: pickImagePath,
      );
    } catch (caught) {
      if (mounted()) {
        setState(() {
          picking = false;
          if (seq == _seq) error = caught.toString();
        });
      }
      return false;
    }
    if (!mounted()) return false;
    final picked = res.asset;
    if (res.error != null || picked == null) {
      setState(() {
        picking = false;
        if (seq == _seq && res.error != null) error = res.error;
      });
      return false;
    }

    ui.Image? decoded;
    if (decodePreview) {
      decoded = await decodeUiImage(picked.bytes);
      if (!mounted()) {
        decoded?.dispose();
        return false;
      }
      if (decoded == null) {
        setState(() {
          picking = false;
          if (seq == _seq) error = 'Choose a valid PNG or JPEG image.';
        });
        return false;
      }
    }

    if (seq != _seq) {
      decoded?.dispose();
      setState(() => picking = false);
      return false;
    }

    final String? applyError;
    try {
      applyError = apply(picked);
    } catch (caught) {
      decoded?.dispose();
      if (mounted()) {
        setState(() {
          picking = false;
          error = caught.toString();
        });
      }
      return false;
    }
    if (!mounted()) {
      decoded?.dispose();
      return false;
    }
    if (applyError != null) {
      decoded?.dispose();
      setState(() {
        picking = false;
        error = applyError;
      });
      return false;
    }

    setState(() {
      picking = false;
      error = null;
      asset = picked;
      if (decodePreview) {
        preview?.dispose();
        preview = decoded;
      }
      onAccepted?.call();
    });
    return true;
  }
}
