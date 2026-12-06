/// Home transcription: the phone only relays the pendant's audio.
///
/// Live Opus frames are cut into ~30 s Ogg files named by their start time and
/// queued in Documents/stream_upload; SyncService uploads them to omi-sync
/// (PUT /v1/stream/<pendant>/<start>.ogg), which transcribes them on the home
/// PC and builds the conversations the app later pulls. Nothing heavy runs on
/// the phone, so iOS has no reason to slow or close the app in the background.
import 'dart:io';
import 'dart:typed_data';
import 'package:path_provider/path_provider.dart';
import 'ogg_opus.dart';

/// One queued chunk: Documents/stream_upload/<pendant key>__<start ms>.ogg
class StreamChunkFile {
  final File file;
  final String deviceKey;
  final int startMs;
  StreamChunkFile(this.file, this.deviceKey, this.startMs);

  static final _name = RegExp(r'^([A-Za-z0-9][A-Za-z0-9_-]{0,63})__(\d{12,14})\.ogg$');

  static StreamChunkFile? fromFile(File f) {
    final m = _name.firstMatch(f.uri.pathSegments.last);
    return m == null ? null : StreamChunkFile(f, m.group(1)!, int.parse(m.group(2)!));
  }

  static String nameFor(String deviceKey, int startMs) => '${safeKey(deviceKey)}__$startMs.ogg';
}

/// The server accepts letters, digits, '-' and '_' (max 64).
String safeKey(String deviceKey) {
  final k = deviceKey.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '');
  if (k.isEmpty) return 'omi';
  return k.length > 64 ? k.substring(0, 64) : k;
}

Future<Directory> streamUploadDir() async =>
    Directory('${(await getApplicationDocumentsDirectory()).path}/stream_upload');

/// Writes an Ogg file atomically into [dir] for the uploader.
Future<File> queueChunk(Directory dir, String deviceKey, int startMs, List<Uint8List> frames) async {
  dir.createSync(recursive: true);
  final f = File('${dir.path}/${StreamChunkFile.nameFor(deviceKey, startMs)}');
  final tmp = File('${f.path}.tmp');
  await tmp.writeAsBytes(OggOpusWriter.build(frames), flush: true);
  await tmp.rename(f.path);
  return f;
}

/// Cuts a live stream of Opus frames into chunks of about [chunkLength].
///
/// Chunk start times follow on from each other exactly (start + audio length)
/// while frames keep arriving, so the server can stitch words cut at a chunk
/// edge. A pause in the stream (link drop, stop) re-anchors to the wall clock.
class HomeRelay {
  HomeRelay({
    required this.deviceKey,
    required this.onChunk,
    this.chunkLength = const Duration(seconds: 30),
    DateTime Function()? clock,
  }) : _clock = clock ?? DateTime.now;

  final String deviceKey;
  final Future<void> Function(String deviceKey, int startMs, List<Uint8List> frames) onChunk;
  final Duration chunkLength;
  final DateTime Function() _clock;

  /// A gap this long between frames means the stream paused.
  static const resyncAfter = Duration(milliseconds: 1500);

  final List<Uint8List> _frames = [];
  int _samples = 0; // 48 kHz samples in _frames
  int? _startMs;
  int? _nextStartMs; // where the next chunk begins if the stream continues
  DateTime? _lastFrameAt;

  int get bufferedMs => _samples ~/ 48;

  void add(Uint8List frame) {
    final now = _clock();
    if (_lastFrameAt != null && now.difference(_lastFrameAt!) > resyncAfter) {
      // The stream paused: close what we have and start again from the clock.
      flush();
      _nextStartMs = null;
    }
    _lastFrameAt = now;
    if (_frames.isEmpty) {
      final perFrame = OggOpusWriter.samplesPerPacket(frame) ~/ 48;
      _startMs = _nextStartMs ?? now.millisecondsSinceEpoch - perFrame;
    }
    _frames.add(frame);
    _samples += OggOpusWriter.samplesPerPacket(frame);
    if (_samples >= chunkLength.inMilliseconds * 48) flush();
  }

  /// Closes the current chunk (stop, disconnect, before a reminder clip).
  void flush() {
    if (_frames.isEmpty || _startMs == null) return;
    final frames = List<Uint8List>.of(_frames);
    final start = _startMs!;
    _nextStartMs = start + _samples ~/ 48;
    _frames.clear();
    _samples = 0;
    _startMs = null;
    onChunk(deviceKey, start, frames);
  }

  /// A pause the relay can't see (frames diverted elsewhere, e.g. a reminder).
  void breakStream() {
    flush();
    _nextStartMs = null;
    _lastFrameAt = null;
  }
}
