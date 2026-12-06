import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/services/home_relay.dart';
import 'package:omi_local/services/offline_audio.dart';
import 'package:omi_local/services/ring_protocol.dart';

// Pendant frames: TOC config 23 (20 ms), one frame per packet.
Uint8List frame([int len = 40]) => Uint8List(len)..[0] = 23 << 3;

Uint8List record(int ts, int frames) {
  final r = Uint8List(RingProtocol.recordSize);
  ByteData.sublistView(r).setUint32(0, ts, Endian.big);
  var o = 4;
  for (var i = 0; i < frames; i++) {
    final f = frame();
    r[o++] = f.length;
    r.setRange(o, o + f.length, f);
    o += f.length;
  }
  return r;
}

void main() {
  test('pendant keys keep only what the server accepts', () {
    expect(safeKey('A0:8A:0C:FC'), 'A08A0CFC');
    expect(safeKey('::'), 'omi');
    expect(StreamChunkFile.nameFor('A0:8A', 1765000000000), 'A08A__1765000000000.ogg');
    final parsed = StreamChunkFile.fromFile(File('/x/A08A__1765000000000.ogg'))!;
    expect((parsed.deviceKey, parsed.startMs), ('A08A', 1765000000000));
    expect(StreamChunkFile.fromFile(File('/x/A08A__1765000000000.ogg.tmp')), isNull);
  });

  test('cuts 30 s chunks whose start times follow on exactly', () {
    var now = DateTime.utc(2026, 12, 5, 20);
    final chunks = <(int, int)>[];
    final relay = HomeRelay(
      deviceKey: 'A08A',
      onChunk: (k, start, frames) async => chunks.add((start, frames.length)),
      clock: () => now,
    );
    final t0 = now.millisecondsSinceEpoch;
    for (var i = 0; i < 1600; i++) {
      now = now.add(const Duration(milliseconds: 20));
      relay.add(frame());
    }
    expect(chunks.length, 1);
    expect(chunks[0].$2, 1500); // 30 s of 20 ms frames
    expect(chunks[0].$1, t0); // the first frame's start
    relay.flush();
    expect(chunks[1], (t0 + 30000, 100));
  });

  test('a pause in the stream re-anchors to the clock', () {
    var now = DateTime.utc(2026, 12, 5, 20);
    final starts = <int>[];
    final relay = HomeRelay(deviceKey: 'A', onChunk: (k, s, f) async => starts.add(s), clock: () => now);
    for (var i = 0; i < 50; i++) {
      now = now.add(const Duration(milliseconds: 20));
      relay.add(frame());
    }
    now = now.add(const Duration(minutes: 5));
    relay.add(frame());
    relay.flush();
    expect(starts.length, 2);
    expect(starts[1], now.millisecondsSinceEpoch - 20);
  });

  test('a reminder cut out of the stream starts the next chunk from the clock', () {
    var now = DateTime.utc(2026, 12, 5, 20);
    final starts = <int>[];
    final relay = HomeRelay(deviceKey: 'A', onChunk: (k, s, f) async => starts.add(s), clock: () => now);
    relay.add(frame());
    relay.breakStream();
    now = now.add(const Duration(seconds: 1)); // under the resync gap
    relay.add(frame());
    relay.flush();
    expect(starts[1], now.millisecondsSinceEpoch - 20);
  });

  test('offline batches go home as chunks at their recorded times', () async {
    final dir = await Directory.systemTemp.createTemp('relay');
    addTearDown(() => dir.delete(recursive: true));
    const t0 = 1764964800; // pendant epoch seconds
    // Each record holds 5 frames (100 ms); ten records share a timestamp second.
    final records = <Uint8List>[
      for (var i = 0; i < 450; i++) record(t0 + i ~/ 10, 5), // 45 s
      for (var i = 0; i < 50; i++) record(t0 + 600 + i ~/ 10, 5), // 5 s, ten minutes later
    ];
    final f = File('${dir.path}/ring_7_1764970000000.rec');
    await f.writeAsBytes([for (final r in records) ...r]);
    final queued = <(int, int)>[];
    final n = await relayRingFile(f, (start, frames) async => queued.add((start, frames.length)));
    expect(n, 3);
    expect(queued, [(t0 * 1000, 1500), (t0 * 1000 + 30000, 750), ((t0 + 600) * 1000, 250)]);
    expect(f.existsSync(), isFalse);
  });
}
