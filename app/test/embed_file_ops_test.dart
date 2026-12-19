import 'dart:io';

import 'package:canvelis/canvas_folder.dart';
import 'package:canvelis/settings.dart';
import 'package:canvelis/src/rust/api.dart' as core;
import 'package:canvelis/src/rust/frb_generated.dart';
import 'package:canvelis/trash_store.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  setUpAll(() => RustLib.init());

  test(
    'copy, move, trash, restore and Canvelis export retain every embed',
    () async {
      final root = await Directory.systemTemp.createTemp(
        'canvelis-embed-file-ops',
      );
      addTearDown(() => root.delete(recursive: true));
      final destination = await Directory('${root.path}/destination').create();
      final movedTo = await Directory('${root.path}/moved').create();
      core.newConfiguredCanvas(
        config: const CanvasSetupDefaults(
          spaceKind: core.SpaceKind.pages,
        ).toNewCanvasConfig(),
      );
      core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.zero);
      final page = core.addPage(afterActive: false);
      expect(page, 1);
      expect(core.jumpToPage(index: page, fitMode: 1), isTrue);
      core.frame(width: 1000, height: 800, frameIntervalUs: BigInt.zero);
      final image = await File(
        'test/fixtures/embeds/clean/opaque.png',
      ).readAsBytes();
      final ticket = core.beginAddImages();
      final items = [
        for (var i = 0; i < 4; i++)
          (await core.intakeBytes(
            bytes: image,
            budgetLeft: core.addBudget(ticket: ticket),
          )).item!,
      ];
      final ids = core.addImages(ticket: ticket, items: items).added;
      expect(ids, hasLength(4));
      for (final (index, state) in core.FloatingState.values.indexed) {
        final id = ids[index];
        expect(core.floatEmbed(id: id), isTrue);
        expect(
          core.moveFloatingEmbed(
            id: id,
            rect: [100.25 + index, 200.5, 128.0, 96.0],
            commit: true,
          ),
          isTrue,
        );
        if (state != core.FloatingState.open) {
          expect(core.setFloatingEmbedState(id: id, state: state), isTrue);
        }
      }
      final initial = core.listEmbeds();
      expect(initial.last.pageIndex, 1);
      expect(initial.map((embed) => embed.state), [
        core.FloatingState.closed,
        core.FloatingState.minimized,
        core.FloatingState.open,
        null,
      ]);
      final asset = core.imageAssetBytes(assetId: initial.first.assetId);
      final canvasId = List<int>.filled(16, 12);
      final originalBytes = await core.saveDocument(canvasId: canvasId);
      final original = await File(
        '${root.path}/original.cnvl',
      ).writeAsBytes(originalBytes);

      Future<void> reopen(String path) async {
        await core.openDocument(bytes: await File(path).readAsBytes());
        expect(core.listEmbeds(), initial);
        expect(
          core.imageAssetBytes(assetId: initial.first.assetId),
          orderedEquals(asset!),
        );
        // The same id yields identical serialized geometry, ordering and asset bytes.
        expect(
          await core.saveDocument(canvasId: canvasId),
          orderedEquals(originalBytes),
        );
      }

      final copied = await CanvasFolder.copyEntry(
        root.path,
        original.path,
        destination.path,
      );
      await reopen(copied.path);
      final moved = await CanvasFolder.moveEntry(
        root.path,
        copied.path,
        movedTo.path,
      );
      await reopen(moved.path);
      final trash = TrashStore();
      final trashed = await trash.moveToTrash(root.path, moved.path);
      await reopen(trashed.payloadPath);
      final restored = await trash.restore(root.path, trashed.id);
      await reopen(restored.restoredPath);
      final exported = await File('${root.path}/export.cnvl').writeAsBytes(
        await core.saveDocument(canvasId: List<int>.filled(16, 15)),
      );
      await reopen(exported.path);
      expect(await original.readAsBytes(), orderedEquals(originalBytes));
    },
  );
}
