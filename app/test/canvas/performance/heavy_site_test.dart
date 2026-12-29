import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';

import '../../../integration_test/heavy_metrics.dart';
import '../../../integration_test/heavy_site.dart';

void main() {
  test('continuous WebM repeats the original VP8 blocks with monotonic millisecond timestamps', () {
    final original = heavyVideoClip(shortLoop: true).single;
    final seed = ByteData.sublistView(original);
    expect(seed.getFloat64(0xfe), 2000);
    final blocks = Uint8List.sublistView(original, 0x1ec, 0x47ca);
    final chunks = heavyVideoClip(shortLoop: false).toList();
    final header = ByteData.sublistView(chunks.first);
    expect(header.getUint32(36), 0x18538067);
    expect(header.getUint64(40) - (1 << 56), chunks.fold<int>(0, (n, part) => n + part.length) - 48);
    expect(header.getUint32(48), 0x1549a966);
    expect(header.getFloat64(93), 600000);
    expect(header.getUint32(101), 0x1654ae6b);
    expect(chunks.length, 601);
    for (var i = 0; i < 300; i++) {
      final cluster = ByteData.sublistView(chunks[1 + 2 * i]);
      expect(cluster.getUint32(0), 0x1f43b675);
      expect(cluster.getUint8(4), 0x20);
      expect(cluster.getUint16(5), blocks.length + 6);
      expect(cluster.getUint16(7), 0xe784);
      expect(cluster.getUint32(9), i * 2000);
      expect(chunks[2 + 2 * i], same(chunks[2]));
    }
    expect(chunks[2], orderedEquals(blocks));
    final data = ByteData.sublistView(blocks);
    var offset = 0;
    for (var i = 0; i < 60; i++) {
      expect(blocks[offset++], 0xa3);
      final size = blocks[offset] < 128 ? data.getUint16(offset) & 0x3fff : blocks[offset] & 0x7f;
      offset += blocks[offset] < 128 ? 2 : 1;
      expect(data.getInt16(offset + 1), (i * 1000 / 30).round());
      offset += size;
    }
    expect(offset, blocks.length);
  });

  test('phase pairing preserves raw timestamps and invalid samples across repeat boundaries', () {
    expect([for (final us in [-1, 0, 1967000, 2000000, 2033000, 599967000]) heavyVideoPhaseUs(us)],
        [-1, 0, 1967000, 0, 33000, 1967000]);
    final frames = <HeavyVideoFrame>[
      for (final us in [1967000, 2000000, 2033000, 3967000, 4000000, 4033000])
        (atUs: us, shownUs: us, mediaUs: heavyVideoPhaseUs(us), sequence: us ~/ 1000),
    ];
    expect(heavyControlStart(frames, saveStartUs: 2001000, idleStartUs: 2500000, marginUs: 1000000), 3001000);
  });

  for (final shortLoop in [true, false]) {
    final mode = shortLoop ? 'short_loop' : 'continuous';
    test('$mode keeps raw media time and reports missing presentation callbacks at the boundary', () async {
      final site = await HeavySite.start(shortLoop: shortLoop);
      addTearDown(site.close);
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      final base = Uri.parse(site.address);
      final clip = await client.getUrl(base.replace(path: '/clip'));
      final response = await clip.close();
      expect(response.headers.contentType?.mimeType, 'video/webm');
      final size = await response.fold<int>(0, (n, bytes) => n + bytes.length);
      expect(size, heavyVideoClip(shortLoop: shortLoop).fold<int>(0, (n, part) => n + part.length));

      final raw = shortLoop ? 33000 : 2033000;
      final request = await client.getUrl(base.replace(path: '/frame', queryParameters: {
        ...base.queryParameters,
        'origin': '1',
        'sent': '2100000',
        'frame': ['1967000,1967000,60,60,1968000,0', '2033000,$raw,62,61,2034000,0'],
      }));
      await (await request.close()).drain<void>();
      expect(site.video.last.mediaUs, raw);
      expect(site.captureRow(1)['raw_media_us'], raw);
      expect(site.presentations.last.mediaUs, 33000);
      final evidence = site.evidence(site.presentations.first.atUs, site.presentations.last.atUs);
      expect(evidence['playback'], mode);
      expect(heavyCaptureIssues(evidence), {'missing presentation callbacks'});
    });
  }
}
