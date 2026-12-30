import 'package:canvelis/library_paths.dart';
import 'package:canvelis/pdf_links.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  setUp(() {
    final previous = LibraryPaths.context;
    addTearDown(() => LibraryPaths.context = previous);
    LibraryPaths.context = p.posix;
  });

  test('relative originals keep the exact path across desktop platforms', () {
    final links = PdfLinks('/Docs', '/Docs/Canvelis/Notes.cnvl');
    final link = links.picked('/Docs/Books/Book X.pdf');
    expect(link, '../Books/Book X.pdf');
    LibraryPaths.context = p.windows;
    final moved = PdfLinks(r'D:\Sync', r'D:\Sync\Canvelis\Notes.cnvl');
    expect(moved.resolve(link), r'D:\Sync\Books\Book X.pdf');
    expect(moved.picked(r'D:\Sync\Books\Book X.pdf'), link);
    expect(moved.picked(r'E:\Books\Book X.pdf'), r'E:\Books\Book X.pdf');
  });

  test('relative paths cannot escape the grant or use process-relative paths', () {
    final links = PdfLinks('/Docs/Canvelis', '/Docs/Canvelis/Term/Notes.cnvl');
    for (final path in ['../../../Private.pdf', '../.hidden/book.pdf', 'file:foo.pdf', r'..\secret.pdf',
        'sub/../book.pdf', 'book.txt', 'book.pdf:extra.pdf', 'folder//book.pdf']) {
      expect(links.resolve(path), isNull, reason: path);
    }
    expect(PdfLinks('/Docs', null).resolve('Book.pdf'), isNull);
    expect(PdfLinks(null, null).picked('/Docs/Book.pdf'), '/Docs/Book.pdf');
    expect(links.resolve('/tmp/legacy.pdf'), '/tmp/legacy.pdf');
  });

  test('document URIs stay opaque while a document path displays only the basename', () {
    const uri = 'content://provider/document/primary%3ABooks%2FBook%20X.pdf';
    final links = PdfLinks('/Docs', '/Docs/Notes.cnvl');
    expect(links.picked(uri), uri);
    expect(links.resolve(uri), uri);
    expect(pdfFileName(uri), 'Book X.pdf');
    expect(pdfFileName(r'C:\Books\كتاب X.PDF'), 'كتاب X.PDF');
  });
}
