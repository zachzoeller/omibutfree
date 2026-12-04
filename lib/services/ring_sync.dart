/// Fetches offline audio from the pendant's ring storage (firmware 3.0.20+).
///
/// Data-safety rule (same as the official app): the pendant is told to free
/// audio (CMD_RING_ADVANCE) only after the records are fully written to a file
/// on the phone and renamed into place. Any failure before that leaves the
/// pendant untouched, and the next sync starts from the same sequence number.
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'ring_protocol.dart';

/// The two storage characteristics, abstracted so tests can fake a pendant.
abstract class StorageLink {
  Future<List<int>> readStatus();
  Stream<List<int>> get notifications; // control characteristic, already subscribed
  Future<void> writeControl(List<int> data);
}

class RingSyncResult {
  final int files;
  final int records;
  final int droppedPackets; // overwritten on the pendant before we got them
  const RingSyncResult(this.files, this.records, this.droppedPackets);
}

class RingSyncException implements Exception {
  final String message;
  const RingSyncException(this.message);
  @override
  String toString() => 'RingSyncException: $message';
}

class RingSyncSession {
  final StorageLink link;
  final Directory outDir;

  /// Records per READ. Smaller batches mean a dropped connection loses less
  /// progress; each batch is saved and freed on the pendant before the next.
  final int batchPackets;
  final Duration replyTimeout;
  final Duration idleTimeout;
  final void Function(int received, int total)? onProgress;

  /// Retries of a batch whose transfer stalled.
  final int maxAttempts;
  final Duration retryDelay;

  /// Diagnostic trace: commands sent and notifications received, with timing.
  final void Function(String line)? log;

  RingSyncSession({
    required this.link,
    required this.outDir,
    this.batchPackets = 1000,
    this.replyTimeout = const Duration(seconds: 10),
    this.idleTimeout = const Duration(seconds: 20),
    this.onProgress,
    this.log,
    this.maxAttempts = 3,
    this.retryDelay = const Duration(seconds: 3),
  });

  final Stopwatch _clock = Stopwatch()..start();
  int _dataChunks = 0;
  int _dataBytes = 0;
  static String _hex(List<int> v, [int max = 48]) =>
      v.take(max).map((b) => b.toRadixString(16).padLeft(2, '0')).join() + (v.length > max ? '…' : '');
  void _trace(String s) => log?.call('${_clock.elapsedMilliseconds}ms $s');

  Future<void> _write(List<int> cmd) {
    _trace('> ${_hex(cmd)}');
    return link.writeControl(cmd);
  }

  StreamSubscription<List<int>>? _sub;
  Completer<List<int>>? _waiter;
  bool Function(List<int>)? _waitFor;
  void Function(List<int>)? _onData;

  void _dispatch(List<int> v) {
    if (v.isEmpty) return;
    if (v[0] == RingProtocol.notifyData) {
      _dataChunks++;
      _dataBytes += v.length - 1;
      if (_dataChunks <= 3) _trace('< DATA ${v.length - 1}B');
    } else {
      _trace('< ${_hex(v)}');
    }
    if (v[0] == RingProtocol.notifyData) {
      _onData?.call(v.sublist(1));
      return;
    }
    final w = _waiter;
    if (w != null && !w.isCompleted && (_waitFor?.call(v) ?? false)) {
      w.complete(v);
    }
  }

  Future<List<int>> _await(bool Function(List<int>) match, Duration timeout, String what) {
    _waitFor = match;
    _waiter = Completer<List<int>>();
    return _waiter!.future.timeout(timeout, onTimeout: () => throw RingSyncException('no $what from pendant'));
  }

  Future<RingInfo> _info() async {
    final reply = _await((v) => v[0] == RingProtocol.notifyInfo, replyTimeout, 'INFO');
    await _write(RingProtocol.encodeInfo());
    final info = RingProtocol.parseInfo(await reply);
    if (info == null) throw const RingSyncException('malformed INFO');
    if (info.packetSize != RingProtocol.recordSize) {
      throw RingSyncException('unexpected record size ${info.packetSize}');
    }
    return info;
  }

  /// Pulls everything unread, one batch at a time.
  Future<RingSyncResult> run() async {
    outDir.createSync(recursive: true);
    _sub = link.notifications.listen(_dispatch);
    var files = 0, records = 0, dropped = 0;
    try {
      var info = await _info();
      dropped = info.droppedPackets;
      final total = info.unread;
      while (info.unread > 0) {
        int? got;
        for (var attempt = 1;; attempt++) {
          try {
            got = await _readBatch(info.readSeq, records, total);
            break;
          } on RingSyncException catch (e) {
            // The pendant's storage can be slow to wake after offline
            // recording; a stalled first read usually works on a retry.
            if (!e.message.contains('stalled') || attempt >= maxAttempts) rethrow;
            _trace('retrying after stall (attempt ${attempt + 1})');
            await Future<void>.delayed(retryDelay);
          }
        }
        if (got == null) {
          // Sequence overwritten while we asked for it: re-read the ring state.
          info = await _info();
          continue;
        }
        files++;
        records += got;
        final before = info.readSeq;
        info = await _info();
        if (info.unread > 0 && info.readSeq <= before) {
          // ADVANCE didn't take: stop rather than fetch the same audio forever.
          throw const RingSyncException('pendant did not free the saved audio');
        }
      }
      return RingSyncResult(files, records, dropped);
    } finally {
      await _sub?.cancel();
      _onData = null;
    }
  }

  /// One READ → file → ADVANCE cycle. Returns records saved, or null if the
  /// pendant said the start sequence is no longer there.
  Future<int?> _readBatch(int startSeq, int doneSoFar, int total) async {
    final part = File('${outDir.path}/ring_${startSeq}_${DateTime.now().millisecondsSinceEpoch}.rec.part');
    final sink = part.openWrite();
    final reassembler = RingRecordReassembler();
    var count = 0;
    _dataChunks = 0;
    _dataBytes = 0;
    Timer? idle;
    final idleExpired = Completer<void>();
    void kick() {
      idle?.cancel();
      idle = Timer(idleTimeout, () {
        if (!idleExpired.isCompleted) idleExpired.complete();
      });
    }

    _onData = (chunk) {
      kick();
      for (final r in reassembler.add(chunk)) {
        sink.add(r);
        count++;
      }
      onProgress?.call(doneSoFar + count, total);
    };

    try {
      final doneReply = _await(
        (v) => v[0] == RingProtocol.notifyDone || (v[0] == RingProtocol.notifyAck && v.length > 1 && v[1] != 0),
        const Duration(days: 1), // bounded by the idle timer instead
        'DONE',
      );
      kick();
      await _write(RingProtocol.encodeRead(startSeq, packetCount: batchPackets));
      final reply = await Future.any([
        doneReply,
        idleExpired.future.then<List<int>>((_) => throw const RingSyncException('transfer stalled')),
      ]);
      idle?.cancel();
      _onData = null;
      _trace('data total: $_dataChunks chunks, $_dataBytes bytes, $count records');

      if (reply[0] == RingProtocol.notifyAck) {
        if (reply[1] == RingProtocol.statusSeqOutOfRange) return null;
        throw RingSyncException('pendant refused READ (status ${reply[1]})');
      }
      final done = RingProtocol.parseDone(reply)!;
      if (done.status == RingProtocol.statusSeqOutOfRange) return null;
      if (!done.isOk) throw RingSyncException('READ ended with status ${done.status}');
      if (reassembler.pendingBytes != 0) throw const RingSyncException('partial record at end of transfer');
      final expected = done.nextSeq - startSeq;
      if (count != expected) {
        throw RingSyncException('got $count records, pendant reported $expected');
      }

      // Durable on the phone first...
      await sink.flush();
      await sink.close();
      if (count > 0) {
        await part.rename(part.path.substring(0, part.path.length - '.part'.length));
      } else {
        await part.delete();
      }
      // ...then let the pendant free it.
      final ack = _await((v) => v[0] == RingProtocol.notifyAck, replyTimeout, 'ADVANCE ack');
      await _write(RingProtocol.encodeAdvance(done.nextSeq));
      final a = await ack;
      if (a.length > 1 && a[1] != 0) {
        // The audio is safe on the phone. If the pendant offers it again,
        // conversation ids come from ring sequence numbers, so re-processing
        // replaces rather than duplicates (see OfflineAudioProcessor).
        debugPrint('ADVANCE not acknowledged (status ${a[1]})');
      }
      return count;
    } catch (e) {
      idle?.cancel();
      _onData = null;
      _trace('failed: $e (data so far: $_dataChunks chunks, $_dataBytes bytes, $count records)');
      try {
        await sink.close();
      } catch (_) {}
      if (part.existsSync()) part.deleteSync();
      try {
        await _write([RingProtocol.cmdStop]);
      } catch (_) {}
      rethrow;
    }
  }
}

extension on RingDone {
  bool get isOk => status == RingProtocol.statusOk;
}

/// Saved-but-unprocessed batches, oldest first.
List<File> pendingRingFiles(Directory dir) {
  if (!dir.existsSync()) return [];
  final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.rec')).toList();
  int seqOf(File f) => int.tryParse(RegExp(r'ring_(\d+)_').firstMatch(f.path)?.group(1) ?? '') ?? 0;
  files.sort((a, b) => seqOf(a).compareTo(seqOf(b)));
  return files;
}

/// Reads a saved batch back into records.
List<Uint8List> readRecords(Uint8List bytes) => [
      for (var i = 0; i + RingProtocol.recordSize <= bytes.length; i += RingProtocol.recordSize)
        Uint8List.sublistView(bytes, i, i + RingProtocol.recordSize),
    ];
