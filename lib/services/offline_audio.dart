/// Turns audio fetched from the pendant's offline storage into conversations.
///
/// A saved batch (ring_<seq>_<ms>.rec, raw 444-byte records) is split into
/// recordings wherever the record timestamps jump by more than [maxGap],
/// decoded, transcribed on the phone and saved with its real start time.
/// Conversation ids derive from ring sequence numbers, so processing the same
/// audio twice (crash mid-way, pendant offering a batch again) replaces
/// instead of duplicating. A batch file is deleted only when all its
/// conversations are saved.
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../models/conversation.dart';
import 'ring_protocol.dart';
import 'ring_sync.dart';

class RecordingGroup {
  final int firstSeq; // ring sequence of its first record
  final int? startEpoch; // UTC seconds of its first timed record, null if the clock was unset
  final List<Uint8List> frames;
  RecordingGroup(this.firstSeq, this.startEpoch, this.frames);
}

/// Splits records into recordings at time gaps. Records without a usable
/// timestamp join the recording they follow.
List<RecordingGroup> groupRecords(List<Uint8List> records, int startSeq, {Duration maxGap = const Duration(minutes: 2)}) {
  final groups = <RecordingGroup>[];
  RecordingGroup? current;
  int? lastTs;
  for (var i = 0; i < records.length; i++) {
    final ts = RingProtocol.recordTimestamp(records[i]);
    final frames = RingProtocol.framesOfRecord(records[i]);
    final gap = ts != 0 && lastTs != null && (ts - lastTs > maxGap.inSeconds || ts < lastTs);
    if (current == null || gap) {
      current = RecordingGroup(startSeq + i, ts == 0 ? null : ts, []);
      groups.add(current);
    } else if (current.startEpoch == null && ts != 0) {
      // First timed record of a group that began untimed: anchor it here.
      current = RecordingGroup(current.firstSeq, ts, current.frames);
      groups[groups.length - 1] = current;
    }
    current.frames.addAll(frames);
    if (ts != 0) lastTs = ts;
  }
  return groups.where((g) => g.frames.isNotEmpty).toList();
}

int _seqOf(File f) => int.parse(RegExp(r'ring_(\d+)_').firstMatch(f.path)!.group(1)!);
int _savedMsOf(File f) => int.parse(RegExp(r'ring_\d+_(\d+)\.rec$').firstMatch(f.path)!.group(1)!);

class OfflineAudioProcessor {
  /// Opus frame → PCM16 bytes (null if it can't be decoded).
  final Uint8List? Function(Uint8List frame) decode;

  /// 16 kHz mono PCM16 → timed segments.
  final Future<List<TranscriptSegment>> Function(Uint8List pcm) transcribe;

  /// Saves a finished conversation (summary, memories, tasks, database).
  final Future<void> Function(Conversation c) save;

  /// Distinguishes pendants so their sequence numbers can't collide.
  final String deviceKey;

  OfflineAudioProcessor({required this.decode, required this.transcribe, required this.save, required this.deviceKey});

  static String conversationId(String deviceKey, int firstSeq) =>
      const Uuid().v5(Namespace.url.value, 'omi-ring:$deviceKey:$firstSeq');

  /// Processes every pending batch in [dir]. Returns conversations saved.
  Future<int> processAll(Directory dir, {void Function(String status)? onStatus}) async {
    var saved = 0;
    for (final file in pendingRingFiles(dir)) {
      onStatus?.call('Transcribing offline audio…');
      saved += await processFile(file);
    }
    return saved;
  }

  Future<int> processFile(File file) async {
    final records = readRecords(await file.readAsBytes());
    final groups = groupRecords(records, _seqOf(file));
    var saved = 0;
    for (final g in groups) {
      final pcm = BytesBuilder(copy: false);
      for (final f in g.frames) {
        final p = decode(f);
        if (p != null) pcm.add(p);
      }
      final audio = pcm.takeBytes();
      final seconds = audio.length / 2 / 16000;
      if (seconds < 1) continue;

      final segments = await transcribe(audio);
      if (segments.isEmpty) continue; // silence

      final created = g.startEpoch != null
          ? DateTime.fromMillisecondsSinceEpoch(g.startEpoch! * 1000)
          // Pendant clock was unset: best guess is "just before it was fetched".
          : DateTime.fromMillisecondsSinceEpoch(_savedMsOf(file)).subtract(Duration(milliseconds: (seconds * 1000).round()));
      await save(Conversation(
        id: conversationId(deviceKey, g.firstSeq),
        createdAt: created,
        title: g.startEpoch == null ? 'Offline recording (time unknown)' : '',
        segments: segments,
      ));
      saved++;
    }
    await file.delete();
    debugPrint('Processed ${file.path}: ${groups.length} recording(s), $saved saved');
    return saved;
  }
}
