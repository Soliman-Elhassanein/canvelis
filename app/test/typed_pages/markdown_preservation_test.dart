import 'dart:io';
import 'dart:typed_data';

import 'package:canvelis/export/markdown_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late Directory directory;
  setUp(() {
    directory = Directory.systemTemp.createTempSync('canvelis_preserve_md_');
  });
  tearDown(() => directory.deleteSync(recursive: true));

  test('import and save preserve Markdown, HTML and literal image examples', () async {
    const source = '# **Notes** 📝  \n'
        '[link](https://example.org) ==old== <u>original</u>\n'
        '<span style="color: red">keep me</span>\n'
        '<!-- author annotation -->\n'
        '~~~markdown\n![example](local.png)\n~~~\n'
        '![remote](https://example.org/picture.png)\n';
    final input = File('${directory.path}/original.md')..writeAsStringSync(source);
    File('${directory.path}/local.png').writeAsBytesSync([1]);
    final requests = <String>[];
    final imported = await importMarkdownPage(
      filePath: input.path,
      fileName: 'original.md',
      bytes: input.readAsBytesSync(),
      allowSiblingImages: true,
      intakeImage: (path) async {
        requests.add(path);
        return 7;
      },
    );
    expect(imported.error, isNull);
    expect(requests, isEmpty);
    expect(imported.images, isEmpty);
    expect(imported.text, source);

    final output = File('${directory.path}/copy.md');
    final result = await saveMarkdownPage(
      pageName: 'copy',
      text: imported.text,
      target: MarkdownSaveFile(output.path),
      readAsset: (_) => null,
    );
    expect(result.fail, isNull);
    expect(output.readAsStringSync(), source);
  });

  test('save leaves asset references inside long code fences alone', () async {
    const source = '````md\n![literal](asset:42)\n````\n';
    final output = File('${directory.path}/example.md');
    final reads = <int>[];
    final result = await saveMarkdownPage(
      pageName: 'example',
      text: source,
      target: MarkdownSaveFile(output.path),
      readAsset: (id) {
        reads.add(id);
        return Uint8List.fromList([1]);
      },
    );
    expect(result.fail, isNull);
    expect(reads, isEmpty);
    expect(result.saved!.imagesFolder, isNull);
    expect(output.readAsStringSync(), source);
  });
}
