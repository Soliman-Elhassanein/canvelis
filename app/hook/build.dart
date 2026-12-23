import 'dart:io';

import 'package:code_assets/code_assets.dart';
import 'package:crypto/crypto.dart';
import 'package:hooks/hooks.dart';

const pdfiumRelease = 'chromium_7811';

const pdfiumHashes = {
  'android-arm': '3d67be8a7f8a4f77e5a91530fbab69e0b27a8f4f4db5d4a0df512fbfaf40bd27',
  'android-arm64': 'ef8c440d29e2a0820a65554487d23020bd88756ee2d6aad8f8fb59bab3b2eb14',
  'android-x64': 'dd8c2880d41baf4c6406d5d2bf0c1beffe42b45e756ff08a9c612ad35d5a5c64',
  'android-x86': '1f17b13f9a6dbbd7ac0ce5c1a82e74e50486c175f6d55d8c876f187b58362add',
  'linux-arm': '47d514fc6f058df90bf8671bf0c7d82e5a9ab36a1224d0787a7305edd4974caf',
  'linux-arm64': 'f2cd46ddeb297a54082aac22eb23f21030bdd9cee4ac513a341e07dd9c51bcc7',
  'linux-x64': 'd106072a29b3689a5d6739948f98a97fe3ec82f5a1c309dc44e86f6c549fb44e',
  'linux-x86': '02475862d602c74c7c5cbb1436d33bf4b404d3b1ea96d68b427398ed5fee8811',
  'mac-arm64': '9f2b17bc233ee8ed2fa0fc794d39015f419bd22d8264c6bbb023365daa221fb5',
  'mac-x64': '2c3d717277e2c9bdb1cc032045ea70bb1ebec0d19a32319a56b332cdaed7bf82',
  'win-arm64': '0b4b52d6efe1858d565c600164af870c9954b8446e1a4a042b13a81672d23143',
  'win-x64': '019b6ee6e54e5508002e43c5199b00f6caca26d32dd23c7bb229ff6855cd5394',
  'win-x86': '4cee79604c985a058deeaf319ea7f4e1eed775b085c842001f602f35dfbefd8c',
};

void main(List<String> args) => build(args, (input, output) async {
  if (!input.config.buildCodeAssets || input.config.code.targetOS == OS.iOS) return;
  final library = pdfiumLibrary(input.outputDirectoryShared, input.config.code.targetOS,
      input.config.code.targetArchitecture);
  checkPdfium(library.file, library.target);
  output.dependencies.add(library.file.uri);
});

({File file, String target}) pdfiumLibrary(Uri shared, OS os, Architecture architecture) {
  final (platform, name) = switch (os) {
    OS.windows => ('win', 'pdfium.dll'),
    OS.macOS => ('mac', 'libpdfium.dylib'),
    _ => (os.name, 'libpdfium.so'),
  };
  final target = '$platform-${architecture == Architecture.ia32 ? 'x86' : architecture.name}';
  return (
    file: File.fromUri(shared.resolve('../../pdfium_dart/build/$pdfiumRelease/$target/$name')),
    target: target,
  );
}

void checkPdfium(File library, String target) {
  if (!library.existsSync()) {
    throw StateError('PDFium is not at ${library.path}, so it cannot be checked. '
        'If pdfium_dart was updated, update pdfiumRelease and pdfiumHashes in hook/build.dart.');
  }
  final actual = sha256.convert(library.readAsBytesSync()).toString();
  if (actual != pdfiumHashes[target]) {
    throw StateError('PDFium for $target is not the expected file: its SHA-256 is $actual. '
        'Do not ship this build. Delete ${library.path} to download it again.');
  }
}
