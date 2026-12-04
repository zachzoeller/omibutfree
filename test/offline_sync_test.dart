import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/models/conversation.dart';
import 'package:omi_local/services/offline_audio.dart';
import 'package:omi_local/services/ring_protocol.dart';
import 'package:omi_local/services/ring_sync.dart';
import 'package:omi_local/services/sherpa_service.dart';

/// A 444-byte ring record: [ts u32 BE][size][frame]... zero padded.
Uint8List record(int ts, List<List<int>> frames) {
  final r = Uint8List(RingProtocol.recordSize);
  ByteData.sublistView(r).setUint32(0, ts, Endian.big);
  var o = 4;
  for (final f in frames) {
    r[o++] = f.length;
    r.setRange(o, o + f.length, f);
    o += f.length;
  }
  return r;
}

List<int> frame(int marker, [int len = 40]) => List.filled(len, marker);

/// Simulated pendant speaking the ring protocol over a StorageLink.
class FakePendant implements StorageLink {
  final List<Uint8List> ring; // index = sequence number
  int readSeq;
  final _out = StreamController<List<int>>.broadcast();
  final rnd = Random(7);

  // Fault injection
  int? stallAfterRecords; // stop sending mid-transfer
  int stallNextReads = 0; // stall only the next N reads, then behave
  int? doneStatus;
  int? readAckStatus; // refuse READ with ACK [status]
  bool ignoreAdvance = false;
  int lieAboutNextSeqBy = 0;
  bool rtcValid = true;

  final commands = <int>[];

  FakePendant(this.ring, {this.readSeq = 0});

  int get writeSeq => ring.length;

  @override
  Stream<List<int>> get notifications => _out.stream;

  @override
  Future<List<int>> readStatus() async {
    final b = ByteData(16)
      ..setUint32(0, (writeSeq - readSeq) * 444, Endian.little)
      ..setUint32(4, writeSeq - readSeq, Endian.little)
      ..setUint32(8, 1 << 20, Endian.little)
      ..setUint32(12, rtcValid ? 1 : 0, Endian.little);
    return b.buffer.asUint8List();
  }

  void _send(List<int> v) => scheduleMicrotask(() => _out.add(v));

  @override
  Future<void> writeControl(List<int> data) async {
    commands.add(data[0]);
    final bd = ByteData.sublistView(Uint8List.fromList(data));
    switch (data[0]) {
      case RingProtocol.cmdInfo:
        final info = ByteData(31)
          ..setUint8(0, RingProtocol.notifyInfo)
          ..setUint64(1, readSeq, Endian.big)
          ..setUint64(9, writeSeq, Endian.big)
          ..setUint32(17, 10000, Endian.big)
          ..setUint64(21, 3, Endian.big)
          ..setUint16(29, 444, Endian.big);
        _send(info.buffer.asUint8List());
      case RingProtocol.cmdRead:
        if (readAckStatus != null) {
          _send([RingProtocol.notifyAck, readAckStatus!]);
          return;
        }
        final start = bd.getUint64(1, Endian.big);
        final count = data.length >= 13 ? bd.getUint32(9, Endian.big) : writeSeq - start;
        final end = min(start + count, writeSeq);
        final bytes = BytesBuilder();
        for (var s = start; s < end; s++) {
          bytes.add(ring[s]);
        }
        var payload = bytes.takeBytes();
        final stall = stallAfterRecords != null || stallNextReads > 0;
        if (stallNextReads > 0) stallNextReads--;
        if (stall) payload = payload.sublist(0, (stallAfterRecords ?? 0) * 444 + 100);
        // Unaligned BLE chunks
        var i = 0;
        while (i < payload.length) {
          final n = min(1 + rnd.nextInt(240), payload.length - i);
          _send([RingProtocol.notifyData, ...payload.sublist(i, i + n)]);
          i += n;
        }
        if (stall) return; // never sends DONE
        final done = ByteData(10)
          ..setUint8(0, RingProtocol.notifyDone)
          ..setUint8(1, doneStatus ?? 0)
          ..setUint64(2, end + lieAboutNextSeqBy, Endian.big);
        _send(done.buffer.asUint8List());
      case RingProtocol.cmdAdvance:
        if (!ignoreAdvance) readSeq = bd.getUint64(1, Endian.big);
        _send([RingProtocol.notifyAck, ignoreAdvance ? 9 : 0]);
      case RingProtocol.cmdStop:
        break;
    }
  }
}

void main() {
  late Directory dir;
  setUp(() async => dir = await Directory.systemTemp.createTemp('offline'));
  tearDown(() => dir.delete(recursive: true));

  const t0 = 1796400000; // 2026-12-04 ~15:20 UTC

  List<Uint8List> makeRing(int n, {int startTs = t0}) =>
      [for (var i = 0; i < n; i++) record(startTs + i, [frame(i % 250 + 1), frame(i % 250 + 1, 30)])];

  RingSyncSession session(FakePendant p, {int batch = 1000}) => RingSyncSession(
        link: p,
        outDir: dir,
        batchPackets: batch,
        replyTimeout: const Duration(milliseconds: 300),
        idleTimeout: const Duration(milliseconds: 300),
        retryDelay: const Duration(milliseconds: 10),
      );

  group('wire format', () {
    test('status, info and done parse; commands encode big endian', () {
      final status = RingProtocol.parseStatus([0x10, 0, 0, 0, 5, 0, 0, 0, 0, 1, 0, 0, 1, 0, 0, 0])!;
      expect(status.usedBytes, 16);
      expect(status.unreadPackets, 5);
      expect(status.freeBytes, 256);
      expect(status.rtcValid, isTrue);
      expect(RingProtocol.encodeRead(258, packetCount: 3), [0x11, 0, 0, 0, 0, 0, 0, 1, 2, 0, 0, 0, 3]);
      expect(RingProtocol.encodeAdvance(258), [0x12, 0, 0, 0, 0, 0, 0, 1, 2]);
      expect(RingProtocol.parseDone([0x04, 0, 0, 0, 0, 0, 0, 0, 1, 2])!.nextSeq, 258);
      // 2026-01-26T05:09:01Z → the firmware PR's example bytes
      expect(RingProtocol.encodeTimeSync(DateTime.utc(2026, 1, 26, 5, 9, 1)), [0xed, 0xf6, 0x76, 0x69]);
    });

    test('record timestamps: UTC, or 0 when the uptime flag is set', () {
      expect(RingProtocol.recordTimestamp(record(t0, [])), t0);
      expect(RingProtocol.recordTimestamp(record(0x80000000 | 1234, [])), 0);
    });

    test('payload frames, padding and the overflow marker', () {
      final payload = Uint8List(440);
      payload.setAll(0, [3, 1, 2, 3, 0, 0, 2, 9, 9]);
      payload[438] = 5; // size byte whose frame would run past the block
      final frames = RingProtocol.parseAudioPayload(payload);
      expect(frames.map((f) => f.toList()), [
        [1, 2, 3],
        [9, 9]
      ]);
    });

    test('reassembler rebuilds records from unaligned chunks', () {
      final recs = makeRing(3);
      final all = BytesBuilder()..add(recs[0])..add(recs[1])..add(recs[2]);
      final bytes = all.toBytes();
      final r = RingRecordReassembler();
      final out = <Uint8List>[...r.add(bytes.sublist(0, 100)), ...r.add(bytes.sublist(100, 900)), ...r.add(bytes.sublist(900))];
      expect(out.length, 3);
      expect(out[2], recs[2]);
      expect(r.pendingBytes, 0);
    });

    test('firmware version picks the storage protocol', () {
      expect(storageProtocolFor('3.0.20'), StorageProtocol.ring);
      expect(storageProtocolFor('v3.1.2'), StorageProtocol.ring);
      expect(storageProtocolFor('3.0.18'), StorageProtocol.multiFile);
      expect(storageProtocolFor('2.0.10'), StorageProtocol.legacySdCard);
      expect(storageProtocolFor(null), StorageProtocol.unknown);
      expect(storageProtocolFor('dev'), StorageProtocol.unknown);
    });
  });

  group('fetching from the pendant', () {
    test('everything arrives in order, in batches, and is freed only after saving', () async {
      final p = FakePendant(makeRing(25));
      final result = await session(p, batch: 10).run();
      expect(result.records, 25);
      expect(result.files, 3);
      expect(result.droppedPackets, 3);
      expect(p.readSeq, 25, reason: 'pendant freed everything');
      final files = pendingRingFiles(dir);
      expect(files.length, 3);
      final got = [for (final f in files) ...readRecords(f.readAsBytesSync())];
      expect(got.length, 25);
      for (var i = 0; i < 25; i++) {
        expect(got[i], p.ring[i]);
      }
      expect(dir.listSync().where((e) => e.path.endsWith('.part')), isEmpty);
    });

    test('starts from where the pendant says, not from zero', () async {
      final p = FakePendant(makeRing(12), readSeq: 7);
      await session(p).run();
      expect(readRecords(pendingRingFiles(dir).single.readAsBytesSync()).length, 5);
      expect(pendingRingFiles(dir).single.path, contains('ring_7_'));
    });

    test('a stalled transfer keeps the audio on the pendant and leaves no partial file', () async {
      final p = FakePendant(makeRing(20))..stallAfterRecords = 8;
      await expectLater(session(p).run(), throwsA(isA<RingSyncException>()));
      expect(p.readSeq, 0);
      expect(dir.listSync(), isEmpty);
      expect(p.commands.last, RingProtocol.cmdStop);
    });

    test('a stall that clears on retry (storage waking up) still fetches everything', () async {
      final p = FakePendant(makeRing(15))..stallNextReads = 2;
      final r = await session(p, batch: 10).run();
      expect(r.records, 15);
      expect(p.readSeq, 15);
      expect(dir.listSync().where((e) => e.path.endsWith('.part')), isEmpty);
    });

    test('a failed READ is not acknowledged', () async {
      final p = FakePendant(makeRing(5))..doneStatus = 9;
      await expectLater(session(p).run(), throwsA(isA<RingSyncException>()));
      expect(p.readSeq, 0);
      expect(dir.listSync(), isEmpty);
    });

    test('a record count that disagrees with the pendant is not acknowledged', () async {
      final p = FakePendant(makeRing(5))..lieAboutNextSeqBy = 1;
      await expectLater(session(p).run(), throwsA(isA<RingSyncException>()));
      expect(p.readSeq, 0);
      expect(dir.listSync(), isEmpty);
    });

    test('if the pendant will not free saved audio, stop instead of looping', () async {
      final p = FakePendant(makeRing(30))..ignoreAdvance = true;
      await expectLater(session(p, batch: 10).run(),
          throwsA(predicate((e) => e.toString().contains('did not free'))));
      expect(pendingRingFiles(dir).length, 1, reason: 'the fetched batch is kept on the phone');
    });

    test('nothing to fetch sends no READ', () async {
      final p = FakePendant(makeRing(4), readSeq: 4);
      final r = await session(p).run();
      expect(r.records, 0);
      expect(p.commands, [RingProtocol.cmdInfo]);
    });
  });

  group('turning audio into conversations', () {
    test('records split into recordings at gaps over 2 minutes', () {
      final recs = [
        ...makeRing(5, startTs: t0),
        ...makeRing(3, startTs: t0 + 5 + 60), // 1 min pause: same recording
        ...makeRing(4, startTs: t0 + 3600), // an hour later: new recording
      ];
      final groups = groupRecords(recs, 100);
      expect(groups.length, 2);
      expect(groups[0].firstSeq, 100);
      expect(groups[0].startEpoch, t0);
      expect(groups[0].frames.length, 16);
      expect(groups[1].firstSeq, 108);
      expect(groups[1].startEpoch, t0 + 3600);
    });

    test('records without a clock join the recording they follow', () {
      final recs = [
        record(0x80000000 | 10, [frame(1)]),
        record(0x80000000 | 11, [frame(2)]),
        record(t0, [frame(3)]),
      ];
      final groups = groupRecords(recs, 0);
      expect(groups.length, 1);
      expect(groups.single.startEpoch, t0, reason: 'anchored at the first timed record');
    });

    /// Every save (in order) plus the database as it ends up (id → latest).
    final db = <String, Conversation>{};
    final kept = <String>[]; // audio pieces handed over: "<id>__<firstSeq>"
    setUp(() {
      db.clear();
      kept.clear();
    });

    Future<(List<Conversation>, OfflineAudioProcessor)> run({bool silent = false, bool Function(Uint8List pcm)? speech}) async {
      final saved = <Conversation>[];
      final proc = OfflineAudioProcessor(
        deviceKey: 'pendant-1',
        decode: (f) => Uint8List(16000 * 2 ~/ 10), // each frame = 100 ms of PCM
        transcribe: (pcm) async => silent || !(speech?.call(pcm) ?? true)
            ? []
            : [TranscriptSegment(text: 'Hello there', speakerId: 0, startTime: 0, endTime: pcm.length / 32000)],
        save: (c) async {
          saved.add(c);
          db[c.id] = c;
        },
        load: (id) async => db[id],
        keepAudio: (id, seq, ogg) async {
          expect(String.fromCharCodes(ogg.sublist(0, 4)), 'OggS');
          kept.add('${id}__$seq');
        },
      );
      return (saved, proc);
    }

    test('saves each recording at its real time with a stable id, then deletes the batch', () async {
      final p = FakePendant([...makeRing(30, startTs: t0), ...makeRing(30, startTs: t0 + 7200)]);
      await session(p).run();
      final (saved, proc) = await run();
      expect(await proc.processAll(dir), 2);
      expect(saved.map((c) => c.createdAt.toUtc()), [
        DateTime.fromMillisecondsSinceEpoch(t0 * 1000, isUtc: true),
        DateTime.fromMillisecondsSinceEpoch((t0 + 7200) * 1000, isUtc: true),
      ]);
      expect(saved.first.id, OfflineAudioProcessor.conversationId('pendant-1', 0, t0));
      expect(saved.last.id, OfflineAudioProcessor.conversationId('pendant-1', 30, t0 + 7200));
      expect(saved.first.segments.single.endTime, closeTo(6.0, 0.01)); // 60 frames x 100 ms
      expect(pendingRingFiles(dir), isEmpty);
    });

    test('a recording spanning several batches stays one conversation', () async {
      // 25 records, 1 s apart, fetched 10 per batch → 3 batch files
      await session(FakePendant(makeRing(25)), batch: 10).run();
      expect(pendingRingFiles(dir).length, 3);
      final (saved, proc) = await run();
      await proc.processAll(dir);
      expect(db.length, 1, reason: 'one conversation, not three');
      final c = db.values.single;
      expect(c.createdAt.toUtc(), DateTime.fromMillisecondsSinceEpoch(t0 * 1000, isUtc: true));
      // Each batch adds a 2 s segment (20 frames x 100 ms), times keep counting
      expect(c.segments.map((s) => s.startTime), [0, 2, 4]);
      expect(c.segments.last.endTime, closeTo(5.0, 0.01)); // 50 frames total
      expect(saved.length, 3, reason: 'saved after each piece, so nothing waits on the next batch');
    });

    test('audio is kept for every piece of a conversation, silent middles included', () async {
      await session(FakePendant(makeRing(30)), batch: 10).run();
      var n = 0;
      final (_, proc) = await run(speech: (_) => n++ != 1);
      await proc.processAll(dir);
      final id = db.keys.single;
      expect(kept, ['${id}__0', '${id}__10', '${id}__20']);
    });

    test('silence that never became a conversation is not kept', () async {
      await session(FakePendant(makeRing(20))).run();
      final (_, proc) = await run(silent: true);
      await proc.processAll(dir);
      expect(kept, isEmpty);
    });

    test('a real pause at a batch boundary starts a new conversation', () async {
      final ring = [...makeRing(10, startTs: t0), ...makeRing(10, startTs: t0 + 600)];
      await session(FakePendant(ring), batch: 10).run();
      final (_, proc) = await run();
      await proc.processAll(dir);
      expect(db.length, 2);
    });

    test('a later fetch does not glue a new recording onto an old one', () async {
      await session(FakePendant(makeRing(10, startTs: t0)), batch: 10).run();
      final (_, proc) = await run();
      await proc.processAll(dir);
      // Next day, contiguous sequence numbers, new recording
      final p = FakePendant([...makeRing(10, startTs: t0), ...makeRing(10, startTs: t0 + 86400)], readSeq: 10);
      await session(p, batch: 10).run();
      await proc.processAll(dir);
      expect(db.length, 2);
    });

    test('silence in the middle batch keeps the recording together', () async {
      await session(FakePendant(makeRing(30)), batch: 10).run();
      var n = 0;
      final (_, proc) = await run(speech: (_) => n++ != 1); // second batch is silent
      await proc.processAll(dir);
      expect(db.length, 1);
      expect(db.values.single.segments.map((s) => s.startTime), [0, 4]);
    });

    test('re-running a batch after a crash does not append it twice', () async {
      await session(FakePendant(makeRing(20)), batch: 10).run();
      final files = pendingRingFiles(dir);
      final backup = files[1].readAsBytesSync();
      final (_, proc) = await run();
      await proc.processFile(files[0]);
      final contAfterFirst = File('${dir.path}/continuation.json').readAsStringSync();
      await proc.processFile(files[1]);
      // Simulate a crash after saving the second piece but before its batch
      // file and the continuation marker were updated.
      files[1].writeAsBytesSync(backup);
      File('${dir.path}/continuation.json').writeAsStringSync(contAfterFirst);
      await proc.processFile(files[1]);
      expect(db.values.single.segments.length, 2);
    });

    test('ids differ if the pendant ever reuses positions for new audio', () {
      expect(OfflineAudioProcessor.conversationId('p', 5, t0), isNot(OfflineAudioProcessor.conversationId('p', 5, t0 + 3600)));
      expect(OfflineAudioProcessor.conversationId('p', 5, t0), OfflineAudioProcessor.conversationId('p', 5, t0));
    });

    test('processing the same audio twice gives the same ids (no duplicates)', () async {
      final ring = makeRing(20);
      await session(FakePendant(ring)).run();
      final (first, proc1) = await run();
      await proc1.processAll(dir);
      await session(FakePendant(ring)).run(); // pendant offers it again
      final (second, proc2) = await run();
      await proc2.processAll(dir);
      expect(second.map((c) => c.id), first.map((c) => c.id));
    });

    test('silence is not saved as a conversation', () async {
      await session(FakePendant(makeRing(20))).run();
      final (saved, proc) = await run(silent: true);
      expect(await proc.processAll(dir), 0);
      expect(saved, isEmpty);
      expect(pendingRingFiles(dir), isEmpty);
    });

    test('a recording with no clock is dated just before the fetch and labelled', () async {
      final ring = [for (var i = 0; i < 20; i++) record(0x80000000 | i, [frame(1)])];
      final before = DateTime.now();
      await session(FakePendant(ring)).run();
      final (saved, proc) = await run();
      await proc.processAll(dir);
      expect(saved.single.title, 'Offline recording (time unknown)');
      expect(saved.single.createdAt.isBefore(before), isTrue);
      expect(before.difference(saved.single.createdAt).inSeconds, inInclusiveRange(1, 4)); // 2 s of audio
    });
  });

  // Opt-in, real model: SHERPA_MODEL_DIR=… SHERPA_LIB_DIR=… flutter test test/offline_sync_test.dart
  final modelDir = Platform.environment['SHERPA_MODEL_DIR'];
  test('real model: whole-recording transcription on a background isolate', () async {
    Uint8List pcm(String name) => Uint8List.sublistView(File('${Platform.environment['SHERPA_WAVS'] ?? '$modelDir/test_wavs'}/$name').readAsBytesSync(), 44);
    final audio = (BytesBuilder()
          ..add(pcm('0.wav'))
          ..add(Uint8List(32000))
          ..add(pcm('1.wav')))
        .toBytes();
    final segments = await SherpaService.transcribeInBackground(modelDir!, audio,
        libraryDir: Platform.environment['SHERPA_LIB_DIR']);
    for (final s in segments) {
      // ignore: avoid_print
      print('${s.startTime.toStringAsFixed(2)}–${s.endTime.toStringAsFixed(2)}  ${s.text}');
    }
    final text = segments.map((s) => s.text.toLowerCase().replaceAll(RegExp(r'[^a-z ]'), '')).join(' ');
    expect(text, contains('after early nightfall'));
    expect(text, contains('blessed soul in heaven'));
    expect(segments.last.endTime, closeTo(audio.length / 32000, 0.01));
  }, skip: modelDir == null ? 'set SHERPA_MODEL_DIR and SHERPA_LIB_DIR to run' : false);
}
