/// Wire format of the Omi pendant's offline storage (firmware 3.0.20+).
///
/// Ported from the official app's `app/lib/services/devices/ring_protocol.dart`
/// (github.com/BasedHardware/omi, MIT licence), firmware PR #7216, and the
/// time-sync service from PR #4391. Pure data helpers, no Bluetooth, so they
/// can be unit tested.
///
///   Storage service 30295780-…: control char 30295781 (write + notify),
///   status char 30295782 (read, 16 bytes = 4 x u32 LE:
///   used_bytes, unread_packets, free_bytes, rtc_valid).
///
///   Commands (control char):  0x10 INFO  0x11 READ [seq u64 BE](count u32 BE)
///                             0x12 ADVANCE [seq u64 BE]  0x03 STOP
///   Notifications (control):  0x01 ACK [status]
///                             0x02 INFO [read u64][write u64][cap u32][dropped u64][pkt_size u16]
///                             0x03 DATA [bytes…]   (not aligned to records)
///                             0x04 DONE [status][next_seq u64]
///                             0x05 READ_BEGIN [start u64][count u32]
///   Record (444 bytes): [timestamp u32 BE][audio 440: ([size u8][opus frame])… zero padded]
///   Timestamp bit 31 set = seconds since boot (clock unset), not UTC.
import 'dart:typed_data';

class RingProtocol {
  static const String storageServiceUuid = '30295780-4301-eabd-2904-2849adfeae43';
  static const String controlCharUuid = '30295781-4301-eabd-2904-2849adfeae43';
  static const String statusCharUuid = '30295782-4301-eabd-2904-2849adfeae43';
  static const String timeSyncServiceUuid = '19b10030-e8f2-537e-4f6c-d104768a1214';
  static const String timeSyncWriteCharUuid = '19b10031-e8f2-537e-4f6c-d104768a1214';

  static const int recordSize = 444;
  static const int timestampBytes = 4;
  static const int audioPayloadBytes = recordSize - timestampBytes;

  static const int notifyAck = 0x01;
  static const int notifyInfo = 0x02;
  static const int notifyData = 0x03;
  static const int notifyDone = 0x04;
  static const int notifyReadBegin = 0x05;

  static const int cmdInfo = 0x10;
  static const int cmdRead = 0x11;
  static const int cmdAdvance = 0x12;
  static const int cmdStop = 0x03;

  static const int statusOk = 0;
  static const int statusSeqOutOfRange = 10;

  static const int recordTimestampUptimeFlag = 0x80000000;

  static RingStatus? parseStatus(List<int> value) {
    if (value.length < 16) return null;
    final bd = ByteData.sublistView(Uint8List.fromList(value));
    return RingStatus(
      usedBytes: bd.getUint32(0, Endian.little),
      unreadPackets: bd.getUint32(4, Endian.little),
      freeBytes: bd.getUint32(8, Endian.little),
      rtcValid: bd.getUint32(12, Endian.little) != 0,
    );
  }

  static RingInfo? parseInfo(List<int> value) {
    if (value.isEmpty || value[0] != notifyInfo || value.length < 31) return null;
    final bd = ByteData.sublistView(Uint8List.fromList(value));
    return RingInfo(
      readSeq: bd.getUint64(1, Endian.big),
      writeSeq: bd.getUint64(9, Endian.big),
      capacityPackets: bd.getUint32(17, Endian.big),
      droppedPackets: bd.getUint64(21, Endian.big),
      packetSize: bd.getUint16(29, Endian.big),
    );
  }

  static RingDone? parseDone(List<int> value) {
    if (value.isEmpty || value[0] != notifyDone || value.length < 10) return null;
    final bd = ByteData.sublistView(Uint8List.fromList(value));
    return RingDone(status: bd.getUint8(1), nextSeq: bd.getUint64(2, Endian.big));
  }

  static Uint8List encodeInfo() => Uint8List.fromList([cmdInfo]);

  static Uint8List encodeRead(int startSeq, {int? packetCount}) {
    final hasCount = packetCount != null && packetCount > 0;
    final cmd = ByteData(hasCount ? 13 : 9)
      ..setUint8(0, cmdRead)
      ..setUint64(1, startSeq, Endian.big);
    if (hasCount) cmd.setUint32(9, packetCount, Endian.big);
    return cmd.buffer.asUint8List();
  }

  static Uint8List encodeAdvance(int newReadSeq) {
    final cmd = ByteData(9)
      ..setUint8(0, cmdAdvance)
      ..setUint64(1, newReadSeq, Endian.big);
    return cmd.buffer.asUint8List();
  }

  /// Time sync: 4 bytes, UTC epoch seconds, little endian (firmware memcpy
  /// into a uint32 on a little-endian nRF5340).
  static Uint8List encodeTimeSync(DateTime now) {
    final b = ByteData(4)..setUint32(0, now.toUtc().millisecondsSinceEpoch ~/ 1000, Endian.little);
    return b.buffer.asUint8List();
  }

  /// Epoch seconds of a record, or 0 when the pendant's clock wasn't set.
  static int recordTimestamp(List<int> record) {
    final raw = (record[0] << 24) | (record[1] << 16) | (record[2] << 8) | record[3];
    return raw & recordTimestampUptimeFlag != 0 ? 0 : raw;
  }

  /// Opus frames in a record's 440-byte payload: [size][frame]… with zero
  /// padding. A size byte whose frame would reach the end of the block is the
  /// firmware's overflow marker (the frame continues in the next record's
  /// block), so parsing stops there, as in the official parser.
  static List<Uint8List> parseAudioPayload(List<int> audio) {
    final frames = <Uint8List>[];
    var offset = 0;
    while (offset < audio.length - 1) {
      final size = audio[offset];
      if (size == 0) {
        offset += 1;
        continue;
      }
      if (offset + 1 + size >= audio.length) break;
      frames.add(Uint8List.fromList(audio.sublist(offset + 1, offset + 1 + size)));
      offset += size + 1;
    }
    return frames;
  }

  static List<Uint8List> framesOfRecord(List<int> record) =>
      parseAudioPayload(record.sublist(timestampBytes, recordSize));
}

/// Which offline storage protocol a firmware version speaks.
enum StorageProtocol { legacySdCard, multiFile, ring, unknown }

StorageProtocol storageProtocolFor(String? firmware) {
  if (firmware == null) return StorageProtocol.unknown;
  final m = RegExp(r'(\d+)\.(\d+)\.(\d+)').firstMatch(firmware);
  if (m == null) return StorageProtocol.unknown;
  final v = [for (var i = 1; i <= 3; i++) int.parse(m.group(i)!)];
  int cmp(List<int> o) {
    for (var i = 0; i < 3; i++) {
      if (v[i] != o[i]) return v[i].compareTo(o[i]);
    }
    return 0;
  }

  if (cmp([3, 0, 20]) >= 0) return StorageProtocol.ring;
  if (cmp([3, 0, 17]) >= 0) return StorageProtocol.multiFile;
  return StorageProtocol.legacySdCard;
}

class RingStatus {
  final int usedBytes;
  final int unreadPackets;
  final int freeBytes;
  final bool rtcValid;
  const RingStatus({required this.usedBytes, required this.unreadPackets, required this.freeBytes, required this.rtcValid});
}

class RingInfo {
  final int readSeq;
  final int writeSeq;
  final int capacityPackets;
  final int droppedPackets;
  final int packetSize;
  const RingInfo({
    required this.readSeq,
    required this.writeSeq,
    required this.capacityPackets,
    required this.droppedPackets,
    required this.packetSize,
  });
  int get unread => writeSeq - readSeq;
}

class RingDone {
  final int status;
  final int nextSeq;
  const RingDone({required this.status, required this.nextSeq});
}

/// Rebuilds 444-byte records from DATA chunks that don't align to records.
class RingRecordReassembler {
  final BytesBuilder _buf = BytesBuilder(copy: false);
  Uint8List _pending = Uint8List(0);

  /// Adds a chunk (opcode already stripped) and returns completed records.
  List<Uint8List> add(List<int> chunk) {
    _buf
      ..add(_pending)
      ..add(chunk);
    final all = _buf.takeBytes();
    final whole = all.length - all.length % RingProtocol.recordSize;
    final out = <Uint8List>[
      for (var i = 0; i < whole; i += RingProtocol.recordSize)
        Uint8List.sublistView(all, i, i + RingProtocol.recordSize),
    ];
    _pending = Uint8List.fromList(Uint8List.sublistView(all, whole));
    return out;
  }

  int get pendingBytes => _pending.length;
}
