/// Wraps raw Opus packets (as the pendant stores them) in an Ogg Opus file
/// (RFC 7845), without re-encoding. Plays in browsers, VLC, ffmpeg, etc.
import 'dart:convert';
import 'dart:typed_data';

class OggOpusWriter {
  /// Samples at 48 kHz in one Opus packet, from its TOC byte (RFC 6716 §3.1).
  static int samplesPerPacket(Uint8List packet) {
    if (packet.isEmpty) return 0;
    final toc = packet[0];
    final config = toc >> 3;
    int frameSamples;
    if (config < 12) {
      // SILK: 10, 20, 40, 60 ms
      frameSamples = const [480, 960, 1920, 2880][config & 3];
    } else if (config < 16) {
      // Hybrid: 10, 20 ms
      frameSamples = (config & 1) == 0 ? 480 : 960;
    } else {
      // CELT: 2.5, 5, 10, 20 ms
      frameSamples = const [120, 240, 480, 960][config & 3];
    }
    final int frames;
    switch (toc & 3) {
      case 0:
        frames = 1;
      case 1:
      case 2:
        frames = 2;
      default:
        frames = packet.length > 1 ? packet[1] & 0x3f : 0;
    }
    return frameSamples * frames;
  }

  /// Builds a complete .ogg file from the packets.
  static Uint8List build(List<Uint8List> packets, {int inputSampleRate = 16000, int serial = 0x4f4d4931}) {
    final out = BytesBuilder(copy: false);
    var pageSeq = 0;

    // ID header (BOS page)
    final head = ByteData(19);
    final magic = ascii.encode('OpusHead');
    for (var i = 0; i < 8; i++) {
      head.setUint8(i, magic[i]);
    }
    head
      ..setUint8(8, 1) // version
      ..setUint8(9, 1) // mono
      ..setUint16(10, 0, Endian.little) // pre-skip: frames come straight from the pendant's encoder
      ..setUint32(12, inputSampleRate, Endian.little)
      ..setInt16(16, 0, Endian.little) // output gain
      ..setUint8(18, 0); // mapping family
    out.add(_page([head.buffer.asUint8List()], granule: 0, seq: pageSeq++, serial: serial, flags: 0x02));

    // Comment header
    final vendor = utf8.encode('omi-local');
    final tags = BytesBuilder()
      ..add(ascii.encode('OpusTags'))
      ..add(_u32(vendor.length))
      ..add(vendor)
      ..add(_u32(0));
    out.add(_page([tags.toBytes()], granule: 0, seq: pageSeq++, serial: serial));

    // Audio: up to ~1 s per page, 255 lacing values max
    var granule = 0;
    var i = 0;
    while (i < packets.length) {
      final pagePackets = <Uint8List>[];
      var segments = 0;
      var samples = 0;
      while (i < packets.length) {
        final p = packets[i];
        final needed = p.length ~/ 255 + 1;
        if (segments + needed > 255 || samples >= 48000) break;
        pagePackets.add(p);
        segments += needed;
        samples += samplesPerPacket(p);
        i++;
      }
      if (pagePackets.isEmpty) {
        // A single packet larger than one page can hold doesn't occur for
        // pendant frames (<256 bytes); skip defensively.
        i++;
        continue;
      }
      granule += samples;
      final last = i >= packets.length;
      out.add(_page(pagePackets, granule: granule, seq: pageSeq++, serial: serial, flags: last ? 0x04 : 0));
    }
    if (packets.isEmpty) {
      out.add(_page(const [], granule: 0, seq: pageSeq++, serial: serial, flags: 0x04));
    }
    return out.takeBytes();
  }

  /// Duration in seconds of the packets.
  static double durationSeconds(List<Uint8List> packets) =>
      packets.fold<int>(0, (n, p) => n + samplesPerPacket(p)) / 48000;

  static Uint8List _u32(int v) => (ByteData(4)..setUint32(0, v, Endian.little)).buffer.asUint8List();

  static Uint8List _page(List<Uint8List> packets, {required int granule, required int seq, required int serial, int flags = 0}) {
    final lacing = <int>[];
    for (final p in packets) {
      var n = p.length;
      while (n >= 255) {
        lacing.add(255);
        n -= 255;
      }
      lacing.add(n);
    }
    final header = ByteData(27 + lacing.length);
    final oggs = ascii.encode('OggS');
    for (var k = 0; k < 4; k++) {
      header.setUint8(k, oggs[k]);
    }
    header
      ..setUint8(4, 0) // version
      ..setUint8(5, flags)
      ..setUint64(6, granule, Endian.little)
      ..setUint32(14, serial, Endian.little)
      ..setUint32(18, seq, Endian.little)
      ..setUint32(22, 0, Endian.little) // CRC, filled below
      ..setUint8(26, lacing.length);
    for (var k = 0; k < lacing.length; k++) {
      header.setUint8(27 + k, lacing[k]);
    }
    final page = BytesBuilder(copy: false)..add(header.buffer.asUint8List());
    for (final p in packets) {
      page.add(p);
    }
    final bytes = page.takeBytes();
    final crc = _crc(bytes);
    ByteData.sublistView(bytes).setUint32(22, crc, Endian.little);
    return bytes;
  }

  static final List<int> _table = () {
    final t = List<int>.filled(256, 0);
    for (var i = 0; i < 256; i++) {
      var r = i << 24;
      for (var j = 0; j < 8; j++) {
        r = (r & 0x80000000) != 0 ? ((r << 1) ^ 0x04c11db7) : (r << 1);
      }
      t[i] = r & 0xffffffff;
    }
    return t;
  }();

  /// Ogg's CRC-32: polynomial 0x04c11db7, not reflected, initial 0.
  static int _crc(Uint8List data) {
    var crc = 0;
    for (final b in data) {
      crc = ((crc << 8) ^ _table[((crc >> 24) & 0xff) ^ b]) & 0xffffffff;
    }
    return crc;
  }
}
