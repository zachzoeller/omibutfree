import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:omi_local/services/ogg_opus.dart';
import 'package:omi_local/services/ring_protocol.dart';
import 'package:omi_local/services/ring_sync.dart';

/// Splits an Ogg stream into pages: (flags, granule, seq, packets).
List<(int, int, int, List<Uint8List>)> pages(Uint8List b) {
  final out = <(int, int, int, List<Uint8List>)>[];
  var o = 0;
  while (o < b.length) {
    expect(String.fromCharCodes(b.sublist(o, o + 4)), 'OggS');
    final bd = ByteData.sublistView(b, o);
    final flags = bd.getUint8(5);
    final granule = bd.getUint64(6, Endian.little);
    final seq = bd.getUint32(18, Endian.little);
    final nseg = bd.getUint8(26);
    final lacing = b.sublist(o + 27, o + 27 + nseg);
    var p = o + 27 + nseg;
    final packets = <Uint8List>[];
    var cur = BytesBuilder();
    for (final l in lacing) {
      cur.add(b.sublist(p, p + l));
      p += l;
      if (l < 255) packets.add(cur.takeBytes());
    }
    out.add((flags, granule, seq, packets));
    o = p;
  }
  return out;
}

void main() {
  // Pendant frames: TOC config 23 (CELT wideband, 20 ms), one frame per packet.
  Uint8List frame(int len) => Uint8List(len)..[0] = 23 << 3;

  test('samples per packet come from the TOC byte', () {
    expect(OggOpusWriter.samplesPerPacket(frame(80)), 960); // 20 ms
    expect(OggOpusWriter.samplesPerPacket(Uint8List.fromList([(23 << 3) | 1, 0])), 1920); // two frames
    expect(OggOpusWriter.samplesPerPacket(Uint8List.fromList([(1 << 3), 0])), 960); // SILK 20 ms
    expect(OggOpusWriter.samplesPerPacket(Uint8List.fromList([(23 << 3) | 3, 3])), 2880); // code 3, 3 frames
  });

  test('file structure: headers, every packet in order, granule = samples, EOS', () {
    final frames = [for (var i = 0; i < 130; i++) frame(60 + i % 50)..[1] = i];
    final p = pages(OggOpusWriter.build(frames));
    expect(String.fromCharCodes(p[0].$4.single.sublist(0, 8)), 'OpusHead');
    expect(p[0].$1 & 0x02, 0x02, reason: 'beginning of stream');
    expect(String.fromCharCodes(p[1].$4.single.sublist(0, 8)), 'OpusTags');
    final audio = [for (final pg in p.skip(2)) ...pg.$4];
    expect(audio.length, 130);
    for (var i = 0; i < 130; i++) {
      expect(audio[i], frames[i]);
    }
    expect(p.last.$2, 130 * 960);
    expect(p.last.$1 & 0x04, 0x04, reason: 'end of stream');
    expect([for (final pg in p) pg.$3], List.generate(p.length, (i) => i), reason: 'page sequence numbers');
    expect(OggOpusWriter.durationSeconds(frames), closeTo(2.6, 1e-9));
  });

  // Opt-in on a Mac: a real pendant batch must be readable by Core Audio.
  // REC=<ring_*.rec copied off the phone> flutter test test/ogg_opus_test.dart
  final rec = Platform.environment['REC'];
  test('real pendant audio becomes an Ogg file macOS can read', () async {
    final frames = [for (final r in readRecords(File(rec!).readAsBytesSync())) ...RingProtocol.framesOfRecord(r)];
    final out = File('${Directory.systemTemp.createTempSync('ogg').path}/a.ogg')
      ..writeAsBytesSync(OggOpusWriter.build(frames));
    final info = await Process.run('afinfo', [out.path]);
    expect(info.stdout, contains('opus'));
    final dur = RegExp(r'estimated duration: ([\d.]+)').firstMatch(info.stdout as String)!.group(1)!;
    expect(double.parse(dur), closeTo(OggOpusWriter.durationSeconds(frames), 0.05));
    final wav = '${out.path}.wav';
    final conv = await Process.run('afconvert', ['-f', 'WAVE', '-d', 'LEI16@16000', out.path, wav]);
    expect(conv.exitCode, 0, reason: '${conv.stderr}');
  }, skip: rec == null || !Platform.isMacOS ? 'set REC to a pendant batch file (macOS)' : false);
}
