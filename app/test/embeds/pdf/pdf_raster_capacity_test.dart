import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:canvelis/canvas/adapters/pdf_engine.dart';
import 'package:canvelis/canvas/adapters/pdf_reader.dart';
import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/embeds/pdf_rasters.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdfium.dart';

const _benchmark = bool.fromEnvironment('PDF_RASTER_BENCH');
const _repeats = _benchmark ? 10000 : 4;

class _Memory extends PictureMemory {
  _Memory() : super(limit: 4 << 20);

  int reads = 0;

  @override
  bool get hidden {
    reads++;
    return super.hidden;
  }
}

Future<void> _sharp(PdfRasters pages, PdfRasterKey key, [Stopwatch? timer]) async {
  final ready = Completer<void>();
  void check() {
    if (ready.isCompleted || pages.tile(key) == null) return;
    timer?.stop();
    ready.complete();
  }

  pages.addListener(check);
  try {
    check();
    await ready.future.timeout(const Duration(seconds: 5));
  } finally {
    pages.removeListener(check);
  }
  final image = pages.whole(key.page, key.width)!;
  expect(image, same(pages.tile(key)));
  expect((image.width, image.height), (key.width, key.width * 3 ~/ 2));
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('shared PDF views keep a zoom fallback and recover after eviction and hiding', () async {
    final memory = _Memory();
    var passes = 0;
    final order = WorkOrder(penDown: () {
      passes++;
      return false;
    });
    var requests = 0;
    var conversions = 0;
    var disposals = 0;
    final created = ui.Image.onCreate;
    final disposed = ui.Image.onDispose;
    ui.Image.onCreate = (image) {
      conversions++;
      created?.call(image);
    };
    ui.Image.onDispose = (image) {
      disposals++;
      disposed?.call(image);
    };
    addTearDown(() {
      ui.Image.onCreate = created;
      ui.Image.onDispose = disposed;
    });

    Future<PdfRasters> document(String name) async {
      final path = File('test/fixtures/pdf/$name.pdf').absolute.path;
      if (_benchmark) {
        pdfiumPath = testPdfium;
        await openPdf(path);
        addTearDown(() => closePdf(path));
      }
      final pages = PdfRasters((area, {wanted}) async {
        requests++;
        if (_benchmark) return renderPdf(path, area, wanted: wanted, overlayNotes: true);
        return Uint8List(area.width * area.height * 4);
      }, List.filled(8, (width: 2.0, height: 3.0)), order, memory: memory);
      addTearDown(pages.dispose);
      return pages;
    }

    final book = await document('reading');
    final other = await document('outline');
    final initialRenders = _benchmark ? await pdfPageRenderCount() : 0;
    final small = book.wholeKey(0, 128);
    final large = book.wholeKey(0, 256);
    final nearby = book.wholeKey(1, 128);
    final separate = other.wholeKey(0, 128);
    const pageBytes = 128 * 192 * 4;

    void repeat(String phase, PdfRasterKey key, {bool alternate = false}) {
      final before = requests;
      final starts = passes;
      final reads = memory.reads;
      final watch = Stopwatch()..start();
      for (var i = 0; i < _repeats; i++) {
        book.want(1, [key], trim: true);
        if (alternate) book.want(2, [key], trim: true);
        other.want(3, [separate], trim: true);
      }
      watch.stop();
      expect(requests, before);
      if (_benchmark) {
        debugPrint('pdf phase=$phase demands=${(alternate ? 3 : 2) * _repeats} scheduler_passes=${passes - starts} '
            'hidden_reads=${memory.reads - reads} '
            'elapsed_us=${watch.elapsedMicroseconds}');
      }
    }

    final cold = Stopwatch()..start();
    book.want(1, [small], trim: true);
    book.want(2, [small], trim: true);
    other.want(3, [separate], trim: true);
    await _sharp(book, small, cold);
    await _sharp(other, separate);
    expect(requests, 2);
    expect(memory.used, 2 * pageBytes);
    final fallback = book.tile(small);
    expect(other.tile(separate), isNot(same(fallback)));
    repeat('warm', small);
    repeat('alternating', small, alternate: true);

    final zoom = Stopwatch()..start();
    for (var page = 1; page < 8; page++) {
      book.want(2, [book.wholeKey(page, page.isOdd ? 128 : 256)], trim: true);
    }
    expect(requests, 3);
    book.release(2);
    book.want(1, [large], trim: true);
    expect(book.whole(0, 256), same(fallback));
    await _sharp(book, large, zoom);
    expect(requests, 4);
    expect(book.tile(small), isNull);
    expect(memory.used, 5 * pageBytes);
    repeat('zoomed', large);

    void prefetch() => book.want(1, [large], near: [nearby], trim: true);
    prefetch();
    await _sharp(book, nearby);
    memory.relieve(hidden: false);
    expect(book.tile(nearby), isNull);
    expect(memory.used, 5 * pageBytes);
    prefetch();
    await _sharp(book, nearby);
    expect(requests, 6);

    book.want(2, [book.wholeKey(7, 256)], trim: true);
    expect(requests, 7);
    if (_benchmark) {
      other.want(3, [separate], near: [other.wholeKey(0, 256)], trim: true);
      expect(requests, 8);
      other.want(3, [separate], trim: true);
    }
    memory.relieve(hidden: true);
    book.release(2);
    book.want(1, [large], trim: true);
    expect(book.whole(0, 256), isNull);
    final resume = Stopwatch()..start();
    memory.resume();
    await _sharp(book, large, resume);
    await _sharp(other, separate);
    expect(requests, _benchmark ? 10 : 9);
    expect(conversions, _benchmark ? const int.fromEnvironment('PDF_EXPECT_CONVERSIONS', defaultValue: 7) : 7);
    expect(memory.used, 5 * pageBytes);
    if (_benchmark) {
      final native = await pdfPageRenderCount() - initialRenders;
      expect(native, 9);
      expect(conversions, lessThanOrEqualTo(native));
      debugPrint('pdf render_requests=$requests native_renders=$native conversions=$conversions retained_bytes=${memory.used} '
          'cold_sharp_us=${cold.elapsedMicroseconds} zoom_sharp_us=${zoom.elapsedMicroseconds} '
          'resume_sharp_us=${resume.elapsedMicroseconds}');
    }
    book.release(1);
    other.release(3);
    expect(memory.used, 0);
    expect(disposals, conversions);
  });
}
