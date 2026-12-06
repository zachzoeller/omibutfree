/// Second pass: re-transcribes saved pendant audio with Parakeet and replaces
/// the live (Kroko) text of that stretch of the conversation.
///
/// Jobs are files in Documents/refine: `<conversationId>__<offsetMs>.opus`,
/// the conversation's Opus frames (u16 LE length + frame) starting
/// `offsetMs` into the conversation. Live conversations are one job at
/// offset 0; offline recordings arriving in pieces are one job per piece.
/// Replacing only the job's time range makes re-running a job harmless and
/// lets pieces be improved as they arrive.
import 'debug_log.dart';
import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';

import '../models/conversation.dart';
import 'opus_decoder_service.dart';
import 'parakeet_service.dart';
import 'settings_service.dart';

class RefineJob {
  final File file;
  final String conversationId;
  final double offsetSeconds;
  RefineJob(this.file, this.conversationId, this.offsetSeconds);

  static final _name = RegExp(r'^(.+)__(\d+)\.opus$');

  static RefineJob? fromFile(File f) {
    final m = _name.firstMatch(f.uri.pathSegments.last);
    if (m == null) return null;
    return RefineJob(f, m.group(1)!, int.parse(m.group(2)!) / 1000);
  }
}

/// Writes Opus frames as u16 LE length + bytes.
void writeFrames(IOSink sink, Uint8List frame) {
  if (frame.isEmpty || frame.length > maxOpusFrame) return;
  sink.add([frame.length & 0xff, (frame.length >> 8) & 0xff]);
  sink.add(frame);
}

/// Largest valid Opus frame (RFC 6716).
const maxOpusFrame = 1275;

/// Reads frames back. A real Opus frame is never empty, so zero lengths are
/// damage (iOS can leave a zero-filled hole when the app is killed mid-write)
/// and are skipped: decoded, each would become 20 ms of made-up audio, and a
/// hole of a few MB turned into hours of it and a memory kill. A length no
/// Opus frame can have means the framing is lost: stop there.
List<Uint8List> readFrames(Uint8List bytes) {
  final out = <Uint8List>[];
  var o = 0;
  while (o + 2 <= bytes.length) {
    final n = bytes[o] | (bytes[o + 1] << 8);
    o += 2;
    if (n == 0) continue;
    if (n > maxOpusFrame) break;
    if (o + n > bytes.length) break; // torn write at the end
    out.add(Uint8List.sublistView(bytes, o, o + n));
    o += n;
  }
  return out;
}

/// The refined segments take the place of the old ones in
/// [offset, offset + duration); everything else is kept. If the second pass
/// heard nothing, the old text stays rather than being wiped.
List<TranscriptSegment> replaceRange(
  List<TranscriptSegment> existing,
  List<TranscriptSegment> refined,
  double offset,
  double duration,
) {
  if (refined.isEmpty) return existing;
  final end = offset + duration + 0.5; // live segments can run slightly past
  final kept = existing.where((s) => s.startTime < offset - 0.01 || s.startTime >= end).toList();
  final shifted = [
    for (final s in refined)
      TranscriptSegment(
        text: s.text,
        speakerId: s.speakerId,
        startTime: s.startTime + offset,
        endTime: s.endTime + offset,
        isUser: s.isUser,
      ),
  ];
  return [...kept, ...shifted]..sort((a, b) => a.startTime.compareTo(b.startTime));
}

/// Records a live conversation's pendant audio to a job file. Synchronous
/// (frames arrive every 20 ms; an async open could race and split a file).
class LiveAudioRecorder {
  final String dirPath;
  LiveAudioRecorder(this.dirPath);

  IOSink? _sink;
  File? _part;
  String? conversationId;

  bool get isOpen => _sink != null;

  void append(String convId, Uint8List frame) {
    if (conversationId != convId) {
      discard();
      Directory(dirPath).createSync(recursive: true);
      _part = File('$dirPath/${convId}__0.opus.part');
      _sink = _part!.openWrite();
      conversationId = convId;
    }
    writeFrames(_sink!, frame);
  }

  /// The conversation was saved: its audio becomes a job.
  Future<bool> finish(String convId) async {
    if (conversationId != convId) return false;
    final sink = _sink!, part = _part!;
    _sink = null;
    _part = null;
    conversationId = null;
    await sink.flush();
    await sink.close();
    await part.rename(part.path.substring(0, part.path.length - '.part'.length));
    return true;
  }

  /// The conversation was dropped (nothing said): throw its audio away.
  void discard() {
    final sink = _sink, part = _part;
    _sink = null;
    _part = null;
    conversationId = null;
    if (sink != null) {
      sink.close().whenComplete(() {
        if (part != null && part.existsSync()) part.deleteSync();
      });
    }
  }
}

class RefineService extends ChangeNotifier {
  RefineService._();
  static final RefineService instance = RefineService._();

  Future<Conversation?> Function(String id)? _load;
  Future<void> Function(Conversation c)? _save;

  bool _running = false;

  /// Set while the app is in the background: the Parakeet pass needs about
  /// 1 GB, which risks iOS ending the app mid-recording. Work stops between
  /// pieces and resumes when the app is opened.
  bool paused = false;
  String _status = '';
  int _pending = 0;
  int _refined = 0;
  String _lastError = '';

  bool get isRunning => _running;
  String get status => _status;
  int get pending => _pending;
  int get refinedThisSession => _refined;
  String get lastError => _lastError;

  static Future<Directory> jobsDir() async => Directory('${(await getApplicationDocumentsDirectory()).path}/refine');

  void configure({required Future<Conversation?> Function(String) load, required Future<void> Function(Conversation) save}) {
    _load = load;
    _save = save;
  }

  /// Queues one piece of audio (offline recordings).
  Future<void> addJob(String conversationId, double offsetSeconds, List<Uint8List> frames) async {
    final dir = await jobsDir();
    dir.createSync(recursive: true);
    final f = File('${dir.path}/${conversationId}__${(offsetSeconds * 1000).round()}.opus');
    final tmp = File('${f.path}.tmp');
    final sink = tmp.openWrite();
    for (final fr in frames) {
      writeFrames(sink, fr);
    }
    await sink.close();
    await tmp.rename(f.path);
  }

  Future<List<RefineJob>> _jobs() async {
    final dir = await jobsDir();
    if (!dir.existsSync()) return [];
    final files = dir.listSync().whereType<File>().where((f) => f.path.endsWith('.opus')).toList()
      ..sort((a, b) => a.statSync().modified.compareTo(b.statSync().modified));
    return [for (final f in files) RefineJob.fromFile(f)].whereType<RefineJob>().toList();
  }

  Future<void> refreshPending() async {
    _pending = (await _jobs()).length;
    notifyListeners();
  }

  void _set(String s) {
    _status = s;
    notifyListeners();
  }

  /// Short trace in preferences (refine_debug), readable off the phone.
  void _trace(String line) {
    final t = DateTime.now().toIso8601String().substring(11, 19);
    final prev = SettingsService.prefs.getString('refine_debug') ?? '';
    final lines = '$prev\n$t $line'.trim().split('\n');
    SettingsService.prefs.setString('refine_debug', lines.skip(lines.length > 40 ? lines.length - 40 : 0).join('\n'));
  }

  /// Works through the queue. Safe to call often.
  Future<void> process() async {
    if (_running || paused || _load == null || _save == null) return;
    // Home mode: the NAS transcribes; Parakeet (~2 GB) must not load on the
    // phone (in the background it got the app killed over and over).
    if (!SettingsService.refineEnabled || SettingsService.useHome) {
      await refreshPending();
      return;
    }
    _running = true;
    _lastError = '';
    OpusDecoderService? decoder;
    try {
      var jobs = await _jobs();
      _pending = jobs.length;
      if (jobs.isEmpty) return;
      _trace('process: ${jobs.length} job(s), model ready=${await ParakeetService.isReady()}');

      if (!await ParakeetService.isReady()) {
        final net = await Connectivity().checkConnectivity();
        if (!net.contains(ConnectivityResult.wifi) && !net.contains(ConnectivityResult.ethernet)) {
          _set('Waiting for Wi-Fi to download the Parakeet model (460 MB)');
          _trace('waiting for Wi-Fi ($net)');
          return;
        }
        _set('Downloading the Parakeet model (460 MB)…');
        await ParakeetService.ensureDownloaded();
      }

      decoder = OpusDecoderService();
      await decoder.initialize();
      while (jobs.isNotEmpty && !paused) {
        final job = jobs.first;
        _set('Improving transcripts · ${jobs.length} left');
        await _run(job, decoder);
        jobs = await _jobs();
        _pending = jobs.length;
      }
    } catch (e) {
      _lastError = '$e';
      _trace('error: $e');
      debugPrint('Refine failed: $e');
    } finally {
      decoder?.dispose();
      _running = false;
      _set('');
      await refreshPending();
    }
  }

  /// Audio is decoded and transcribed this many frames (10 minutes) at a
  /// time, so a long conversation never needs more than a few tens of MB.
  static const chunkFrames = 30000;

  /// A job started this many times without finishing (the app died or was
  /// ended by iOS each time) is set aside (refine/failed)
  /// instead of crashing the app on every start.
  static const maxAttempts = 3;

  /// Counts starts of a job in `<job>.attempts`, written before the work so
  /// it survives a kill. Returns false when the job has been set aside.
  Future<bool> _guard(RefineJob job) async {
    final marker = File('${job.file.path}.attempts');
    final tries = marker.existsSync() ? int.tryParse(marker.readAsStringSync().trim()) ?? 0 : 0;
    if (tries >= maxAttempts) {
      final failed = Directory('${job.file.parent.path}/failed')..createSync(recursive: true);
      await job.file.rename('${failed.path}/${job.file.uri.pathSegments.last}');
      if (marker.existsSync()) marker.deleteSync();
      dlog('refine: set aside ${job.conversationId.substring(0, 8)} after $tries failed tries');
      _trace('set aside ${job.conversationId.substring(0, 8)}@${job.offsetSeconds}s after $tries tries');
      return false;
    }
    marker.writeAsStringSync('${tries + 1}', flush: true);
    return true;
  }

  /// Takes back the start counted by [_guard]: the job was paused, not failed.
  void _unguard(RefineJob job) {
    final marker = File('${job.file.path}.attempts');
    if (!marker.existsSync()) return;
    final tries = int.tryParse(marker.readAsStringSync().trim()) ?? 1;
    if (tries <= 1) {
      marker.deleteSync();
    } else {
      marker.writeAsStringSync('${tries - 1}', flush: true);
    }
  }

  Future<void> _finish(RefineJob job) async {
    if (job.file.existsSync()) await job.file.delete();
    final marker = File('${job.file.path}.attempts');
    if (marker.existsSync()) marker.deleteSync();
  }

  Future<void> _run(RefineJob job, OpusDecoderService decoder) async {
    dlog('refine: job ${job.conversationId.substring(0, 8)}@${job.offsetSeconds}s ${job.file.lengthSync()} bytes');
    if (!await _guard(job)) return;
    final frames = readFrames(await job.file.readAsBytes());
    dlog('refine: ${frames.length} frames');
    var conv = await _load!(job.conversationId);
    if (conv == null || frames.length < 25) {
      // Conversation deleted, or no audio: nothing to improve.
      dlog('refine: ${conv == null ? 'conversation missing' : 'no audio'}');
      await _finish(job);
      return;
    }
    final sw = Stopwatch()..start();
    var total = 0;
    var offset = job.offsetSeconds;
    for (var start = 0; start < frames.length; start += chunkFrames) {
      if (paused) {
        // Pieces already done are saved; redoing them later gives the same text.
        dlog('refine: paused (app in background)');
        _unguard(job);
        return;
      }
      final end = start + chunkFrames < frames.length ? start + chunkFrames : frames.length;
      final pcm = BytesBuilder(copy: false);
      for (var i = start; i < end; i++) {
        final p = decoder.decode(frames[i]);
        if (p != null) pcm.add(p);
        // Decoding runs on the main isolate: let the UI breathe.
        if (i % 500 == 499) await Future<void>.delayed(Duration.zero);
      }
      final audio = pcm.takeBytes();
      final seconds = audio.length / 2 / 16000;
      dlog('refine: piece @${offset.toStringAsFixed(0)}s ${seconds.toStringAsFixed(0)} s, parakeet start');
      if (seconds >= 0.5) {
        final refined = await ParakeetService.transcribeInBackground(audio);
        dlog('refine: parakeet done, ${refined.length} segments');
        // Reload: the conversation may have changed while Parakeet ran.
        conv = await _load!(job.conversationId);
        if (conv == null) break;
        conv.segments = replaceRange(conv.segments, refined, offset, seconds);
        await _save!(conv);
        total += refined.length;
      }
      offset += seconds;
    }
    _trace('job ${job.conversationId.substring(0, 8)}@${job.offsetSeconds}s: ${(offset - job.offsetSeconds).toStringAsFixed(0)} s audio, '
        '$total segments in ${sw.elapsed.inSeconds} s');
    await _finish(job);
    _refined++;
    debugPrint('Refined ${job.conversationId} @${job.offsetSeconds}s: $total segments');
  }
}
