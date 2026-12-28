import 'dart:async';
import 'dart:typed_data';

import 'package:canvelis/canvas/render/picture_memory.dart';
import 'package:canvelis/canvas/render/vello_scheduler.dart';
import 'package:canvelis/embeds/pdf_rasters.dart';
import 'package:flutter_test/flutter_test.dart';

class _Memory extends PictureMemory {
  int reads = 0;
  bool admit = true;

  @override
  bool get hidden {
    reads++;
    return super.hidden;
  }

  @override
  bool room(int bytes, Kept rank) => admit && super.room(bytes, rank);
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _Memory memory;
  late PdfRasters pages;
  late List<int> draws;
  late bool writing;

  setUp(() {
    memory = _Memory();
    draws = [];
    writing = false;
    pages = PdfRasters((area, {wanted}) async {
      draws.add(area.width);
      return Uint8List(area.width * area.height * 4);
    }, const [(width: 1, height: 1)], WorkOrder(penDown: () => writing), memory: memory);
    addTearDown(pages.dispose);
  });

  PdfRasterKey key(int width) => pages.wholeKey(0, width);

  Future<void> ready(int count) async {
    final done = Completer<void>();
    void changed() {
      if (--count == 0) done.complete();
    }
    pages.addListener(changed);
    try {
      await done.future.timeout(const Duration(seconds: 5));
    } finally {
      pages.removeListener(changed);
    }
    await pumpEventQueue();
  }

  test('equal fresh lists skip rebuilding queued work but still wake it on pen lift', () async {
    writing = true;
    pages.want(1, [], near: [key(2)], trim: true);
    memory.reads = 0;
    pages.want(1, [], near: [key(2)], trim: true);
    expect(memory.reads, 0);
    writing = false;
    pages.want(1, [], near: [key(2)], trim: true);
    await ready(1);
    expect(draws, [2]);
  });

  test('reused lists preserve submitted order until resubmitted across readers', () async {
    final visible = [key(1), key(2), key(3)];
    final near = [key(4), key(5), key(6)];
    pages.want(1, visible, near: near);
    visible.setAll(1, [key(3), key(2)]);
    near.setAll(0, [key(6), key(5), key(4)]);
    pages.want(1, visible, near: near);
    visible.clear();
    near.clear();
    pages.want(2, [key(4)]);
    await ready(6);
    expect(draws, [1, 3, 2, 4, 6, 5]);
  });

  test('promoting a nearby page changes priority even with the same combined order', () async {
    writing = true;
    pages.want(1, [], near: [key(1)]);
    pages.want(1, [key(1)]);
    await ready(1);
    expect(draws, [1]);
  });

  test('trim changes and another reader leaving invalidate identical demand', () async {
    pages.want(1, [key(1), key(2), key(3)]);
    await ready(3);
    pages.want(2, [key(2)]);
    pages.want(1, [key(1)]);
    expect(pages.tile(key(3)), isNotNull);
    pages.want(1, [key(1)], trim: true);
    expect(pages.tile(key(3)), isNull);
    expect(pages.tile(key(2)), isNotNull);
    pages.release(2);
    pages.want(1, [key(1)], trim: true);
    expect(pages.tile(key(2)), isNull);
    pages.want(1, []);
    expect(pages.bytes, 0);
  });

  test('identical demand retries refused nearby work and warning evictions', () async {
    void request() => pages.want(1, [], near: [key(2)]);
    memory.admit = false;
    request();
    await pumpEventQueue();
    expect(draws, isEmpty);
    memory.admit = true;
    request();
    await ready(1);
    request();
    memory.relieve(hidden: false);
    expect(pages.bytes, 0);
    request();
    await ready(1);
    expect(draws, [2, 2]);
  });

  test('a full queue keeps checking for work beyond the waiting limit', () {
    writing = true;
    final near = List.generate(257, (index) => key(index + 1));
    pages.want(1, [], near: near);
    memory.reads = 0;
    pages.want(1, [], near: near);
    expect(memory.reads, greaterThan(0));
  });

  test('redraw and resume restore unchanged visible pages', () async {
    pages.want(1, [key(2)]);
    await ready(1);
    pages.redraw(0);
    await ready(1);
    memory.relieve(hidden: true);
    pages.want(1, [key(2)]);
    expect(pages.bytes, 0);
    memory.resume();
    await ready(1);
    expect(draws, [2, 2, 2]);
  });
}
