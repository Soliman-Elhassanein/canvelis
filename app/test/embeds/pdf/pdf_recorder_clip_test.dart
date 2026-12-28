import 'package:canvelis/canvas/render/pinned_card.dart';
import 'package:canvelis/canvas/render/retained_ink.dart' show pageRect;
import 'package:canvelis/embeds/pinned_embeds.dart';
import 'package:canvelis/embeds/recorder_box.dart';
import 'package:canvelis/settings.dart' show CanvasSetupDefaults;
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import '../../support/pdf_windows.dart';
import '../../support/pills.dart';
import '../../support/web_pages.dart' show webPicturePng;

core.FrameOut _frame() => core.frame(width: desktop.width, height: desktop.height, frameIntervalUs: BigInt.zero);

double _firstSheetBottom() {
  core.newConfiguredCanvas(config: const CanvasSetupDefaults().toNewCanvasConfig());
  _frame();
  core.addPage(afterActive: true);
  core.jumpToPage(index: 0, fitMode: 1);
  core.pan(dx: 0, dy: desktop.height / 2 + 60 - pageRect(_frame().pages.first).bottom);
  return pageRect(_frame().pages.first).bottom;
}

void main() {
  setUpPdfWindows();

  for (final adjacent in [true, false]) {
    testWidgets('recorder Play under a PDF on the ${adjacent ? 'next' : 'same'} sheet', (tester) async {
      final edge = _firstSheetBottom();
      final recorder = core.addRecorder()!;
      final pdf = add();
      expect(core.pinEmbed(id: pdf, shown: [360, edge - (adjacent ? 200 : 300), 540, 500]), isTrue);
      await open(tester);
      final frame = _frame();
      expect(frame.pages.first.pinnedEmbeds.first.id, recorder);
      expect(frame.pages[adjacent ? 1 : 0].pinnedEmbeds.last.id, pdf);
      final layer = find.byType(PinnedEmbeds);
      final pinned = tester.widget<PinnedEmbeds>(layer);
      final pdfs = pinned.inUse.pdfs;
      final before = pdfs.readingOf(pdf)!.place;
      var plays = 0;
      final playback = OverlayEntry(builder: (_) => Positioned.fill(child: PinnedEmbeds(
        embeds: pinned.embeds, inUse: pinned.inUse, presses: pinned.presses, viewport: pinned.viewport,
        togglePill: pinned.togglePill, pill: (_, _, _, _) => const SizedBox.shrink(),
        accepts: pinned.accepts, controls: (child) => child, onResize: pinned.onResize,
        onCorner: pinned.onCorner, titleOf: pinned.titleOf, onSignal: pinned.onSignal, onTouchpad: pinned.onTouchpad,
        recorder: (embed) => RecorderBox(
          id: embed.id, mode: core.AudioMode.idle, samples: BigInt.zero, length: BigInt.from(48000),
          missing: false, onRecord: () {}, onMain: () => plays++, onSeek: (_) {}, onImport: () {}, onKeep: null,
        ),
      )));
      Overlay.of(tester.element(layer)).insert(playback);
      await tester.pump();
      final at = tester.getCenter(find.byKey(ValueKey('recorder-play-$recorder')));
      expect(pageRect(frame.pages.first).contains(at), isTrue);
      expect(frame.pinned.last.card.contains(at), isTrue);
      await click(tester, at);
      expect(plays, adjacent ? 1 : 0);
      expect(pdfs.focused, adjacent ? isNull : pdf);
      expect(pdfs.lastTouched, adjacent ? isNull : pdf);
      expect(pdfs.readingOf(pdf)!.place, before);
      playback.remove();
      playback.dispose();
      await close(tester);
    });
  }

  for (final focused in [true, false]) {
    for (final trackpad in [false, true]) {
      final device = trackpad ? 'trackpad' : 'wheel';
      testWidgets('website pill forwards $device beneath a clipped PDF, focused $focused', (tester) async {
        final edge = _firstSheetBottom();
        final rect = <double>[400, edge - 160, 400, 210];
        final site = core.addWeb(name: 'Site', address: 'https://example.org/', rect: rect)!;
        expect(core.pinWeb(id: site, shown: rect, png: await webPicturePng(tester)), isTrue);
        final pdf = add();
        expect(core.pinEmbed(id: pdf, shown: [360, edge - 225, 540, 500]), isTrue);
        await open(tester);
        final pinned = tester.widget<PinnedEmbeds>(find.byType(PinnedEmbeds));
        final pdfs = pinned.inUse.pdfs;
        if (focused) await click(tester, Offset(600, edge + 110));
        final before = pdfs.readingOf(pdf)!.place;
        final frame = _frame();
        final at = tester.getCenter(faceOf(site));
        expect(pinned.inUse.id, focused ? pdf : isNull);
        expect(frame.pages.first.pinnedEmbeds.single.id, site);
        expect(pageRect(frame.pages.first).contains(at), isTrue);
        expect(frame.pages.last.pinnedEmbeds.single.card.contains(at), isTrue);
        if (trackpad) {
          final pad = TestPointer(7, PointerDeviceKind.trackpad);
          await tester.sendEventToBinding(pad.panZoomStart(at));
          await tester.sendEventToBinding(pad.panZoomUpdate(at, pan: const Offset(0, -30)));
          await tester.sendEventToBinding(pad.panZoomEnd());
          await wait(tester);
        } else {
          await wheel(tester, at, 16);
        }
        expect(pageRect(_frame().pages.first), isNot(pageRect(frame.pages.first)));
        expect(pdfs.readingOf(pdf)!.place, before);
        await close(tester);
      });
    }
  }
}
