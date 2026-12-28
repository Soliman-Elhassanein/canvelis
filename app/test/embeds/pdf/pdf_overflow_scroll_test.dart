import 'dart:math' as math;

import 'package:canvelis/canvas/adapters/rust_engine.dart';
import 'package:canvelis/canvas/app/pdf_marks.dart';
import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/retained_ink.dart' show pageRect;
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/settings.dart' show CanvasSetupDefaults;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';

core.FrameOut _frame() => core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);

Future<List<({int inside, int outside})>> _redAt(WidgetTester tester, double edge, List<double> rows) async {
  final samples = await tester.runAsync(() async {
    final image = await captureImage(tester.element(find.byType(MaterialApp)));
    try {
      final pixels = (await image.toByteData())!;
      int red(double x, double y) {
        final i = 4 * (y.round() * image.width + x.round());
        return pixels.getUint8(i) - math.max(pixels.getUint8(i + 1), pixels.getUint8(i + 2));
      }
      return [for (final y in rows) (inside: red(edge - 50, y), outside: red(edge + 50, y))];
    } finally {
      image.dispose();
    }
  });
  return samples!;
}

void main() {
  setUpPdfWindows();

  testWidgets('a focused PDF scrolls the same stroke across the sheet edge before and after settling', (tester) async {
    core.newConfiguredCanvas(config: const CanvasSetupDefaults(spaceKind: core.SpaceKind.pages).toNewCanvasConfig());
    _frame();
    core.jumpToPage(index: 0, fitMode: 1);
    final right = pageRect(_frame().pages.single).right;
    final id = add(link: 'reading.pdf', pages: [(2, 7)]);
    expect(core.pinEmbed(id: id, shown: [right - 420, 150, 540, 500]), isTrue);
    expect(RustEngine().changePdfMarks(id, remove: [], add: [
      AddPdfMark(2, PdfInkMark(id: PdfMark.newId(), color: 0xFFFF0000, width: .04, strokes: const [
        [(x: .6, y: .3), (x: .96, y: .3)],
      ])),
    ]), isTrue);
    await open(tester);
    final frame = _frame();
    final edge = pageRect(frame.pages.single).right;
    final card = frame.pinned.single.pictureRect;
    final pdfs = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds)).inUse.pdfs;
    await click(tester, card.center);
    expect(pdfs.focused, id);
    final reading = pdfs.readingOf(id)!;
    await pumpWork(tester, () => reading.drawn);
    final page = reading.spotOf(0)!;
    final y = card.top + (page.top + .3 * page.height) * card.width / reading.width;
    const delta = 80.0;
    final rows = [y, y - delta];
    final before = await _redAt(tester, edge, rows);
    expect(before.first.inside, 255);
    expect(before.first.outside, inExclusiveRange(0, before.first.inside));
    expect(before.last.inside, lessThan(before.first.inside / 2));
    expect(before.last.outside, lessThan(before.first.outside / 2));
    final down = core.pdfEmbed(id: id)!.down;

    final mouse = TestPointer(1, PointerDeviceKind.mouse)..hover(card.center);
    await tester.sendEventToBinding(mouse.scroll(const Offset(0, delta)));
    await tester.pump();
    final moving = await _redAt(tester, edge, rows);
    expect(core.pdfEmbed(id: id)!.down, down);
    expect(reading.place.down, greaterThan(down));
    expect(pdfs.focused, id);
    await pumpWork(tester, () => core.pdfEmbed(id: id)!.down > down);
    await wait(tester);
    final settled = await _redAt(tester, edge, rows);
    expect(pdfs.focused, id);
    await close(tester);

    for (final (phase, samples) in [('before settling', moving), ('after settling', settled)]) {
      expect(samples.first.inside, lessThan(before.first.inside / 2), reason: 'old stroke inside $phase');
      expect(samples.first.outside, lessThan(before.first.outside / 2), reason: 'old stroke outside $phase');
      expect(samples.last.inside, before.first.inside, reason: 'moved stroke inside $phase');
      expect(samples.last.outside, inExclusiveRange(before.first.outside / 2, samples.last.inside), reason: 'moved stroke outside $phase');
    }
  });
}
