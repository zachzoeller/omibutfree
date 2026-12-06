/// Turns audio fetched from the pendant's offline storage into conversations.
///
/// A saved batch (ring_<seq>_<ms>.rec, raw 444-byte records) is split into
/// recordings wherever the record timestamps jump by more than [maxGap],
/// decoded, transcribed on the phone and saved with its real start time.
/// Conversation ids derive from ring sequence numbers, so processing the same
/// audio twice (crash mid-way, pendant offering a batch again) replaces
/// instead of duplicating. A batch file is deleted only when all its
/// conversations are saved.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';
import 'package:flutter/foundation.dart';
import 'package:uuid/uuid.dart';
import '../models/conversation.dart';
import 'ogg_opus.dart';
import 'ring_protocol.dart';
import 'ring_sync.dart';

class RecordingGroup {
  final int firstSeq; // ring sequence of its first record
  int? startEpoch; // UTC seconds of its first timed record, null if the clock was unset
  int? lastEpoch; // UTC seconds of its last timed record
  final List<Uint8List> frames = [];
  RecordingGroup(this.firstSeq, this.startEpoch) : lastEpoch = startEpoch;
}

/// Splits records into recordings at time gaps. Records without a usable
/// timestamp join the recording they follow.
List<RecordingGroup> groupRecords(List<Uint8List> records, int startSeq, {Duration maxGap = const Duration(minutes: 2)}) {
  final groups = <RecordingGroup>[];
  RecordingGroup? current;
  int? lastTs;
  for (var i = 0; i < records.length; i++) {
    final ts = RingProtocol.recordTimestamp(records[i]);
    final gap = ts != 0 && lastTs != null && (ts - lastTs > maxGap.inSeconds || ts < lastTs);
    if (current == null || gap) {
      current = RecordingGroup(startSeq + i, ts == 0 ? null : ts);
      groups.add(current);
    } else if (current.startEpoch == null && ts != 0) {
      current.startEpoch = ts; // began untimed: anchor at the first timed record
    }
    current.frames.addAll(RingProtocol.framesOfRecord(records[i]));
    if (ts != 0) {
      lastTs = ts;
      current.lastEpoch = ts;
    }
  }
  return groups.where((g) => g.frames.isNotEmpty).toList();
}

/// Where the last processed batch ended, so a recording that continues into
/// the next batch is appended to the same conversation instead of starting a
/// new one. Stored as offline_audio/continuation.json.
class Continuation {
  final String conversationId;
  final bool saved; // a conversation exists (false while only silence so far)
  final int createdAtMs;
  final int endSeq; // sequence right after the last processed record
  final int? lastEpoch;
  final double seconds; // audio so far, the offset for the next piece

  const Continuation({
    required this.conversationId,
    required this.saved,
    required this.createdAtMs,
    required this.endSeq,
    required this.lastEpoch,
    required this.seconds,
  });

  Map<String, dynamic> toJson() => {
        'conversationId': conversationId,
        'saved': saved,
        'createdAtMs': createdAtMs,
        'endSeq': endSeq,
        'lastEpoch': lastEpoch,
        'seconds': seconds,
      };

  static Continuation? fromJson(Map<String, dynamic> j) => Continuation(
        conversationId: j['conversationId'] as String,
        saved: j['saved'] as bool,
        createdAtMs: j['createdAtMs'] as int,
        endSeq: j['endSeq'] as int,
        lastEpoch: j['lastEpoch'] as int?,
        seconds: (j['seconds'] as num).toDouble(),
      );

  static File _file(Directory dir) => File('${dir.path}/continuation.json');

  static Continuation? load(Directory dir) {
    try {
      final f = _file(dir);
      return f.existsSync() ? fromJson(jsonDecode(f.readAsStringSync()) as Map<String, dynamic>) : null;
    } catch (_) {
      return null;
    }
  }

  static void store(Directory dir, Continuation? c) {
    final f = _file(dir);
    if (c == null) {
      if (f.existsSync()) f.deleteSync();
      return;
    }
    final tmp = File('${f.path}.tmp')..writeAsStringSync(jsonEncode(c.toJson()), flush: true);
    tmp.renameSync(f.path);
  }
}

int _seqOf(File f) => int.parse(RegExp(r'ring_(\d+)_').firstMatch(f.path)!.group(1)!);
int _savedMsOf(File f) => int.parse(RegExp(r'ring_\d+_(\d+)\.rec$').firstMatch(f.path)!.group(1)!);

class OfflineAudioProcessor {
  /// Opus frame → PCM16 bytes (null if it can't be decoded).
  final Uint8List? Function(Uint8List frame) decode;

  /// 16 kHz mono PCM16 → timed segments.
  final Future<List<TranscriptSegment>> Function(Uint8List pcm) transcribe;

  /// Saves a conversation (summary, memories, tasks, database).
  final Future<void> Function(Conversation c) save;

  /// Loads a saved conversation, to append the next piece of a recording.
  final Future<Conversation?> Function(String id) load;

  /// Distinguishes pendants so their sequence numbers can't collide.
  final String deviceKey;

  final Duration maxGap;

  /// Receives each piece of a saved conversation's audio as an Ogg Opus file
  /// (the pendant's own Opus frames, not re-encoded), to keep or upload.
  /// Named by conversation id and the piece's first ring sequence, so a
  /// re-run overwrites rather than duplicates.
  final Future<void> Function(String conversationId, int firstSeq, Uint8List ogg)? keepAudio;

  /// Queues a piece for the Parakeet second pass, with its start offset in
  /// the conversation.
  final Future<void> Function(String conversationId, double offsetSeconds, List<Uint8List> frames)? refine;

  OfflineAudioProcessor({
    required this.decode,
    required this.transcribe,
    required this.save,
    required this.load,
    required this.deviceKey,
    this.maxGap = const Duration(minutes: 2),
    this.keepAudio,
    this.refine,
  });

  /// Stable across re-fetches of the same audio (same position and start
  /// time), but different if the pendant's storage positions ever restart.
  static String conversationId(String deviceKey, int firstSeq, int? startEpoch) =>
      const Uuid().v5(Namespace.url.value, 'omi-ring:$deviceKey:$firstSeq:${startEpoch ?? 0}');

  /// Processes every pending batch in [dir], oldest first. Returns the number
  /// of conversation saves (new conversations and appended pieces).
  Future<int> processAll(Directory dir,
      {void Function(String status)? onStatus, bool Function()? shouldStop}) async {
    var saved = 0;
    for (final file in pendingRingFiles(dir)) {
      if (shouldStop?.call() ?? false) break;
      onStatus?.call('Transcribing offline audio…');
      saved += await processFile(file);
    }
    return saved;
  }

  bool _continues(Continuation? c, RecordingGroup g) {
    if (c == null || g.firstSeq != c.endSeq) return false; // not right after it
    if (c.lastEpoch == null || g.startEpoch == null) return true; // no clock to compare: contiguous is enough
    final gap = g.startEpoch! - c.lastEpoch!;
    return gap >= 0 && gap <= maxGap.inSeconds;
  }

  Future<int> processFile(File file) async {
    final dir = file.parent;
    final records = readRecords(await file.readAsBytes());
    final fileStart = _seqOf(file);
    final groups = groupRecords(records, fileStart, maxGap: maxGap);
    var cont = Continuation.load(dir);
    Continuation? next;
    var saves = 0;

    for (var i = 0; i < groups.length; i++) {
      final g = groups[i];
      final base = i == 0 && _continues(cont, g) ? cont : null;

      final pcm = BytesBuilder(copy: false);
      for (var k = 0; k < g.frames.length; k++) {
        final p = decode(g.frames[k]);
        if (p != null) pcm.add(p);
        if (k % 500 == 499) await Future<void>.delayed(Duration.zero); // keep the UI responsive
      }
      final audio = pcm.takeBytes();
      final seconds = audio.length / 2 / 16000;
      final offset = base?.seconds ?? 0;
      final segments = seconds >= 1 ? await transcribe(audio) : <TranscriptSegment>[];

      final id = base?.conversationId ?? conversationId(deviceKey, g.firstSeq, g.startEpoch);
      final createdAtMs = base?.createdAtMs ??
          (g.startEpoch != null
              ? g.startEpoch! * 1000
              // Pendant clock was unset: best guess is "just before it was fetched".
              : _savedMsOf(file) - (seconds * 1000).round());
      var saved = base?.saved ?? false;

      if (segments.isNotEmpty) {
        final shifted = [
          for (final s in segments)
            TranscriptSegment(
              text: s.text,
              speakerId: s.speakerId,
              startTime: s.startTime + offset,
              endTime: s.endTime + offset,
              isUser: s.isUser,
            ),
        ];
        final existing = saved ? await load(id) : null;
        // Re-run after a crash: this piece is already in the conversation.
        final alreadyMerged = existing != null &&
            existing.segments.isNotEmpty &&
            existing.segments.last.endTime > offset + 0.01;
        if (!alreadyMerged) {
          await save(Conversation(
            id: id,
            createdAt: DateTime.fromMillisecondsSinceEpoch(createdAtMs),
            title: existing?.title ?? (g.startEpoch == null && base == null ? 'Offline recording (time unknown)' : ''),
            summary: existing?.summary ?? '',
            segments: [...?existing?.segments, ...shifted],
          ));
          saves++;
        }
        saved = true;
      }

      // Keep the audio of anything that belongs to a conversation (silent
      // stretches inside one too, so playback stays continuous).
      if (saved && keepAudio != null && g.frames.isNotEmpty) {
        await keepAudio!(id, g.firstSeq, OggOpusWriter.build(g.frames));
      }
      if (saved && refine != null && segments.isNotEmpty) {
        await refine!(id, offset, g.frames);
      }

      if (i == groups.length - 1) {
        next = Continuation(
          conversationId: id,
          saved: saved,
          createdAtMs: createdAtMs,
          endSeq: fileStart + records.length,
          lastEpoch: g.lastEpoch ?? base?.lastEpoch,
          seconds: offset + seconds,
        );
      }
    }

    // File first, then the marker: a crash in between at worst splits a
    // recording; it can't duplicate or lose audio.
    await file.delete();
    Continuation.store(dir, groups.isEmpty ? cont : next);
    debugPrint('Processed ${file.path}: ${groups.length} recording(s), $saves save(s)');
    return saves;
  }
}

/// Home transcription: queues a fetched batch's recordings for upload as
/// ~30 s Ogg chunks named by their real start time, then deletes the batch.
/// [queue] writes one chunk (home_relay.queueChunk). Returns chunks queued.
Future<int> relayRingFile(
  File file,
  Future<void> Function(int startMs, List<Uint8List> frames) queue, {
  Duration chunkLength = const Duration(seconds: 30),
  Duration maxGap = const Duration(minutes: 2),
}) async {
  final records = readRecords(await file.readAsBytes());
  final groups = groupRecords(records, _seqOf(file), maxGap: maxGap);
  var queued = 0;
  for (final g in groups) {
    final totalMs = g.frames.fold<int>(0, (n, f) => n + OggOpusWriter.samplesPerPacket(f)) ~/ 48;
    // Pendant clock unset: best guess is "just before it was fetched".
    var start = g.startEpoch != null ? g.startEpoch! * 1000 : _savedMsOf(file) - totalMs;
    var chunk = <Uint8List>[];
    var samples = 0;
    for (final f in g.frames) {
      chunk.add(f);
      samples += OggOpusWriter.samplesPerPacket(f);
      if (samples >= chunkLength.inMilliseconds * 48) {
        await queue(start, chunk);
        queued++;
        start += samples ~/ 48;
        chunk = [];
        samples = 0;
      }
    }
    if (chunk.isNotEmpty) {
      await queue(start, chunk);
      queued++;
    }
  }
  await file.delete();
  return queued;
}
